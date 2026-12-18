import AVFoundation
import Foundation
import OSLog
import UniformTypeIdentifiers

private enum AssetTransferRetry {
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

@MainActor
enum PlaybackDiagnostics {
    private static let logger = Logger(subsystem: "app.nearview.ios", category: "playback")

    static func inspectVideoTracks(_ item: AVPlayerItem) async -> Bool {
        do {
            let tracks = try await item.asset.loadTracks(withMediaType: .video)
            var formats: [String] = []
            var hasHEVCMain10 = false
            for track in tracks {
                let size = try await track.load(.naturalSize)
                let descriptions = try await track.load(.formatDescriptions)
                let codecs = descriptions.map { description -> String in
                    let subtype = CMFormatDescriptionGetMediaSubType(description)
                    let isHEVC = subtype == kCMVideoCodecType_HEVC || subtype == 0x68657631
                    let bitDepth = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? NSNumber
                    hasHEVCMain10 = hasHEVCMain10 || (isHEVC && bitDepth.map { $0.intValue > 8 } == true)
                    return String(format: "%08X%@%@", subtype, isHEVC ? "/HEVC" : "",
                                  bitDepth.map { "/\($0.intValue)-bit" } ?? "")
                }
                formats.append("\(Int(size.width))x\(Int(size.height)) [\(codecs.joined(separator: ","))]")
            }
            let group = try await item.asset.loadMediaSelectionGroup(for: .visual)
            var selected = group.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) } != nil
            if !selected, let group, let option = group.options.first, !tracks.isEmpty {
                item.select(option, in: group)
                selected = true
                logger.notice("AVPlayer had no selected visual option; selected the first available video option")
            }
            let presentation = "\(Int(item.presentationSize.width))x\(Int(item.presentationSize.height))"
            logger.info("AVPlayer video diagnostic: tracks=\(tracks.count), selected=\(selected), presentation=\(presentation), formats=\(formats.joined(separator: "; "), privacy: .public)")
            return hasHEVCMain10
        } catch {
            let value = error as NSError
            logger.error("AVPlayer track inspection failed: \(value.domain, privacy: .public) (\(value.code)) \(value.localizedDescription, privacy: .private)")
            return false
        }
    }
}


final class PlaybackMemoryBuffer: @unchecked Sendable {
    // shortcut: retain one contiguous offset window; add multi-range caching for frequent distant seeks.
    static let capacity = 100 * 1_024 * 1_024
    private static let segmentSize = 1 * 1_024 * 1_024
    private struct Segment {
        var offset: Int64
        var data: Data
    }

    private let lock = NSLock()
    private var segments: [Segment] = []
    private var byteCount = 0

    func read(from lower: Int64, through upper: Int64) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let first = segments.first, lower >= first.offset, upper >= lower else { return nil }
        let length = min(Int64(Self.segmentSize), upper - lower + 1)
        let limit = lower + length
        var cursor = lower
        var result = Data()
        for segment in segments {
            let end = segment.offset + Int64(segment.data.count)
            if end <= cursor { continue }
            if segment.offset > cursor { break }
            let next = min(limit, end)
            result.append(segment.data.subdata(in: Int(cursor - segment.offset)..<Int(next - segment.offset)))
            cursor = next
            if cursor == limit { return result }
        }
        return result.isEmpty ? nil : result
    }

    func store(_ data: Data, at position: Int64) {
        guard position >= 0, !data.isEmpty else { return }
        var incoming = data
        var incomingOffset = position
        if incoming.count > Self.capacity {
            let removed = incoming.count - Self.capacity
            incoming = Data(incoming.suffix(Self.capacity))
            let (offset, overflow) = incomingOffset.addingReportingOverflow(Int64(removed))
            guard !overflow else { return }
            incomingOffset = offset
        }
        let (incomingEnd, overflow) = incomingOffset.addingReportingOverflow(Int64(incoming.count))
        guard !overflow else { return }

        lock.lock()
        defer { lock.unlock() }
        guard let first = segments.first, let last = segments.last else {
            append(incoming, at: incomingOffset)
            trim(fromFront: true)
            return
        }
        let start = first.offset
        let end = last.offset + Int64(last.data.count)
        if incomingOffset > end || incomingEnd < start {
            segments.removeAll(keepingCapacity: true)
            byteCount = 0
            append(incoming, at: incomingOffset)
            trim(fromFront: true)
            return
        }
        if incomingOffset < start {
            let count = min(Int(start - incomingOffset), incoming.count)
            prepend(Data(incoming.prefix(count)), at: incomingOffset)
        }
        let currentEnd = segments[segments.count - 1].offset + Int64(segments[segments.count - 1].data.count)
        if incomingEnd > currentEnd {
            let suffixStart = Int(currentEnd - incomingOffset)
            append(Data(incoming.suffix(from: suffixStart)), at: currentEnd)
        }
        trim(fromFront: incomingOffset >= start)
    }

    func clear() {
        lock.lock()
        segments.removeAll(keepingCapacity: false)
        byteCount = 0
        lock.unlock()
    }

    private func append(_ data: Data, at offset: Int64) {
        var sourceOffset = 0
        var nextOffset = offset
        if let last = segments.indices.last {
            let lastEnd = segments[last].offset + Int64(segments[last].data.count)
            if lastEnd == nextOffset, segments[last].data.count < Self.segmentSize {
                let count = min(Self.segmentSize - segments[last].data.count, data.count)
                segments[last].data.append(data.subdata(in: 0..<count))
                byteCount += count
                sourceOffset = count
                nextOffset += Int64(count)
            }
        }
        while sourceOffset < data.count {
            let count = min(Self.segmentSize, data.count - sourceOffset)
            segments.append(Segment(offset: nextOffset, data: data.subdata(in: sourceOffset..<(sourceOffset + count))))
            byteCount += count
            sourceOffset += count
            nextOffset += Int64(count)
        }
    }

    private func prepend(_ data: Data, at offset: Int64) {
        var prefix: [Segment] = []
        var sourceOffset = 0
        var nextOffset = offset
        while sourceOffset < data.count {
            let count = min(Self.segmentSize, data.count - sourceOffset)
            prefix.append(Segment(offset: nextOffset, data: data.subdata(in: sourceOffset..<(sourceOffset + count))))
            sourceOffset += count
            nextOffset += Int64(count)
        }
        segments.insert(contentsOf: prefix, at: 0)
        byteCount += data.count
    }

    private func trim(fromFront: Bool) {
        while byteCount > Self.capacity {
            let excess = byteCount - Self.capacity
            let index = fromFront ? 0 : segments.count - 1
            let count = segments[index].data.count
            if count <= excess {
                byteCount -= count
                if fromFront { segments.removeFirst() }
                else { segments.removeLast() }
            } else {
                let amount = fromFront ? excess : count - excess
                if fromFront {
                    segments[index].data.removeSubrange(0..<amount)
                    segments[index].offset += Int64(amount)
                } else {
                    segments[index].data.removeSubrange(amount..<count)
                }
                byteCount -= excess
            }
        }
    }
}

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
    private final class PrefetchState {
        let lower: Int64
        let upper: Int64
        let contentLength: Int64
        var received: Int64 = 0
        var task: URLSessionDataTask?

        init(lower: Int64, upper: Int64, contentLength: Int64) {
            self.lower = lower
            self.upper = upper
            self.contentLength = contentLength
        }
    }

    private final class RequestState: @unchecked Sendable {
        let loadingRequest: AVAssetResourceLoadingRequest
        var contentLength: Int64 = 0
        var lower: Int64 = 0
        var upper: Int64 = 0
        var requestedUpper: Int64 = 0
        var nextOffset: Int64 = 0
        var received: Int64 = 0
        var retryCount = 0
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
    private var prefetchTasks: [Int: PrefetchState] = [:]
    private var isInvalidated = false
    private let memoryBuffer = PlaybackMemoryBuffer()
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
        config.timeoutIntervalForRequest = 120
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
        memoryBuffer.clear()
        queue.async { [self] in
            guard !isInvalidated else { return }
            isInvalidated = true
            memoryBuffer.clear()
            cancelPrefetch()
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
        guard let state = requests.removeValue(forKey: key) else { return }
        if let task = state.task {
            taskRequests.removeValue(forKey: task.taskIdentifier)
            taskKinds.removeValue(forKey: task.taskIdentifier)
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let taskID = dataTask.taskIdentifier
        if let state = prefetchTasks[taskID] {
            guard let http = response as? HTTPURLResponse, http.url == originURL else {
                completionHandler(.cancel)
                prefetchTasks.removeValue(forKey: taskID)
                return
            }
            let expectedRange = "bytes \(state.lower)-\(state.upper)/\(state.contentLength)"
            let expectedLength = state.upper - state.lower + 1
            let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
            guard http.statusCode == 206,
                  http.value(forHTTPHeaderField: "Content-Range") == expectedRange,
                  http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) == expectedLength,
                  encoding == nil || encoding == "identity" else {
                completionHandler(.cancel)
                prefetchTasks.removeValue(forKey: taskID)
                return
            }
            completionHandler(.allow)
            return
        }
        guard let key = taskRequests[taskID], let state = requests[key],
              let kind = taskKinds[taskID], let http = response as? HTTPURLResponse,
              http.url == originURL else {
            completionHandler(.cancel)
            if let key = taskRequests[taskID] { finish(key, error: MediaError.invalidResponse) }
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
                  http.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true else {
                completionHandler(.cancel)
                finish(key, error: MediaError.invalidRange)
                return
            }
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !isInvalidated else { return }
        let taskID = dataTask.taskIdentifier
        if let state = prefetchTasks[taskID] {
            let (total, overflow) = state.received.addingReportingOverflow(Int64(data.count))
            guard !overflow, total <= state.upper - state.lower + 1 else {
                prefetchTasks.removeValue(forKey: taskID)
                dataTask.cancel()
                return
            }
            memoryBuffer.store(data, at: state.lower + state.received)
            state.received = total
            receivedByteCount += Double(data.count)
            return
        }
        guard let key = taskRequests[taskID], taskKinds[taskID] == .range,
              let state = requests[key], let request = state.loadingRequest.dataRequest else { return }
        let (total, overflow) = state.received.addingReportingOverflow(Int64(data.count))
        guard !overflow, total <= state.upper - state.lower + 1 else {
            finish(key, error: MediaError.invalidRange)
            return
        }
        let absoluteStart = state.lower + state.received
        request.respond(with: data)
        memoryBuffer.store(data, at: absoluteStart)
        state.nextOffset = absoluteStart + Int64(data.count)
        state.received = total
        state.retryCount = 0
        receivedByteCount += Double(data.count)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskID = task.taskIdentifier
        if prefetchTasks.removeValue(forKey: taskID) != nil { return }
        guard let key = taskRequests.removeValue(forKey: taskID), let state = requests[key] else { return }
        let kind = taskKinds.removeValue(forKey: taskID)
        state.task = nil
        if let error {
            if let kind, retry(key, state: state, kind: kind, error: error) { return }
            finish(key, error: error)
        } else if kind == .head {
            state.retryCount = 0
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
            state.requestedUpper = upper
            state.nextOffset = lower
            continueLoading(key, state)
        } else {
            guard state.received == state.upper - state.lower + 1 else {
                if retry(key, state: state, kind: .range, error: URLError(.networkConnectionLost)) { return }
                finish(key, error: MediaError.invalidRange)
                return
            }
            state.retryCount = 0
            continueLoading(key, state)
        }
    }

    private func retry(_ key: ObjectIdentifier, state: RequestState, kind: TaskKind, error: Error) -> Bool {
        let attempt = state.retryCount + 1
        guard AssetTransferRetry.shouldRetry(error, attempt: attempt) else { return false }
        state.retryCount = attempt
        if kind == .range {
            state.lower = state.nextOffset
            state.upper = state.requestedUpper
            state.received = 0
        }
        queue.asyncAfter(deadline: .now() + AssetTransferRetry.delay(for: attempt)) { [weak self] in
            guard let self, !isInvalidated, requests[key] === state else { return }
            start(kind, state: state)
        }
        return true
    }

    private func continueLoading(_ key: ObjectIdentifier, _ state: RequestState) {
        guard let request = state.loadingRequest.dataRequest else { finish(key); return }
        guard state.nextOffset <= state.requestedUpper else { finish(key); return }
        if let data = memoryBuffer.read(from: state.nextOffset, through: state.requestedUpper) {
            request.respond(with: data)
            state.nextOffset += Int64(data.count)
            if state.nextOffset > state.requestedUpper { finish(key); return }
        }
        cancelPrefetch()
        state.lower = state.nextOffset
        state.upper = state.requestedUpper
        state.received = 0
        start(.range, state: state)
    }

    private func startPrefetch(after upper: Int64, contentLength: Int64) {
        guard !isInvalidated, upper < contentLength - 1, prefetchTasks.isEmpty,
              memoryBuffer.read(from: upper + 1, through: upper + 1) == nil else { return }
        let lower = upper + 1
        let (end, overflow) = lower.addingReportingOverflow(Int64(PlaybackMemoryBuffer.capacity) - 1)
        let upper = min(contentLength - 1, overflow ? contentLength - 1 : end)
        var request = URLRequest(url: originURL)
        request.httpMethod = "GET"
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("bytes=\(lower)-\(upper)", forHTTPHeaderField: "Range")
        let task = session.dataTask(with: request)
        let state = PrefetchState(lower: lower, upper: upper, contentLength: contentLength)
        state.task = task
        prefetchTasks[task.taskIdentifier] = state
        task.resume()
    }

    private func cancelPrefetch() {
        for taskID in Array(prefetchTasks.keys) {
            prefetchTasks.removeValue(forKey: taskID)?.task?.cancel()
        }
    }

    private func start(_ kind: TaskKind, state: RequestState) {
        var request = URLRequest(url: originURL)
        request.httpMethod = kind == .head ? "HEAD" : "GET"
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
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
        let prefetchAfter = error == nil && state.nextOffset > state.requestedUpper
            ? state.requestedUpper : nil
        if let error { state.loadingRequest.finishLoading(with: error) }
        else { state.loadingRequest.finishLoading() }
        if let prefetchAfter { startPrefetch(after: prefetchAfter, contentLength: state.contentLength) }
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
