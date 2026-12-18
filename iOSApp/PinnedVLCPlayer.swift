import Combine
import Foundation
import MobileVLCKit
import Network
import OSLog
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private enum VLCProxyError: LocalizedError {
    case invalidRequest, unauthorizedLocalRequest, unsupportedMethod, missingFileLength
    case remoteStatus(Int), invalidRange, invalidRemoteResponse, shortRead

    var errorDescription: String? {
        switch self {
        case .invalidRequest: "本机视频代理收到无效请求。"
        case .unauthorizedLocalRequest: "本机视频代理拒绝了无效的临时地址。"
        case .unsupportedMethod: "播放器发出了不支持的读取请求。"
        case .missingFileLength: "Mac 没有提供有效的文件大小；文件可能为空或已被移除。"
        case .remoteStatus(401): "Mac 拒绝了此设备的读取请求；请重新配对。"
        case .remoteStatus(403): "Mac 拒绝了视频读取请求；请确认该设备仍有授权。"
        case .remoteStatus(404): "Mac 上的视频已移动或删除；请刷新目录。"
        case .remoteStatus(let status): "Mac 返回 HTTP \(status)，无法读取视频。请确认共享仍开启并重试。"
        case .invalidRange: "Mac 返回的视频数据范围无效。"
        case .invalidRemoteResponse: "Mac 返回了无效的视频响应。"
        case .shortRead: "视频流在读取完成前中断。"
        }
    }
}

private struct VLCProxyRequest {
    let method: String
    let headers: [String: String]
}

private enum VLCProxyRequestParser {
    static func parse(_ data: Data, token: String, fileExtension: String) throws -> VLCProxyRequest {
        guard let text = String(data: data, encoding: .ascii) else { throw VLCProxyError.invalidRequest }
        let lines = text.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count == 3, (parts[2] == "HTTP/1.0" || parts[2] == "HTTP/1.1"),
              parts[1] == "/\(token)/video.\(fileExtension)" else { throw VLCProxyError.unauthorizedLocalRequest }
        let method = String(parts[0])
        guard method == "GET" || method == "HEAD" else { throw VLCProxyError.unsupportedMethod }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { throw VLCProxyError.invalidRequest }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, headers[name] == nil else { throw VLCProxyError.invalidRequest }
            headers[name] = value
        }
        return VLCProxyRequest(method: method, headers: headers)
    }
}

private final class VLCProxyClient: @unchecked Sendable {
    let id = UUID()
    let connection: NWConnection
    var requestData = Data()
    var task: Task<Void, Never>?
    var isServing = false

    init(_ connection: NWConnection) { self.connection = connection }
}

private final class VLCProxyServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.nearview.ios.vlc-proxy")
    private let token: String
    private let fileExtension: String
    private var listener: NWListener?
    private var continuation: CheckedContinuation<URL, Error>?
    private var clients: [UUID: VLCProxyClient] = [:]
    private var timeout: DispatchWorkItem?
    private var stopped = false
    private var requestHandler: (@Sendable (VLCProxyRequest, NWConnection) -> Task<Void, Never>)?
    private let timeoutHandler: (@Sendable () -> Void)?

    init(token: String, fileExtension: String, timeoutHandler: (@Sendable () -> Void)? = nil) {
        self.token = token
        self.fileExtension = fileExtension
        self.timeoutHandler = timeoutHandler
    }

    func start(handler: @escaping @Sendable (VLCProxyRequest, NWConnection) -> Task<Void, Never>) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                queue.async { [self] in
                    guard !stopped, !Task.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let parameters = NWParameters.tcp
                    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
                    do {
                        self.requestHandler = handler
                        let listener = try NWListener(using: parameters)
                        self.listener = listener
                        self.continuation = continuation
                        listener.stateUpdateHandler = { [weak self] state in self?.update(state) }
                        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                        listener.start(queue: queue)
                        let timeout = DispatchWorkItem { [weak self] in
                            guard let self, continuationPending else { return }
                            complete(.failure(URLError(.timedOut)))
                            timeoutHandler?()
                            stopOnQueue()
                        }
                        self.timeout = timeout
                        queue.asyncAfter(deadline: .now() + 10, execute: timeout)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: { [weak self] in self?.stop() }
    }

    func stop() { queue.async { [self] in stopOnQueue() } }

    private var continuationPending: Bool { continuation != nil }

    private func update(_ state: NWListener.State) {
        switch state {
        case .ready:
            guard let port = listener?.port,
                  let url = URL(string: "http://127.0.0.1:\(port.rawValue)/\(token)/video.\(fileExtension)") else {
                complete(.failure(VLCProxyError.invalidRemoteResponse))
                return
            }
            timeout?.cancel()
            timeout = nil
            complete(.success(url))
        case .failed(let error):
            complete(.failure(error))
            stopOnQueue()
        case .cancelled:
            complete(.failure(CancellationError()))
        default: break
        }
    }

    private func complete(_ result: Result<URL, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, clients.count < 8 else { connection.cancel(); return }
        let client = VLCProxyClient(connection)
        clients[client.id] = client
        connection.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .ready: receiveHeader(client)
            case .failed, .cancelled: close(client)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func receiveHeader(_ client: VLCProxyClient) {
        guard !stopped, !client.isServing else { return }
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { [weak self, weak client] data, _, complete, error in
            guard let self, let client, !stopped else { return }
            if error != nil { close(client); return }
            if let data { client.requestData.append(data) }
            guard client.requestData.count <= 16_384 else { reject(client, status: 431); return }
            guard let end = client.requestData.range(of: Data("\r\n\r\n".utf8)) else {
                if complete { reject(client, status: 400) }
                else { receiveHeader(client) }
                return
            }
            guard end.upperBound == client.requestData.endIndex,
                  let request = try? VLCProxyRequestParser.parse(client.requestData, token: token,
                                                                 fileExtension: fileExtension) else {
                reject(client, status: 404)
                return
            }
            client.isServing = true
            guard let requestHandler else { reject(client, status: 503); return }
            client.task = requestHandler(request, client.connection)
            client.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak client] _, _, _, _ in
                guard let self, let client else { return }
                close(client)
            }
        }
    }

    private func reject(_ client: VLCProxyClient, status: Int) {
        let reason = status == 404 ? "Not Found" : status == 431 ? "Request Header Fields Too Large" : "Bad Request"
        let response = "HTTP/1.1 \(status) \(reason)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        client.connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self, weak client] _ in
            guard let self, let client else { return }
            close(client)
        })
    }

    private func close(_ client: VLCProxyClient) {
        queue.async { [self, client] in
            guard clients.removeValue(forKey: client.id) != nil else { return }
            client.task?.cancel()
            client.task = nil
            client.connection.stateUpdateHandler = nil
            client.connection.cancel()
        }
    }

    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true
        timeout?.cancel()
        timeout = nil
        complete(.failure(CancellationError()))
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        for client in clients.values {
            client.task?.cancel()
            client.connection.cancel()
        }
        clients.removeAll()
    }
}

private final class PinnedVLCProxy: @unchecked Sendable {
    private let originURL: URL
    private let auth: String
    private let onError: @Sendable (Error) -> Void
    private let delegate: PinnedSessionDelegate
    private let session: URLSession
    private let server: VLCProxyServer
    private let token: String
    private let fileExtension: String
    private let contentType: String
    private let onTransferRate: @Sendable (Double) -> Void
    private let transferLock = NSLock()
    private var transferBytes = 0.0
    private var timer: DispatchSourceTimer?
    private var lastSample = ProcessInfo.processInfo.systemUptime
    private let lengthLock = NSLock()
    private var length: Int64?
    private let clientQueue = DispatchQueue(label: "app.nearview.ios.vlc-clients")
    private let memoryBuffer = PlaybackMemoryBuffer()
    private let prefetchLock = NSLock()
    private var prefetchTask: Task<Void, Never>?
    private var prefetchID: UUID?
    private var prefetchStopped = false
    private var stopped = false

    init(originURL: URL, fileExtension: String, payload: PairingPayload,
         onError: @escaping @Sendable (Error) -> Void,
         onTransferRate: @escaping @Sendable (Double) -> Void) throws {
        self.originURL = originURL
        auth = "Basic " + Data("\(payload.username):\(payload.credential)".utf8).base64EncodedString()
        self.onError = onError
        self.onTransferRate = onTransferRate
        token = try PairingSecrets.randomHex(bytes: 32)
        self.fileExtension = VideoCatalog.videoExtensions.contains(fileExtension.lowercased())
            ? fileExtension.lowercased() : "mkv"
        contentType = UTType(filenameExtension: self.fileExtension)?.preferredMIMEType
            ?? (self.fileExtension == "mkv" ? "video/x-matroska" : "application/octet-stream")
        server = VLCProxyServer(token: token, fileExtension: self.fileExtension) { onError(URLError(.timedOut)) }
        delegate = PinnedSessionDelegate(pin: payload.certificateSHA256, origin: originURL,
                                         pinsPublicKey: payload.version == 2)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 0
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    func start() async throws -> URL {
        do {
            let url = try await server.start { [weak self] request, connection in
                Task { [weak self] in await self?.handle(request, over: connection) }
            }
            try Task.checkCancellation()
            try clientQueue.sync {
                guard !stopped else { throw CancellationError() }
                startTimer()
            }
            return url
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        stopPrefetch()
        memoryBuffer.clear()
        clientQueue.async { [self] in
            guard !stopped else { return }
            stopped = true
            timer?.cancel()
            timer = nil
            onTransferRate(0)
            session.invalidateAndCancel()
            server.stop()
        }
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: clientQueue)
        timer.schedule(deadline: .now() + 1, repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, !stopped else { return }
            let now = ProcessInfo.processInfo.systemUptime
            onTransferRate(takeTransferSample() / max(now - lastSample, 0.001))
            lastSample = now
        }
        self.timer = timer
        timer.resume()
    }

    private func handle(_ request: VLCProxyRequest, over connection: NWConnection) async {
        defer { connection.cancel() }
        var hasResponded = false
        do {
            try Task.checkCancellation()
            let size = try await contentLength()
            if request.method == "HEAD" {
                try await response(200, length: size, range: nil, connection)
                return
            }
            let bounds = try byteRange(request.headers["range"], length: size)
            let partial = request.headers["range"] != nil
            let status = partial ? 206 : 200
            let range = partial ? "bytes \(bounds.lower)-\(bounds.upper)/\(size)" : nil
            let expected = bounds.upper - bounds.lower + 1
            try await response(status, length: expected, range: range, connection)
            hasResponded = true
            var cursor = bounds.lower
            while cursor <= bounds.upper {
                try Task.checkCancellation()
                if let cached = memoryBuffer.read(from: cursor, through: bounds.upper) {
                    try await send(cached, connection)
                    cursor += Int64(cached.count)
                    continue
                }
                cancelPrefetch()
                cursor += try await transferRange(from: cursor, through: bounds.upper, length: size, connection: connection)
            }
            startPrefetch(from: bounds.upper + 1, length: size)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { connection.cancel(); return }
            onError(error)
            if !hasResponded {
                let status = (error as? VLCProxyError).map { value in
                    if case .invalidRange = value { return 416 }
                    return 502
                } ?? 502
                let contentRange = status == 416 ? "bytes */\(cachedLength() ?? 0)" : nil
                try? await response(status, length: 0, range: contentRange, connection)
            }
        }
    }

    private func startPrefetch(from lower: Int64, length: Int64) {
        prefetchLock.lock()
        guard !prefetchStopped, prefetchTask == nil, lower < length,
              memoryBuffer.read(from: lower, through: lower) == nil else {
            prefetchLock.unlock()
            return
        }
        let id = UUID()
        prefetchID = id
        prefetchTask = Task { [weak self] in
            guard let self else { return }
            await self.prefetch(from: lower, length: length)
            self.finishPrefetch(id)
        }
        prefetchLock.unlock()
    }

    private func finishPrefetch(_ id: UUID) {
        prefetchLock.lock()
        defer { prefetchLock.unlock() }
        guard prefetchID == id else { return }
        prefetchID = nil
        prefetchTask = nil
    }

    private func cancelPrefetch() {
        prefetchLock.lock()
        let task = prefetchTask
        prefetchTask = nil
        prefetchID = nil
        prefetchLock.unlock()
        task?.cancel()
    }

    private func stopPrefetch() {
        prefetchLock.lock()
        prefetchStopped = true
        let task = prefetchTask
        prefetchTask = nil
        prefetchID = nil
        prefetchLock.unlock()
        task?.cancel()
    }

    private func storeCacheData(_ data: Data, at offset: Int64) -> Bool {
        prefetchLock.lock()
        defer { prefetchLock.unlock() }
        guard !prefetchStopped else { return false }
        memoryBuffer.store(data, at: offset)
        return true
    }

    private func prefetch(from lower: Int64, length: Int64) async {
        let (end, overflow) = lower.addingReportingOverflow(Int64(PlaybackMemoryBuffer.capacity) - 1)
        let upper = min(length - 1, overflow ? length - 1 : end)
        var request = URLRequest(url: originURL)
        request.httpMethod = "GET"
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("bytes=\(lower)-\(upper)", forHTTPHeaderField: "Range")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.url == originURL else { return }
            let expected = upper - lower + 1
            let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
            guard http.statusCode == 206,
                  http.value(forHTTPHeaderField: "Content-Range") == "bytes \(lower)-\(upper)/\(length)",
                  http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) == expected,
                  encoding == nil || encoding == "identity" else { return }
            var buffer = Data()
            buffer.reserveCapacity(64 * 1_024)
            var received: Int64 = 0
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count == 64 * 1_024 {
                    try Task.checkCancellation()
                    guard received + Int64(buffer.count) <= expected else { return }
                    let offset = lower + received
                    guard storeCacheData(buffer, at: offset) else { return }
                    recordTransfer(buffer.count)
                    received += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            if !buffer.isEmpty {
                try Task.checkCancellation()
                guard received + Int64(buffer.count) <= expected else { return }
                guard storeCacheData(buffer, at: lower + received) else { return }
                recordTransfer(buffer.count)
                received += Int64(buffer.count)
            }
            guard received == expected else { return }
        } catch { }
    }

    private func contentLength() async throws -> Int64 {
        if let length = cachedLength() { return length }
        var request = URLRequest(url: originURL)
        request.httpMethod = "HEAD"
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        let (_, result) = try await session.bytes(for: request)
        guard let http = result as? HTTPURLResponse, http.url == originURL else {
            throw VLCProxyError.invalidRemoteResponse
        }
        guard http.statusCode == 200 else { throw VLCProxyError.remoteStatus(http.statusCode) }
        guard let value = http.value(forHTTPHeaderField: "Content-Length"),
              let count = Int64(value), count > 0 else { throw VLCProxyError.missingFileLength }
        saveLength(count)
        return count
    }

    private func saveLength(_ count: Int64) {
        lengthLock.lock()
        defer { lengthLock.unlock() }
        length = count
    }

    private func cachedLength() -> Int64? {
        lengthLock.lock()
        defer { lengthLock.unlock() }
        return length
    }

    private func byteRange(_ header: String?, length: Int64) throws -> (lower: Int64, upper: Int64) {
        guard let header else { return (0, length - 1) }
        guard header.hasPrefix("bytes="), !header.contains(","),
              let dash = header.dropFirst(6).firstIndex(of: "-") else { throw VLCProxyError.invalidRange }
        let value = header.dropFirst(6)
        let first = value[..<dash]
        let last = value[value.index(after: dash)...]
        let lower: Int64
        let upper: Int64
        if first.isEmpty {
            guard let suffix = Int64(last), suffix > 0 else { throw VLCProxyError.invalidRange }
            lower = max(0, length - suffix)
            upper = length - 1
        } else {
            guard let start = Int64(first), start >= 0, start < length else { throw VLCProxyError.invalidRange }
            lower = start
            if last.isEmpty { upper = length - 1 }
            else {
                guard let end = Int64(last), end >= start else { throw VLCProxyError.invalidRange }
                upper = min(end, length - 1)
            }
        }
        guard upper >= lower else { throw VLCProxyError.invalidRange }
        return (lower, upper)
    }

    private func response(_ status: Int, length: Int64, range: String?, _ connection: NWConnection) async throws {
        let reason = status == 200 ? "OK" : status == 206 ? "Partial Content" : status == 416 ? "Range Not Satisfiable" : "Bad Gateway"
        var header = "HTTP/1.1 \(status) \(reason)\r\nAccept-Ranges: bytes\r\n" +
            "Content-Type: \(contentType)\r\nContent-Length: \(length)\r\nConnection: close\r\n"
        if let range { header += "Content-Range: \(range)\r\n" }
        header += "\r\n"
        try await send(Data(header.utf8), connection)
    }

    private func send(_ data: Data, _ connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private func recordTransfer(_ count: Int) {
        transferLock.lock()
        defer { transferLock.unlock() }
        transferBytes += Double(count)
    }

    private func takeTransferSample() -> Double {
        transferLock.lock()
        defer { transferLock.unlock() }
        defer { transferBytes = 0 }
        return transferBytes
    }
}

private extension PinnedVLCProxy {
    func transferRange(from start: Int64, through end: Int64, length: Int64,
                       connection: NWConnection) async throws -> Int64 {
        let total = end - start + 1
        var fetched: Int64 = 0
        var retries = 0
        var lastRetryOffset: Int64 = 0
        while fetched < total {
            try Task.checkCancellation()
            let lower = start + fetched
            let remaining = end - lower + 1
            var request = URLRequest(url: originURL)
            request.httpMethod = "GET"
            request.setValue(auth, forHTTPHeaderField: "Authorization")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("bytes=\(lower)-\(end)", forHTTPHeaderField: "Range")
            request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse, http.url == originURL else {
                    throw VLCProxyError.invalidRemoteResponse
                }
                let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
                guard http.statusCode == 206,
                      http.value(forHTTPHeaderField: "Content-Range") == "bytes \(lower)-\(end)/\(length)",
                      http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) == remaining,
                      encoding == nil || encoding == "identity" else {
                    throw http.statusCode == 206 ? VLCProxyError.invalidRange : VLCProxyError.remoteStatus(http.statusCode)
                }
                var buffer = Data()
                buffer.reserveCapacity(64 * 1_024)
                var received: Int64 = 0
                for try await byte in bytes {
                    buffer.append(byte)
                    if buffer.count == 64 * 1_024 {
                        try Task.checkCancellation()
                        let count = Int64(buffer.count)
                        guard received + count <= remaining else { throw VLCProxyError.invalidRange }
                        try await send(buffer, connection)
                        guard storeCacheData(buffer, at: lower + received) else { throw CancellationError() }
                        recordTransfer(buffer.count)
                        fetched += count
                        received += count
                        buffer.removeAll(keepingCapacity: true)
                    }
                }
                if !buffer.isEmpty {
                    try Task.checkCancellation()
                    let count = Int64(buffer.count)
                    guard received + count <= remaining else { throw VLCProxyError.invalidRange }
                    try await send(buffer, connection)
                    guard storeCacheData(buffer, at: lower + received) else { throw CancellationError() }
                    recordTransfer(buffer.count)
                    fetched += count
                    received += count
                }
                guard received == remaining else { throw URLError(.networkConnectionLost) }
                retries = 0
            } catch {
                if fetched > lastRetryOffset {
                    retries = 0
                    lastRetryOffset = fetched
                }
                let attempt = retries + 1
                guard PinnedTransferRetry.shouldRetry(error, attempt: attempt) else { throw error }
                retries = attempt
                try await Task.sleep(for: .milliseconds(Int64(PinnedTransferRetry.delay(for: attempt) * 1_000)))
            }
        }
        return fetched
    }
}

@MainActor
final class PinnedVLCPlayback: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    let player = VLCMediaPlayer()
    @Published private(set) var currentTime = 0.0
    @Published private(set) var duration = 0.0
    @Published private(set) var isPlaying = false
    @Published private(set) var status = "正在准备播放器…"

    static func requiresReauthorization(_ error: Error) -> Bool {
        guard let error = error as? VLCProxyError,
              case .remoteStatus(401) = error else { return false }
        return true
    }

    private let proxy: PinnedVLCProxy?
    private let localURL: URL?
    private let onError: @Sendable (Error) -> Void
    private let logger = Logger(subsystem: "app.nearview.ios", category: "vlc-playback")
    private weak var inlineContainer: UIView?
    private weak var fullscreenContainer: UIView?
    private var timer: Timer?
    private var playbackRequested = false
    private var didReportError = false
    private var didSelectVideoTrack = false
    private var didLogVideoOutput = false

    init(originURL: URL, filename: String, payload: PairingPayload,
         onError: @escaping @Sendable (Error) -> Void,
         onTransferRate: @escaping @Sendable (Double) -> Void) throws {
        proxy = try PinnedVLCProxy(originURL: originURL,
                                   fileExtension: (filename as NSString).pathExtension,
                                   payload: payload, onError: onError, onTransferRate: onTransferRate)
        localURL = nil
        self.onError = onError
        super.init()
        configurePlayer()
    }

    init(localURL: URL, onError: @escaping @Sendable (Error) -> Void,
         onTransferRate: @escaping @Sendable (Double) -> Void) {
        proxy = nil
        self.localURL = localURL
        self.onError = onError
        super.init()
        configurePlayer()
    }

    private func configurePlayer() {
        player.delegate = self
    }

    func start() async throws {
        do {
            let url: URL
            if let proxy {
                url = try await proxy.start()
            } else if let localURL {
                url = localURL
            } else {
                throw VLCProxyError.invalidRemoteResponse
            }
            try Task.checkCancellation()
            let media = VLCMedia(url: url)
            if proxy != nil {
                media.addOption(":network-caching=500")
                media.addOption(":http-continuous")
            }
            player.media = media
            playbackRequested = true
            status = "正在加载视频…"
            timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshState() }
            }
            updateDrawableMount()
        } catch {
            stop()
            throw error
        }
    }

    func setInlineContainer(_ view: UIView?) {
        inlineContainer = view
        updateDrawableMount()
    }

    func setFullscreenContainer(_ view: UIView?) {
        fullscreenContainer = view
        updateDrawableMount()
    }

    func clearInlineContainer(_ view: UIView) {
        if inlineContainer === view {
            inlineContainer = nil
            updateDrawableMount()
        }
    }

    func clearFullscreenContainer(_ view: UIView) {
        if fullscreenContainer === view {
            fullscreenContainer = nil
            updateDrawableMount()
        }
    }

    private func updateDrawableMount() {
        guard let container = fullscreenContainer ?? inlineContainer else {
            player.drawable = nil
            return
        }
        guard !container.bounds.isEmpty else { return }
        if (player.drawable as? UIView) !== container { player.drawable = container }
        guard playbackRequested else { return }
        playbackRequested = false
        player.play()
    }

    func togglePlayback() {
        if player.isPlaying { player.pause() }
        else { player.play() }
        refreshState()
    }

    func seek(to seconds: Double) {
        guard player.isSeekable, seconds.isFinite else { return }
        let value = min(max(seconds * 1_000, 0), Double(Int32.max))
        player.time = VLCTime(int: Int32(value.rounded()))
        refreshState()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        player.delegate = nil
        proxy?.stop()
        playbackRequested = false
        player.stop()
        player.drawable = nil
        inlineContainer = nil
        fullscreenContainer = nil
        isPlaying = false
        status = "已停止"
    }

    nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.refreshState() }
    }

    nonisolated func mediaPlayerTimeChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.refreshState() }
    }

    private func refreshState() {
        currentTime = max(0, Double(player.time.intValue) / 1_000)
        duration = max(0, Double(player.media?.length.intValue ?? 0) / 1_000)
        isPlaying = player.isPlaying
        if !didSelectVideoTrack, player.numberOfVideoTracks > 0, player.currentVideoTrackIndex < 0,
           let track = player.videoTrackIndexes.compactMap({ ($0 as? NSNumber)?.int32Value }).first(where: { $0 >= 0 }) {
            didSelectVideoTrack = true
            logger.notice("VLC has video tracks but none selected; selecting track \(track)")
            player.currentVideoTrackIndex = track
        }
        switch player.state {
        case .opening, .buffering: status = "正在缓冲视频…"
        case .playing:
            if !didLogVideoOutput {
                didLogVideoOutput = true
                let size = player.videoSize
                let tracks = player.numberOfVideoTracks
                let selected = player.currentVideoTrackIndex
                let output = player.hasVideoOut
                let dimensions = "\(Int(size.width))x\(Int(size.height))"
                logger.info("VLC video: tracks=\(tracks), selected=\(selected), output=\(output), size=\(dimensions)")
            }
            status = "正在播放视频"
        case .paused: status = "已暂停"
        case .ended: status = "播放完成"
        case .error:
            status = "播放失败"
            if !didReportError {
                didReportError = true
                onError(NSError(domain: "MobileVLCKit", code: Int(player.state.rawValue),
                                userInfo: [NSLocalizedDescriptionKey: "VLC 无法解码此视频的音视频流。请检查编码是否受 VLC 支持以及文件是否完整。"]))
            }
        default: break
        }
    }
}

@MainActor
private final class VLCVideoContainer: UIView {
    weak var playback: PinnedVLCPlayback?

    override func layoutSubviews() {
        super.layoutSubviews()
        playback?.setInlineContainer(self)
    }
}

@MainActor
struct VLCVideoSurface: UIViewRepresentable {
    let playback: PinnedVLCPlayback

    func makeCoordinator() -> Coordinator { Coordinator(playback) }

    func makeUIView(context: Context) -> UIView {
        let view = VLCVideoContainer()
        view.backgroundColor = .black
        view.playback = playback
        playback.setInlineContainer(view)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        playback.setInlineContainer(view)
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.playback.clearInlineContainer(view)
    }

    @MainActor
    final class Coordinator {
        let playback: PinnedVLCPlayback
        init(_ playback: PinnedVLCPlayback) { self.playback = playback }
    }
}


@MainActor
struct VLCPlaybackControls: View {
    @ObservedObject var playback: PinnedVLCPlayback

    var body: some View {
        VStack(spacing: 8) {
            Slider(value: Binding(get: { playback.currentTime }, set: { playback.seek(to: $0) }),
                   in: 0...max(playback.duration, 1))
                .disabled(playback.duration <= 0)
                .accessibilityLabel("播放进度")
            HStack {
                Text(playback.currentTime.formatted(.number.precision(.fractionLength(0))))
                Spacer()
                Text(playback.status).lineLimit(1)
                Spacer()
                Text(playback.duration.formatted(.number.precision(.fractionLength(0))))
                Button(playback.isPlaying ? "暂停" : "播放") { playback.togglePlayback() }
                    .accessibilityLabel(playback.isPlaying ? "暂停播放" : "继续播放")
            }
            .font(.caption.monospacedDigit())
        }
    }
}

@MainActor
struct VLCFullscreenPlayback: View {
    let playback: PinnedVLCPlayback
    let onClose: () -> Void

    var body: some View {
        VLCFullscreenSurface(playback: playback)
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) {
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.headline)
                        .foregroundStyle(.white).padding(12)
                        .background(.black.opacity(0.65), in: Circle())
                }
                .padding(20)
                .accessibilityLabel("退出全屏")
            }
            .overlay(alignment: .bottom) {
                VLCPlaybackControls(playback: playback)
                    .padding(.horizontal, 28).padding(.bottom, 24)
                    .foregroundStyle(.white)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
            }
            .background(.black)
    }
}

@MainActor
private struct VLCFullscreenSurface: UIViewControllerRepresentable {
    let playback: PinnedVLCPlayback

    func makeUIViewController(context: Context) -> VLCFullscreenViewController {
        VLCFullscreenViewController(playback: playback)
    }

    func updateUIViewController(_ controller: VLCFullscreenViewController, context: Context) {
        controller.attach()
    }

    static func dismantleUIViewController(_ controller: VLCFullscreenViewController, coordinator: ()) {
        controller.detach()
    }
}

@MainActor
private final class VLCFullscreenViewController: UIViewController {
    let playback: PinnedVLCPlayback
    private weak var playbackScene: UIWindowScene?
    private var previousOrientation: UIInterfaceOrientationMask = .portrait

    init(playback: PinnedVLCPlayback) {
        self.playback = playback
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func loadView() {
        let view = UIView()
        view.backgroundColor = .black
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        attach()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        attach()
    }

    func attach() {
        playback.setFullscreenContainer(view)
    }

    func detach() {
        if isViewLoaded { playback.clearFullscreenContainer(view) }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard playbackScene == nil, let scene = view.window?.windowScene else { return }
        playbackScene = scene
        switch scene.interfaceOrientation {
        case .landscapeLeft: previousOrientation = .landscapeLeft
        case .landscapeRight: previousOrientation = .landscapeRight
        case .portraitUpsideDown: previousOrientation = .portraitUpsideDown
        default: previousOrientation = .portrait
        }
        setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape))
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        playbackScene?.requestGeometryUpdate(.iOS(interfaceOrientations: previousOrientation))
        playbackScene = nil
        detach()
    }
}
