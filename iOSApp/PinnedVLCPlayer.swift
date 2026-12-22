import AVFoundation
import Combine
import Foundation
import MobileVLCKit
import Network
import OSLog
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum StreamProxyError: LocalizedError, Sendable {
    case invalidRemoteResponse
    case missingFileLength
    case remoteStatus(Int)
    case invalidRange

    var errorDescription: String? {
        switch self {
        case .invalidRemoteResponse:
            "Mac 返回了无效的流媒体响应。"
        case .missingFileLength:
            "无法读取视频大小，文件可能为空或已被移除。"
        case .remoteStatus(401):
            "设备配对已失效，请重新扫描 Mac 二维码。"
        case .remoteStatus(403):
            "Mac 拒绝了访问请求，请检查配对状态。"
        case .remoteStatus(404):
            "Mac 上的该视频已移动或删除，请返回刷新目录。"
        case .remoteStatus(let code):
            "Mac 流媒体响应异常（HTTP \(code)）。"
        case .invalidRange:
            "请求的视频字节范围无效。"
        }
    }
}

private struct LocalHTTPRequest: Sendable {
    let method: String
    let headers: [String: String]
    let prefersKeepAlive: Bool
    let consumedBytes: Int
}

private enum LocalHTTPParser {
    static func parse(_ data: Data, expectedPath: String) throws -> LocalHTTPRequest? {
        guard let marker = data.range(of: Data([13, 10, 13, 10])) else {
            guard data.count <= 16_384 else { throw StreamProxyError.invalidRemoteResponse }
            return nil
        }
        guard marker.upperBound <= 16_384,
              let headerText = String(data: data[..<marker.lowerBound], encoding: .ascii) else {
            throw StreamProxyError.invalidRemoteResponse
        }
        let lines = headerText.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count == 3,
              (parts[2] == "HTTP/1.0" || parts[2] == "HTTP/1.1") else {
            throw StreamProxyError.invalidRemoteResponse
        }
        let targetPath = URLComponents(string: "http://127.0.0.1" + String(parts[1]))?.path ?? String(parts[1])
        guard targetPath == expectedPath else {
            throw StreamProxyError.invalidRemoteResponse
        }
        let method = String(parts[0])
        guard method == "GET" || method == "HEAD" else {
            throw StreamProxyError.invalidRemoteResponse
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                headers[name] = value
            }
        }
        let conn = headers["connection"]?.lowercased()
        let keepAlive = parts[2] == "HTTP/1.0" ? (conn == "keep-alive") : (conn != "close")
        return LocalHTTPRequest(
            method: method,
            headers: headers,
            prefersKeepAlive: keepAlive,
            consumedBytes: marker.upperBound
        )
    }
}

/// 零逐字节开销的 URLSessionDataDelegate 分片拉取器：直接接收底层 CFNetwork 聚合 Data 块并流式回调。
private final class UpstreamChunkTask: PinnedSessionDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private let expectedLower: Int64
    private let expectedUpper: Int64
    private let totalLength: Int64
    private let expectedValidator: NearviewSourceVersion.Validator?
    private let onChunk: @Sendable (Data) async throws -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int64, Error>?
    private var dataTask: URLSessionDataTask?
    private var pendingChunks: [Data] = []
    private var isDraining = false
    private var bufferedBytes = 0
    private var receivedBytes: Int64 = 0
    private var completedFromNetwork = false
    private var networkError: Error?
    private var finished = false
    private var taskSuspended = false

    private static let highWatermark = 4 * 1_024 * 1_024
    private static let lowWatermark = 1 * 1_024 * 1_024

    init(
        payload: PairingPayload,
        lower: Int64,
        upper: Int64,
        totalLength: Int64,
        expectedValidator: NearviewSourceVersion.Validator?,
        onChunk: @escaping @Sendable (Data) async throws -> Void
    ) {
        self.expectedLower = lower
        self.expectedUpper = upper
        self.totalLength = totalLength
        self.expectedValidator = expectedValidator
        self.onChunk = onChunk
        super.init(pin: payload.certificateSHA256, host: payload.host, port: payload.port)
    }

    func execute(using session: URLSession, request: URLRequest) async throws -> Int64 {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if finished {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                let task = session.dataTask(with: request)
                task.delegate = self
                self.dataTask = task
                lock.unlock()
                task.resume()
            }
        } onCancel: { [weak self] in
            self?.abort(CancellationError())
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            abort(StreamProxyError.invalidRemoteResponse)
            return
        }
        let expectedCount = expectedUpper - expectedLower + 1
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard http.statusCode == 206,
              http.value(forHTTPHeaderField: "Content-Range") == "bytes \(expectedLower)-\(expectedUpper)/\(totalLength)",
              http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) == expectedCount,
              encoding == nil || encoding == "identity" else {
            completionHandler(.cancel)
            let err: Error = http.statusCode == 206
                ? StreamProxyError.invalidRange
                : StreamProxyError.remoteStatus(http.statusCode)
            abort(err)
            return
        }
        if let expectedValidator, let actual = NearviewSourceVersion.validator(http), actual.value != expectedValidator.value {
            completionHandler(.cancel)
            abort(StreamProxyError.remoteStatus(409))
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        var shouldStartDrain = false
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        pendingChunks.append(data)
        bufferedBytes += data.count
        if bufferedBytes >= Self.highWatermark, !taskSuspended {
            taskSuspended = true
            dataTask.suspend()
        }
        if !isDraining {
            isDraining = true
            shouldStartDrain = true
        }
        lock.unlock()

        if shouldStartDrain {
            Task { await self.drainLoop() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        var shouldStartDrain = false
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        completedFromNetwork = true
        networkError = error
        if !isDraining {
            isDraining = true
            shouldStartDrain = true
        }
        lock.unlock()

        if shouldStartDrain {
            Task { await self.drainLoop() }
        }
    }

    private func drainLoop() async {
        while true {
            let nextChunk: Data? = lock.withLock {
                if finished { return nil }
                guard !pendingChunks.isEmpty else { return nil }
                let chunk = pendingChunks.removeFirst()
                bufferedBytes -= chunk.count
                if taskSuspended && bufferedBytes <= Self.lowWatermark {
                    taskSuspended = false
                    dataTask?.resume()
                }
                return chunk
            }

            if let nextChunk {
                do {
                    try await onChunk(nextChunk)
                    lock.withLock {
                        receivedBytes += Int64(nextChunk.count)
                    }
                } catch {
                    abort(error)
                    return
                }
            } else {
                let doneState: Result<Int64, Error>? = lock.withLock {
                    if finished { return nil }
                    if !pendingChunks.isEmpty { return nil }
                    guard completedFromNetwork else {
                        isDraining = false
                        return nil
                    }
                    let expectedCount = expectedUpper - expectedLower + 1
                    if let networkError {
                        return .failure(networkError)
                    } else if receivedBytes == expectedCount {
                        return .success(receivedBytes)
                    } else {
                        return .failure(URLError(.networkConnectionLost))
                    }
                }
                if let doneState {
                    complete(doneState)
                    return
                }
                let stillDraining = lock.withLock { isDraining && !finished }
                if !stillDraining { return }
            }
        }
    }

    private func abort(_ error: Error) {
        complete(.failure(error))
    }

    private func complete(_ result: Result<Int64, Error>) {
        let (pendingContinuation, taskToCancel, wasSuspended): (CheckedContinuation<Int64, Error>?, URLSessionDataTask?, Bool) = lock.withLock {
            guard !finished else { return (nil, nil, false) }
            finished = true
            pendingChunks.removeAll()
            let cont = continuation
            let t = dataTask
            let susp = taskSuspended
            continuation = nil
            dataTask = nil
            taskSuspended = false
            return (cont, t, susp)
        }
        if wasSuspended {
            taskToCancel?.resume()
        }
        taskToCancel?.cancel()
        pendingContinuation?.resume(with: result)
    }
}

private struct ClientSocketClosedError: Error {}

private final class LockedOffset: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64

    init(_ initial: Int64 = 0) {
        self.value = initial
    }

    func advance(by delta: Int64) -> Int64 {
        lock.withLock {
            let current = value
            value += delta
            return current
        }
    }

    var current: Int64 {
        lock.withLock { value }
    }
}

/// 本地 127.0.0.1 HTTP/1.1 Keep-Alive 流媒体代理（同时服务 AVPlayer 与 MobileVLCKit）：
/// - 支持最多 64 路并发本地 Range 探测与连接复用；
/// - 远端采用 16 MiB 滑动分窗 + Keep-Alive TLS 连接池 + 多区间 LRU 内存缓存；
/// - 严格区分“播放器本地主动断开探测连接”与“远端 Mac 真实故障”，彻底根除拖动/加载误杀播放器的问题。
final class LocalMediaProxy: @unchecked Sendable {
    private static let upstreamWindowSize: Int64 = 16 * 1_024 * 1_024
    private static let smallProbePrefetchSize: Int64 = 1 * 1_024 * 1_024
    private static let maxLocalClients = 64

    private final class ProxyClient: @unchecked Sendable {
        let id = UUID()
        let connection: NWConnection
        var buffer = Data()
        var activeTask: Task<Void, Never>?
        var closed = false

        init(_ connection: NWConnection) {
            self.connection = connection
        }
    }

    private let pathComponents: [String]
    private let fileExtension: String
    private let expectedLocalPath: String
    private let onFatalRemoteError: @Sendable (Error) -> Void
    private let onTransferRate: @Sendable (Double) -> Void
    private let onEndpointUpdated: (@Sendable (PairingPayload) -> Void)?

    private let serverQueue = DispatchQueue(label: "app.nearview.ios.local-proxy", qos: .userInitiated)
    private var listener: NWListener?
    private var startContinuation: CheckedContinuation<URL, Error>?
    private var clients: [UUID: ProxyClient] = [:]
    private var rateTimer: DispatchSourceTimer?
    private var stopped = false

    private let stateLock = NSLock()
    private var currentPayload: PairingPayload
    private var upstreamSession: URLSession
    private var cachedFileLength: Int64?
    private var cachedContentType: String
    private var cachedValidator: NearviewSourceVersion.Validator?
    private var transferredBytes = 0.0
    private var lastSampleUptime = ProcessInfo.processInfo.systemUptime

    private let memoryBuffer = PlaybackMemoryBuffer()

    init(
        pathComponents: [String],
        filename: String,
        payload: PairingPayload,
        onFatalRemoteError: @escaping @Sendable (Error) -> Void,
        onTransferRate: @escaping @Sendable (Double) -> Void,
        onEndpointUpdated: (@Sendable (PairingPayload) -> Void)? = nil
    ) throws {
        self.pathComponents = pathComponents
        self.currentPayload = payload
        self.onFatalRemoteError = onFatalRemoteError
        self.onTransferRate = onTransferRate
        self.onEndpointUpdated = onEndpointUpdated

        let rawExt = (filename as NSString).pathExtension.lowercased()
        let ext = VideoCatalog.videoExtensions.contains(rawExt) ? rawExt : "mp4"
        self.fileExtension = ext
        let token = try PairingSecrets.randomHex(bytes: 24)
        self.expectedLocalPath = "/\(token)/video.\(ext)"
        self.cachedContentType = UTType(filenameExtension: ext)?.preferredMIMEType
            ?? (ext == "mkv" ? "video/x-matroska" : "application/octet-stream")
        self.upstreamSession = Self.makeSession(for: payload)
    }

    private static func makeSession(for payload: PairingPayload) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 0
        config.httpMaximumConnectionsPerHost = 6
        config.httpShouldUsePipelining = false
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let delegate = PinnedSessionDelegate(pin: payload.certificateSHA256, host: payload.host, port: payload.port)
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    func start() async throws -> URL {
        // 先验证远端文件元数据（含自动 Bonjour 寻址恢复），确保交给播放器的代理立即可读
        _ = try await ensureRemoteMetadata()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                serverQueue.async { [self] in
                    guard !stopped else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let tcp = NWProtocolTCP.Options()
                        tcp.noDelay = true
                        let params = NWParameters(tls: nil, tcp: tcp)
                        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
                        let listener = try NWListener(using: params)
                        self.listener = listener
                        self.startContinuation = continuation

                        listener.stateUpdateHandler = { [weak self] state in
                            self?.handleListenerState(state)
                        }
                        listener.newConnectionHandler = { [weak self] conn in
                            self?.acceptClient(conn)
                        }
                        listener.start(queue: serverQueue)
                        startRateTimer()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: { [weak self] in
            self?.stop()
        }
    }

    func stop() {
        memoryBuffer.clear()
        let oldSession: URLSession = stateLock.withLock {
            upstreamSession
        }
        oldSession.invalidateAndCancel()

        serverQueue.async { [self] in
            guard !stopped else { return }
            stopped = true
            rateTimer?.cancel()
            rateTimer = nil
            onTransferRate(0)
            if let cont = startContinuation {
                startContinuation = nil
                cont.resume(throwing: CancellationError())
            }
            listener?.stateUpdateHandler = nil
            listener?.newConnectionHandler = nil
            listener?.cancel()
            listener = nil
            for client in clients.values {
                client.closed = true
                client.activeTask?.cancel()
                client.connection.cancel()
            }
            clients.removeAll()
        }
    }

    private func startRateTimer() {
        let timer = DispatchSource.makeTimerSource(queue: serverQueue)
        timer.schedule(deadline: .now() + 1, repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, !stopped else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let rate = stateLock.withLock { () -> Double in
                let elapsed = max(now - lastSampleUptime, 0.001)
                let value = transferredBytes / elapsed
                transferredBytes = 0
                lastSampleUptime = now
                return value
            }
            onTransferRate(rate)
        }
        self.rateTimer = timer
        timer.resume()
    }

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            guard let port = listener?.port,
                  let url = URL(string: "http://127.0.0.1:\(port.rawValue)\(expectedLocalPath)") else {
                if let cont = startContinuation {
                    startContinuation = nil
                    cont.resume(throwing: StreamProxyError.invalidRemoteResponse)
                }
                return
            }
            if let cont = startContinuation {
                startContinuation = nil
                cont.resume(returning: url)
            }
        case .failed(let error):
            if let cont = startContinuation {
                startContinuation = nil
                cont.resume(throwing: error)
            }
            stop()
        case .cancelled:
            if let cont = startContinuation {
                startContinuation = nil
                cont.resume(throwing: CancellationError())
            }
        default:
            break
        }
    }

    private func acceptClient(_ connection: NWConnection) {
        guard !stopped, clients.count < Self.maxLocalClients else {
            connection.cancel()
            return
        }
        let client = ProxyClient(connection)
        clients[client.id] = client
        connection.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .ready:
                self.readNextRequest(client)
            case .failed, .cancelled:
                self.closeClient(client)
            default:
                break
            }
        }
        connection.start(queue: serverQueue)
    }

    private func closeClient(_ client: ProxyClient) {
        guard !client.closed else { return }
        client.closed = true
        clients.removeValue(forKey: client.id)
        client.activeTask?.cancel()
        client.activeTask = nil
        client.connection.stateUpdateHandler = nil
        client.connection.cancel()
    }

    private func readNextRequest(_ client: ProxyClient) {
        guard !stopped, !client.closed, client.activeTask == nil else { return }
        if !client.buffer.isEmpty {
            do {
                if let req = try LocalHTTPParser.parse(client.buffer, expectedPath: expectedLocalPath) {
                    client.buffer.removeFirst(req.consumedBytes)
                    dispatchRequest(req, for: client)
                    return
                }
            } catch {
                closeClient(client)
                return
            }
        }
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self, weak client] data, _, complete, error in
            guard let self, let client, !self.stopped, !client.closed else { return }
            if error != nil {
                self.closeClient(client)
                return
            }
            if let data, !data.isEmpty {
                client.buffer.append(data)
            }
            do {
                if let req = try LocalHTTPParser.parse(client.buffer, expectedPath: self.expectedLocalPath) {
                    client.buffer.removeFirst(req.consumedBytes)
                    self.dispatchRequest(req, for: client)
                } else if complete {
                    self.closeClient(client)
                } else {
                    self.readNextRequest(client)
                }
            } catch {
                self.closeClient(client)
            }
        }
    }

    private func dispatchRequest(_ request: LocalHTTPRequest, for client: ProxyClient) {
        client.activeTask = Task { [weak self, weak client] in
            guard let self, let client else { return }
            let keepOpen = await self.serve(request: request, over: client.connection)
            self.serverQueue.async { [weak self, weak client] in
                guard let self, let client, !client.closed else { return }
                client.activeTask = nil
                if keepOpen && request.prefersKeepAlive && !self.stopped {
                    self.readNextRequest(client)
                } else {
                    self.closeClient(client)
                }
            }
        }
    }

    private func serve(request: LocalHTTPRequest, over connection: NWConnection) async -> Bool {
        var headersSent = false
        do {
            try Task.checkCancellation()
            let meta = try await ensureRemoteMetadata()
            let totalSize = meta.length

            if request.method == "HEAD" {
                try await sendResponseHeader(
                    status: 200,
                    contentType: meta.contentType,
                    contentLength: totalSize,
                    etag: meta.validator?.value,
                    contentRange: nil,
                    keepAlive: request.prefersKeepAlive,
                    to: connection
                )
                return true
            }

            let rangeHeader = request.headers["range"]
            let multiRange = rangeHeader?.contains(",") == true
            let bounds: (lower: Int64, upper: Int64)
            if multiRange || rangeHeader == nil {
                bounds = (0, totalSize - 1)
            } else {
                bounds = try Self.parseRange(rangeHeader!, totalLength: totalSize)
            }

            let isPartial = rangeHeader != nil && !multiRange
            let status = isPartial ? 206 : 200
            let contentRange = isPartial ? "bytes \(bounds.lower)-\(bounds.upper)/\(totalSize)" : nil
            let expectedLength = bounds.upper - bounds.lower + 1

            try await sendResponseHeader(
                status: status,
                contentType: meta.contentType,
                contentLength: expectedLength,
                etag: meta.validator?.value,
                contentRange: contentRange,
                keepAlive: request.prefersKeepAlive,
                to: connection
            )
            headersSent = true

            var cursor = bounds.lower
            while cursor <= bounds.upper {
                try Task.checkCancellation()
                if let cached = memoryBuffer.read(from: cursor, through: bounds.upper) {
                    try await sendToLocalClient(cached, over: connection)
                    cursor += Int64(cached.count)
                    continue
                }
                // 对极小头部探测（如 AVPlayer 首包 bytes=0-1）顺带预热前 1 MiB 缓存，减少往返次数
                if bounds.upper - cursor < 64 * 1_024, cursor < Self.smallProbePrefetchSize {
                    let prefetchUpper = min(totalSize - 1, cursor + Self.smallProbePrefetchSize - 1)
                    try await warmCacheWindow(lower: cursor, upper: prefetchUpper, totalLength: totalSize)
                    if let cached = memoryBuffer.read(from: cursor, through: bounds.upper) {
                        try await sendToLocalClient(cached, over: connection)
                        cursor += Int64(cached.count)
                        continue
                    }
                }
                let windowUpper = min(bounds.upper, cursor + Self.upstreamWindowSize - 1)
                let streamed = try await streamUpstreamWindow(
                    lower: cursor,
                    upper: windowUpper,
                    totalLength: totalSize,
                    to: connection
                )
                cursor += streamed
            }
            return true
        } catch is CancellationError {
            return false
        } catch is ClientSocketClosedError {
            // AVPlayer / VLC 在定位索引或拖动时主动关闭本地连接属于正常行为，绝不视作播放失败
            return false
        } catch let error as StreamProxyError {
            if case .invalidRange = error, !headersSent {
                let len = stateLock.withLock { cachedFileLength ?? 0 }
                try? await sendResponseHeader(
                    status: 416,
                    contentType: "application/octet-stream",
                    contentLength: 0,
                    etag: nil,
                    contentRange: "bytes */\(len)",
                    keepAlive: false,
                    to: connection
                )
                return false
            }
            onFatalRemoteError(error)
            return false
        } catch {
            if !Task.isCancelled {
                onFatalRemoteError(error)
            }
            return false
        }
    }

    private func ensureRemoteMetadata() async throws -> (length: Int64, contentType: String, validator: NearviewSourceVersion.Validator?) {
        if let existing = stateLock.withLock({ () -> (Int64, String, NearviewSourceVersion.Validator?)? in
            guard let len = cachedFileLength else { return nil }
            return (len, cachedContentType, cachedValidator)
        }) {
            return existing
        }

        var attempt = 0
        var didTryBonjour = false
        while true {
            try Task.checkCancellation()
            let (payload, session) = stateLock.withLock { (currentPayload, upstreamSession) }
            guard let originURL = payload.url(pathComponents: pathComponents) else {
                throw StreamProxyError.invalidRemoteResponse
            }
            var request = URLRequest(url: originURL)
            request.httpMethod = "HEAD"
            request.setValue(payload.basicAuthorizationHeader, forHTTPHeaderField: "Authorization")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
            do {
                let (_, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw StreamProxyError.invalidRemoteResponse
                }
                guard http.statusCode == 200 else {
                    throw StreamProxyError.remoteStatus(http.statusCode)
                }
                guard let lenStr = http.value(forHTTPHeaderField: "Content-Length"),
                      let len = Int64(lenStr), len > 0 else {
                    throw StreamProxyError.missingFileLength
                }
                let mime = http.value(forHTTPHeaderField: "Content-Type") ?? cachedContentType
                let validator = NearviewSourceVersion.validator(http)
                memoryBuffer.setFileLength(len)
                stateLock.withLock {
                    cachedFileLength = len
                    cachedContentType = mime
                    cachedValidator = validator
                }
                return (len, mime, validator)
            } catch {
                if !didTryBonjour, (error as NSError).domain == NSURLErrorDomain, !Task.isCancelled {
                    didTryBonjour = true
                    if let resolved = await PeerDiscovery().resolve(payload) {
                        updateEndpoint(resolved)
                        continue
                    }
                }
                attempt += 1
                guard PinnedTransferRetry.shouldRetry(error, attempt: attempt) else {
                    throw error
                }
                try await Task.sleep(for: .milliseconds(Int64(PinnedTransferRetry.delay(for: attempt) * 1_000)))
            }
        }
    }

    private func updateEndpoint(_ updated: PairingPayload) {
        let oldSession: URLSession? = stateLock.withLock {
            guard updated != currentPayload else { return nil }
            let previous = upstreamSession
            currentPayload = updated
            upstreamSession = Self.makeSession(for: updated)
            return previous
        }
        oldSession?.finishTasksAndInvalidate()
        onEndpointUpdated?(updated)
    }

    private func warmCacheWindow(lower: Int64, upper: Int64, totalLength: Int64) async throws {
        let (payload, session, validator) = stateLock.withLock { (currentPayload, upstreamSession, cachedValidator) }
        guard let originURL = payload.url(pathComponents: pathComponents) else { return }
        var request = URLRequest(url: originURL)
        request.httpMethod = "GET"
        request.setValue(payload.basicAuthorizationHeader, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=\(lower)-\(upper)", forHTTPHeaderField: "Range")
        NearviewSourceVersion.apply(validator, to: &request)

        let writeCursor = LockedOffset(lower)
        let task = UpstreamChunkTask(
            payload: payload,
            lower: lower,
            upper: upper,
            totalLength: totalLength,
            expectedValidator: validator
        ) { [weak self] chunk in
            guard let self else { throw CancellationError() }
            let offset = writeCursor.advance(by: Int64(chunk.count))
            self.memoryBuffer.store(chunk, at: offset)
            self.recordTransferred(chunk.count)
        }
        _ = try? await task.execute(using: session, request: request)
    }

    private func streamUpstreamWindow(
        lower: Int64,
        upper: Int64,
        totalLength: Int64,
        to connection: NWConnection
    ) async throws -> Int64 {
        let totalNeeded = upper - lower + 1
        var fetched: Int64 = 0
        var retries = 0
        var didTryBonjour = false

        while fetched < totalNeeded {
            try Task.checkCancellation()
            let curLower = lower + fetched
            let (payload, session, validator) = stateLock.withLock { (currentPayload, upstreamSession, cachedValidator) }
            guard let originURL = payload.url(pathComponents: pathComponents) else {
                throw StreamProxyError.invalidRemoteResponse
            }
            var request = URLRequest(url: originURL)
            request.httpMethod = "GET"
            request.setValue(payload.basicAuthorizationHeader, forHTTPHeaderField: "Authorization")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("bytes=\(curLower)-\(upper)", forHTTPHeaderField: "Range")
            NearviewSourceVersion.apply(validator, to: &request)

            let taskFetched = LockedOffset(0)

            let chunkTask = UpstreamChunkTask(
                payload: payload,
                lower: curLower,
                upper: upper,
                totalLength: totalLength,
                expectedValidator: validator
            ) { [weak self] chunk in
                guard let self else { throw CancellationError() }
                try Task.checkCancellation()
                let chunkOffset = curLower + taskFetched.advance(by: Int64(chunk.count))
                self.memoryBuffer.store(chunk, at: chunkOffset)
                self.recordTransferred(chunk.count)
                try await self.sendToLocalClient(chunk, over: connection)
            }

            do {
                let count = try await chunkTask.execute(using: session, request: request)
                fetched += count
                retries = 0
            } catch is ClientSocketClosedError {
                throw ClientSocketClosedError()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let partial = taskFetched.current
                if partial > 0 {
                    fetched += partial
                    retries = 0
                }
                if !didTryBonjour, (error as NSError).domain == NSURLErrorDomain {
                    didTryBonjour = true
                    if let resolved = await PeerDiscovery().resolve(payload) {
                        updateEndpoint(resolved)
                        continue
                    }
                }
                let nextAttempt = retries + 1
                guard PinnedTransferRetry.shouldRetry(error, attempt: nextAttempt) else {
                    throw error
                }
                retries = nextAttempt
                try await Task.sleep(for: .milliseconds(Int64(PinnedTransferRetry.delay(for: nextAttempt) * 1_000)))
            }
        }
        return fetched
    }

    private func recordTransferred(_ bytes: Int) {
        stateLock.withLock {
            transferredBytes += Double(bytes)
        }
    }

    private func sendResponseHeader(
        status: Int,
        contentType: String,
        contentLength: Int64,
        etag: String?,
        contentRange: String?,
        keepAlive: Bool,
        to connection: NWConnection
    ) async throws {
        let reason = status == 200 ? "OK" : status == 206 ? "Partial Content" : status == 416 ? "Range Not Satisfiable" : "Bad Gateway"
        var header = "HTTP/1.1 \(status) \(reason)\r\n"
        header += "Accept-Ranges: bytes\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(contentLength)\r\n"
        header += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n"
        if let etag { header += "ETag: \(etag)\r\n" }
        if let contentRange { header += "Content-Range: \(contentRange)\r\n" }
        header += "\r\n"
        try await sendToLocalClient(Data(header.utf8), over: connection)
    }

    private func sendToLocalClient(_ data: Data, over connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if error != nil {
                    continuation.resume(throwing: ClientSocketClosedError())
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private static func parseRange(_ header: String, totalLength: Int64) throws -> (lower: Int64, upper: Int64) {
        guard header.hasPrefix("bytes="),
              let dash = header.dropFirst(6).firstIndex(of: "-") else {
            throw StreamProxyError.invalidRange
        }
        let spec = header.dropFirst(6)
        let first = spec[..<dash].trimmingCharacters(in: .whitespaces)
        let last = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespaces)
        if first.isEmpty {
            guard let suffix = Int64(last), suffix > 0 else { throw StreamProxyError.invalidRange }
            return (max(0, totalLength - suffix), totalLength - 1)
        }
        guard let lower = Int64(first), lower >= 0, lower < totalLength else {
            throw StreamProxyError.invalidRange
        }
        if last.isEmpty {
            return (lower, totalLength - 1)
        }
        guard let upper = Int64(last), upper >= lower else {
            throw StreamProxyError.invalidRange
        }
        return (lower, min(upper, totalLength - 1))
    }
}

struct MediaTrackChoice: Identifiable, Equatable, Sendable {
    let id: Int
    let title: String
}

enum PlaybackEngineKind: Equatable, Sendable {
    case nativeAVPlayer
    case vlc
}

/// 统一混合播放控制器：
/// - 自动激活 iOS `.playback` 音频会话，确保静音拨片开启时正常出声；
/// - MP4/MOV/M4V 优先检测音视频全轨硬件可解码性（`AVAssetTrack.isDecodable`），支持 HDR/杜比视界极低功耗播放；
/// - 若含 DTS/FLAC/Opus 等非原生轨、MKV/AVI/RMVB/TS 等容器，或硬解运行期报错，无缝自动切换至 MobileVLCKit 播放。
@MainActor
final class PinnedVLCPlayback: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    @Published private(set) var engine: PlaybackEngineKind = .nativeAVPlayer
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = true
    @Published private(set) var canControl = false
    @Published private(set) var playbackRate: Float = 1.0
    @Published private(set) var status = "正在准备播放…"
    @Published private(set) var audioTracks: [MediaTrackChoice] = []
    @Published private(set) var selectedAudioTrackID: Int = -1
    @Published private(set) var subtitleTracks: [MediaTrackChoice] = []
    @Published private(set) var selectedSubtitleTrackID: Int = -1

    let filename: String
    let isRemote: Bool

    static func requiresReauthorization(_ error: Error) -> Bool {
        if let err = error as? StreamProxyError, case .remoteStatus(401) = err {
            return true
        }
        return false
    }

    var avPlayerInstance: AVPlayer? { avPlayer }
    var vlcPlayerInstance: VLCMediaPlayer? { vlcPlayer }

    private let proxy: LocalMediaProxy?
    private let localURL: URL?
    private let onError: @Sendable (Error) -> Void
    private let logger = Logger(subsystem: "app.nearview.ios", category: "playback")

    private var resolvedStreamURL: URL?
    private var avPlayer: AVPlayer?
    private var avTimeObserver: Any?
    private var avStatusCancellables: Set<AnyCancellable> = []
    private var avAudioOptions: [AVMediaSelectionOption] = []
    private var avSubtitleOptions: [AVMediaSelectionOption] = []
    private var avAudioGroup: AVMediaSelectionGroup?
    private var avSubtitleGroup: AVMediaSelectionGroup?

    private var vlcPlayer: VLCMediaPlayer?
    private weak var vlcContainerView: UIView?
    private var vlcPendingPlay = false
    private var vlcPollTimer: Timer?
    private var vlcBufferingStart: TimeInterval?
    private var vlcDidRetryStall = false
    private var vlcSelectedVideoTrack = false

    private var didStop = false
    private var didReportError = false

    init(
        pathComponents: [String],
        filename: String,
        payload: PairingPayload,
        onError: @escaping @Sendable (Error) -> Void,
        onTransferRate: @escaping @Sendable (Double) -> Void,
        onEndpointUpdated: (@Sendable (PairingPayload) -> Void)? = nil
    ) throws {
        self.filename = filename
        self.isRemote = true
        self.localURL = nil
        self.onError = onError
        self.proxy = try LocalMediaProxy(
            pathComponents: pathComponents,
            filename: filename,
            payload: payload,
            onFatalRemoteError: onError,
            onTransferRate: onTransferRate,
            onEndpointUpdated: onEndpointUpdated
        )
        super.init()
    }

    init(
        localURL: URL,
        filename: String,
        onError: @escaping @Sendable (Error) -> Void
    ) {
        self.filename = filename
        self.isRemote = false
        self.localURL = localURL
        self.proxy = nil
        self.onError = onError
        super.init()
    }

    func start() async throws {
        guard !didStop else { throw CancellationError() }
        activateAudioSession()

        do {
            let url: URL
            if let proxy {
                status = "正在连接 Mac…"
                url = try await proxy.start()
            } else if let localURL {
                url = localURL
            } else {
                throw StreamProxyError.invalidRemoteResponse
            }
            try Task.checkCancellation()
            guard !didStop else { throw CancellationError() }
            resolvedStreamURL = url

            if VideoCatalog.prefersNativeAVPlayer(filename) {
                status = "正在准备硬件解码…"
                if await canPlayNativelyWithAVPlayer(url: url) {
                    guard !didStop else { throw CancellationError() }
                    startAVPlayer(with: url)
                    return
                }
                logger.info("Falling back to VLC because container has non-native tracks: \(self.filename, privacy: .public)")
            }

            guard !didStop else { throw CancellationError() }
            startVLCPlayer(with: url)
        } catch {
            if !didStop && !(error is CancellationError) {
                stop()
            }
            throw error
        }
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? session.setActive(true)
    }

    /// 精确验证视频轨与音频轨均受系统硬件解码器原生支持（避免出现“有画面无声音”）。
    private func canPlayNativelyWithAVPlayer(url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        do {
            let (playable, tracks) = try await asset.load(.isPlayable, .tracks)
            guard playable, !tracks.isEmpty else { return false }
            var videoCount = 0
            var decodableVideoCount = 0
            var audioCount = 0
            var decodableAudioCount = 0

            for track in tracks {
                if track.mediaType == .video {
                    videoCount += 1
                    if (try? await track.load(.isDecodable)) == true {
                        decodableVideoCount += 1
                    }
                } else if track.mediaType == .audio {
                    audioCount += 1
                    if (try? await track.load(.isDecodable)) == true {
                        decodableAudioCount += 1
                    }
                }
            }
            guard videoCount > 0, decodableVideoCount > 0 else { return false }
            if audioCount > 0 && decodableAudioCount == 0 {
                return false
            }
            return true
        } catch {
            return false
        }
    }

    // MARK: - Native AVPlayer Engine

    private func startAVPlayer(with url: URL) {
        tearDownVLC()
        engine = .nativeAVPlayer
        isBuffering = true
        status = "正在缓冲…"

        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = isRemote ? 8.0 : 2.0

        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        self.avPlayer = player

        item.publisher(for: \.status, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, !self.didStop else { return }
                switch status {
                case .readyToPlay:
                    self.canControl = true
                    let seconds = item.duration.seconds
                    if seconds.isFinite && seconds > 0 {
                        self.duration = seconds
                    }
                    self.loadAVMediaSelectionTracks(from: asset, item: item)
                case .failed:
                    self.logger.error("AVPlayerItem failed, switching seamlessly to VLC fallback")
                    let resumeSeconds = self.currentTime
                    self.tearDownAVPlayer()
                    if let streamURL = self.resolvedStreamURL {
                        self.startVLCPlayer(with: streamURL, initialSeekSeconds: resumeSeconds)
                    }
                default:
                    break
                }
            }
            .store(in: &avStatusCancellables)

        player.publisher(for: \.timeControlStatus, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] controlStatus in
                guard let self, !self.didStop else { return }
                switch controlStatus {
                case .playing:
                    self.isPlaying = true
                    self.isBuffering = false
                    self.canControl = true
                    self.status = "正在播放"
                case .paused:
                    self.isPlaying = false
                    self.isBuffering = false
                    if item.status == .readyToPlay {
                        self.status = "已暂停"
                    }
                case .waitingToPlayAtSpecifiedRate:
                    self.isBuffering = true
                    self.status = "正在缓冲…"
                @unknown default:
                    break
                }
            }
            .store(in: &avStatusCancellables)

        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, !self.didStop else { return }
                self.isPlaying = false
                self.isBuffering = false
                self.status = "播放完成"
            }
            .store(in: &avStatusCancellables)

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        avTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, !self.didStop else { return }
                let secs = time.seconds
                if secs.isFinite && secs >= 0 {
                    self.currentTime = secs
                }
                if let dur = self.avPlayer?.currentItem?.duration.seconds, dur.isFinite && dur > 0 {
                    self.duration = dur
                }
            }
        }

        player.playImmediately(atRate: playbackRate)
    }

    private func loadAVMediaSelectionTracks(from asset: AVURLAsset, item: AVPlayerItem) {
        Task { @MainActor [weak self] in
            guard let self, !self.didStop else { return }
            if let audioGroup = try? await asset.loadMediaSelectionGroup(for: .audible) {
                self.avAudioGroup = audioGroup
                self.avAudioOptions = audioGroup.options
                self.audioTracks = audioGroup.options.enumerated().map { idx, opt in
                    MediaTrackChoice(id: idx, title: opt.displayName)
                }
                if let current = item.currentMediaSelection.selectedMediaOption(in: audioGroup),
                   let idx = audioGroup.options.firstIndex(of: current) {
                    self.selectedAudioTrackID = idx
                }
            }
            if let subGroup = try? await asset.loadMediaSelectionGroup(for: .legible) {
                self.avSubtitleGroup = subGroup
                self.avSubtitleOptions = subGroup.options
                var choices = [MediaTrackChoice(id: -1, title: "关闭字幕")]
                for (idx, opt) in subGroup.options.enumerated() {
                    choices.append(MediaTrackChoice(id: idx, title: opt.displayName))
                }
                self.subtitleTracks = choices
                if let current = item.currentMediaSelection.selectedMediaOption(in: subGroup),
                   let idx = subGroup.options.firstIndex(of: current) {
                    self.selectedSubtitleTrackID = idx
                } else {
                    self.selectedSubtitleTrackID = -1
                }
            }
        }
    }

    private func tearDownAVPlayer() {
        avStatusCancellables.removeAll()
        if let observer = avTimeObserver, let player = avPlayer {
            player.removeTimeObserver(observer)
        }
        avTimeObserver = nil
        avPlayer?.pause()
        avPlayer?.replaceCurrentItem(with: nil)
        avPlayer = nil
        avAudioOptions = []
        avSubtitleOptions = []
        avAudioGroup = nil
        avSubtitleGroup = nil
    }

    // MARK: - MobileVLCKit Engine

    private func startVLCPlayer(with url: URL, initialSeekSeconds: Double = 0) {
        tearDownAVPlayer()
        tearDownVLC()
        engine = .vlc
        isBuffering = true
        status = "正在加载全格式解码器…"

        let player = VLCMediaPlayer()
        player.delegate = self
        let media = VLCMedia(url: url)
        if isRemote {
            media.addOption(":network-caching=1500")
        } else {
            media.addOption(":file-caching=1000")
        }
        player.media = media
        self.vlcPlayer = player
        self.vlcPendingPlay = true

        vlcPollTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshVLCState()
            }
        }

        mountVLCDrawableIfReady()
        if initialSeekSeconds > 1 {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                self?.seek(to: initialSeekSeconds)
            }
        }
    }

    func bindVLCContainer(_ view: UIView) {
        guard !didStop else { return }
        vlcContainerView = view
        mountVLCDrawableIfReady()
    }

    func unbindVLCContainer(_ view: UIView) {
        if vlcContainerView === view {
            vlcContainerView = nil
        }
    }

    private func mountVLCDrawableIfReady() {
        guard !didStop, engine == .vlc, let player = vlcPlayer, let view = vlcContainerView else { return }
        guard !view.bounds.isEmpty else { return }
        if (player.drawable as? UIView) !== view {
            player.drawable = view
        }
        if vlcPendingPlay {
            vlcPendingPlay = false
            vlcBufferingStart = ProcessInfo.processInfo.systemUptime
            player.rate = playbackRate
            player.play()
        }
    }

    private func tearDownVLC() {
        vlcPollTimer?.invalidate()
        vlcPollTimer = nil
        vlcPendingPlay = false
        if let player = vlcPlayer {
            player.delegate = nil
            player.stop()
            player.drawable = nil
        }
        vlcPlayer = nil
    }

    nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.refreshVLCState() }
    }

    nonisolated func mediaPlayerTimeChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.refreshVLCState() }
    }

    private func refreshVLCState() {
        guard !didStop, engine == .vlc, let player = vlcPlayer else { return }

        let elapsedMS = Double(player.time.intValue)
        if elapsedMS >= 0 {
            currentTime = elapsedMS / 1_000
        }

        let mediaLengthMS = Double(player.media?.length.intValue ?? 0)
        if mediaLengthMS > 0 {
            duration = mediaLengthMS / 1_000
        } else if let remaining = player.remainingTime?.intValue, remaining < 0, elapsedMS >= 0 {
            let estimated = (elapsedMS + abs(Double(remaining))) / 1_000
            if estimated > 0 { duration = estimated }
        }

        isPlaying = player.isPlaying
        let state = player.state
        canControl = state == .playing || state == .paused || state == .ended

        if !vlcSelectedVideoTrack, player.numberOfVideoTracks > 0, player.currentVideoTrackIndex < 0,
           let track = player.videoTrackIndexes.compactMap({ ($0 as? NSNumber)?.int32Value }).first(where: { $0 >= 0 }) {
            vlcSelectedVideoTrack = true
            player.currentVideoTrackIndex = track
        }

        refreshVLCTrackMenus(player: player)

        switch state {
        case .opening, .buffering:
            isBuffering = true
            status = "正在缓冲…"
            if vlcBufferingStart == nil {
                vlcBufferingStart = ProcessInfo.processInfo.systemUptime
            } else if let since = vlcBufferingStart, ProcessInfo.processInfo.systemUptime - since > 20 {
                if !vlcDidRetryStall, let url = resolvedStreamURL {
                    vlcDidRetryStall = true
                    let resumeAt = currentTime
                    logger.warning("VLC buffering stalled >20s, rebuilding media stream")
                    startVLCPlayer(with: url, initialSeekSeconds: resumeAt)
                }
            }
        case .playing, .esAdded:
            isBuffering = false
            vlcBufferingStart = nil
            vlcDidRetryStall = false
            status = "正在播放"
        case .paused:
            isBuffering = false
            vlcBufferingStart = nil
            status = "已暂停"
        case .ended:
            isBuffering = false
            isPlaying = false
            vlcBufferingStart = nil
            status = "播放完成"
        case .error:
            isBuffering = false
            isPlaying = false
            vlcBufferingStart = nil
            reportFatalError(NSError(
                domain: "MobileVLCKit",
                code: Int(state.rawValue),
                userInfo: [NSLocalizedDescriptionKey: "无法解码该视频流，请检查文件是否完整或编码格式是否有效。"]
            ))
        default:
            break
        }
    }

    private func refreshVLCTrackMenus(player: VLCMediaPlayer) {
        let aNames = player.audioTrackNames as? [String] ?? []
        let aIndexes = (player.audioTrackIndexes as? [NSNumber])?.map(\.intValue) ?? []
        if aNames.count == aIndexes.count {
            let validAudio = zip(aIndexes, aNames)
                .filter { $0.0 >= 0 }
                .map { MediaTrackChoice(id: $0.0, title: $0.1) }
            if validAudio != audioTracks {
                audioTracks = validAudio
            }
            selectedAudioTrackID = Int(player.currentAudioTrackIndex)
        }

        let sNames = player.videoSubTitlesNames as? [String] ?? []
        let sIndexes = (player.videoSubTitlesIndexes as? [NSNumber])?.map(\.intValue) ?? []
        if sNames.count == sIndexes.count, !sIndexes.isEmpty {
            let validSubs = zip(sIndexes, sNames).map { idx, title in
                MediaTrackChoice(id: idx, title: idx < 0 ? "关闭字幕" : title)
            }
            if validSubs != subtitleTracks {
                subtitleTracks = validSubs
            }
            selectedSubtitleTrackID = Int(player.currentVideoSubTitleIndex)
        }
    }

    // MARK: - Unified Controls

    func togglePlayback() {
        switch engine {
        case .nativeAVPlayer:
            guard let player = avPlayer else { return }
            if isPlaying {
                player.pause()
            } else {
                if status == "播放完成" {
                    player.seek(to: .zero)
                }
                player.playImmediately(atRate: playbackRate)
            }
        case .vlc:
            guard let player = vlcPlayer else { return }
            if player.isPlaying {
                player.pause()
            } else {
                if player.state == .ended, let url = resolvedStreamURL {
                    startVLCPlayer(with: url)
                } else {
                    vlcBufferingStart = ProcessInfo.processInfo.systemUptime
                    player.play()
                    player.rate = playbackRate
                }
            }
            refreshVLCState()
        }
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let clamped = duration > 0 ? min(max(0, seconds), duration) : max(0, seconds)
        currentTime = clamped

        switch engine {
        case .nativeAVPlayer:
            guard let player = avPlayer else { return }
            let target = CMTime(seconds: clamped, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        case .vlc:
            guard let player = vlcPlayer, player.isSeekable else { return }
            if duration > 0 && clamped > Double(Int32.max) / 1_000 {
                player.position = Float(clamped / duration)
            } else {
                let ms = Int32(clamped * 1_000)
                player.time = VLCTime(int: ms)
            }
        }
    }

    func skip(by deltaSeconds: Double) {
        seek(to: currentTime + deltaSeconds)
    }

    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        switch engine {
        case .nativeAVPlayer:
            if isPlaying {
                avPlayer?.rate = rate
            }
        case .vlc:
            vlcPlayer?.rate = rate
        }
    }

    func selectAudioTrack(_ id: Int) {
        selectedAudioTrackID = id
        switch engine {
        case .nativeAVPlayer:
            guard let item = avPlayer?.currentItem, let group = avAudioGroup,
                  id >= 0, id < avAudioOptions.count else { return }
            item.select(avAudioOptions[id], in: group)
        case .vlc:
            vlcPlayer?.currentAudioTrackIndex = Int32(id)
        }
    }

    func selectSubtitleTrack(_ id: Int) {
        selectedSubtitleTrackID = id
        switch engine {
        case .nativeAVPlayer:
            guard let item = avPlayer?.currentItem, let group = avSubtitleGroup else { return }
            if id < 0 {
                item.select(nil, in: group)
            } else if id < avSubtitleOptions.count {
                item.select(avSubtitleOptions[id], in: group)
            }
        case .vlc:
            vlcPlayer?.currentVideoSubTitleIndex = Int32(id)
        }
    }

    func stop() {
        guard !didStop else { return }
        didStop = true
        tearDownAVPlayer()
        tearDownVLC()
        proxy?.stop()
        vlcContainerView = nil
        isPlaying = false
        isBuffering = false
        canControl = false
        status = "已停止"
    }

    private func reportFatalError(_ error: Error) {
        guard !didReportError else { return }
        didReportError = true
        status = "播放失败"
        onError(error)
    }
}
