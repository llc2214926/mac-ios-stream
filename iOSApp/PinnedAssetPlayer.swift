import AVFoundation
import Foundation
import UniformTypeIdentifiers

@MainActor
final class PinnedAssetPlayer {
    let player: AVPlayer?
    private let resourceLoader: PinnedAssetResourceLoader?

    init(_ payload: PairingPayload, pathSegments: [String], onTransferRate: @escaping @Sendable (Double) -> Void) {
        guard let url = payload.url(pathComponents: pathSegments),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            player = nil
            resourceLoader = nil
            return
        }
        components.scheme = "nearview-media"
        guard let assetURL = components.url else {
            player = nil
            resourceLoader = nil
            return
        }
        let loader = PinnedAssetResourceLoader(originURL: url, payload: payload, onTransferRate: onTransferRate)
        let asset = AVURLAsset(url: assetURL)
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        resourceLoader = loader
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
    }

    func stop() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        resourceLoader?.invalidate()
    }

    deinit { resourceLoader?.invalidate() }
}

private final class PinnedAssetResourceLoader: PinnedSessionDelegate, AVAssetResourceLoaderDelegate,
                                               URLSessionDataDelegate, @unchecked Sendable {
    private enum TaskKind { case head, range }
    private final class RequestState {
        let loadingRequest: AVAssetResourceLoadingRequest
        var contentLength: Int64 = 0
        var lower: Int64 = 0
        var upper: Int64 = 0
        var received: Int64 = 0
        var task: URLSessionDataTask?
        init(_ request: AVAssetResourceLoadingRequest) { loadingRequest = request }
    }

    let queue = DispatchQueue(label: "nearview.resource-loader")
    private let originURL: URL
    private let auth: String
    private var session: URLSession!
    private var requests: [ObjectIdentifier: RequestState] = [:]
    private var taskRequests: [Int: ObjectIdentifier] = [:]
    private var taskKinds: [Int: TaskKind] = [:]
    private var isInvalidated = false
    private let onTransferRate: @Sendable (Double) -> Void
    private var transferTimer: DispatchSourceTimer?
    private var receivedByteCount = 0.0
    private var lastTransferSample = ProcessInfo.processInfo.systemUptime

    init(originURL: URL, payload: PairingPayload, onTransferRate: @escaping @Sendable (Double) -> Void) {
        self.originURL = originURL
        self.onTransferRate = onTransferRate
        auth = "Basic " + Data("\(payload.username):\(payload.credential)".utf8).base64EncodedString()
        super.init(pin: payload.certificateSHA256, origin: originURL, pinsPublicKey: payload.version == 2)
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.underlyingQueue = queue
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, !self.isInvalidated else { return }
            let now = ProcessInfo.processInfo.systemUptime
            self.onTransferRate(self.receivedByteCount / max(now - self.lastTransferSample, 0.001))
            self.receivedByteCount = 0
            self.lastTransferSample = now
        }
        transferTimer = timer
        timer.resume()
    }

    func invalidate() {
        queue.async { [self] in
            guard !isInvalidated else { return }
            isInvalidated = true
            transferTimer?.cancel()
            transferTimer = nil
            onTransferRate(0)
            for key in Array(requests.keys) { finish(key, error: URLError(.cancelled)) }
            session.invalidateAndCancel()
        }
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard !isInvalidated else { return false }
        let key = ObjectIdentifier(request)
        guard requests[key] == nil else { return false }
        let state = RequestState(request)
        requests[key] = state
        start(.head, state: state)
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel request: AVAssetResourceLoadingRequest) {
        let key = ObjectIdentifier(request)
        guard let state = requests.removeValue(forKey: key), let task = state.task else { return }
        taskRequests.removeValue(forKey: task.taskIdentifier)
        taskKinds.removeValue(forKey: task.taskIdentifier)
        task.cancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let key = taskRequests[dataTask.taskIdentifier], let state = requests[key],
              let kind = taskKinds[dataTask.taskIdentifier], let http = response as? HTTPURLResponse,
              http.url == originURL else {
            completionHandler(.cancel)
            if let key = taskRequests[dataTask.taskIdentifier] { finish(key, error: MediaError.invalidResponse) }
            return
        }
        switch kind {
        case .head:
            guard http.statusCode == 200 else {
                completionHandler(.cancel)
                finish(key, error: MediaError.httpStatus(http.statusCode))
                return
            }
            guard let value = http.value(forHTTPHeaderField: "Content-Length"),
                  let length = Int64(value), length > 0 else {
                completionHandler(.cancel)
                finish(key, error: MediaError.missingOrEmptyFile)
                return
            }
            state.contentLength = length
            if let info = state.loadingRequest.contentInformationRequest {
                let mime = http.value(forHTTPHeaderField: "Content-Type")?
                    .split(separator: ";", maxSplits: 1).first.map(String.init)
                info.contentType = mime.flatMap { UTType(mimeType: $0)?.identifier } ?? UTType.data.identifier
                info.contentLength = length
                info.isByteRangeAccessSupported = true
            }
            completionHandler(.allow)
        case .range:
            let expectedRange = "bytes \(state.lower)-\(state.upper)/\(state.contentLength)"
            let expectedLength = state.upper - state.lower + 1
            guard http.statusCode == 206,
                  http.value(forHTTPHeaderField: "Content-Range") == expectedRange,
                  http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) == expectedLength,
                  http.value(forHTTPHeaderField: "Content-Encoding") == nil else {
                completionHandler(.cancel)
                finish(key, error: MediaError.invalidRange)
                return
            }
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let key = taskRequests[dataTask.taskIdentifier], taskKinds[dataTask.taskIdentifier] == .range,
              let state = requests[key], let request = state.loadingRequest.dataRequest else { return }
        let (total, overflow) = state.received.addingReportingOverflow(Int64(data.count))
        guard !overflow, total <= state.upper - state.lower + 1 else {
            finish(key, error: MediaError.invalidRange)
            return
        }
        state.received = total
        receivedByteCount += Double(data.count)
        request.respond(with: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let key = taskRequests.removeValue(forKey: task.taskIdentifier), let state = requests[key] else { return }
        let kind = taskKinds.removeValue(forKey: task.taskIdentifier)
        state.task = nil
        if let error {
            finish(key, error: error)
        } else if kind == .head {
            guard let data = state.loadingRequest.dataRequest else { finish(key); return }
            let lower = max(data.requestedOffset, data.currentOffset)
            guard lower >= 0, lower < state.contentLength else {
                finish(key, error: MediaError.invalidRange)
                return
            }
            let upper: Int64
            if data.requestsAllDataToEndOfResource {
                upper = state.contentLength - 1
            } else {
                guard data.requestedLength > 0 else {
                    finish(key, error: MediaError.invalidRange)
                    return
                }
                let (end, overflow) = data.requestedOffset.addingReportingOverflow(Int64(data.requestedLength) - 1)
                guard !overflow else {
                    finish(key, error: MediaError.invalidRange)
                    return
                }
                upper = min(end, state.contentLength - 1)
            }
            guard upper >= lower else { finish(key, error: MediaError.invalidRange); return }
            state.lower = lower
            state.upper = upper
            start(.range, state: state)
        } else {
            finish(key, error: state.received == state.upper - state.lower + 1 ? nil : MediaError.invalidRange)
        }
    }

    private func start(_ kind: TaskKind, state: RequestState) {
        var request = URLRequest(url: originURL)
        request.httpMethod = kind == .head ? "HEAD" : "GET"
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if kind == .range { request.setValue("bytes=\(state.lower)-\(state.upper)", forHTTPHeaderField: "Range") }
        let task = session.dataTask(with: request)
        state.task = task
        taskRequests[task.taskIdentifier] = ObjectIdentifier(state.loadingRequest)
        taskKinds[task.taskIdentifier] = kind
        task.resume()
    }

    private func finish(_ key: ObjectIdentifier, error: Error? = nil) {
        guard let state = requests.removeValue(forKey: key) else { return }
        if let task = state.task {
            taskRequests.removeValue(forKey: task.taskIdentifier)
            taskKinds.removeValue(forKey: task.taskIdentifier)
            task.cancel()
        }
        if let error { state.loadingRequest.finishLoading(with: error) }
        else { state.loadingRequest.finishLoading() }
    }
}

private enum MediaError: LocalizedError {
    case invalidResponse, invalidRange, missingOrEmptyFile, httpStatus(Int)
    var errorDescription: String? {
        switch self {
        case .invalidResponse: "服务器没有返回可用的视频信息。"
        case .invalidRange: "服务器返回的视频数据范围无效。"
        case .missingOrEmptyFile: "服务器没有提供有效的文件大小；文件可能为空、无法访问或已被移除。"
        case .httpStatus(401): "Mac 拒绝了此设备的读取请求；请重新配对。"
        case .httpStatus(403): "Mac 拒绝了视频读取请求；请确认该设备仍有授权。"
        case .httpStatus(404): "Mac 上的视频已移动或删除；请刷新目录。"
        case .httpStatus(let status): "Mac 返回 HTTP \(status)，无法读取视频。请确认共享仍开启并重试。"
        }
    }
}
