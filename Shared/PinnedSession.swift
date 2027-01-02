import CryptoKit
import Foundation
import Security

class PinnedSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let pin: String
    private let expectedHost: String
    private let expectedPort: Int

    init(pin: String, host: String, port: Int) {
        self.pin = pin.lowercased()
        self.expectedHost = host
        self.expectedPort = port
    }

    convenience init(pin: String, origin: URL) {
        self.init(pin: pin, host: origin.host ?? "", port: origin.port ?? 443)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        evaluate(challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        evaluate(challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    private func evaluate(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == expectedHost,
              challenge.protectionSpace.port == expectedPort,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first,
              let key = SecCertificateCopyKey(leaf),
              let keyBytes = SecKeyCopyExternalRepresentation(key, nil) as Data? else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let digest = SHA256.hash(data: keyBytes).map { String(format: "%02x", $0) }.joined()
        // 使用固定 P-256 公钥指纹 + 基础 X.509 自签锚点校验，支持局域网 DHCP 地址迁移且防止中间人伪造。
        let policy = SecPolicyCreateBasicX509()
        guard PairingSecrets.equal(digest, pin),
              SecTrustSetPolicies(trust, policy) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

/// 针对同一台已配对 Mac 复用持久 TLS 连接池（HTTP/1.1 Keep-Alive），避免每次目录浏览、心跳和分片读取重复握手。
final class PinnedSessionPool: @unchecked Sendable {
    private struct EndpointKey: Equatable {
        let host: String
        let port: Int
        let pin: String
    }

    private let lock = NSLock()
    private var currentKey: EndpointKey?
    private var currentSession: URLSession?
    private let requestTimeout: TimeInterval
    private let resourceTimeout: TimeInterval

    init(requestTimeout: TimeInterval = 4.5, resourceTimeout: TimeInterval = 12) {
        self.requestTimeout = requestTimeout
        self.resourceTimeout = resourceTimeout
    }

    func session(for payload: PairingPayload) -> URLSession {
        let key = EndpointKey(host: payload.host, port: payload.port, pin: payload.certificateSHA256)
        lock.lock()
        defer { lock.unlock() }
        if currentKey == key, let existing = currentSession {
            return existing
        }
        let previous = currentSession
        let session = Self.buildSession(for: payload, requestTimeout: requestTimeout, resourceTimeout: resourceTimeout)
        currentKey = key
        currentSession = session
        previous?.finishTasksAndInvalidate()
        return session
    }

    /// 当发生网络超时或半开连接复位时，立即丢弃旧连接池并按需重建，防止下次重试继续复用死连接。
    func reset(matching failedSession: URLSession? = nil) {
        let old: URLSession? = lock.withLock {
            if let failedSession, let existing = currentSession, existing !== failedSession {
                return nil
            }
            let prev = currentSession
            currentSession = nil
            currentKey = nil
            return prev
        }
        if failedSession == nil {
            old?.invalidateAndCancel()
        } else {
            old?.finishTasksAndInvalidate()
        }
    }

    func invalidate() {
        reset(matching: nil)
    }

    static func makeOneShotSession(for payload: PairingPayload, timeout: TimeInterval = 3.5) -> URLSession {
        buildSession(for: payload, requestTimeout: timeout, resourceTimeout: timeout + 1.5, maxConnections: 1)
    }

    private static func buildSession(
        for payload: PairingPayload,
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval,
        maxConnections: Int = 6
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.httpMaximumConnectionsPerHost = maxConnections
        config.httpShouldUsePipelining = false
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let delegate = PinnedSessionDelegate(pin: payload.certificateSHA256, host: payload.host, port: payload.port)
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }
}

enum PinnedTransferRetry {
    static let maximumAttempts = 6

    static func shouldRetry(_ error: Error, attempt: Int) -> Bool {
        guard attempt <= maximumAttempts else { return false }
        let value = error as NSError
        return value.domain == NSURLErrorDomain && [-1001, -1004, -1005, -1009].contains(value.code)
    }

    static func delay(for attempt: Int) -> TimeInterval {
        min(0.4 * pow(1.8, Double(max(0, attempt - 1))), 6.0)
    }
}

enum PinnedDownloadError: LocalizedError, Sendable {
    case invalidResponse
    case httpStatus(Int)
    case insufficientDiskSpace
    case unverifiedPartial
    case differentSource

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            "Mac 返回了无效的下载响应。"
        case .httpStatus(401):
            "Mac 拒绝了此设备的访问请求，请重新配对。"
        case .httpStatus(404):
            "Mac 上的原视频或字幕已被移动或删除。"
        case .httpStatus(409), .differentSource:
            "共享来源已变化。请恢复原来的 Mac 和共享文件夹后再继续。"
        case .unverifiedPartial:
            "旧分片没有文件版本信息，已保留原数据。请确认后取消此任务并重新下载。"
        case .httpStatus(let status):
            "下载失败（HTTP \(status)），请确认 Mac 仍在共享。"
        case .insufficientDiskSpace:
            "iPhone 可用存储空间不足，无法保存此视频。"
        }
    }
}

struct DownloadProgressSnapshot: Sendable {
    let bytesWritten: Int64
    let expectedBytes: Int64
    let bytesPerSecond: Double
    let validator: NearviewSourceVersion.Validator?
}

/// 高性能断点续传下载器：使用 URLSessionDataDelegate 零逐字节开销接收数据，512 KiB 聚合写盘，网络中断或暂停均保留已下载分片。
final class PinnedRangeDownload: PinnedSessionDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private static let writeBufferThreshold = 512 * 1_024

    private let originURL: URL
    private let authorization: String
    private let partFileURL: URL
    private let expectedRootID: String?
    private let onMetadata: @MainActor @Sendable (NearviewSourceVersion.Validator?, Int64) throws -> Void
    private let onProgress: @Sendable (DownloadProgressSnapshot) -> Void
    private let queue = DispatchQueue(label: "app.nearview.ios.range-download", qos: .utility)
    private lazy var delegateQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.underlyingQueue = queue
        return q
    }()

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var file: FileHandle?
    private var writeBuffer = Data()
    private var continuation: CheckedContinuation<Int64, Error>?
    private var expectedLength: Int64?
    private var sourceValidator: NearviewSourceVersion.Validator?
    private var requestedOffset: Int64 = 0
    private var written: Int64 = 0
    private var retries = 0
    private var lastProgressTime = 0.0
    private var speedWindowTime = ProcessInfo.processInfo.systemUptime
    private var speedWindowBytes: Int64 = 0
    private var currentSpeed: Double = 0
    private var finished = false
    private var started = false

    init(
        originURL: URL,
        payload: PairingPayload,
        partFileURL: URL,
        initialValidator: NearviewSourceVersion.Validator? = nil,
        expectedLength: Int64? = nil,
        expectedRootID: String? = nil,
        onMetadata: @escaping @MainActor @Sendable (NearviewSourceVersion.Validator?, Int64) throws -> Void,
        onProgress: @escaping @Sendable (DownloadProgressSnapshot) -> Void
    ) {
        self.originURL = originURL
        self.partFileURL = partFileURL
        self.expectedRootID = expectedRootID
        self.onMetadata = onMetadata
        self.authorization = payload.basicAuthorizationHeader
        self.sourceValidator = initialValidator
        self.expectedLength = expectedLength
        self.onProgress = onProgress
        super.init(pin: payload.certificateSHA256, host: payload.host, port: payload.port)
    }

    func run() async throws -> Int64 {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.sync {
                    guard !finished, !started else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    started = true
                    self.continuation = continuation
                    do {
                        try preparePartFile()
                        let config = URLSessionConfiguration.ephemeral
                        config.timeoutIntervalForRequest = 30
                        config.timeoutIntervalForResource = 0
                        config.urlCache = nil
                        config.connectionProxyDictionary = [:]
                        config.requestCachePolicy = .reloadIgnoringLocalCacheData
                        session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
                        speedWindowTime = ProcessInfo.processInfo.systemUptime
                        startRequest()
                    } catch {
                        finish(.failure(error))
                    }
                }
            }
        } onCancel: { [weak self] in self?.suspend() }
    }

    // 关闭写入后再由队列根据任务状态决定是否保留分片。
    func suspend() {
        queue.async { self.finish(.failure(CancellationError())) }
    }

    private func preparePartFile() throws {
        let manager = FileManager.default
        if !manager.fileExists(atPath: partFileURL.path) {
            guard manager.createFile(
                atPath: partFileURL.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw CocoaError(.fileWriteUnknown)
            }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = partFileURL
            try? mutableURL.setResourceValues(values)
        }
        let handle = try FileHandle(forWritingTo: partFileURL)
        let endOffset = try handle.seekToEnd()
        written = Int64(endOffset)
        if written > 0, sourceValidator == nil {
            try handle.close()
            throw PinnedDownloadError.unverifiedPartial
        }
        file = handle
        writeBuffer.reserveCapacity(Self.writeBufferThreshold + 64 * 1_024)
    }

    private func flushBuffer() throws {
        guard !writeBuffer.isEmpty, let file else { return }
        try file.write(contentsOf: writeBuffer)
        writeBuffer.removeAll(keepingCapacity: true)
    }

    // 先保存版本和总长度，再放行响应体。进程异常退出时，分片一定有对应的版本。
    private func acceptResponse(_ completion: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let total = expectedLength, let validator = sourceValidator else {
            completion(.cancel)
            finish(.failure(PinnedDownloadError.invalidResponse))
            return
        }
        Task { @MainActor [self] in
            let result = Result { try onMetadata(validator, total) }
            queue.async { [self] in
                guard !finished else { completion(.cancel); return }
                switch result {
                case .success:
                    reportProgress(force: true)
                    completion(.allow)
                case .failure(let error):
                    completion(.cancel)
                    finish(.failure(error))
                }
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard !finished, dataTask.taskIdentifier == task?.taskIdentifier else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse, http.url == originURL else {
            completionHandler(.cancel)
            finish(.failure(PinnedDownloadError.invalidResponse))
            return
        }
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard encoding == nil || encoding == "identity" else {
            completionHandler(.cancel)
            finish(.failure(PinnedDownloadError.invalidResponse))
            return
        }

        // 若已完整下载且服务端返回 416，直接校验完成
        if http.statusCode == 416, let expectedLength, written == expectedLength, expectedLength > 0 {
            completionHandler(.cancel)
            finish(.success(expectedLength))
            return
        }

        // 若源文件在 Mac 上被修改，If-Range 会触发服务端返回 200 OK 全量数据，自动重置分片从头下载
        if http.statusCode == 200, requestedOffset > 0 {
            guard let total = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init), total > 0,
                  let validator = NearviewSourceVersion.validator(http) else {
                completionHandler(.cancel)
                finish(.failure(PinnedDownloadError.invalidResponse))
                return
            }
            do {
                try resetPartForNewSource()
                expectedLength = total
                sourceValidator = validator
                acceptResponse(completionHandler)
                return
            } catch {
                completionHandler(.cancel)
                finish(.failure(error))
                return
            }
        }

        guard http.statusCode == 206 else {
            completionHandler(.cancel)
            // 共享根目录已变更时保留原分片，绝不拿另一个目录里的同名视频续传。
            finish(.failure(PinnedDownloadError.httpStatus(http.statusCode)))
            return
        }

        guard let responseValidator = NearviewSourceVersion.validator(http),
              let range = Self.parseRange(http.value(forHTTPHeaderField: "Content-Range")),
              range.lower == requestedOffset, range.lower < range.total,
              range.upper == range.total - 1,
              http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) == range.total - range.lower else {
            completionHandler(.cancel)
            finish(.failure(PinnedDownloadError.invalidResponse))
            return
        }
        if requestedOffset > 0, let existing = sourceValidator, responseValidator.value != existing.value {
            completionHandler(.cancel)
            do {
                try resetPartForNewSource()
                self.task = nil
                startRequest()
            } catch {
                finish(.failure(error))
            }
            return
        }
        sourceValidator = responseValidator
        expectedLength = range.total
        acceptResponse(completionHandler)
    }

    private func resetPartForNewSource() throws {
        guard let file else { throw PinnedDownloadError.invalidResponse }
        try file.truncate(atOffset: 0)
        try file.seek(toOffset: 0)
        writeBuffer.removeAll(keepingCapacity: true)
        written = 0
        requestedOffset = 0
        sourceValidator = nil
        expectedLength = nil
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !finished, dataTask.taskIdentifier == task?.taskIdentifier,
              let expectedLength else { return }
        let (end, overflow) = written.addingReportingOverflow(Int64(data.count))
        guard !overflow, end <= expectedLength else {
            finish(.failure(PinnedDownloadError.invalidResponse))
            return
        }
        do {
            writeBuffer.append(data)
            written = end
            speedWindowBytes += Int64(data.count)
            retries = 0
            if writeBuffer.count >= Self.writeBufferThreshold {
                try flushBuffer()
            }
            reportProgress()
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished, task.taskIdentifier == self.task?.taskIdentifier else { return }
        self.task = nil
        do {
            try flushBuffer()
        } catch {
            finish(.failure(error))
            return
        }
        if let error {
            if let expectedLength, written == expectedLength {
                finishSuccess(expectedLength)
            } else {
                retryOrFinish(error)
            }
        } else if let expectedLength, written == expectedLength {
            finishSuccess(expectedLength)
        } else {
            retryOrFinish(URLError(.networkConnectionLost))
        }
    }

    private func finishSuccess(_ total: Int64) {
        do {
            try flushBuffer()
            try file?.synchronize()
            reportProgress(force: true)
            finish(.success(total))
        } catch {
            finish(.failure(error))
        }
    }

    private func startRequest() {
        guard !finished, task == nil, let session else { return }
        if let expectedLength, written == expectedLength, expectedLength > 0 {
            finishSuccess(expectedLength)
            return
        }
        requestedOffset = written
        var request = URLRequest(url: originURL)
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue(expectedRootID, forHTTPHeaderField: SharedServerStatus.rootHeader)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("bytes=\(requestedOffset)-", forHTTPHeaderField: "Range")
        if requestedOffset > 0, let sourceValidator {
            request.setValue(sourceValidator.value, forHTTPHeaderField: "If-Range")
        }
        let nextTask = session.dataTask(with: request)
        self.task = nextTask
        nextTask.resume()
    }

    private func retryOrFinish(_ error: Error) {
        let attempt = retries + 1
        guard PinnedTransferRetry.shouldRetry(error, attempt: attempt) else {
            finish(.failure(error))
            return
        }
        retries = attempt
        queue.asyncAfter(deadline: .now() + PinnedTransferRetry.delay(for: attempt)) { [weak self] in
            self?.startRequest()
        }
    }

    private func reportProgress(force: Bool = false) {
        guard let expectedLength else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - speedWindowTime
        if elapsed >= 0.4 {
            let instant = Double(speedWindowBytes) / elapsed
            currentSpeed = currentSpeed == 0 ? instant : (currentSpeed * 0.45 + instant * 0.55)
            speedWindowBytes = 0
            speedWindowTime = now
        }
        guard force || now - lastProgressTime >= 0.2 || written == expectedLength else { return }
        lastProgressTime = now
        onProgress(DownloadProgressSnapshot(
            bytesWritten: written,
            expectedBytes: expectedLength,
            bytesPerSecond: written == expectedLength ? 0 : currentSpeed,
            validator: sourceValidator
        ))
    }

    private func finish(_ result: Result<Int64, Error>) {
        guard !finished else { return }
        finished = true
        task?.cancel()
        task = nil
        try? flushBuffer()
        try? file?.synchronize()
        try? file?.close()
        file = nil
        let pending = continuation
        continuation = nil
        session?.finishTasksAndInvalidate()
        session = nil
        pending?.resume(with: result)
    }

    private static func parseRange(_ value: String?) -> (lower: Int64, upper: Int64, total: Int64)? {
        guard let value else { return nil }
        let parts = value.split(separator: " ")
        guard parts.count == 2, parts[0] == "bytes" else { return nil }
        let totalParts = parts[1].split(separator: "/")
        guard totalParts.count == 2 else { return nil }
        let bounds = totalParts[0].split(separator: "-")
        guard bounds.count == 2,
              let lower = Int64(bounds[0]),
              let upper = Int64(bounds[1]),
              let total = Int64(totalParts[1]) else { return nil }
        return (lower, upper, total)
    }
}
