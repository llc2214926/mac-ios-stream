import AVFoundation
import AVKit
import Combine
import Foundation
import OSLog
import SwiftUI

private typealias DirectoryEntry = VideoCatalog.Entry

private enum LocalVideoStore {
    static let folderName = "近映视频"

    static func directory() throws -> URL {
        let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
        let directory = documents.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func cleanupPartials() {
        let directories = [FileManager.default.temporaryDirectory, try? directory()].compactMap { $0 }
        let files = directories.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
        files.filter { $0.lastPathComponent.hasPrefix(".nearview-") && $0.pathExtension == "partial" }
            .forEach { try? FileManager.default.removeItem(at: $0) }
    }

    static func entries() throws -> [DirectoryEntry] {
        try FileManager.default.contentsOfDirectory(at: directory(),
                                                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                                                    options: [.skipsHiddenFiles]).compactMap { url in
            guard VideoCatalog.isVideo(url.lastPathComponent) else { return nil }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            return DirectoryEntry(name: url.lastPathComponent, isDirectory: false,
                                  size: values.fileSize.map { UInt64(max(0, $0)) })
        }
    }

    static func fileURL(named name: String) throws -> URL {
        guard VideoCatalog.isVideo(name) else { throw LocalVideoError.invalidName }
        let url = try directory().appendingPathComponent(name, isDirectory: false)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw LocalVideoError.unavailable }
        return url
    }

    static func destination(for name: String) throws -> URL {
        guard VideoCatalog.isVideo(name) else { throw LocalVideoError.invalidName }
        let directory = try directory()
        let original = directory.appendingPathComponent(name, isDirectory: false)
        guard FileManager.default.fileExists(atPath: original.path) else { return original }
        let base = original.deletingPathExtension().lastPathComponent
        let ext = original.pathExtension
        var suffix = 2
        while true {
            let candidate = directory.appendingPathComponent("\(base) (\(suffix)).\(ext)", isDirectory: false)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            suffix += 1
        }
    }

    static func remove(named name: String) throws {
        try FileManager.default.removeItem(at: fileURL(named: name))
    }
}

@MainActor
private final class BrowserModel: ObservableObject {
    @Published var payloadText = ""
    @Published private(set) var entries: [DirectoryEntry] = []
    @Published private(set) var breadcrumbs: [String] = []
    @Published private(set) var selectedFile: String?
    @Published private(set) var player: AVPlayer?
    @Published private(set) var vlcPlayback: PinnedVLCPlayback?
    @Published private(set) var transferRate = 0.0
    @Published private(set) var rootName = "近映"
    @Published private(set) var status = "未连接"
    @Published private(set) var errorMessage: String?
    @Published private(set) var isLoading = false
    @Published private(set) var isConnecting = false
    @Published private(set) var hasPairing = false
    @Published private(set) var showingLocalVideos = false
    @Published private(set) var isDownloading = false
    @Published private(set) var downloadMessage: String?
    @Published private(set) var downloadBytesWritten: Int64 = 0
    @Published private(set) var downloadBytesExpected: Int64?

    var downloadFraction: Double {
        guard let total = downloadBytesExpected, total > 0 else { return 0 }
        return min(1, Double(downloadBytesWritten) / Double(total))
    }
    private var payload: PairingPayload?
    private var pinnedPlayer: PinnedAssetPlayer?
    private var playerStatus: AnyCancellable?
    private var playerTimeControlStatus: AnyCancellable?
    private var playerStallTask: Task<Void, Never>?
    private var diagnosedPlayerItem: ObjectIdentifier?
    private var directoryTask: Task<Void, Never>?
    private var directoryRequestID = UUID()
    private var heartbeatTask: Task<Void, Never>?
    private var playbackID = UUID()
    private var connectionID = UUID()
    private var didRestore = false
    private var directoryNeedsRetry = false
    private static let profileAccount = "ios-pairing-v2"
    private static func usesVLC(for filename: String) -> Bool {
        !["mp4", "m4v", "mov"].contains((filename as NSString).pathExtension.lowercased())
    }
    private let logger = Logger(subsystem: "app.nearview.ios", category: "browser")

    deinit { directoryTask?.cancel(); heartbeatTask?.cancel() }
    func restore() {
        guard !didRestore else { return }
        didRestore = true
        LocalVideoStore.cleanupPartials()
        do {
            guard let data = try PairingKeychain.load(Self.profileAccount) else { return }
            let saved = try JSONDecoder().decode(PairingPayload.self, from: data)
            guard saved.baseURL != nil else { throw BrowserError.invalidPairing }
            useProfile(saved)
        } catch { logFailure(error, operation: "restore pairing"); errorMessage = BrowserDiagnostics.failureMessage(error) }
    }

    @discardableResult
    func connect() async -> Bool {
        guard !isConnecting else { return false }
        isConnecting = true
        heartbeatTask?.cancel()
        errorMessage = nil
        defer { isConnecting = false }
        do {
            let decoded = try PairingPayload.decode(payloadText)
            let connected: PairingPayload
            if decoded.version == 2 {
                let body = try JSONEncoder().encode(deviceClaim())
                let (data, endpoint) = try await read(decoded, url: { $0.url(pathComponents: ["__nearview_pair"]) }, method: "POST", body: body)
                connected = try JSONDecoder().decode(PairingPayload.self, from: data)
                guard connected.baseURL != nil, connected.version == 2,
                      connected.serviceID == endpoint.serviceID, connected.pathPrefix == endpoint.pathPrefix,
                      connected.certificateSHA256 == endpoint.certificateSHA256,
                      connected.host == endpoint.host, connected.port == endpoint.port,
                      !connected.rootName.isEmpty, connected.rootName.utf8.count <= 1_024 else { throw BrowserError.invalidResponse }
            } else { connected = decoded }
            try Task.checkCancellation()
            try PairingKeychain.save(JSONEncoder().encode(connected), account: Self.profileAccount)
            useProfile(connected)
            return true
        } catch {
            logFailure(error, operation: "pairing")
            errorMessage = BrowserDiagnostics.failureMessage(error)
            if payload != nil { startHeartbeat() }
            return false
        }
    }

    private func useProfile(_ connected: PairingPayload) {
        connectionID = UUID()
        directoryTask?.cancel()
        heartbeatTask?.cancel()
        closePlayer()
        payload = connected
        payloadText = ""
        rootName = connected.rootName
        hasPairing = true
        breadcrumbs = []
        showingLocalVideos = false
        entries = []
        loadDirectory()
        startHeartbeat()
    }

    private func read(_ candidate: PairingPayload, url: (PairingPayload) -> URL?, method: String = "GET", body: Data? = nil,
                      maximumBytes: Int = 4_096) async throws -> (Data, PairingPayload) {
        do { return (try await fetch(candidate, url: url(candidate), method: method, body: body, maximumBytes: maximumBytes), candidate) }
        catch {
            guard (error as NSError).domain == NSURLErrorDomain, !Task.isCancelled, candidate.version == 2,
                  let discovered = await PeerDiscovery().resolve(candidate) else { throw error }
            try Task.checkCancellation()
            return (try await fetch(discovered, url: url(discovered), method: method, body: body, maximumBytes: maximumBytes), discovered)
        }
    }

    private func fetch(_ candidate: PairingPayload, url: URL?, method: String, body: Data?, maximumBytes: Int) async throws -> Data {
        guard let url else { throw BrowserError.invalidPairing }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 20
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config,
                                 delegate: PinnedSessionDelegate(pin: candidate.certificateSHA256, origin: url, pinsPublicKey: candidate.version == 2), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue("Basic \(Data("\(candidate.username):\(candidate.credential)".utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw BrowserError.invalidResponse }
        guard http.statusCode == 200 else { throw BrowserError.http(http.statusCode) }
        guard response.expectedContentLength <= maximumBytes else { throw BrowserError.listingTooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw BrowserError.listingTooLarge }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }

    func open(_ entry: DirectoryEntry) {
        if showingLocalVideos {
            openLocal(entry)
            return
        }
        guard let payload,
              payload.url(pathComponents: breadcrumbs + [entry.name]) != nil else {
            errorMessage = BrowserError.invalidPath.localizedDescription
            return
        }
        closePlayer()
        errorMessage = nil
        if !isDownloading { downloadMessage = nil }
        if entry.isDirectory {
            breadcrumbs.append(entry.name)
            loadDirectory()
        } else {
            selectedFile = entry.name
            if Self.usesVLC(for: entry.name) {
                openVLCPlayer()
            } else {
                openPlayer()
            }
        }
    }

    func go(to depth: Int) {
        guard depth >= 0, depth <= breadcrumbs.count else { return }
        closePlayer()
        if showingLocalVideos {
            breadcrumbs = []
            loadLocalVideos()
            return
        }
        breadcrumbs = Array(breadcrumbs.prefix(depth))
        loadDirectory()
    }

    private func closePlayer() {
        if selectedFile != nil { logger.notice("Closing selected player") }
        playbackID = UUID()
        diagnosedPlayerItem = nil
        playerStatus = nil
        playerTimeControlStatus = nil
        playerStallTask?.cancel()
        playerStallTask = nil
        pinnedPlayer?.stop()
        pinnedPlayer = nil
        vlcPlayback?.stop()
        vlcPlayback = nil
        player = nil
        transferRate = 0
        selectedFile = nil
    }

    private func openPlayer() {
        guard let payload, let file = selectedFile else { return }
        if Self.usesVLC(for: file) { openVLCPlayer(); return }
        let id = UUID()
        playbackID = id
        transferRate = 0
        playerStatus = nil
        playerTimeControlStatus = nil
        playerStallTask?.cancel()
        playerStallTask = nil
        logger.info("Preparing AVPlayer item")
        let pinned = PinnedAssetPlayer(payload, pathSegments: breadcrumbs + [file]) { [weak self] rate in
            Task { @MainActor [weak self] in
                guard let self, self.playbackID == id else { return }
                self.transferRate = rate
            }
        }
        pinnedPlayer = pinned
        player = pinned.player
        status = "正在加载视频…"
        guard let item = player?.currentItem else {
            logger.error("AVPlayer setup failed: no current item")
            status = "播放失败"
            errorMessage = "无法建立安全的播放连接。"
            return
        }
        let onHEVCFallback: @MainActor () -> Void = { [weak self] in self?.openVLCPlayer() }
        observePlayer(item, playbackID: id, onHEVCFallback: onHEVCFallback)
    }

    private func loadDirectory() {
        directoryTask?.cancel()
        let path = breadcrumbs
        let id = connectionID
        let requestID = UUID()
        directoryRequestID = requestID
        entries = []
        guard let candidate = payload else {
            isLoading = false
            status = "未连接"
            return
        }
        directoryNeedsRetry = false
        isLoading = true
        status = "正在读取目录…"
        errorMessage = nil
        directoryTask = Task {
            defer {
                if !Task.isCancelled, connectionID == id, directoryRequestID == requestID, !showingLocalVideos {
                    isLoading = false
                }
            }
            do {
                let (allEntries, endpoint) = try await VideoCatalog.loadDirectory(
                    version: candidate.version, key: VideoCatalog.key(for: candidate), path: path, profile: candidate
                ) { profile, offset in
                    do {
                        return try await self.read(profile, url: { VideoCatalog.url(payload: $0, components: path, offset: offset) },
                                                   maximumBytes: VideoCatalog.maximumBytes + 28)
                    } catch BrowserError.http(404) where offset > 0 {
                        throw VideoCatalog.DirectoryReadFailure.changed
                    }
                }
                try Task.checkCancellation()
                guard connectionID == id, directoryRequestID == requestID, !showingLocalVideos else { return }
                try rememberEndpoint(endpoint, replacing: candidate)
                entries = allEntries.sorted { lhs, rhs in
                    if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
                status = "已连接"
            } catch {
                guard !Task.isCancelled, connectionID == id, directoryRequestID == requestID, !showingLocalVideos else { return }
                if case BrowserError.http(401) = error { reject(candidate) }
                else {
                    status = "读取目录失败"
                    directoryNeedsRetry = (error as NSError).domain == NSURLErrorDomain ||
                        (error as? VideoCatalog.DirectoryReadFailure)?.shouldRetryDirectory == true
                    logFailure(error, operation: "directory listing")
                    errorMessage = BrowserDiagnostics.failureMessage(error)
                }
            }
        }
    }

    private func refreshStatus(_ candidate: PairingPayload, id: UUID) async throws {
        let (data, endpoint) = try await read(candidate, url: { $0.url(pathComponents: ["__nearview_status"]) })
        let server = try JSONDecoder().decode(SharedServerStatus.self, from: data)
        guard !server.rootName.isEmpty, server.rootName.utf8.count <= 1_024 else { throw BrowserError.invalidResponse }
        try Task.checkCancellation()
        guard connectionID == id else { return }
        let changedRoot = rootName != server.rootName
        try rememberEndpoint(endpoint.endpoint(host: endpoint.host, port: endpoint.port, rootName: server.rootName), replacing: candidate)
        if changedRoot, !showingLocalVideos { go(to: 0) }
        else if !showingLocalVideos, directoryNeedsRetry, !isLoading { loadDirectory() }
        if status == "等待 Mac 开启共享" { status = "已连接"; errorMessage = nil }
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        guard payload?.version == 2 else { return }
        let id = connectionID
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self, self.connectionID == id, let candidate = self.payload else { return }
                do { try await self.refreshStatus(candidate, id: id) }
                catch {
                    guard !Task.isCancelled, self.connectionID == id else { return }
                    if case BrowserError.http(401) = error { self.reject(candidate); return }
                    self.logFailure(error, operation: "heartbeat")
                    self.errorMessage = BrowserDiagnostics.failureMessage(error)
                    if !self.isLoading { self.status = "等待 Mac 开启共享" }
                }
            }
        }
    }

    private func reject(_ candidate: PairingPayload) {
        guard matches(candidate) else { return }
        let keepLocalVideos = showingLocalVideos
        connectionID = UUID()
        heartbeatTask?.cancel()
        directoryTask?.cancel()
        if !keepLocalVideos { closePlayer() }
        payload = nil
        hasPairing = false
        isLoading = false
        if keepLocalVideos { loadLocalVideos() }
        else {
            entries = []
            breadcrumbs = []
        }
        rootName = "近映"
        status = keepLocalVideos ? "本地视频" : "设备授权已失效"
        errorMessage = keepLocalVideos ? nil : "Mac 已断开此设备或替换了配对。请扫描新的配对码。"
        do { try PairingKeychain.delete(Self.profileAccount) }
        catch { logFailure(error, operation: "clear revoked pairing"); errorMessage = "设备授权已失效；" + BrowserDiagnostics.failureMessage(error) }
    }
}

extension BrowserModel {
    func showVideos(local: Bool) {
        guard showingLocalVideos != local else { return }
        directoryRequestID = UUID()
        directoryTask?.cancel()
        closePlayer()
        showingLocalVideos = local
        breadcrumbs = []
        if local { loadLocalVideos() }
        else { loadDirectory() }
    }

    func downloadSelected() {
        guard !showingLocalVideos, !isDownloading, let candidate = payload,
              let file = selectedFile, let url = candidate.url(pathComponents: breadcrumbs + [file]) else { return }
        isDownloading = true
        downloadBytesWritten = 0
        downloadBytesExpected = nil
        downloadMessage = "正在下载到本地…"
        Task {
            defer { isDownloading = false }
            do {
                let destination = try await download(candidate, from: url, named: file) { [weak self] written, total in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.downloadBytesWritten = written
                        self.downloadBytesExpected = total
                    }
                }
                downloadBytesWritten = downloadBytesExpected ?? downloadBytesWritten
                downloadMessage = "已保存到本地视频：\(destination.lastPathComponent)"
                if showingLocalVideos { loadLocalVideos() }
            } catch {
                if case PinnedDownloadError.httpStatus(401) = error { reject(candidate) }
                downloadMessage = BrowserDiagnostics.failureMessage(error)
            }
        }
    }

    func deleteLocal(_ entry: DirectoryEntry) {
        guard showingLocalVideos else { return }
        if selectedFile == entry.name { closePlayer() }
        do {
            try LocalVideoStore.remove(named: entry.name)
            loadLocalVideos()
        } catch {
            errorMessage = BrowserDiagnostics.failureMessage(error)
        }
    }

    func stopPlaybackForBackground() {
        closePlayer()
    }
}

private extension BrowserModel {
    func openVLCPlayer() {
        guard let candidate = payload, let file = selectedFile,
              let url = candidate.url(pathComponents: breadcrumbs + [file]) else {
            errorMessage = BrowserError.invalidPath.localizedDescription
            status = "播放失败"
            return
        }
        openVLCPlayer(url, candidate: candidate)
    }

    func openVLCPlayer(_ url: URL, candidate: PairingPayload?) {
        let id = UUID()
        playbackID = id
        transferRate = 0
        playerStatus = nil
        playerTimeControlStatus = nil
        playerStallTask?.cancel()
        playerStallTask = nil
        pinnedPlayer?.stop()
        pinnedPlayer = nil
        vlcPlayback?.stop()
        vlcPlayback = nil
        player = nil
        let onError: @Sendable (Error) -> Void = { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.playbackID == id else { return }
                if let candidate, PinnedVLCPlayback.requiresReauthorization(error) {
                    self.reject(candidate)
                    return
                }
                self.logFailure(error, operation: candidate == nil ? "local VLC playback" : "VLC playback")
                self.errorMessage = BrowserDiagnostics.failureMessage(error)
                self.status = "播放失败"
                self.vlcPlayback?.stop()
            }
        }
        let onTransferRate: @Sendable (Double) -> Void = { [weak self] rate in
            Task { @MainActor [weak self] in
                guard let self, self.playbackID == id else { return }
                self.transferRate = rate
            }
        }
        do {
            let playback: PinnedVLCPlayback
            if let candidate {
                playback = try PinnedVLCPlayback(originURL: url, filename: selectedFile ?? url.lastPathComponent,
                                                 payload: candidate, onError: onError,
                                                 onTransferRate: onTransferRate)
            } else {
                playback = PinnedVLCPlayback(localURL: url, onError: onError, onTransferRate: onTransferRate)
            }
            vlcPlayback = playback
            status = "正在加载视频…"
            Task {
                do {
                    try await playback.start()
                    guard playbackID == id else { playback.stop(); return }
                    status = playback.status
                } catch {
                    guard playbackID == id else { playback.stop(); return }
                    logFailure(error, operation: candidate == nil ? "start local VLC playback" : "start VLC playback")
                    errorMessage = BrowserDiagnostics.failureMessage(error)
                    status = "播放失败"
                    playback.stop()
                }
            }
        } catch {
            logFailure(error, operation: candidate == nil ? "create local VLC player" : "create VLC player")
            errorMessage = BrowserDiagnostics.failureMessage(error)
            status = "播放失败"
        }
    }

    func loadLocalVideos() {
        do {
            entries = try LocalVideoStore.entries().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            status = "本地视频"
            errorMessage = nil
        } catch {
            entries = []
            status = "读取本地目录失败"
            errorMessage = BrowserDiagnostics.failureMessage(error)
        }
        isLoading = false
    }

    func openLocal(_ entry: DirectoryEntry) {
        guard !entry.isDirectory else { return }
        let url: URL
        do { url = try LocalVideoStore.fileURL(named: entry.name) }
        catch { errorMessage = BrowserDiagnostics.failureMessage(error); return }
        closePlayer()
        errorMessage = nil
        downloadMessage = nil
        selectedFile = entry.name
        if Self.usesVLC(for: entry.name) {
            openVLCPlayer(url, candidate: nil)
        } else {
            openLocalPlayer(url)
        }
    }

    func openLocalPlayer(_ url: URL) {
        player = AVPlayer(url: url)
        status = "正在加载视频…"
        guard let item = player?.currentItem else {
            status = "播放失败"
            errorMessage = "无法打开本地视频。"
            return
        }
        let onHEVCFallback: @MainActor () -> Void = { [weak self] in self?.openVLCPlayer(url, candidate: nil) }
        observePlayer(item, playbackID: playbackID, onHEVCFallback: onHEVCFallback)
    }

    func observePlayer(_ item: AVPlayerItem, playbackID id: UUID, onHEVCFallback: @escaping @MainActor () -> Void) {
        playerStatus = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] value in
                guard let self, let item, self.playbackID == id, self.player?.currentItem === item else { return }
                switch value {
                case .readyToPlay:
                    self.logger.info("AVPlayer is ready to play")
                    guard self.diagnosedPlayerItem != ObjectIdentifier(item) else { break }
                    self.diagnosedPlayerItem = ObjectIdentifier(item)
                    self.status = "正在检查视频格式…"
                    Task { @MainActor [weak self, weak item] in
                        guard let self, let item, self.playbackID == id, self.player?.currentItem === item else { return }
                        if await PlaybackDiagnostics.inspectVideoTracks(item) {
                            guard self.playbackID == id, self.player?.currentItem === item else { return }
                            self.logger.notice("HEVC Main 10 asset detected; switching to VLC")
                            onHEVCFallback()
                        } else {
                            guard self.playbackID == id, self.player?.currentItem === item else { return }
                            self.status = "正在播放视频"
                            self.player?.play()
                        }
                    }
                case .failed:
                    self.playerStallTask?.cancel()
                    self.playerStallTask = nil
                    self.status = "播放失败"
                    if let error = item.error {
                        self.errorMessage = BrowserDiagnostics.failureMessage(error)
                        self.logFailure(error, operation: "playback")
                    } else {
                        self.logger.error("AVPlayer item failed without an NSError")
                        self.errorMessage = "播放器报告失败，但没有提供系统错误详情。请检查视频文件并重试。"
                    }
                    self.pinnedPlayer?.stop()
                default:
                    self.status = "正在加载视频…"
                }
            }
        playerTimeControlStatus = player?.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] value in
                guard let self, let item, self.playbackID == id, self.player?.currentItem === item else { return }
                switch value {
                case .waitingToPlayAtSpecifiedRate:
                    self.status = "正在缓冲视频…"
                    self.logger.notice("AVPlayer waiting to play; reason=\(self.player?.reasonForWaitingToPlay?.rawValue ?? "unknown", privacy: .public)")
                    guard self.playerStallTask == nil else { break }
                    self.playerStallTask = Task { @MainActor [weak self, weak item] in
                        do { try await Task.sleep(for: .seconds(10)) } catch { return }
                        guard let self, let item, self.playbackID == id,
                              self.player?.currentItem === item,
                              self.player?.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
                        self.logger.error("AVPlayer stalled for 10 seconds; retrying this item with VLC")
                        onHEVCFallback()
                    }
                case .playing:
                    self.playerStallTask?.cancel()
                    self.playerStallTask = nil
                    self.status = "正在播放视频"
                case .paused:
                    self.playerStallTask?.cancel()
                    self.playerStallTask = nil
                @unknown default: break
                }
            }
    }

    func download(_ candidate: PairingPayload, from url: URL, named name: String,
                  progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> URL {
        let temporaryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(".nearview-\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        let total = try await downloadPinnedRange(originURL: url, username: candidate.username,
                                                  credential: candidate.credential,
                                                  pin: candidate.certificateSHA256,
                                                  pinsPublicKey: candidate.version == 2,
                                                  fileURL: temporaryURL, onProgress: progress)
        try Task.checkCancellation()
        let attributes = try FileManager.default.attributesOfItem(atPath: temporaryURL.path)
        guard (attributes[.size] as? NSNumber)?.int64Value == total, total > 0 else {
            throw LocalVideoError.unavailable
        }
        let destination = try LocalVideoStore.destination(for: name)
        try FileManager.default.moveItem(at: temporaryURL, to: destination)
        return destination
    }
}
extension BrowserModel {
    func retry() {
        errorMessage = nil
        if showingLocalVideos {
            guard let file = selectedFile else { loadLocalVideos(); return }
            do {
                let url = try LocalVideoStore.fileURL(named: file)
                closePlayer()
                selectedFile = file
                if Self.usesVLC(for: file) {
                    openVLCPlayer(url, candidate: nil)
                } else {
                    openLocalPlayer(url)
                }
            } catch { errorMessage = BrowserDiagnostics.failureMessage(error) }
            return
        }
        guard let file = selectedFile, let candidate = payload else { loadDirectory(); return }
        let id = connectionID
        Task {
            do {
                if candidate.version == 2 { try await refreshStatus(candidate, id: id) }
                guard connectionID == id, selectedFile == file else { return }
                openPlayer()
            } catch {
                guard connectionID == id else { return }
                if case BrowserError.http(401) = error { reject(candidate) }
                else { logFailure(error, operation: "retry"); errorMessage = BrowserDiagnostics.failureMessage(error); status = "连接失败" }
            }
        }
    }
}

private extension BrowserModel {
    func logFailure(_ error: Error, operation: String) {
        let value = error as NSError
        logger.error("\(operation, privacy: .public) failed: \(value.domain, privacy: .public) (\(value.code)) \(value.localizedDescription, privacy: .private)")
    }

    func deviceClaim() throws -> PairingClaim {
        let identity: PairingClaim
        if let data = try PairingKeychain.load("ios-phone-v1") {
            identity = try JSONDecoder().decode(PairingClaim.self, from: data)
            guard UUID(uuidString: identity.deviceID) != nil, PairingSecrets.validHex(identity.deviceSecret, bytes: 32) else {
                throw BrowserError.invalidPairing
            }
        } else {
            identity = PairingClaim(deviceID: UUID().uuidString, deviceName: "iPhone", deviceSecret: try PairingSecrets.randomHex(bytes: 32))
            try PairingKeychain.save(JSONEncoder().encode(identity), account: "ios-phone-v1")
        }
        var name = UIDevice.current.name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        while String(String.UnicodeScalarView(name)).utf8.count > 160 { name.removeLast() }
        let label = String(String.UnicodeScalarView(name)).trimmingCharacters(in: .whitespacesAndNewlines)
        return PairingClaim(deviceID: identity.deviceID, deviceName: label.isEmpty ? "iPhone" : label, deviceSecret: identity.deviceSecret)
    }

    func matches(_ candidate: PairingPayload) -> Bool {
        payload?.serviceID == candidate.serviceID && payload?.username == candidate.username && payload?.credential == candidate.credential
    }

    func rememberEndpoint(_ updated: PairingPayload, replacing candidate: PairingPayload) throws {
        guard matches(candidate), payload != updated else { return }
        try PairingKeychain.save(JSONEncoder().encode(updated), account: Self.profileAccount)
        payload = updated
        rootName = updated.rootName
    }
}

@main
struct BrowserApp: App {
    var body: some Scene {
        WindowGroup { BrowserView() }
    }
}

private struct BrowserView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = BrowserModel()
    @State private var showPairing = false
    @State private var showScanner = false
    @State private var scannerError: String?
    @State private var showFullscreen = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Circle().fill(model.errorMessage == nil ? .green : .orange).frame(width: 8, height: 8)
                    Text(model.status).font(.subheadline)
                    Spacer()
                    Button("重试", action: model.retry).disabled(model.isLoading)
                    Button("配对", systemImage: "qrcode") { showPairing = true }
                }
                .padding(.horizontal)
                Picker("视频目录", selection: Binding(get: { model.showingLocalVideos },
                                                       set: { model.showVideos(local: $0) })) {
                    Text("共享").tag(false)
                    Text("本地").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                if let error = model.errorMessage {
                    Text(error).font(.footnote).foregroundStyle(.red).padding(.horizontal)
                }
                if let file = model.selectedFile {
                    HStack {
                        Text(file).font(.headline).lineLimit(2)
                        Spacer()
                        Button("全屏横屏", systemImage: "arrow.up.left.and.arrow.down.right") {
                            showFullscreen = true
                        }
                        .disabled(model.vlcPlayback.map { !$0.canControl } ?? (model.player?.currentItem?.status != .readyToPlay))
                        if !model.showingLocalVideos {
                            Button("下载到本地", systemImage: "arrow.down.to.line") { model.downloadSelected() }
                                .disabled(model.isDownloading)
                        }
                    }
                    .padding(.horizontal)
                    if let message = model.downloadMessage {
                        Text(message).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                    }
                    if model.isDownloading { ProgressView("正在下载到本地… \(Int(model.downloadFraction * 100))%", value: model.downloadFraction).padding(.horizontal) }
                    if let playback = model.vlcPlayback {
                        VLCVideoSurface(playback: playback).frame(height: 240)
                    } else {
                        VideoPlayer(player: model.player).frame(height: 240)
                    }
                    Text("接收速率 \(Int64(model.transferRate).formatted(.byteCount(style: .file, spellsOutZero: false)))/s")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing).padding(.horizontal)
                    if let playback = model.vlcPlayback {
                        VLCPlaybackControls(playback: playback).padding(.horizontal)
                    }
                    Button("返回目录") { model.go(to: model.breadcrumbs.count) }.padding(.horizontal)
                }
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        Button(model.showingLocalVideos ? "本地视频" : "根目录") { model.go(to: 0) }
                        if !model.showingLocalVideos {
                            ForEach(Array(model.breadcrumbs.enumerated()), id: \.offset) { index, crumb in
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                                Button(crumb) { model.go(to: index + 1) }
                            }
                        }
                    }
                    .font(.subheadline)
                    .padding(.horizontal)
                }
                List {
                    ForEach(model.entries) { entry in
                        Button { model.open(entry) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: entry.isDirectory ? "folder.fill" : "play.rectangle")
                                    .foregroundStyle(.tint)
                                Text(entry.name).foregroundStyle(.primary).lineLimit(2)
                                Spacer()
                                if !entry.isDirectory, let size = entry.size {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .disabled(model.isLoading)
                        .swipeActions(edge: .trailing) {
                            if model.showingLocalVideos {
                                Button("删除", systemImage: "trash", role: .destructive) { model.deleteLocal(entry) }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .overlay {
                    if model.isLoading { ProgressView() }
                    else if model.entries.isEmpty && model.errorMessage == nil {
                        ContentUnavailableView(model.showingLocalVideos ? "暂无本地视频" : "暂无视频",
                                               systemImage: "play.rectangle")
                    }
                }
            }
            .padding(.top)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("<") {
                        let depth = model.selectedFile == nil ? max(0, model.breadcrumbs.count - 1) : model.breadcrumbs.count
                        model.go(to: depth)
                    }
                    .disabled(model.selectedFile == nil && model.breadcrumbs.isEmpty)
                    .accessibilityLabel("返回上一级目录")
                }
            }
            .navigationTitle(model.showingLocalVideos ? "本地视频" : model.rootName)
            .sheet(isPresented: $showPairing) { pairingForm }
            .fullScreenCover(isPresented: $showFullscreen) {
                if let playback = model.vlcPlayback {
                    VLCFullscreenPlayback(playback: playback) { showFullscreen = false }
                } else if let player = model.player {
                    ZStack(alignment: .topLeading) {
                        FullscreenVideoPlayer(player: player).ignoresSafeArea()
                        fullscreenCloseButton
                    }
                    .background(.black)
                }
            }
        }
        .tint(Color(red: 0.23, green: 0.40, blue: 0.32))
        .task { model.restore(); showPairing = !model.hasPairing }
        .onChange(of: model.hasPairing) { _, paired in if !paired { showPairing = true } }
        .onChange(of: model.selectedFile) { _, file in if file == nil { showFullscreen = false } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model.stopPlaybackForBackground() }
        }
    }
    private var fullscreenCloseButton: some View {
        Button { showFullscreen = false } label: {
            Image(systemName: "xmark").font(.headline)
                .foregroundStyle(.white).padding(12)
                .background(.black.opacity(0.65), in: Circle())
        }
        .padding(20)
        .accessibilityLabel("退出全屏")
    }

    private var pairingForm: some View {
        NavigationStack {
            Form {
                Section {
                    Button("扫描 Mac 上的二维码", systemImage: "qrcode.viewfinder") {
                        scannerError = nil
                        showScanner = true
                    }
                }
                Section("或粘贴配对信息") {
                    TextEditor(text: $model.payloadText)
                        .frame(minHeight: 130)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("配对信息")
                    Button("连接") { Task { if await model.connect() { showPairing = false } } }
                        .disabled(model.isConnecting)
                    if model.isConnecting { ProgressView("正在配对…") }
                    if let error = model.errorMessage { Text(error).font(.footnote).foregroundStyle(.red) }
                }
                Section {
                    Text("Mac 与 iPhone 需在同一局域网。配对会安全保存在本机，下次自动连接。新手机需使用 Mac 生成的新配对码。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("连接 Mac")
            .navigationDestination(isPresented: $showScanner) {
                ZStack(alignment: .bottom) {
                    VStack(spacing: 0) {
                        PairingScannerView { result in
                            switch result {
                            case .success(let value):
                                model.payloadText = value
                                showScanner = false
                                Task { if await model.connect() { showPairing = false } }
                            case .failure(let error):
                                scannerError = error.localizedDescription
                            }
                        }
                        VStack(spacing: 4) {
                            Text("请让完整二维码和白边进入画面，调亮 Mac 屏幕并调整距离至清晰对焦。")
                            Text("扫码成功后取景页会关闭；若随后出现连接错误，表示扫码已成功，请按提示检查配对或网络。")
                        }
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(12)
                        .frame(maxWidth: .infinity)
                        .background(.black.opacity(0.78))
                    }
                    if let scannerError {
                        Text(scannerError).font(.footnote).foregroundStyle(.white)
                            .padding().frame(maxWidth: .infinity).background(.red.opacity(0.85))
                    }
                }
                .navigationTitle("扫描二维码")
                .navigationBarTitleDisplayMode(.inline)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { showPairing = false } }
            }
        }
    }
}

@MainActor
private struct FullscreenVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> LandscapePlayerViewController {
        let controller = LandscapePlayerViewController()
        controller.player = player
        return controller
    }

    func updateUIViewController(_ controller: LandscapePlayerViewController, context: Context) {
        controller.player = player
    }

    static func dismantleUIViewController(_ controller: LandscapePlayerViewController, coordinator: ()) {
        controller.player = nil
    }
}

private final class LandscapePlayerViewController: AVPlayerViewController {
    private weak var playbackScene: UIWindowScene?
    private var previousOrientation: UIInterfaceOrientationMask = .portrait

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
    }
}
