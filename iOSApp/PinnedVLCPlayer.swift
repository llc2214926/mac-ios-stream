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
        let headerByteCount = data.distance(from: data.startIndex, to: marker.lowerBound)
        let headerEndOffset = headerByteCount + 4
        guard headerEndOffset <= 16_384,
              let headerText = String(data: data[data.startIndex..<marker.lowerBound], encoding: .isoLatin1) else {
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
            consumedBytes: headerEndOffset
        )
    }
}

/// 零逐字节开销的 URLSessionDataDelegate 分片拉取器：
/// - 选用 512 KiB ~ 2 MiB 短分窗，绝不调用 `dataTask.suspend()` 占死 URLSession Keep-Alive 连接池；
/// - 单锁状态机保证同一任务最多只有一个 `drainLoop` 顺序向本地播放器写流，杜绝字节乱序或重复。
private final class UpstreamChunkTask: PinnedSessionDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private enum DrainStep {
        case chunk(Data)
        case finish(Result<Int64, Error>)
        case idle
    }

    private let expectedLower: Int64
    private let expectedUpper: Int64
    private let totalLength: Int64
    private let expectedValidator: NearviewSourceVersion.Validator?
    private let onNetworkData: @Sendable (Int64, Data) -> Void
    private let onDeliverChunk: @Sendable (Data) async throws -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int64, Error>?
    private var dataTask: URLSessionDataTask?
    private var pendingChunks: [Data] = []
    private var isDraining = false
    private var networkReceivedBytes: Int64 = 0
    private var deliveredBytes: Int64 = 0
    private var completedFromNetwork = false
    private var networkError: Error?
    private var finished = false

    init(
        payload: PairingPayload,
        lower: Int64,
        upper: Int64,
        totalLength: Int64,
        expectedValidator: NearviewSourceVersion.Validator?,
        onNetworkData: @escaping @Sendable (Int64, Data) -> Void,
        onDeliverChunk: @escaping @Sendable (Data) async throws -> Void
    ) {
        self.expectedLower = lower
        self.expectedUpper = upper
        self.totalLength = totalLength
        self.expectedValidator = expectedValidator
        self.onNetworkData = onNetworkData
        self.onDeliverChunk = onDeliverChunk
        super.init(pin: payload.certificateSHA256, host: payload.host, port: payload.port)
    }

    var currentDeliveredBytes: Int64 {
        lock.withLock { deliveredBytes }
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
        var chunkOffset: Int64 = 0
        let accepted: Bool = lock.withLock {
            guard !finished else { return false }
            chunkOffset = expectedLower + networkReceivedBytes
            networkReceivedBytes += Int64(data.count)
            pendingChunks.append(data)
            if !isDraining {
                isDraining = true
                shouldStartDrain = true
            }
            return true
        }
        guard accepted else { return }
        onNetworkData(chunkOffset, data)

        if shouldStartDrain {
            Task { await self.drainLoop() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let shouldStartDrain: Bool = lock.withLock {
            guard !finished else { return false }
            completedFromNetwork = true
            networkError = error
            if !isDraining {
                isDraining = true
                return true
            }
            return false
        }

        if shouldStartDrain {
            Task { await self.drainLoop() }
        }
    }

    private func drainLoop() async {
        while true {
            let step: DrainStep = lock.withLock {
                if finished { return .idle }
                if !pendingChunks.isEmpty {
                    return .chunk(pendingChunks.removeFirst())
                }
                guard completedFromNetwork else {
                    isDraining = false
                    return .idle
                }
                let expectedCount = expectedUpper - expectedLower + 1
                if let networkError {
                    return .finish(.failure(networkError))
                } else if deliveredBytes == expectedCount && networkReceivedBytes == expectedCount {
                    return .finish(.success(deliveredBytes))
                } else {
                    return .finish(.failure(URLError(.networkConnectionLost)))
                }
            }

            switch step {
            case .idle:
                return
            case .chunk(let chunk):
                do {
                    try await onDeliverChunk(chunk)
                    lock.withLock {
                        deliveredBytes += Int64(chunk.count)
                    }
                } catch {
                    abort(error)
                    return
                }
            case .finish(let result):
                complete(result)
                return
            }
        }
    }

    private func abort(_ error: Error) {
        complete(.failure(error))
    }

    private func complete(_ result: Result<Int64, Error>) {
        let (pendingContinuation, taskToCancel): (CheckedContinuation<Int64, Error>?, URLSessionDataTask?) = lock.withLock {
            guard !finished else { return (nil, nil) }
            finished = true
            isDraining = false
            pendingChunks.removeAll()
            let cont = continuation
            let t = dataTask
            continuation = nil
            dataTask = nil
            return (cont, t)
        }
        taskToCancel?.cancel()
        pendingContinuation?.resume(with: result)
    }
}

private struct ClientSocketClosedError: Error {}

/// 本地 127.0.0.1 HTTP/1.1 Keep-Alive 流媒体代理（同时服务 AVPlayer 与 MobileVLCKit）：
/// - 支持最多 64 路并发本地 Range 探测与连接复用，修复 Data 切片下标并实时监听本地连接提前关闭；
/// - 远端采用首窗 512 KiB / 稳态 2 MiB 短分窗 + Keep-Alive TLS 连接池 + 多区间 LRU 内存缓存，绝不挂起占死连接池；
/// - 首包合并拉取前 256 KiB 元数据与文件头，使 AVPlayer 的 bytes=0-1 与头部探测毫秒级命中内存。
final class LocalMediaProxy: @unchecked Sendable {
    private static let initialWindowSize: Int64 = 512 * 1_024
    private static let steadyWindowSize: Int64 = 2 * 1_024 * 1_024
    private static let bootstrapPrefetchBytes: Int64 = 256 * 1_024
    private static let maxLocalClients = 64

    private final class ProxyClient: @unchecked Sendable {
        let id = UUID()
        let connection: NWConnection
        var buffer = Data()
        var activeTask: Task<Void, Never>?
        var isReceiving = false
        var peerClosedRead = false
        var closed = false

        init(_ connection: NWConnection) {
            self.connection = connection
        }

        func consumePrefix(_ count: Int) {
            if count >= buffer.count {
                buffer = Data()
            } else {
                buffer = Data(buffer.dropFirst(count))
            }
        }
    }

    private let pathComponents: [String]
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
        let token = try PairingSecrets.randomHex(bytes: 24)
        self.expectedLocalPath = "/\(token)/video.\(ext)"
        self.cachedContentType = UTType(filenameExtension: ext)?.preferredMIMEType
            ?? (ext == "mkv" ? "video/x-matroska" : "application/octet-stream")
        self.upstreamSession = Self.makeSession(for: payload)
    }

    private static func makeSession(for payload: PairingPayload) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 0
        config.httpMaximumConnectionsPerHost = 8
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

    func fetchSubtitleCatalog(videoName: String) async throws -> SubtitleCatalog {
        let (payload, session) = stateLock.withLock { (currentPayload, upstreamSession) }
        guard let url = payload.url(
            pathComponents: ["__nearview_subtitles"],
            query: [URLQueryItem(name: "path", value: pathComponents.joined(separator: "/"))]
        ) else {
            throw StreamProxyError.invalidRemoteResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(payload.basicAuthorizationHeader, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw StreamProxyError.invalidRemoteResponse
        }
        guard http.statusCode == 200,
              data.count <= SubtitleCatalog.maximumEncodedBytes else { throw StreamProxyError.invalidRemoteResponse }
        return try SubtitleCatalog.decode(data, videoName: videoName)
    }

    func downloadSubtitle(named name: String, to destination: URL) async throws {
        guard VideoCatalog.isSubtitle(name) else { throw StreamProxyError.invalidRemoteResponse }
        let (payload, session) = stateLock.withLock { (currentPayload, upstreamSession) }
        guard let url = VideoCatalog.subtitleURL(payload: payload, videoPath: pathComponents, name: name) else {
            throw StreamProxyError.invalidRemoteResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(payload.basicAuthorizationHeader, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (temporaryURL, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        guard let http = response as? HTTPURLResponse else {
            throw StreamProxyError.invalidRemoteResponse
        }
        guard http.statusCode == 200 else { throw StreamProxyError.remoteStatus(http.statusCode) }
        let attributes = try FileManager.default.attributesOfItem(atPath: temporaryURL.path)
        guard let size = (attributes[.size] as? NSNumber)?.int64Value,
              size > 0, size <= SubtitleCatalog.maximumFileBytes else {
            throw StreamProxyError.invalidRemoteResponse
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw StreamProxyError.invalidRemoteResponse
        }
        try FileManager.default.moveItem(at: temporaryURL, to: destination)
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
                    client.consumePrefix(req.consumedBytes)
                    armReceiveIfNeeded(client)
                    dispatchRequest(req, for: client)
                    return
                }
            } catch {
                closeClient(client)
                return
            }
        }
        if client.peerClosedRead {
            closeClient(client)
            return
        }
        armReceiveIfNeeded(client)
    }

    private func armReceiveIfNeeded(_ client: ProxyClient) {
        guard !stopped, !client.closed, !client.isReceiving, !client.peerClosedRead else { return }
        client.isReceiving = true
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self, weak client] data, _, complete, error in
            guard let self, let client, !self.stopped, !client.closed else { return }
            client.isReceiving = false
            if error != nil {
                self.closeClient(client)
                return
            }
            if let data, !data.isEmpty {
                if client.buffer.count + data.count > 32_768 {
                    self.closeClient(client)
                    return
                }
                client.buffer.append(data)
            }
            if complete {
                client.peerClosedRead = true
                // 播放器主动关闭探测连接时，立即取消进行中的上游分片拉取，释放连接池
                if client.activeTask != nil || client.buffer.isEmpty {
                    self.closeClient(client)
                    return
                }
            }
            if client.activeTask == nil {
                self.readNextRequest(client)
            } else if !client.peerClosedRead {
                self.armReceiveIfNeeded(client)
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
                if keepOpen && request.prefersKeepAlive && !self.stopped && (!client.peerClosedRead || !client.buffer.isEmpty) {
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
            var isFirstUpstreamWindow = true
            while cursor <= bounds.upper {
                try Task.checkCancellation()
                if let cached = memoryBuffer.read(from: cursor, through: bounds.upper) {
                    try await sendToLocalClient(cached, over: connection)
                    cursor += Int64(cached.count)
                    continue
                }
                let stepSize = isFirstUpstreamWindow ? Self.initialWindowSize : Self.steadyWindowSize
                isFirstUpstreamWindow = false
                let windowUpper = min(bounds.upper, cursor + stepSize - 1)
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

        let startUptime = ProcessInfo.processInfo.systemUptime
        var attempt = 0
        var didTryBonjour = false
        while true {
            try Task.checkCancellation()
            let (payload, session) = stateLock.withLock { (currentPayload, upstreamSession) }
            guard let originURL = payload.url(pathComponents: pathComponents) else {
                throw StreamProxyError.invalidRemoteResponse
            }
            // 一次请求同时拉取文件总长度与前 256 KiB 视频头（ftyp/moov），省去额外 HEAD 往返并预热内存缓存
            var request = URLRequest(url: originURL)
            request.httpMethod = "GET"
            request.setValue(payload.basicAuthorizationHeader, forHTTPHeaderField: "Authorization")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
            request.setValue("bytes=0-\(Self.bootstrapPrefetchBytes - 1)", forHTTPHeaderField: "Range")
            do {
                let (headChunk, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw StreamProxyError.invalidRemoteResponse
                }
                guard http.statusCode == 206 || http.statusCode == 200 else {
                    throw StreamProxyError.remoteStatus(http.statusCode)
                }
                let totalLen: Int64?
                if http.statusCode == 206,
                   let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
                   let slash = contentRange.lastIndex(of: "/") {
                    totalLen = Int64(contentRange[contentRange.index(after: slash)...].trimmingCharacters(in: .whitespaces))
                } else {
                    totalLen = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
                }
                guard let len = totalLen, len > 0 else {
                    throw StreamProxyError.missingFileLength
                }
                let mime = http.value(forHTTPHeaderField: "Content-Type") ?? cachedContentType
                let validator = NearviewSourceVersion.validator(http)
                memoryBuffer.setFileLength(len)
                if !headChunk.isEmpty {
                    memoryBuffer.store(headChunk, at: 0)
                    recordTransferred(headChunk.count)
                }
                stateLock.withLock {
                    cachedFileLength = len
                    cachedContentType = mime
                    cachedValidator = validator
                }
                let ms = Int((ProcessInfo.processInfo.systemUptime - startUptime) * 1_000)
                NearviewDiagnosticLog.info("proxy", "Bootstrap ok size=\(len) prefetched=\(headChunk.count) ms=\(ms)")
                return (len, mime, validator)
            } catch {
                guard !Task.isCancelled, (error as? URLError)?.code != .cancelled else { throw CancellationError() }
                let nsErr = error as NSError
                if nsErr.domain == NSURLErrorDomain, [-1001, -1004, -1005, -1009].contains(nsErr.code) {
                    resetUpstreamSession(matching: session)
                }
                if !didTryBonjour, nsErr.domain == NSURLErrorDomain, !Task.isCancelled {
                    didTryBonjour = true
                    if let resolved = await PeerDiscovery().resolve(payload) {
                        try Task.checkCancellation()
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

    private func resetUpstreamSession(matching failedSession: URLSession) {
        let oldSession: URLSession? = stateLock.withLock {
            guard upstreamSession === failedSession else { return nil }
            let previous = upstreamSession
            upstreamSession = Self.makeSession(for: currentPayload)
            return previous
        }
        // 只切换后续请求的连接池，不打断同一会话中其他正常的 Range 窗口。
        oldSession?.finishTasksAndInvalidate()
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
            if let cached = memoryBuffer.read(from: curLower, through: upper) {
                try await sendToLocalClient(cached, over: connection)
                fetched += Int64(cached.count)
                continue
            }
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

            let chunkTask = UpstreamChunkTask(
                payload: payload,
                lower: curLower,
                upper: upper,
                totalLength: totalLength,
                expectedValidator: validator,
                onNetworkData: { [weak self] offset, chunk in
                    guard let self else { return }
                    self.memoryBuffer.store(chunk, at: offset)
                    self.recordTransferred(chunk.count)
                },
                onDeliverChunk: { [weak self] chunk in
                    guard let self else { throw CancellationError() }
                    try Task.checkCancellation()
                    try await self.sendToLocalClient(chunk, over: connection)
                }
            )

            do {
                let count = try await chunkTask.execute(using: session, request: request)
                fetched += count
                retries = 0
            } catch is ClientSocketClosedError {
                throw ClientSocketClosedError()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let partial = chunkTask.currentDeliveredBytes
                if partial > 0 {
                    fetched += partial
                    retries = 0
                }
                guard !Task.isCancelled, (error as? URLError)?.code != .cancelled else { throw CancellationError() }
                let nsErr = error as NSError
                if nsErr.domain == NSURLErrorDomain, [-1001, -1004, -1005, -1009].contains(nsErr.code) {
                    resetUpstreamSession(matching: session)
                }
                if !didTryBonjour, nsErr.domain == NSURLErrorDomain, !Task.isCancelled {
                    didTryBonjour = true
                    if let resolved = await PeerDiscovery().resolve(payload) {
                        try Task.checkCancellation()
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
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > 6,
              trimmed.prefix(6).lowercased() == "bytes=",
              let dash = trimmed.dropFirst(6).firstIndex(of: "-") else {
            throw StreamProxyError.invalidRange
        }
        let spec = trimmed.dropFirst(6)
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

private struct ExternalSubtitleChoice: Sendable {
    let id: Int
    let entry: SubtitleCatalog.Entry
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

    @Published private(set) var avPlayerInstance: AVPlayer?
    var vlcPlayerInstance: VLCMediaPlayer? { vlcPlayer }

    private var proxy: LocalMediaProxy?
    private var proxyStartTask: Task<URL, Error>?
    private let localURL: URL?
    private let localSubtitleNames: [String]
    private let onError: @Sendable (Error) -> Void
    private let logger = Logger(subsystem: "app.nearview.ios", category: "playback")

    private enum EngineStart {
        case native(AVURLAsset)
        case vlc(seek: Double)
    }

    private var resolvedStreamURL: URL?
    private var pendingStart: EngineStart?
    private var isInBackground = false
    private var wantsPlayback = true
    private var shouldPlay: Bool { wantsPlayback && !isInBackground && !didStop && !didReportError }

    private var avPlayer: AVPlayer? {
        didSet { avPlayerInstance = avPlayer }
    }
    private var avTimeObserver: Any?
    private var avStartupWatchdogTask: Task<Void, Never>?
    private var avStatusCancellables: Set<AnyCancellable> = []
    private var avAudioOptions: [AVMediaSelectionOption] = []
    private var avSubtitleOptions: [AVMediaSelectionOption] = []
    private var avAudioGroup: AVMediaSelectionGroup?
    private var avSubtitleGroup: AVMediaSelectionGroup?
    private var lastAVObservedSeconds: Double = -1

    private var vlcPlayer: VLCMediaPlayer?
    private weak var vlcContainerView: UIView?
    private var vlcPendingPlay = false
    private var vlcPollTimer: Timer?
    private var vlcBufferingStart: TimeInterval?
    private var vlcDidRetryStall = false
    private var vlcSelectedVideoTrack = false
    private var vlcPendingInitialSeek: Double?
    private var vlcSeekBaselineMS: Int32?
    private var lastVLCTimeMS: Int32 = -1
    private var lastVLCTimeAdvanceUptime: TimeInterval = 0
    private var vlcHasRenderedPlayback = false
    private var externalSubtitles: [ExternalSubtitleChoice] = []
    private var externalSubtitleFiles: [Int: URL] = [:]
    private var externalSubtitleTrackIDs: [Int: Int] = [:]
    private var activeExternalSubtitleID: Int?
    // 属于当前影片而非某个 VLC 实例：nil 表示自动，-1 表示用户已关闭字幕。
    private var vlcSubtitlePreference: Int?
    private var initialVLCSubtitleID: Int? { vlcSubtitlePreference ?? externalSubtitles.first?.id }
    private var subtitleLoadTask: Task<Void, Never>?
    private var subtitleDirectory: URL?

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
        self.localSubtitleNames = []
        self.onError = onError
        super.init()
        self.proxy = try LocalMediaProxy(
            pathComponents: pathComponents,
            filename: filename,
            payload: payload,
            onFatalRemoteError: { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.reportFatalError(error)
                }
            },
            onTransferRate: onTransferRate,
            onEndpointUpdated: onEndpointUpdated
        )
    }

    init(
        localURL: URL,
        filename: String,
        localSubtitleNames: [String] = [],
        onError: @escaping @Sendable (Error) -> Void
    ) {
        self.filename = filename
        self.isRemote = false
        self.localURL = localURL
        self.localSubtitleNames = localSubtitleNames
        self.proxy = nil
        self.onError = onError
        super.init()
    }

    func start() async throws {
        guard !didStop else { throw CancellationError() }
        let startUptime = ProcessInfo.processInfo.systemUptime

        do {
            try Task.checkCancellation()
            let url: URL
            if let proxy {
                if shouldPlay { status = "正在连接 Mac…" }
                // stop() 也要能立即中止尚无 URLSessionTask 的 Bonjour 寻址和重试等待。
                let task = Task { try await proxy.start() }
                proxyStartTask = task
                defer { proxyStartTask = nil }
                url = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
            } else if let localURL {
                url = localURL
            } else {
                throw StreamProxyError.invalidRemoteResponse
            }
            try Task.checkCancellation()
            guard !didStop, !didReportError else { throw CancellationError() }
            resolvedStreamURL = url
            try await discoverExternalSubtitles()
            try Task.checkCancellation()
            guard !didStop, !didReportError else { throw CancellationError() }

            if VideoCatalog.prefersNativeAVPlayer(filename) && externalSubtitles.isEmpty {
                if shouldPlay { status = "正在准备硬件解码…" }
                let probeStart = ProcessInfo.processInfo.systemUptime
                let preparedAsset = await prepareNativeAVAsset(url: url)
                try Task.checkCancellation()
                guard !didStop, !didReportError else { throw CancellationError() }
                if let preparedAsset {
                    let probeMs = Int((ProcessInfo.processInfo.systemUptime - probeStart) * 1_000)
                    let totalMs = Int((ProcessInfo.processInfo.systemUptime - startUptime) * 1_000)
                    NearviewDiagnosticLog.info("playback", "Native AVPlayer ready file=\(filename) probeMs=\(probeMs) totalMs=\(totalMs)")
                    startEngine(.native(preparedAsset))
                    return
                }
                let probeMs = Int((ProcessInfo.processInfo.systemUptime - probeStart) * 1_000)
                logger.info("Falling back to VLC after \(probeMs)ms for: \(self.filename, privacy: .public)")
                NearviewDiagnosticLog.info("playback", "Falling back to VLC file=\(filename) probeMs=\(probeMs)")
            }

            startEngine(.vlc(seek: 0))
        } catch {
            stop()
            throw error
        }
    }

    private func discoverExternalSubtitles() async throws {
        let catalog: SubtitleCatalog
        if let proxy {
            do {
                catalog = try await proxy.fetchSubtitleCatalog(videoName: filename)
            } catch {
                if Self.requiresReauthorization(error) { throw error }
                logger.info("External subtitle lookup skipped: \(error.localizedDescription, privacy: .public)")
                externalSubtitles = []
                return
            }
        } else if localURL != nil {
            catalog = SubtitleCatalog.owned(fileNames: localSubtitleNames)
        } else {
            catalog = SubtitleCatalog(entries: [])
        }

        // 本地已按归属校验，视频改名后字幕仍可保留原名。远端仍按视频文件名匹配。
        let matches = localURL != nil ? Set(localSubtitleNames)
            : Set(VideoCatalog.matchingSubtitleNames(videoName: filename, subtitleNames: catalog.fileNames))
        externalSubtitles = catalog.entries.enumerated().compactMap { index, entry in
            guard VideoCatalog.isSubtitle(entry.name), matches.contains(entry.name) else { return nil }
            if (entry.name as NSString).pathExtension.lowercased() == "idx" {
                guard let companion = entry.companionName,
                      VideoCatalog.subtitleCompanionName(for: entry.name, among: [entry.name, companion]) == companion else {
                    return nil
                }
            }
            return ExternalSubtitleChoice(id: Int.min + index, entry: entry)
        }
    }

    // 探测完成、AV 回退、VLC 重建统一遵循暂停意图；只在用户继续时创建待启动的引擎。
    private func startEngine(_ start: EngineStart) {
        guard !didStop, !didReportError, let url = resolvedStreamURL else { return }
        guard shouldPlay else {
            pendingStart = start
            canControl = !isInBackground
            isBuffering = false
            status = "已暂停"
            return
        }
        pendingStart = nil
        activateAudioSession()
        switch start {
        case .native(let asset): startAVPlayer(with: asset)
        case .vlc(let seek): startVLCPlayer(with: url, initialSeekSeconds: seek)
        }
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? session.setActive(true)
    }

    /// 一次性完成容器头探测与音视频全轨硬件解码校验，成功直接复用同一 AVURLAsset，超时（6 秒）或含非原生轨立即回退 VLC。
    private func prepareNativeAVAsset(url: URL) async -> AVURLAsset? {
        let asset = AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: false]
        )
        return await withTaskGroup(of: AVURLAsset??.self) { group in
            group.addTask {
                do {
                    let (playable, tracks) = try await asset.load(.isPlayable, .tracks)
                    guard playable, !tracks.isEmpty else { return .some(nil) }

                    let relevantTracks = tracks.filter { $0.mediaType == .video || $0.mediaType == .audio }
                    guard !relevantTracks.isEmpty else { return .some(nil) }

                    var videoCount = 0
                    var decodableVideoCount = 0
                    var audioCount = 0
                    var decodableAudioCount = 0

                    for track in relevantTracks {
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

                    guard videoCount > 0, decodableVideoCount > 0 else { return .some(nil) }
                    if audioCount > 0 && decodableAudioCount == 0 {
                        return .some(nil)
                    }
                    return .some(asset)
                } catch {
                    return .some(nil)
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(6))
                return nil
            }

            for await outcome in group {
                if let unwrapped = outcome {
                    group.cancelAll()
                    return unwrapped
                } else {
                    // 6 秒超时触发：立即取消资产探测并平滑切换至 VLC 引擎
                    asset.cancelLoading()
                    group.cancelAll()
                    return nil
                }
            }
            return nil
        }
    }

    // MARK: - Native AVPlayer Engine

    private func startAVPlayer(with asset: AVURLAsset) {
        tearDownVLC()
        engine = .nativeAVPlayer
        isBuffering = true
        lastAVObservedSeconds = -1
        status = "正在缓冲…"

        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = isRemote ? 6.0 : 2.0

        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        self.avPlayer = player

        item.publisher(for: \.status, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak player, weak item] status in
                guard let self, !self.didStop,
                      self.engine == .nativeAVPlayer,
                      let player, self.avPlayer === player,
                      let item else { return }
                switch status {
                case .readyToPlay:
                    self.avStartupWatchdogTask?.cancel()
                    self.avStartupWatchdogTask = nil
                    self.canControl = !self.isInBackground
                    let seconds = item.duration.seconds
                    if seconds.isFinite && seconds > 0 {
                        self.duration = seconds
                    }
                    if self.shouldPlay, player.timeControlStatus == .playing {
                        self.isBuffering = false
                        self.isPlaying = true
                        self.status = "正在播放"
                    }
                    self.loadAVMediaSelectionTracks(from: asset, item: item)
                case .failed:
                    self.avStartupWatchdogTask?.cancel()
                    self.avStartupWatchdogTask = nil
                    guard !self.didReportError else { return }
                    self.logger.error("AVPlayerItem failed, switching seamlessly to VLC fallback")
                    NearviewDiagnosticLog.error("playback", "AVPlayerItem failed err=\(item.error?.localizedDescription ?? "unknown"), switching to VLC")
                    self.startEngine(.vlc(seek: self.currentTime))
                default:
                    break
                }
            }
            .store(in: &avStatusCancellables)

        player.publisher(for: \.timeControlStatus, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak player, weak item] controlStatus in
                guard let self, !self.didStop,
                      self.engine == .nativeAVPlayer,
                      let player, self.avPlayer === player else { return }
                guard self.shouldPlay else {
                    if player.timeControlStatus != .paused { player.pause() }
                    return
                }
                switch controlStatus {
                case .playing:
                    self.isPlaying = true
                    self.isBuffering = false
                    self.canControl = true
                    self.status = "正在播放"
                case .paused:
                    self.isPlaying = false
                    self.isBuffering = false
                    if item?.status == .readyToPlay {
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

        item.publisher(for: \.isPlaybackLikelyToKeepUp, options: [.new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak player] likelyToKeepUp in
                guard let self, !self.didStop,
                      self.engine == .nativeAVPlayer,
                      let player, self.avPlayer === player else { return }
                if self.shouldPlay, likelyToKeepUp, player.timeControlStatus == .playing {
                    self.isBuffering = false
                    self.isPlaying = true
                    self.canControl = true
                    self.status = "正在播放"
                }
            }
            .store(in: &avStatusCancellables)

        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak player] _ in
                guard let self, !self.didStop,
                      self.engine == .nativeAVPlayer,
                      let player, self.avPlayer === player else { return }
                self.isPlaying = false
                self.isBuffering = false
                self.status = "播放完成"
            }
            .store(in: &avStatusCancellables)

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        avTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self, weak player] time in
            Task { @MainActor [weak self, weak player] in
                guard let self, !self.didStop,
                      self.engine == .nativeAVPlayer,
                      let player, self.avPlayer === player else { return }
                let secs = time.seconds
                if secs.isFinite && secs >= 0 {
                    let previous = self.lastAVObservedSeconds
                    self.lastAVObservedSeconds = secs
                    self.currentTime = secs
                    // 兜底：只要播放时钟已在实质推进，立即消除“正在缓冲”浮层
                    if self.shouldPlay, player.rate > 0, previous >= 0, secs > previous + 0.05 {
                        self.isPlaying = true
                        self.isBuffering = false
                        self.canControl = true
                        self.status = "正在播放"
                    }
                }
                if let dur = player.currentItem?.duration.seconds, dur.isFinite && dur > 0 {
                    self.duration = dur
                }
            }
        }

        playAVPlayer(player)
    }

    private func playAVPlayer(_ player: AVPlayer) {
        guard shouldPlay, let item = player.currentItem else { return }
        player.defaultRate = playbackRate
        player.play()

        // 首帧守护只计入实际等待播放的时间，暂停后继续时重新计时。
        avStartupWatchdogTask?.cancel()
        guard item.status == .unknown else { return }
        avStartupWatchdogTask = Task { @MainActor [weak self, weak item] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled, self.shouldPlay,
                  self.engine == .nativeAVPlayer, self.avPlayer === player,
                  let item, item.status == .unknown, !self.isPlaying else { return }
            NearviewDiagnosticLog.error("playback", "AVPlayerItem stayed unknown >10s, switching to VLC file=\(self.filename)")
            self.startEngine(.vlc(seek: self.currentTime))
        }
    }

    private func loadAVMediaSelectionTracks(from asset: AVURLAsset, item: AVPlayerItem) {
        Task { @MainActor [weak self] in
            guard let self, !self.didStop else { return }
            if let audioGroup = try? await asset.loadMediaSelectionGroup(for: .audible), self.avPlayer?.currentItem === item {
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
            if let subGroup = try? await asset.loadMediaSelectionGroup(for: .legible), self.avPlayer?.currentItem === item {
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
        avStartupWatchdogTask?.cancel()
        avStartupWatchdogTask = nil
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
        audioTracks = []
        subtitleTracks = []
        selectedAudioTrackID = -1
        selectedSubtitleTrackID = -1
    }

    // MARK: - MobileVLCKit Engine

    private func startVLCPlayer(with url: URL, initialSeekSeconds: Double = 0) {
        tearDownAVPlayer()
        tearDownVLC()
        engine = .vlc
        isBuffering = true
        vlcSelectedVideoTrack = false
        vlcHasRenderedPlayback = false
        vlcSeekBaselineMS = nil
        lastVLCTimeMS = -1
        lastVLCTimeAdvanceUptime = 0
        vlcBufferingStart = nil
        vlcPendingInitialSeek = initialSeekSeconds > 1 ? initialSeekSeconds : nil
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
        refreshVLCTrackMenus(player: player)
        selectedSubtitleTrackID = initialVLCSubtitleID ?? -1

        vlcPollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshVLCState()
            }
        }

        mountVLCDrawableIfReady()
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
        guard shouldPlay, engine == .vlc, let player = vlcPlayer, let view = vlcContainerView else { return }
        guard !view.bounds.isEmpty else { return }
        if (player.drawable as? UIView) !== view {
            player.drawable = view
        }
        if vlcPendingPlay {
            vlcPendingPlay = false
            vlcBufferingStart = ProcessInfo.processInfo.systemUptime
            player.rate = playbackRate
            player.play()
            if let initialID = initialVLCSubtitleID, initialID < -1 {
                subtitleLoadTask = Task { await loadExternalSubtitle(id: initialID, player: player) }
            }
        }
    }

    private func loadExternalSubtitle(id: Int, player: VLCMediaPlayer) async {
        guard !Task.isCancelled, let choice = externalSubtitles.first(where: { $0.id == id }),
              engine == .vlc, vlcPlayer === player else { return }
        if let trackID = externalSubtitleTrackIDs[id] {
            player.currentVideoSubTitleIndex = Int32(trackID)
            activeExternalSubtitleID = id
            selectedSubtitleTrackID = id
            refreshVLCTrackMenus(player: player)
            return
        }

        do {
            let fileURL = try await externalSubtitleURL(for: choice)
            guard !Task.isCancelled, engine == .vlc, vlcPlayer === player else { return }
            let existingIDs = Set((player.videoSubTitlesIndexes as? [NSNumber])?.map(\.intValue) ?? [])
            guard player.addPlaybackSlave(fileURL, type: .subtitle, enforce: true) == 0 else {
                throw StreamProxyError.invalidRemoteResponse
            }
            var newTrackID: Int?
            for _ in 0..<30 {
                guard !Task.isCancelled, engine == .vlc, vlcPlayer === player else { return }
                let indexes = (player.videoSubTitlesIndexes as? [NSNumber])?.map(\.intValue) ?? []
                if let added = indexes.first(where: { $0 >= 0 && !existingIDs.contains($0) }) {
                    newTrackID = added
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let newTrackID else { throw StreamProxyError.invalidRemoteResponse }
            externalSubtitleTrackIDs[id] = newTrackID
            activeExternalSubtitleID = id
            selectedSubtitleTrackID = id
            refreshVLCTrackMenus(player: player)
        } catch {
            guard !Task.isCancelled else { return }
            logger.warning("External subtitle load failed: \(error.localizedDescription, privacy: .public)")
            activeExternalSubtitleID = nil
            selectedSubtitleTrackID = Int(player.currentVideoSubTitleIndex)
            refreshVLCTrackMenus(player: player)
        }
    }

    private func externalSubtitleURL(for choice: ExternalSubtitleChoice) async throws -> URL {
        if let cached = externalSubtitleFiles[choice.id] { return cached }
        guard VideoCatalog.isSubtitle(choice.entry.name) else { throw StreamProxyError.invalidRemoteResponse }
        if let localURL {
            let file = localURL.deletingLastPathComponent().appendingPathComponent(choice.entry.name)
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values?.isRegularFile == true,
                  values?.isSymbolicLink != true,
                  let size = values?.fileSize, size > 0,
                  Int64(size) <= SubtitleCatalog.maximumFileBytes else {
                throw StreamProxyError.invalidRemoteResponse
            }
            externalSubtitleFiles[choice.id] = file
            return file
        }
        guard let proxy else { throw StreamProxyError.invalidRemoteResponse }
        let directory: URL
        if let subtitleDirectory {
            directory = subtitleDirectory
        } else {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("NearviewSubtitles", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            subtitleDirectory = directory
        }
        let file = directory.appendingPathComponent(choice.entry.name)
        try? FileManager.default.removeItem(at: file)
        try await proxy.downloadSubtitle(named: choice.entry.name, to: file)
        if let companionName = choice.entry.companionName {
            guard VideoCatalog.isSubtitle(companionName),
                  (companionName as NSString).pathExtension.lowercased() == "sub" else {
                throw StreamProxyError.invalidRemoteResponse
            }
            let companionFile = directory.appendingPathComponent(companionName)
            try? FileManager.default.removeItem(at: companionFile)
            try await proxy.downloadSubtitle(named: companionName, to: companionFile)
        }
        externalSubtitleFiles[choice.id] = file
        return file
    }

    private func tearDownVLC() {
        subtitleLoadTask?.cancel()
        subtitleLoadTask = nil
        activeExternalSubtitleID = nil
        externalSubtitleTrackIDs.removeAll()
        vlcPollTimer?.invalidate()
        vlcPollTimer = nil
        vlcPendingPlay = false
        vlcPendingInitialSeek = nil
        vlcSeekBaselineMS = nil
        vlcBufferingStart = nil
        vlcHasRenderedPlayback = false
        lastVLCTimeMS = -1
        lastVLCTimeAdvanceUptime = 0
        if let player = vlcPlayer {
            player.delegate = nil
            player.stop()
            player.drawable = nil
        }
        vlcPlayer = nil
        audioTracks = []
        subtitleTracks = []
        selectedAudioTrackID = -1
        selectedSubtitleTrackID = -1
    }

    nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.refreshVLCState() }
    }

    nonisolated func mediaPlayerTimeChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.refreshVLCState() }
    }

    private func refreshVLCState() {
        guard !didStop, engine == .vlc, let player = vlcPlayer else { return }
        guard shouldPlay else {
            // opening / buffering 期间的暂停可能尚未生效，拦住迟到的播放回调。
            if player.isPlaying { player.pause() }
            return
        }
        mountVLCDrawableIfReady()
        guard !vlcPendingPlay else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let rawTimeMS = player.time.intValue
        let elapsedMS = Double(rawTimeMS)
        if elapsedMS >= 0, vlcSeekBaselineMS == nil {
            currentTime = elapsedMS / 1_000
        }

        var timeAdvanced = false
        if rawTimeMS >= 0 {
            if let seekTargetMS = vlcSeekBaselineMS {
                // 等待 VLC 真正切换到目标区间或开始单调向前推进，避免旧时间戳向新位置跳变瞬间误判已缓冲完成
                if lastVLCTimeMS >= 0, rawTimeMS > lastVLCTimeMS, rawTimeMS - lastVLCTimeMS <= 2_500 {
                    if abs(Int64(rawTimeMS) - Int64(seekTargetMS)) <= 20_000 || player.state == .playing {
                        vlcSeekBaselineMS = nil
                        timeAdvanced = true
                        lastVLCTimeAdvanceUptime = now
                        vlcHasRenderedPlayback = true
                        currentTime = elapsedMS / 1_000
                    }
                }
                lastVLCTimeMS = rawTimeMS
            } else {
                if lastVLCTimeMS >= 0, rawTimeMS > lastVLCTimeMS, rawTimeMS - lastVLCTimeMS <= 2_500 {
                    timeAdvanced = true
                    lastVLCTimeAdvanceUptime = now
                    vlcHasRenderedPlayback = true
                }
                lastVLCTimeMS = rawTimeMS
            }
        }

        let mediaLengthMS = Double(player.media?.length.intValue ?? 0)
        if mediaLengthMS > 0 {
            duration = mediaLengthMS / 1_000
        } else if let remaining = player.remainingTime?.intValue, remaining < 0, elapsedMS >= 0 {
            let estimated = (elapsedMS + abs(Double(remaining))) / 1_000
            if estimated > 0 { duration = estimated }
        }

        let state = player.state
        let noVideoStream = player.numberOfVideoTracks == 0
        let activelyPlaying = player.isPlaying && (
            timeAdvanced ||
            (lastVLCTimeAdvanceUptime > 0 && now - lastVLCTimeAdvanceUptime < 1.1) ||
            (vlcSeekBaselineMS == nil && state == .playing && (player.hasVideoOut || noVideoStream))
        )

        isPlaying = player.isPlaying
        canControl = activelyPlaying || vlcHasRenderedPlayback || state == .playing || state == .paused || state == .ended

        if !vlcSelectedVideoTrack, player.numberOfVideoTracks > 0, player.currentVideoTrackIndex < 0,
           let track = player.videoTrackIndexes.compactMap({ ($0 as? NSNumber)?.int32Value }).first(where: { $0 >= 0 }) {
            vlcSelectedVideoTrack = true
            player.currentVideoTrackIndex = track
        }

        refreshVLCTrackMenus(player: player)

        if let pendingSeek = vlcPendingInitialSeek, player.isSeekable, (activelyPlaying || state == .playing || duration > 0) {
            vlcPendingInitialSeek = nil
            seek(to: pendingSeek)
            return
        }

        // MobileVLCKit 在每次缓存进度事件（0%~100%）都会将 state 置为 .buffering，
        // 且缓冲达 100% 继续播放时 LibVLC 不会再次发送 .playing 状态通知。
        // 因此只要播放时钟正在推进（activelyPlaying），必须立即解除缓冲态。
        if activelyPlaying {
            isBuffering = false
            vlcBufferingStart = nil
            vlcDidRetryStall = false
            status = "正在播放"
            return
        }

        switch state {
        case .opening, .buffering:
            isBuffering = true
            status = "正在缓冲…"
            if vlcBufferingStart == nil {
                vlcBufferingStart = now
            } else if let since = vlcBufferingStart, now - since > 20 {
                if !vlcDidRetryStall {
                    vlcDidRetryStall = true
                    logger.warning("VLC buffering stalled >20s without time advance, rebuilding media stream")
                    startEngine(.vlc(seek: vlcPendingInitialSeek ?? currentTime))
                }
            }
        case .playing, .esAdded:
            if vlcSeekBaselineMS == nil && (player.hasVideoOut || noVideoStream || vlcHasRenderedPlayback) {
                isBuffering = false
                vlcBufferingStart = nil
                vlcDidRetryStall = false
                status = "正在播放"
            } else {
                isBuffering = true
                status = "正在缓冲…"
            }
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
        guard sNames.count == sIndexes.count else { return }
        let loadedIDs = Set(externalSubtitleTrackIDs.values)
        let embedded = zip(sIndexes, sNames)
            .filter { $0.0 >= 0 && !loadedIDs.contains($0.0) }
            .map { MediaTrackChoice(id: $0.0, title: $0.1) }
        guard !embedded.isEmpty || !externalSubtitles.isEmpty else {
            subtitleTracks = []
            selectedSubtitleTrackID = Int(player.currentVideoSubTitleIndex)
            return
        }
        subtitleTracks = [MediaTrackChoice(id: -1, title: "关闭字幕")] + embedded + externalSubtitles.map {
            MediaTrackChoice(id: $0.id, title: $0.entry.name)
        }
        // 内嵌轨道异步出现；等目标轨道可用后再恢复，并覆盖 VLC 迟到的自动选择。
        if let id = vlcSubtitlePreference, id == -1 || embedded.contains(where: { $0.id == id }) {
            if Int(player.currentVideoSubTitleIndex) != id {
                player.currentVideoSubTitleIndex = Int32(id)
            }
            selectedSubtitleTrackID = id
        } else {
            selectedSubtitleTrackID = activeExternalSubtitleID ?? Int(player.currentVideoSubTitleIndex)
        }
    }

    // MARK: - Unified Controls

    private func pausePlayback() {
        wantsPlayback = false
        avStartupWatchdogTask?.cancel()
        avPlayer?.pause()
        if !vlcPendingPlay { vlcPlayer?.pause() }
        lastVLCTimeAdvanceUptime = 0
        vlcBufferingStart = nil
        isPlaying = false
        isBuffering = false
        if !didReportError, status != "播放完成" { status = "已暂停" }
    }

    func pauseForBackground() {
        guard !didStop else { return }
        isInBackground = true
        pausePlayback()
        canControl = false
    }

    func handleSceneForeground() {
        guard isInBackground, !didStop, !didReportError else { return }
        isInBackground = false
        // 未播放过的引擎可能永远收不到 ready / playing；允许用户直接点播放。
        canControl = pendingStart != nil || avPlayer != nil || vlcPlayer != nil
        if !canControl {
            isBuffering = true
            status = "正在准备播放…"
        }
    }

    func togglePlayback() {
        guard !isInBackground, !didStop, !didReportError, canControl else { return }
        if wantsPlayback, isPlaying || avPlayer?.timeControlStatus == .waitingToPlayAtSpecifiedRate || vlcPlayer?.isPlaying == true {
            pausePlayback()
            return
        }
        wantsPlayback = true
        if let pendingStart {
            startEngine(pendingStart)
            return
        }
        switch engine {
        case .nativeAVPlayer:
            guard let player = avPlayer else { return }
            if status == "播放完成" { player.seek(to: .zero) }
            playAVPlayer(player)
        case .vlc:
            guard let player = vlcPlayer else { return }
            if player.state == .ended {
                startEngine(.vlc(seek: 0))
                return
            }
            if !vlcPendingPlay {
                vlcBufferingStart = ProcessInfo.processInfo.systemUptime
                player.play()
                player.rate = playbackRate
            }
            refreshVLCState()
        }
    }

    func seek(to seconds: Double) {
        guard !isInBackground, seconds.isFinite else { return }
        let clamped = duration > 0 ? min(max(0, seconds), duration) : max(0, seconds)
        currentTime = clamped
        if case .vlc? = pendingStart {
            pendingStart = .vlc(seek: clamped)
            return
        }

        switch engine {
        case .nativeAVPlayer:
            guard let player = avPlayer else { return }
            player.currentItem?.cancelPendingSeeks()
            let target = CMTime(seconds: clamped, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] finished in
                guard finished else { return }
                Task { @MainActor [weak self, weak player] in
                    guard let self, !self.didStop,
                          self.engine == .nativeAVPlayer,
                          let player, self.avPlayer === player else { return }
                    self.lastAVObservedSeconds = player.currentTime().seconds
                    if player.timeControlStatus != .waitingToPlayAtSpecifiedRate {
                        self.isBuffering = false
                    }
                }
            }
        case .vlc:
            guard let player = vlcPlayer, player.isSeekable else { return }
            lastVLCTimeAdvanceUptime = 0
            lastVLCTimeMS = -1
            let clampedMS = Int32(min(clamped * 1_000, Double(Int32.max)))
            vlcSeekBaselineMS = player.isPlaying ? clampedMS : nil
            vlcBufferingStart = ProcessInfo.processInfo.systemUptime
            if duration > 0 && clamped > Double(Int32.max) / 1_000 {
                player.position = Float(clamped / duration)
            } else {
                player.time = VLCTime(int: clampedMS)
            }
        }
    }

    func skip(by deltaSeconds: Double) {
        seek(to: currentTime + deltaSeconds)
    }

    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        guard shouldPlay else { return }
        switch engine {
        case .nativeAVPlayer:
            avPlayer?.defaultRate = rate
            if avPlayer?.timeControlStatus == .playing {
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
        switch engine {
        case .nativeAVPlayer:
            guard let item = avPlayer?.currentItem, let group = avSubtitleGroup else { return }
            if id < 0 {
                item.select(nil, in: group)
                vlcSubtitlePreference = -1
            } else if id < avSubtitleOptions.count {
                item.select(avSubtitleOptions[id], in: group)
                vlcSubtitlePreference = nil
            }
        case .vlc:
            guard let player = vlcPlayer else { return }
            vlcSubtitlePreference = id
            subtitleLoadTask?.cancel()
            subtitleLoadTask = nil
            activeExternalSubtitleID = nil
            if id < -1 {
                if !vlcPendingPlay {
                    subtitleLoadTask = Task { await loadExternalSubtitle(id: id, player: player) }
                }
            } else {
                player.currentVideoSubTitleIndex = Int32(id)
            }
        }
        selectedSubtitleTrackID = id
    }

    func stop() {
        guard !didStop else { return }
        didStop = true
        proxyStartTask?.cancel()
        pendingStart = nil
        tearDownAVPlayer()
        tearDownVLC()
        proxy?.stop()
        if let subtitleDirectory { try? FileManager.default.removeItem(at: subtitleDirectory) }
        subtitleDirectory = nil
        externalSubtitleFiles.removeAll()
        externalSubtitles.removeAll()
        vlcContainerView = nil
        isPlaying = false
        isBuffering = false
        canControl = false
        status = "已停止"
    }

    private func reportFatalError(_ error: Error) {
        guard !didStop, !didReportError else { return }
        didReportError = true
        isBuffering = false
        isPlaying = false
        status = "播放失败"
        onError(error)
    }
}
