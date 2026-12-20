import CryptoKit
import Foundation
import Security

class PinnedSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let pin: String
    private let origin: URL
    private let pinsPublicKey: Bool

    init(pin: String, origin: URL, pinsPublicKey: Bool = false) {
        self.pin = pin.lowercased()
        self.origin = origin
        self.pinsPublicKey = pinsPublicKey
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == origin.host,
              challenge.protectionSpace.port == origin.port,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let pinnedData: Data
        if pinsPublicKey {
            guard let key = SecCertificateCopyKey(leaf),
                  let bytes = SecKeyCopyExternalRepresentation(key, nil) as Data? else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            pinnedData = bytes
        } else {
            pinnedData = SecCertificateCopyData(leaf) as Data
        }
        let digest = SHA256.hash(data: pinnedData).map { String(format: "%02x", $0) }.joined()
        // NV2 固定持久公钥以适应局域网地址变化，仍校验证书有效期和服务器名称。
        guard digest == pin,
              SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    // 流式请求通过任务代理接收认证挑战，也必须执行同一套证书固定校验。
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum PinnedTransferRetry {
    static let maximumAttempts = 5

    static func shouldRetry(_ error: Error, attempt: Int) -> Bool {
        guard attempt <= maximumAttempts else { return false }
        let value = error as NSError
        return value.domain == NSURLErrorDomain && [-1001, -1004, -1005, -1009].contains(value.code)
    }

    static func delay(for attempt: Int) -> TimeInterval {
        min(0.5 * pow(2, Double(max(0, attempt - 1))), 8)
    }
}

enum PinnedDownloadError: LocalizedError {
    case invalidResponse, httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidResponse: "Mac 返回了无效的下载响应。"
        case .httpStatus(401): "Mac 拒绝了此设备的下载请求；请重新配对。"
        case .httpStatus(let status): "下载视频失败（HTTP \(status)），请确认 Mac 仍在共享且文件仍存在。"
        }
    }
}

final class PinnedRangeDownload: PinnedSessionDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private let originURL: URL
    private let authorization: String
    private let fileURL: URL
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let queue = DispatchQueue(label: "app.nearview.ios.range-download")
    private lazy var delegateQueue: OperationQueue = {
        let value = OperationQueue()
        value.maxConcurrentOperationCount = 1
        value.underlyingQueue = queue
        return value
    }()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var file: FileHandle?
    private var continuation: CheckedContinuation<Int64, Error>?
    private var expectedLength: Int64?
    private var sourceValidator: NearviewSourceVersion.Validator?
    private var requestedOffset: Int64 = 0
    private var written: Int64 = 0
    private var retries = 0
    private var lastProgressTime = 0.0
    private var finished = false
    private var paused = false
    private var started = false

    init(originURL: URL, username: String, credential: String, pin: String, pinsPublicKey: Bool,
         fileURL: URL, onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.originURL = originURL
        self.fileURL = fileURL
        self.onProgress = onProgress
        authorization = "Basic " + Data("\(username):\(credential)".utf8).base64EncodedString()
        super.init(pin: pin, origin: originURL, pinsPublicKey: pinsPublicKey)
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
                        guard FileManager.default.createFile(atPath: fileURL.path, contents: nil,
                                                             attributes: [.posixPermissions: 0o600]) else {
                            throw CocoaError(.fileWriteUnknown)
                        }
                        file = try FileHandle(forWritingTo: fileURL)
                        let config = URLSessionConfiguration.ephemeral
                        config.timeoutIntervalForRequest = 120
                        config.timeoutIntervalForResource = 0
                        config.urlCache = nil
                        config.connectionProxyDictionary = [:]
                        config.requestCachePolicy = .reloadIgnoringLocalCacheData
                        session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
                        startRequest()
                    } catch { finish(.failure(error)) }
                }
            }
        } onCancel: { [weak self] in
            self?.queue.async { [weak self] in self?.finish(.failure(CancellationError())) }
        }
    }

    func pause() {
        queue.async {
            guard !self.finished, !self.paused else { return }
            self.paused = true
            try? self.file?.synchronize()
            let task = self.task
            self.task = nil
            task?.cancel()
        }
    }

    func resume() {
        queue.async {
            guard !self.finished, self.paused else { return }
            self.paused = false
            if self.written > 0, self.sourceValidator == nil {
                do {
                    try self.file?.truncate(atOffset: 0)
                    try self.file?.seek(toOffset: 0)
                    self.written = 0
                    self.expectedLength = nil
                } catch {
                    self.finish(.failure(error))
                    return
                }
            }
            self.startRequest()
        }
    }

    func cancel() {
        queue.async { self.finish(.failure(CancellationError())) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !finished else {
            completionHandler(.cancel)
            return
        }
        guard dataTask.taskIdentifier == task?.taskIdentifier else {
            completionHandler(.cancel)
            return
        }
        guard !paused, let http = response as? HTTPURLResponse, http.url == originURL else {
            completionHandler(.cancel)
            finish(.failure(PinnedDownloadError.invalidResponse))
            return
        }
        guard http.statusCode == 206 else {
            completionHandler(.cancel)
            finish(.failure(PinnedDownloadError.httpStatus(http.statusCode)))
            return
        }
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        let responseValidator = NearviewSourceVersion.validator(http)
        if expectedLength == nil {
            sourceValidator = responseValidator
        } else if let sourceValidator {
            guard responseValidator == sourceValidator else {
                completionHandler(.cancel)
                finish(.failure(PinnedDownloadError.invalidResponse))
                return
            }
        } else if requestedOffset > 0 {
            completionHandler(.cancel)
            finish(.failure(PinnedDownloadError.invalidResponse))
            return
        }
        guard let range = Self.parseRange(http.value(forHTTPHeaderField: "Content-Range")),
              range.lower == requestedOffset, range.total > 0, range.upper == range.total - 1,
              http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) == range.upper - range.lower + 1,
              encoding == nil || encoding == "identity",
              expectedLength == nil || expectedLength == range.total else {
            completionHandler(.cancel)
            finish(.failure(PinnedDownloadError.invalidResponse))
            return
        }
        expectedLength = range.total
        completionHandler(.allow)
        reportProgress(force: true)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !finished, !paused, dataTask.taskIdentifier == task?.taskIdentifier,
              let file, let expectedLength else { return }
        let (end, overflow) = written.addingReportingOverflow(Int64(data.count))
        guard !overflow, end <= expectedLength else {
            finish(.failure(PinnedDownloadError.invalidResponse))
            return
        }
        do {
            try file.write(contentsOf: data)
            written = end
            retries = 0
            reportProgress()
        } catch { finish(.failure(error)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished, task.taskIdentifier == self.task?.taskIdentifier else { return }
        self.task = nil
        if let error {
            if let expectedLength, written == expectedLength {
                finish(.success(expectedLength))
            } else {
                retryOrFinish(error)
            }
        } else if let expectedLength, written == expectedLength {
            do {
                try file?.synchronize()
                reportProgress(force: true)
                finish(.success(expectedLength))
            } catch { finish(.failure(error)) }
        } else {
            retryOrFinish(URLError(.networkConnectionLost))
        }
    }

    private func startRequest() {
        guard !finished, !paused, task == nil, let session else { return }
        requestedOffset = written
        var request = URLRequest(url: originURL)
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("bytes=\(requestedOffset)-", forHTTPHeaderField: "Range")
        if let sourceValidator {
            NearviewSourceVersion.apply(sourceValidator, to: &request)
        }
        let task = session.dataTask(with: request)
        self.task = task
        task.resume()
    }

    private func retryOrFinish(_ error: Error) {
        guard written == 0 || sourceValidator != nil else {
            finish(.failure(PinnedDownloadError.invalidResponse))
            return
        }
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
        guard force || now - lastProgressTime >= 0.25 || written == expectedLength else { return }
        lastProgressTime = now
        onProgress(written, expectedLength)
    }

    private func finish(_ result: Result<Int64, Error>) {
        guard !finished else { return }
        finished = true
        task?.cancel()
        task = nil
        try? file?.close()
        file = nil
        if case .failure = result { try? FileManager.default.removeItem(at: fileURL) }
        let continuation = self.continuation
        self.continuation = nil
        session?.finishTasksAndInvalidate()
        continuation?.resume(with: result)
    }

    private static func parseRange(_ value: String?) -> (lower: Int64, upper: Int64, total: Int64)? {
        guard let value else { return nil }
        let parts = value.split(separator: " ")
        guard parts.count == 2, parts[0] == "bytes" else { return nil }
        let totalParts = parts[1].split(separator: "/")
        guard totalParts.count == 2 else { return nil }
        let bounds = totalParts[0].split(separator: "-")
        guard bounds.count == 2, let lower = Int64(bounds[0]), let upper = Int64(bounds[1]),
              let total = Int64(totalParts[1]) else { return nil }
        return (lower, upper, total)
    }
}

func downloadPinnedRange(originURL: URL, username: String, credential: String, pin: String,
                         pinsPublicKey: Bool, fileURL: URL,
                         onProgress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> Int64 {
    try await PinnedRangeDownload(originURL: originURL, username: username, credential: credential,
                                  pin: pin, pinsPublicKey: pinsPublicKey, fileURL: fileURL,
                                  onProgress: onProgress).run()
}
