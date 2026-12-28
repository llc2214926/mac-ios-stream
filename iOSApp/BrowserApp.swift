import Darwin
import Foundation
import OSLog
import SwiftUI
import UIKit

private typealias DirectoryEntry = VideoCatalog.Entry

struct LocalVideoItem: Identifiable, Equatable, Sendable {
    let name: String
    let url: URL
    let size: Int64
    let modifiedAt: Date

    var id: String { name }
}

private enum LocalVideoStore {
    private struct Ownership: Codable, Equatable {
        let token: String
        let names: [String]
    }

    private struct Manifest: Codable {
        let version: Int
        var videos: [String: Ownership]
    }

    private static let ownerAttribute = "com.nearview.subtitle-owner"
    static let folderName = "近映视频"

    static func directory() throws -> URL {
        let documents = try FileManager.default.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = documents.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func downloadsStagingDirectory() throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        var directory = support.appendingPathComponent("NearviewDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        return directory
    }

    static func subtitleStageDirectory(for id: UUID) throws -> URL {
        let directory = try downloadsStagingDirectory().appendingPathComponent("\(id.uuidString).subtitles", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return directory
    }

    static func removeDownloadArtifacts(for id: UUID) {
        guard let staging = try? downloadsStagingDirectory() else { return }
        try? FileManager.default.removeItem(at: staging.appendingPathComponent("\(id.uuidString).part"))
        try? FileManager.default.removeItem(at: staging.appendingPathComponent("\(id.uuidString).subtitles"))
    }

    static func cleanupLegacyTmpPartials() {
        let tmp = FileManager.default.temporaryDirectory
        let files = (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix(".nearview-") && file.pathExtension == "partial" {
            try? FileManager.default.removeItem(at: file)
        }
    }

    static func items() throws -> [LocalVideoItem] {
        let dir = try directory()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let urls = try FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )
        return urls.compactMap { url in
            guard VideoCatalog.isVideo(url.lastPathComponent),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  let size = values.fileSize, size > 0 else {
                return nil
            }
            return LocalVideoItem(
                name: url.lastPathComponent,
                url: url,
                size: Int64(size),
                modifiedAt: values.contentModificationDate ?? .distantPast
            )
        }.sorted { lhs, rhs in
            if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    static func fileURL(named name: String) throws -> URL {
        guard VideoCatalog.isVideo(name) else { throw LocalVideoError.invalidName }
        let url = try directory().appendingPathComponent(name, isDirectory: false)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) > 0 else {
            throw LocalVideoError.unavailable
        }
        return url
    }

    static func ownedSubtitleNames(forVideo name: String) throws -> [String] {
        let video = try fileURL(named: name)
        var manifest = try readManifest()
        let previous = manifest.videos
        guard let ownership = resolveOwnership(forVideo: name, at: video, in: &manifest) else {
            if previous != manifest.videos { try writeManifest(manifest) }
            return []
        }
        if previous != manifest.videos { try writeManifest(manifest) }
        let directory = video.deletingLastPathComponent()
        return ownership.names.filter { subtitle in
            guard VideoCatalog.isSubtitle(subtitle) else { return false }
            let url = directory.appendingPathComponent(subtitle, isDirectory: false)
            return isRegularFile(url, maximumSize: SubtitleCatalog.maximumFileBytes) && ownerToken(at: url) == ownership.token
        }
    }

    static func bundleDestinations(videoName: String, subtitleNames: [String]) throws -> (video: URL, subtitles: [String: URL]) {
        guard VideoCatalog.isVideo(videoName),
              Set(subtitleNames).count == subtitleNames.count,
              subtitleNames.allSatisfy({ VideoCatalog.renamedSubtitleName($0, matching: videoName, as: videoName) != nil }) else {
            throw LocalVideoError.invalidName
        }
        let directory = try directory()
        let source = URL(fileURLWithPath: videoName)
        let base = source.deletingPathExtension().lastPathComponent
        let ext = source.pathExtension
        var candidate = videoName
        var suffix = 2
        while true {
            let renamed = Dictionary(uniqueKeysWithValues: subtitleNames.compactMap { name in
                VideoCatalog.renamedSubtitleName(name, matching: videoName, as: candidate).map { (name, $0) }
            })
            let paths = renamed.values.map { directory.appendingPathComponent($0, isDirectory: false) }
            let videoURL = directory.appendingPathComponent(candidate, isDirectory: false)
            if renamed.count == subtitleNames.count,
               Set(renamed.values).count == renamed.count,
               !FileManager.default.fileExists(atPath: videoURL.path),
               paths.allSatisfy({ !FileManager.default.fileExists(atPath: $0.path) }) {
                return (videoURL, Dictionary(uniqueKeysWithValues: renamed.map { ($0.key, directory.appendingPathComponent($0.value, isDirectory: false)) }))
            }
            candidate = "\(base) (\(suffix)).\(ext)"
            suffix += 1
        }
    }

    static func installDownloadedBundle(videoPart: URL, videoName: String, stagedSubtitles: [String: URL]) throws -> URL {
        let bundle = try bundleDestinations(videoName: videoName, subtitleNames: Array(stagedSubtitles.keys).sorted())
        let videoValues = try videoPart.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard videoValues.isRegularFile == true, videoValues.isSymbolicLink != true, (videoValues.fileSize ?? 0) > 0 else {
            throw LocalVideoError.unavailable
        }
        for (name, staged) in stagedSubtitles {
            guard VideoCatalog.isSubtitle(name), isRegularFile(staged, maximumSize: SubtitleCatalog.maximumFileBytes) else {
                throw LocalVideoError.unavailable
            }
        }

        let token = UUID().uuidString
        var moved: [(source: URL, destination: URL)] = []
        do {
            try FileManager.default.moveItem(at: videoPart, to: bundle.video)
            moved.append((videoPart, bundle.video))
            for name in stagedSubtitles.keys.sorted() {
                guard let staged = stagedSubtitles[name], let destination = bundle.subtitles[name] else {
                    throw LocalVideoError.unavailable
                }
                try FileManager.default.moveItem(at: staged, to: destination)
                moved.append((staged, destination))
            }
            if !stagedSubtitles.isEmpty {
                try setOwnerToken(token, at: bundle.video)
                for subtitle in bundle.subtitles.values { try setOwnerToken(token, at: subtitle) }
                var manifest = try readManifest()
                manifest.videos[bundle.video.lastPathComponent] = Ownership(
                    token: token,
                    names: stagedSubtitles.keys.compactMap { bundle.subtitles[$0]?.lastPathComponent }.sorted()
                )
                try writeManifest(manifest)
            }
            return bundle.video
        } catch {
            for item in moved.reversed() where !FileManager.default.fileExists(atPath: item.source.path) {
                try? FileManager.default.moveItem(at: item.destination, to: item.source)
            }
            throw error
        }
    }

    static func remove(named name: String) throws {
        guard VideoCatalog.isVideo(name) else { throw LocalVideoError.invalidName }
        let directory = try directory()
        let video = directory.appendingPathComponent(name, isDirectory: false)
        guard isRegularFile(video, maximumSize: nil) else {
            if !FileManager.default.fileExists(atPath: video.path) { return }
            throw LocalVideoError.unavailable
        }
        var manifest = try readManifest()
        let ownership = resolveOwnership(forVideo: name, at: video, in: &manifest)
        let companions = (ownership?.names ?? []).filter { subtitle in
            guard VideoCatalog.isSubtitle(subtitle) else { return false }
            let url = directory.appendingPathComponent(subtitle, isDirectory: false)
            return isRegularFile(url, maximumSize: nil) && ownership.map { ownerToken(at: url) == $0.token } == true
        }
        let quarantine = directory.appendingPathComponent(".nearview-remove-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var moved: [(source: URL, destination: URL)] = []
        do {
            let videoTarget = quarantine.appendingPathComponent(name, isDirectory: false)
            try FileManager.default.moveItem(at: video, to: videoTarget)
            moved.append((video, videoTarget))
            if let ownership,
               !isRegularFile(videoTarget, maximumSize: nil) || ownerToken(at: videoTarget) != ownership.token {
                throw LocalVideoError.unavailable
            }
            for subtitle in companions {
                let source = directory.appendingPathComponent(subtitle, isDirectory: false)
                let target = quarantine.appendingPathComponent(subtitle, isDirectory: false)
                try FileManager.default.moveItem(at: source, to: target)
                moved.append((source, target))
            }
            if let ownership {
                manifest.videos = manifest.videos.filter {
                    $0.value.token != ownership.token
                }
            } else {
                manifest.videos.removeValue(forKey: name)
            }
            try writeManifest(manifest)
            try? FileManager.default.removeItem(at: quarantine)
        } catch {
            for item in moved.reversed() where !FileManager.default.fileExists(atPath: item.source.path) {
                try? FileManager.default.moveItem(at: item.destination, to: item.source)
            }
            try? FileManager.default.removeItem(at: quarantine)
            throw error
        }
    }

    static func availableDiskBytes() -> Int64? {
        guard let docs = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false),
              let values = try? docs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let available = values.volumeAvailableCapacityForImportantUsage else {
            return nil
        }
        return available
    }

    private static func resolveOwnership(forVideo name: String, at url: URL, in manifest: inout Manifest) -> Ownership? {
        guard let token = ownerToken(at: url) else {
            manifest.videos.removeValue(forKey: name)
            return nil
        }
        if let current = manifest.videos[name], current.token == token { return current }
        guard let renamed = manifest.videos.first(where: { $0.value.token == token }) else {
            manifest.videos.removeValue(forKey: name)
            return nil
        }
        manifest.videos.removeValue(forKey: name)
        manifest.videos.removeValue(forKey: renamed.key)
        manifest.videos[name] = renamed.value
        return renamed.value
    }

    private static func ownershipDirectory() throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = support.appendingPathComponent("Nearview", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return directory
    }

    private static func manifestURL() throws -> URL {
        try ownershipDirectory().appendingPathComponent("local-subtitle-ownership-v1.json", isDirectory: false)
    }

    private static func readManifest() throws -> Manifest {
        let url = try manifestURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return Manifest(version: 1, videos: [:]) }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
        guard manifest.version == 1,
              manifest.videos.allSatisfy({ video, ownership in
                  VideoCatalog.isVideo(video) && !ownership.token.isEmpty &&
                      Set(ownership.names).count == ownership.names.count && ownership.names.allSatisfy(VideoCatalog.isSubtitle)
              }) else { throw CocoaError(.coderReadCorrupt) }
        return manifest
    }

    private static func writeManifest(_ manifest: Manifest) throws {
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: manifestURL(), options: .atomic)
    }

    private static func isRegularFile(_ url: URL, maximumSize: Int64?) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0 else { return false }
        return maximumSize.map { Int64(size) <= $0 } ?? true
    }

    private static func ownerToken(at url: URL) -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
        let size = url.path.withCString { path in
            ownerAttribute.withCString { getxattr(path, $0, nil, 0, 0, 0) }
        }
        guard size > 0, size <= 128 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        let count = url.path.withCString { path in
            ownerAttribute.withCString { getxattr(path, $0, &bytes, bytes.count, 0, 0) }
        }
        guard count == size else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }

    private static func setOwnerToken(_ token: String, at url: URL) throws {
        let bytes = Array(token.utf8)
        let result = url.path.withCString { path in
            ownerAttribute.withCString { name in
                bytes.withUnsafeBytes { setxattr(path, name, $0.baseAddress, bytes.count, 0, 0) }
            }
        }
        guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
}

enum DownloadTaskState: String, Codable, Equatable, Sendable {
    case queued
    case downloading
    case paused
    case failed
}

struct DownloadTaskRecord: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    let pathComponents: [String]
    var bytesWritten: Int64
    var expectedBytes: Int64?
    var bytesPerSecond: Double
    var state: DownloadTaskState
    var validator: NearviewSourceVersion.Validator?
    var errorDescription: String?

    var relativeKey: String { pathComponents.joined(separator: "/") }

    var fraction: Double {
        guard let total = expectedBytes, total > 0 else { return 0 }
        return min(1, max(0, Double(bytesWritten) / Double(total)))
    }
}

enum PlayerPlaylistItem: Equatable, Identifiable {
    case remote(pathComponents: [String], name: String)
    case local(item: LocalVideoItem)

    var id: String {
        switch self {
        case .remote(let path, _): "remote:" + path.joined(separator: "/")
        case .local(let item): "local:" + item.name
        }
    }

    var displayName: String {
        switch self {
        case .remote(_, let name): name
        case .local(let item): item.name
        }
    }
}

enum AppTab: Hashable {
    case shared
    case local
}

@MainActor
private final class BrowserModel: ObservableObject {
    @Published var activeTab: AppTab = .shared
    @Published var payloadText = ""
    @Published var sharedSearchText = ""
    @Published var localSearchText = ""

    @Published private(set) var entries: [DirectoryEntry] = []
    @Published private(set) var breadcrumbs: [String] = []
    @Published private(set) var localVideos: [LocalVideoItem] = []
    @Published private(set) var downloadTasks: [DownloadTaskRecord] = []

    @Published private(set) var rootName = "近映"
    @Published private(set) var status = "未配对"
    @Published private(set) var isConnected = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var pairingErrorMessage: String?
    @Published private(set) var isLoadingDirectory = false
    @Published private(set) var isConnecting = false
    @Published private(set) var hasPairing = false

    // 全屏播放器状态
    @Published var isPresentingPlayer = false
    @Published private(set) var activePlayback: PinnedVLCPlayback?
    @Published private(set) var playerErrorMessage: String?
    @Published private(set) var transferRate: Double = 0
    @Published private(set) var playlist: [PlayerPlaylistItem] = []
    @Published private(set) var currentPlaylistIndex: Int = 0

    private struct CachedDirectory {
        let entries: [DirectoryEntry]
        let revision: UInt64
    }

    @Published private(set) var entriesPath: [String] = []
    private var directoryCache: [String: CachedDirectory] = [:]

    private let sessionPool = PinnedSessionPool(requestTimeout: 4.5, resourceTimeout: 12)
    private var payload: PairingPayload?
    private var lastServerRevision: UInt64 = 0
    private var directoryTask: Task<Void, Never>?
    private var directoryRequestID = UUID()
    private var heartbeatTask: Task<Void, Never>?
    private var playbackID = UUID()
    private var connectionID = UUID()
    private var didRestore = false
    private var directoryNeedsRetry = false

    // 下载引擎运行态
    private var runningDownloadID: UUID?
    private var runningDownloader: PinnedRangeDownload?
    private var runningDownloadSwiftTask: Task<Void, Never>?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var suspendedDownloadsForBackground = false

    private static let profileAccount = "ios-pairing-v2"
    private let logger = Logger(subsystem: "app.nearview.ios", category: "browser")

    var currentFolderTitle: String {
        breadcrumbs.last ?? rootName
    }

    var filteredSharedEntries: [DirectoryEntry] {
        let query = sharedSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return entries }
        return entries.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    var filteredLocalVideos: [LocalVideoItem] {
        let query = localSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return localVideos }
        return localVideos.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    var activeDownloadBadgeCount: Int {
        downloadTasks.filter { $0.state == .downloading || $0.state == .queued }.count
    }

    var localDownloadedNames: Set<String> {
        Set(localVideos.map(\.name))
    }

    var totalLocalBytes: Int64 {
        localVideos.reduce(0) { $0 + $1.size }
    }

    var availableDiskBytes: Int64? {
        LocalVideoStore.availableDiskBytes()
    }

    var canPlayPrevious: Bool {
        currentPlaylistIndex > 0 && currentPlaylistIndex < playlist.count
    }

    var canPlayNext: Bool {
        currentPlaylistIndex + 1 < playlist.count
    }

    var currentPlayingItem: PlayerPlaylistItem? {
        guard currentPlaylistIndex >= 0, currentPlaylistIndex < playlist.count else { return nil }
        return playlist[currentPlaylistIndex]
    }

    func restore() {
        guard !didRestore else { return }
        didRestore = true
        LocalVideoStore.cleanupLegacyTmpPartials()
        reloadLocalVideos()
        restorePersistedDownloads()

        do {
            guard let data = try PairingKeychain.load(Self.profileAccount) else { return }
            let saved = try JSONDecoder().decode(PairingPayload.self, from: data)
            guard saved.baseURL != nil else { throw BrowserError.invalidPairing }
            activateProfile(saved)
        } catch {
            logFailure(error, operation: "restore pairing")
            errorMessage = BrowserDiagnostics.failureMessage(error)
        }
    }

    // MARK: - Pairing & Connection

    @discardableResult
    func connect(with codeOverride: String? = nil) async -> Bool {
        guard !isConnecting else { return false }
        let input = (codeOverride ?? payloadText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else {
            pairingErrorMessage = "请先扫描二维码或粘贴配对码。"
            return false
        }
        isConnecting = true
        heartbeatTask?.cancel()
        pairingErrorMessage = nil
        errorMessage = nil
        defer { isConnecting = false }

        do {
            let decoded = try PairingPayload.decode(input)
            let body = try JSONEncoder().encode(deviceClaim())
            let (data, endpoint) = try await requestRemote(
                decoded,
                url: { $0.url(pathComponents: ["__nearview_pair"]) },
                method: "POST",
                body: body
            )
            let connected = try JSONDecoder().decode(PairingPayload.self, from: data)
            guard connected.baseURL != nil,
                  connected.serviceID == endpoint.serviceID,
                  connected.pathPrefix == endpoint.pathPrefix,
                  connected.certificateSHA256 == endpoint.certificateSHA256,
                  connected.host == endpoint.host,
                  connected.port == endpoint.port,
                  !connected.rootName.isEmpty,
                  connected.rootName.utf8.count <= 1_024 else {
                throw BrowserError.invalidResponse
            }
            try Task.checkCancellation()
            try PairingKeychain.save(JSONEncoder().encode(connected), account: Self.profileAccount)
            activateProfile(connected)
            return true
        } catch {
            logFailure(error, operation: "pairing")
            pairingErrorMessage = BrowserDiagnostics.failureMessage(error)
            if payload != nil { startHeartbeat() }
            return false
        }
    }

    func unpairCurrentMac() {
        connectionID = UUID()
        heartbeatTask?.cancel()
        directoryTask?.cancel()
        if let current = currentPlayingItem, case .remote = current {
            closePlayer()
        }
        cancelAllActiveDownloadsOnUnpair()
        sessionPool.invalidate()
        payload = nil
        hasPairing = false
        isConnected = false
        isLoadingDirectory = false
        entries = []
        entriesPath = []
        breadcrumbs = []
        directoryCache.removeAll()
        rootName = "近映"
        status = "未配对"
        errorMessage = nil
        try? PairingKeychain.delete(Self.profileAccount)
    }

    private func activateProfile(_ connected: PairingPayload) {
        connectionID = UUID()
        directoryTask?.cancel()
        heartbeatTask?.cancel()
        sessionPool.invalidate()
        payload = connected
        payloadText = ""
        pairingErrorMessage = nil
        rootName = connected.rootName
        hasPairing = true
        breadcrumbs = []
        entries = []
        entriesPath = []
        directoryCache.removeAll()
        lastServerRevision = 0
        NearviewDiagnosticLog.info("browser", "Activated profile endpoint=\(connected.host):\(connected.port) root=\(connected.rootName)")
        loadDirectory(forceNetwork: true)
        startHeartbeat()
        pumpDownloadQueue()
    }

    private func requestRemote(
        _ candidate: PairingPayload,
        url: (PairingPayload) -> URL?,
        method: String = "GET",
        body: Data? = nil,
        maximumBytes: Int = 16_384
    ) async throws -> (Data, PairingPayload) {
        do {
            return (try await performHTTP(candidate, url: url(candidate), method: method, body: body, maximumBytes: maximumBytes), candidate)
        } catch {
            let nsErr = error as NSError
            guard nsErr.domain == NSURLErrorDomain, !Task.isCancelled else {
                throw error
            }
            if let discovered = await PeerDiscovery().resolve(candidate) {
                try Task.checkCancellation()
                if discovered != candidate {
                    NearviewDiagnosticLog.info("browser", "Bonjour updated endpoint \(candidate.host):\(candidate.port) -> \(discovered.host):\(discovered.port)")
                    try? rememberEndpoint(discovered, replacing: candidate)
                }
                let data = try await performHTTP(discovered, url: url(discovered), method: method, body: body, maximumBytes: maximumBytes)
                return (data, discovered)
            }
            // 若 mDNS 组播被路由器限流，但原单播地址仅因旧半开连接复位 (-1005) 失败，使用重置后的新连接快速重试一次
            if nsErr.code == NSURLErrorNetworkConnectionLost {
                try Task.checkCancellation()
                let data = try await performHTTP(candidate, url: url(candidate), method: method, body: body, maximumBytes: maximumBytes)
                return (data, candidate)
            }
            throw error
        }
    }

    private func performHTTP(
        _ candidate: PairingPayload,
        url: URL?,
        method: String,
        body: Data?,
        maximumBytes: Int
    ) async throws -> Data {
        guard let url else { throw BrowserError.invalidPairing }
        let session = sessionPool.session(for: candidate)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        if body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue(candidate.basicAuthorizationHeader, forHTTPHeaderField: "Authorization")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain,
               [-1001, -1004, -1005, -1009].contains(nsErr.code) {
                sessionPool.reset(matching: session)
            }
            throw error
        }
        guard let http = response as? HTTPURLResponse else {
            throw BrowserError.invalidResponse
        }
        guard http.statusCode == 200 else {
            throw BrowserError.http(http.statusCode)
        }
        guard data.count <= maximumBytes else {
            throw BrowserError.listingTooLarge
        }
        try Task.checkCancellation()
        return data
    }

    // MARK: - Directory Navigation

    func openSharedEntry(_ entry: DirectoryEntry) {
        let base = entriesPath
        if entry.isDirectory {
            switchToDirectory(base + [entry.name])
        } else {
            let videoEntries = entries.filter { !$0.isDirectory }
            let items = videoEntries.map {
                PlayerPlaylistItem.remote(pathComponents: base + [$0.name], name: $0.name)
            }
            let targetIndex = videoEntries.firstIndex(of: entry) ?? 0
            presentPlaylist(items, startAt: targetIndex)
        }
    }

    func navigateToBreadcrumb(depth: Int) {
        guard depth >= 0, depth <= breadcrumbs.count else { return }
        guard depth != breadcrumbs.count else {
            loadDirectory(forceNetwork: true)
            return
        }
        switchToDirectory(Array(breadcrumbs.prefix(depth)))
    }

    private func switchToDirectory(_ targetPath: [String], forceNetwork: Bool = false) {
        sharedSearchText = ""
        breadcrumbs = targetPath
        entriesPath = targetPath
        let key = targetPath.joined(separator: "/")
        if let cached = directoryCache[key] {
            entries = cached.entries
            errorMessage = nil
            // 若 Mac 目录修订号未变，命中本地目录栈缓存后毫秒级直出，零网络等待
            if !forceNetwork, lastServerRevision > 0, cached.revision == lastServerRevision {
                directoryTask?.cancel()
                isLoadingDirectory = false
                directoryNeedsRetry = false
                return
            }
        } else {
            // 首次进入子目录立即清空旧列表，防止画面停留在旧目录导致假死感或连点拼出错误路径
            entries = []
        }
        loadDirectory(forceNetwork: forceNetwork)
    }

    func refreshCurrentDirectory() async {
        await performDirectoryLoad(path: breadcrumbs, forceNetwork: true)
    }

    func loadDirectory(forceNetwork: Bool = false) {
        let targetPath = breadcrumbs
        directoryTask?.cancel()
        directoryTask = Task { [weak self] in
            await self?.performDirectoryLoad(path: targetPath, forceNetwork: forceNetwork)
        }
    }

    private func performDirectoryLoad(path: [String], forceNetwork: Bool) async {
        let id = connectionID
        let requestID = UUID()
        directoryRequestID = requestID

        guard let candidate = payload else {
            isLoadingDirectory = false
            isConnected = false
            status = "未配对"
            return
        }

        let cacheKey = path.joined(separator: "/")
        if !forceNetwork,
           let cached = directoryCache[cacheKey],
           lastServerRevision > 0,
           cached.revision == lastServerRevision {
            if breadcrumbs == path {
                entries = cached.entries
                entriesPath = path
            }
            isLoadingDirectory = false
            directoryNeedsRetry = false
            errorMessage = nil
            return
        }

        directoryNeedsRetry = false
        isLoadingDirectory = true
        errorMessage = nil
        let startTime = ProcessInfo.processInfo.systemUptime

        defer {
            if !Task.isCancelled, connectionID == id, directoryRequestID == requestID {
                isLoadingDirectory = false
            }
        }

        do {
            let (allEntries, endpoint) = try await VideoCatalog.loadDirectory(
                path: path,
                profile: candidate
            ) { profile, offset in
                do {
                    return try await self.requestRemote(
                        profile,
                        url: { VideoCatalog.url(payload: $0, components: path, offset: offset) },
                        maximumBytes: VideoCatalog.maximumBytes
                    )
                } catch BrowserError.http(404) where offset > 0 {
                    throw VideoCatalog.DirectoryReadFailure.changed
                }
            }
            try Task.checkCancellation()
            guard connectionID == id, directoryRequestID == requestID else { return }
            try rememberEndpoint(endpoint, replacing: candidate)
            let sorted = allEntries.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            entries = sorted
            entriesPath = path
            directoryCache[cacheKey] = CachedDirectory(entries: sorted, revision: lastServerRevision)
            isConnected = true
            status = "已连接"
            errorMessage = nil
            let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - startTime) * 1_000)
            NearviewDiagnosticLog.info("browser", "Catalog loaded path=/\(cacheKey) items=\(sorted.count) ms=\(elapsedMs)")
            pumpDownloadQueue()
        } catch {
            guard !Task.isCancelled, connectionID == id, directoryRequestID == requestID else { return }
            let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - startTime) * 1_000)
            if case BrowserError.http(401) = error {
                handleRevokedAuthorization(candidate)
            } else if case VideoCatalog.DirectoryReadFailure.changed = error {
                loadDirectory(forceNetwork: true)
            } else if case BrowserError.http(404) = error {
                // 404 说明 Mac 在线但该子文件夹已被移动/删除，绝不误判为 Mac 离线或死循环重试
                directoryCache.removeValue(forKey: cacheKey)
                isConnected = true
                status = "已连接"
                directoryNeedsRetry = false
                NearviewDiagnosticLog.error("browser", "Catalog 404 path=/\(cacheKey) ms=\(elapsedMs)")
                if !path.isEmpty {
                    let parent = Array(path.dropLast())
                    let parentKey = parent.joined(separator: "/")
                    breadcrumbs = parent
                    entriesPath = parent
                    entries = directoryCache[parentKey]?.entries ?? []
                    loadDirectory(forceNetwork: true)
                    errorMessage = "原文件夹在 Mac 上已移动或删除，已返回上一级。"
                } else {
                    entries = []
                    entriesPath = []
                    errorMessage = BrowserError.http(404).localizedDescription
                }
            } else {
                isConnected = false
                status = "等待 Mac 共享"
                directoryNeedsRetry = true
                logFailure(error, operation: "directory listing", context: "path=/\(cacheKey) ms=\(elapsedMs)")
                errorMessage = BrowserDiagnostics.failureMessage(error)
            }
        }
    }

    private func pollStatusOnce(_ candidate: PairingPayload, id: UUID) async throws {
        let (data, endpoint) = try await requestRemote(
            candidate,
            url: { $0.url(pathComponents: ["__nearview_status"]) }
        )
        let server = try JSONDecoder().decode(SharedServerStatus.self, from: data)
        guard !server.rootName.isEmpty, server.rootName.utf8.count <= 1_024 else {
            throw BrowserError.invalidResponse
        }
        try Task.checkCancellation()
        guard connectionID == id else { return }

        let rootChanged = rootName != server.rootName
        let previousRev = lastServerRevision
        let revisionChanged = previousRev != 0 && server.catalogRevision != previousRev
        lastServerRevision = server.catalogRevision

        // 若首次拿到服务端 revision，补写当前目录缓存版本号以便后续秒级命中
        let currentKey = breadcrumbs.joined(separator: "/")
        if previousRev == 0, let existing = directoryCache[currentKey], existing.revision == 0 {
            directoryCache[currentKey] = CachedDirectory(entries: existing.entries, revision: server.catalogRevision)
        }

        try rememberEndpoint(
            endpoint.endpoint(host: endpoint.host, port: endpoint.port, rootName: server.rootName),
            replacing: candidate
        )
        isConnected = true
        status = "已连接"
        if directoryNeedsRetry {
            errorMessage = nil
        }

        if rootChanged {
            directoryCache.removeAll()
            switchToDirectory([], forceNetwork: true)
        } else if revisionChanged {
            directoryCache.removeAll()
            if !isLoadingDirectory {
                loadDirectory(forceNetwork: true)
            }
        } else if directoryNeedsRetry && !isLoadingDirectory {
            loadDirectory(forceNetwork: true)
        }
        pumpDownloadQueue()
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        guard payload != nil else { return }
        let id = connectionID
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, let self, self.connectionID == id, let candidate = self.payload else { return }
                do {
                    try await self.pollStatusOnce(candidate, id: id)
                } catch {
                    guard !Task.isCancelled, self.connectionID == id else { return }
                    if case BrowserError.http(401) = error {
                        self.handleRevokedAuthorization(candidate)
                        return
                    }
                    self.isConnected = false
                    if !self.isLoadingDirectory {
                        self.status = "等待 Mac 共享"
                    }
                }
            }
        }
    }

    private func handleRevokedAuthorization(_ candidate: PairingPayload) {
        guard matches(candidate) else { return }
        if let current = currentPlayingItem, case .remote = current {
            closePlayer()
        }
        cancelAllActiveDownloadsOnUnpair()
        connectionID = UUID()
        heartbeatTask?.cancel()
        directoryTask?.cancel()
        sessionPool.invalidate()
        payload = nil
        hasPairing = false
        isConnected = false
        isLoadingDirectory = false
        entries = []
        entriesPath = []
        breadcrumbs = []
        directoryCache.removeAll()
        rootName = "近映"
        status = "授权已失效"
        errorMessage = "Mac 已解除此设备配对或更换了设备，请重新扫描二维码。"
        try? PairingKeychain.delete(Self.profileAccount)
    }

    // MARK: - Cinema Player Management

    func openLocalVideo(_ item: LocalVideoItem) {
        let items = filteredLocalVideos.map { PlayerPlaylistItem.local(item: $0) }
        let index = filteredLocalVideos.firstIndex(of: item) ?? 0
        if items.isEmpty {
            presentPlaylist([.local(item: item)], startAt: 0)
        } else {
            presentPlaylist(items, startAt: index)
        }
    }

    private func presentPlaylist(_ items: [PlayerPlaylistItem], startAt index: Int) {
        guard !items.isEmpty, index >= 0, index < items.count else { return }
        playlist = items
        currentPlaylistIndex = index
        isPresentingPlayer = true
        startCurrentPlaylistItem()
    }

    func playPreviousInPlaylist() {
        guard canPlayPrevious else { return }
        currentPlaylistIndex -= 1
        startCurrentPlaylistItem()
    }

    func playNextInPlaylist() {
        guard canPlayNext else { return }
        currentPlaylistIndex += 1
        startCurrentPlaylistItem()
    }

    func retryCurrentPlayback() {
        startCurrentPlaylistItem()
    }

    func closePlayer() {
        playbackID = UUID()
        activePlayback?.stop()
        activePlayback = nil
        playerErrorMessage = nil
        transferRate = 0
        isPresentingPlayer = false
    }

    func handleSceneBackground() {
        // 切后台时仅暂停画面渲染（避免 iOS GPU 后台限制强杀进程），保留当前播放进度供回到前台继续观看
        activePlayback?.pauseForBackground()
    }

    func handleSceneForeground() {
        reloadLocalVideos()
        if let candidate = payload {
            let id = connectionID
            Task { try? await pollStatusOnce(candidate, id: id) }
        }
        if suspendedDownloadsForBackground {
            suspendedDownloadsForBackground = false
            pumpDownloadQueue()
        }
    }

    private func startCurrentPlaylistItem() {
        guard let item = currentPlayingItem else { return }
        let id = UUID()
        playbackID = id
        transferRate = 0
        playerErrorMessage = nil
        activePlayback?.stop()
        activePlayback = nil

        let onError: @Sendable (Error) -> Void = { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.playbackID == id else { return }
                if let currentPayload = self.payload, PinnedVLCPlayback.requiresReauthorization(error) {
                    self.handleRevokedAuthorization(currentPayload)
                    return
                }
                    self.logFailure(error, operation: "playback", context: "item=\(item.id)")
                self.playerErrorMessage = BrowserDiagnostics.failureMessage(error)
            }
        }

        let onRate: @Sendable (Double) -> Void = { [weak self] rate in
            Task { @MainActor [weak self] in
                guard let self, self.playbackID == id else { return }
                self.transferRate = rate
            }
        }

        do {
            let playback: PinnedVLCPlayback
            switch item {
            case .remote(let pathComponents, let name):
                guard let candidate = payload else {
                    throw BrowserError.invalidPairing
                }
                playback = try PinnedVLCPlayback(
                    pathComponents: pathComponents,
                    filename: name,
                    payload: candidate,
                    onError: onError,
                    onTransferRate: onRate,
                    onEndpointUpdated: { [weak self] updated in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            try? self.rememberEndpoint(updated, replacing: candidate)
                        }
                    }
                )
            case .local(let localItem):
                let verifiedURL = try LocalVideoStore.fileURL(named: localItem.name)
                playback = PinnedVLCPlayback(
                    localURL: verifiedURL,
                    filename: localItem.name,
                    localSubtitleNames: (try? LocalVideoStore.ownedSubtitleNames(forVideo: localItem.name)) ?? [],
                    onError: onError
                )
            }

            activePlayback = playback
            Task {
                do {
                    try await playback.start()
                    guard playbackID == id else { playback.stop(); return }
                } catch {
                    guard playbackID == id, !(error is CancellationError) else { return }
                    if let currentPayload = self.payload, PinnedVLCPlayback.requiresReauthorization(error) {
                        self.handleRevokedAuthorization(currentPayload)
                        return
                    }
                    logFailure(error, operation: "start playback", context: "item=\(item.id)")
                    playerErrorMessage = BrowserDiagnostics.failureMessage(error)
                }
            }
        } catch {
            logFailure(error, operation: "prepare playback", context: "item=\(item.id)")
            playerErrorMessage = BrowserDiagnostics.failureMessage(error)
        }
    }

    // MARK: - Local Videos & Persistent Download Queue

    func reloadLocalVideos() {
        do {
            localVideos = try LocalVideoStore.items()
        } catch {
            localVideos = []
            logFailure(error, operation: "list local videos")
        }
    }

    func deleteLocalVideo(_ item: LocalVideoItem) {
        if let current = currentPlayingItem, case .local(let active) = current, active.id == item.id {
            closePlayer()
        }
        do {
            try LocalVideoStore.remove(named: item.name)
            reloadLocalVideos()
        } catch {
            logFailure(error, operation: "delete local video")
            errorMessage = BrowserDiagnostics.failureMessage(error)
        }
    }

    func downloadTask(forPath pathComponents: [String]) -> DownloadTaskRecord? {
        let key = pathComponents.joined(separator: "/")
        return downloadTasks.first { $0.relativeKey == key }
    }

    func enqueueDownload(name: String, pathComponents: [String], knownSize: UInt64? = nil) {
        guard payload != nil else { return }
        let key = pathComponents.joined(separator: "/")
        if let existingIndex = downloadTasks.firstIndex(where: { $0.relativeKey == key }) {
            let state = downloadTasks[existingIndex].state
            if state == .paused || state == .failed {
                resumeDownload(id: downloadTasks[existingIndex].id)
            }
            return
        }

        if let knownSize, let available = LocalVideoStore.availableDiskBytes(),
           Int64(clamping: knownSize) + 64 * 1_024 * 1_024 > available {
            errorMessage = PinnedDownloadError.insufficientDiskSpace.localizedDescription
            return
        }

        let record = DownloadTaskRecord(
            id: UUID(),
            name: name,
            pathComponents: pathComponents,
            bytesWritten: 0,
            expectedBytes: knownSize.map { Int64(clamping: $0) },
            bytesPerSecond: 0,
            state: .queued,
            validator: nil,
            errorDescription: nil
        )
        downloadTasks.append(record)
        persistDownloads()
        pumpDownloadQueue()
    }

    func enqueueCurrentPlayingRemoteVideo() {
        guard let item = currentPlayingItem, case .remote(let pathComponents, let name) = item else { return }
        enqueueDownload(name: name, pathComponents: pathComponents)
    }

    func pauseDownload(id: UUID) {
        guard let index = downloadTasks.firstIndex(where: { $0.id == id }) else { return }
        downloadTasks[index].state = .paused
        downloadTasks[index].bytesPerSecond = 0
        persistDownloads()

        if runningDownloadID == id {
            let downloader = runningDownloader
            let work = runningDownloadSwiftTask
            runningDownloadID = nil
            runningDownloader = nil
            runningDownloadSwiftTask = nil
            work?.cancel()
            downloader?.suspend()
            pumpDownloadQueue()
        }
    }

    func resumeDownload(id: UUID) {
        guard let index = downloadTasks.firstIndex(where: { $0.id == id }) else { return }
        downloadTasks[index].state = .queued
        downloadTasks[index].errorDescription = nil
        persistDownloads()
        pumpDownloadQueue()
    }

    func cancelDownload(id: UUID) {
        guard let index = downloadTasks.firstIndex(where: { $0.id == id }) else { return }
        let removed = downloadTasks.remove(at: index)
        persistDownloads()

        let isRunning = runningDownloadID == id
        let downloader = isRunning ? runningDownloader : nil
        let work = isRunning ? runningDownloadSwiftTask : nil
        if isRunning {
            runningDownloadID = nil
            runningDownloader = nil
            runningDownloadSwiftTask = nil
        }
        work?.cancel()
        downloader?.cancelAndRemovePart()
        LocalVideoStore.removeDownloadArtifacts(for: removed.id)
        if isRunning { pumpDownloadQueue() }
    }

    private func cancelAllActiveDownloadsOnUnpair() {
        let downloader = runningDownloader
        runningDownloadID = nil
        runningDownloader = nil
        runningDownloadSwiftTask?.cancel()
        runningDownloadSwiftTask = nil
        downloader?.cancelAndRemovePart()
        for task in downloadTasks {
            LocalVideoStore.removeDownloadArtifacts(for: task.id)
        }
        downloadTasks.removeAll()
        persistDownloads()
        endBackgroundDownloadAssertion()
    }

    private func pumpDownloadQueue() {
        guard runningDownloadID == nil, let candidate = payload else {
            if runningDownloadID == nil { endBackgroundDownloadAssertion() }
            return
        }
        guard let nextIndex = downloadTasks.firstIndex(where: { $0.state == .queued }) else {
            endBackgroundDownloadAssertion()
            return
        }

        let taskID = downloadTasks[nextIndex].id
        downloadTasks[nextIndex].state = .downloading
        downloadTasks[nextIndex].errorDescription = nil
        runningDownloadID = taskID
        persistDownloads()
        beginBackgroundDownloadAssertion()

        let recordSnapshot = downloadTasks[nextIndex]
        runningDownloadSwiftTask = Task { [weak self] in
            await self?.runSingleDownload(record: recordSnapshot, initialPayload: candidate)
        }
    }

    private func stageSubtitleFiles(
        _ catalog: SubtitleCatalog,
        for record: DownloadTaskRecord,
        using payload: PairingPayload
    ) async throws -> [String: URL] {
        guard !catalog.fileNames.isEmpty else { return [:] }
        let directory = try LocalVideoStore.subtitleStageDirectory(for: record.id)
        var endpoint = payload
        var files: [String: URL] = [:]
        for name in catalog.fileNames {
            try Task.checkCancellation()
            let destination = directory.appendingPathComponent(name, isDirectory: false)
            try? FileManager.default.removeItem(at: destination)
            endpoint = try await downloadSubtitleSidecar(
                named: name,
                pathComponents: record.pathComponents,
                to: destination,
                using: endpoint
            )
            files[name] = destination
        }
        return files
    }

    private func downloadSubtitleSidecar(
        named name: String,
        pathComponents: [String],
        to destination: URL,
        using payload: PairingPayload
    ) async throws -> PairingPayload {
        guard VideoCatalog.isSubtitle(name), !FileManager.default.fileExists(atPath: destination.path) else {
            throw PinnedDownloadError.invalidResponse
        }
        var endpoint = payload
        var triedBonjour = false
        while true {
            try Task.checkCancellation()
            guard let url = endpoint.url(
                pathComponents: ["__nearview_subtitle"],
                query: [URLQueryItem(name: "path", value: (pathComponents + [name]).joined(separator: "/"))]
            ) else { throw BrowserError.invalidPath }
            let session = sessionPool.session(for: endpoint)
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue(endpoint.basicAuthorizationHeader, forHTTPHeaderField: "Authorization")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            do {
                var headRequest = request
                headRequest.httpMethod = "HEAD"
                let (_, headResponse) = try await session.data(for: headRequest)
                guard let head = headResponse as? HTTPURLResponse, head.url == url else {
                    throw PinnedDownloadError.invalidResponse
                }
                guard head.statusCode == 200,
                      let expectedSize = head.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                      expectedSize > 0, expectedSize <= SubtitleCatalog.maximumFileBytes else {
                    throw PinnedDownloadError.httpStatus(head.statusCode == 200 ? 413 : head.statusCode)
                }
                if let available = LocalVideoStore.availableDiskBytes(), expectedSize + 32 * 1_024 * 1_024 > available {
                    throw PinnedDownloadError.insufficientDiskSpace
                }
                let (temporaryURL, response) = try await session.download(for: request)
                defer { try? FileManager.default.removeItem(at: temporaryURL) }
                guard let http = response as? HTTPURLResponse, http.url == url else {
                    try? FileManager.default.removeItem(at: temporaryURL)
                    throw PinnedDownloadError.invalidResponse
                }
                guard http.statusCode == 200 else {
                    try? FileManager.default.removeItem(at: temporaryURL)
                    throw PinnedDownloadError.httpStatus(http.statusCode)
                }
                let attrs = try FileManager.default.attributesOfItem(atPath: temporaryURL.path)
                guard let size = (attrs[.size] as? NSNumber)?.int64Value,
                      size > 0, size <= SubtitleCatalog.maximumFileBytes else {
                    try? FileManager.default.removeItem(at: temporaryURL)
                    throw PinnedDownloadError.invalidResponse
                }
                try Task.checkCancellation()
                try FileManager.default.moveItem(at: temporaryURL, to: destination)
                return endpoint
            } catch {
                let value = error as NSError
                if value.domain == NSURLErrorDomain, [-1001, -1004, -1005, -1009].contains(value.code) {
                    sessionPool.reset(matching: session)
                    if !triedBonjour, !Task.isCancelled, let discovered = await PeerDiscovery().resolve(endpoint) {
                        triedBonjour = true
                        try? rememberEndpoint(discovered, replacing: endpoint)
                        endpoint = discovered
                        continue
                    }
                }
                throw error
            }
        }
    }

    private func remoteSubtitleCatalog(for record: DownloadTaskRecord, using payload: PairingPayload) async throws -> (SubtitleCatalog, PairingPayload) {
        let (data, endpoint) = try await requestRemote(
            payload,
            url: { candidate in
                candidate.url(
                    pathComponents: ["__nearview_subtitles"],
                    query: [URLQueryItem(name: "path", value: record.pathComponents.joined(separator: "/"))]
                )
            },
            maximumBytes: SubtitleCatalog.maximumEncodedBytes
        )
        return (try SubtitleCatalog.decode(data, videoName: record.name), endpoint)
    }

    private func installDownloadedBundle(
        _ partURL: URL,
        for record: DownloadTaskRecord,
        catalog: SubtitleCatalog,
        using payload: PairingPayload
    ) async throws {
        let staged = try await stageSubtitleFiles(catalog, for: record, using: payload)
        guard runningDownloadID == record.id else { throw CancellationError() }
        _ = try LocalVideoStore.installDownloadedBundle(videoPart: partURL, videoName: record.name, stagedSubtitles: staged)
    }

    private func runSingleDownload(record: DownloadTaskRecord, initialPayload: PairingPayload) async {
        do {
            let stagingDir = try LocalVideoStore.downloadsStagingDirectory()
            let partURL = stagingDir.appendingPathComponent("\(record.id.uuidString).part")

            // 先确认连通性，如 Mac IP 变化则通过 Bonjour 自动刷新
            var activePayload = payload ?? initialPayload
            if activePayload.url(pathComponents: record.pathComponents) == nil {
                throw BrowserError.invalidPath
            }
            if !isConnected, let discovered = await PeerDiscovery().resolve(activePayload) {
                try? rememberEndpoint(discovered, replacing: activePayload)
                activePayload = discovered
            }
            let (subtitleCatalog, catalogEndpoint) = try await remoteSubtitleCatalog(for: record, using: activePayload)
            activePayload = catalogEndpoint
            guard let originURL = activePayload.url(pathComponents: record.pathComponents) else {
                throw BrowserError.invalidPath
            }

            let downloader = PinnedRangeDownload(
                originURL: originURL,
                payload: activePayload,
                partFileURL: partURL,
                initialValidator: record.validator,
                expectedLength: record.expectedBytes
            ) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self,
                          let idx = self.downloadTasks.firstIndex(where: { $0.id == record.id }),
                          self.downloadTasks[idx].state == .downloading else { return }
                    if let avail = LocalVideoStore.availableDiskBytes(),
                       progress.expectedBytes - progress.bytesWritten + 32 * 1_024 * 1_024 > avail {
                        self.runningDownloader?.suspend()
                        self.downloadTasks[idx].state = .failed
                        self.downloadTasks[idx].bytesPerSecond = 0
                        self.downloadTasks[idx].errorDescription = PinnedDownloadError.insufficientDiskSpace.localizedDescription
                        self.runningDownloadID = nil
                        self.runningDownloader = nil
                        self.persistDownloads()
                        return
                    }
                    self.downloadTasks[idx].bytesWritten = progress.bytesWritten
                    self.downloadTasks[idx].expectedBytes = progress.expectedBytes
                    self.downloadTasks[idx].bytesPerSecond = progress.bytesPerSecond
                    self.downloadTasks[idx].validator = progress.validator
                }
            }

            guard runningDownloadID == record.id else { return }
            runningDownloader = downloader

            let finalSize = try await downloader.run()
            guard runningDownloadID == record.id,
                  let idx = downloadTasks.firstIndex(where: { $0.id == record.id }) else {
                return
            }

            let attrs = try FileManager.default.attributesOfItem(atPath: partURL.path)
            guard (attrs[.size] as? NSNumber)?.int64Value == finalSize, finalSize > 0 else {
                throw LocalVideoError.unavailable
            }
            try await installDownloadedBundle(partURL, for: record, catalog: subtitleCatalog, using: activePayload)

            downloadTasks.remove(at: idx)
            runningDownloadID = nil
            runningDownloader = nil
            runningDownloadSwiftTask = nil
            LocalVideoStore.removeDownloadArtifacts(for: record.id)
            persistDownloads()
            reloadLocalVideos()
            pumpDownloadQueue()
        } catch is CancellationError {
            if runningDownloadID == record.id {
                runningDownloadID = nil
                runningDownloader = nil
                runningDownloadSwiftTask = nil
            }
            persistDownloads()
            pumpDownloadQueue()
        } catch {
            guard runningDownloadID == record.id else { return }
            runningDownloadID = nil
            runningDownloader = nil
            runningDownloadSwiftTask = nil

            if case PinnedDownloadError.httpStatus(401) = error {
                handleRevokedAuthorization(initialPayload)
                return
            }

            if let idx = downloadTasks.firstIndex(where: { $0.id == record.id }) {
                downloadTasks[idx].state = .failed
                downloadTasks[idx].bytesPerSecond = 0
                downloadTasks[idx].errorDescription = BrowserDiagnostics.failureMessage(error)
                // 从磁盘实际已写入字节校准断点进度，确保下次点继续无缝续传
                if let partURL = try? partFileURL(for: record.id),
                   let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path),
                   let diskBytes = (attrs[.size] as? NSNumber)?.int64Value {
                    downloadTasks[idx].bytesWritten = diskBytes
                }
            }
            logFailure(error, operation: "download")
            persistDownloads()
            pumpDownloadQueue()
        }
    }

    private func beginBackgroundDownloadAssertion() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "NearviewVideoDownload") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 后台时间即将耗尽：优雅挂起保存 .part 断点，回到前台后自动续传
                if let activeID = self.runningDownloadID,
                   let idx = self.downloadTasks.firstIndex(where: { $0.id == activeID }) {
                    self.suspendedDownloadsForBackground = true
                    self.downloadTasks[idx].state = .queued
                    self.downloadTasks[idx].bytesPerSecond = 0
                    let downloader = self.runningDownloader
                    self.runningDownloadID = nil
                    self.runningDownloader = nil
                    self.runningDownloadSwiftTask = nil
                    downloader?.suspend()
                    self.persistDownloads()
                }
                self.endBackgroundDownloadAssertion()
            }
        }
    }

    private func endBackgroundDownloadAssertion() {
        guard backgroundTaskID != .invalid else { return }
        let id = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    private func partFileURL(for id: UUID) throws -> URL {
        try LocalVideoStore.downloadsStagingDirectory().appendingPathComponent("\(id.uuidString).part")
    }

    private func downloadsMetadataURL() throws -> URL {
        try LocalVideoStore.downloadsStagingDirectory().appendingPathComponent("queue-v1.json")
    }

    private func persistDownloads() {
        guard let url = try? downloadsMetadataURL(),
              let data = try? JSONEncoder().encode(downloadTasks) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func restorePersistedDownloads() {
        guard let stagingDir = try? LocalVideoStore.downloadsStagingDirectory() else { return }
        let metaURL = stagingDir.appendingPathComponent("queue-v1.json")
        let decoded = (try? Data(contentsOf: metaURL)).flatMap {
            try? JSONDecoder().decode([DownloadTaskRecord].self, from: $0)
        } ?? []

        var restored: [DownloadTaskRecord] = []
        var validIDs = Set<String>()
        for var item in decoded {
            let partURL = stagingDir.appendingPathComponent("\(item.id.uuidString).part")
            let diskSize = ((try? FileManager.default.attributesOfItem(atPath: partURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
            item.bytesWritten = diskSize
            item.bytesPerSecond = 0
            if item.state == .downloading {
                item.state = .queued
            }
            restored.append(item)
            validIDs.insert(item.id.uuidString)
        }
        downloadTasks = restored

        // 清理孤立的 .part 文件
        let files = (try? FileManager.default.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "part" {
            let stem = file.deletingPathExtension().lastPathComponent
            if !validIDs.contains(stem) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    // MARK: - Telemetry & Helpers

    private func logFailure(_ error: Error, operation: String, context: String? = nil) {
        let value = error as NSError
        let endpointInfo = payload.map { "\($0.host):\($0.port)" } ?? "none"
        let detail = [context, "endpoint=\(endpointInfo)", value.localizedDescription]
            .compactMap { $0 }
            .joined(separator: " | ")
        logger.error("\(operation, privacy: .public) failed: \(value.domain, privacy: .public) (\(value.code)) \(detail, privacy: .private)")
        NearviewDiagnosticLog.error("browser", "op=\(operation) domain=\(value.domain) code=\(value.code) \(detail)")
        guard let candidate = payload,
              let url = candidate.url(pathComponents: ["__nearview_telemetry"]),
              let body = try? JSONEncoder().encode(DeviceDiagnosticReport(
                  eventID: UUID(),
                  operation: operation,
                  errorDomain: value.domain,
                  errorCode: value.code,
                  message: String(detail.prefix(256))
              )) else { return }
        // 使用独立一次性连接上报诊断，绝不与目录或心跳连接池争用连接
        Task.detached(priority: .utility) {
            let oneShot = PinnedSessionPool.makeOneShotSession(for: candidate, timeout: 3.0)
            defer { oneShot.finishTasksAndInvalidate() }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(candidate.basicAuthorizationHeader, forHTTPHeaderField: "Authorization")
            req.setValue("close", forHTTPHeaderField: "Connection")
            _ = try? await oneShot.data(for: req)
        }
    }

    private func deviceClaim() throws -> PairingClaim {
        let identity: PairingClaim
        if let data = try PairingKeychain.load("ios-phone-v1") {
            identity = try JSONDecoder().decode(PairingClaim.self, from: data)
            guard UUID(uuidString: identity.deviceID) != nil,
                  PairingSecrets.validHex(identity.deviceSecret, bytes: 32) else {
                throw BrowserError.invalidPairing
            }
        } else {
            identity = PairingClaim(
                deviceID: UUID().uuidString,
                deviceName: "iPhone",
                deviceSecret: try PairingSecrets.randomHex(bytes: 32)
            )
            try PairingKeychain.save(JSONEncoder().encode(identity), account: "ios-phone-v1")
        }
        var scalars = UIDevice.current.name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        while String(String.UnicodeScalarView(scalars)).utf8.count > 160 { scalars.removeLast() }
        let label = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return PairingClaim(
            deviceID: identity.deviceID,
            deviceName: label.isEmpty ? "iPhone" : label,
            deviceSecret: identity.deviceSecret
        )
    }

    private func matches(_ candidate: PairingPayload) -> Bool {
        payload?.serviceID == candidate.serviceID &&
            payload?.username == candidate.username &&
            payload?.credential == candidate.credential
    }

    private func rememberEndpoint(_ updated: PairingPayload, replacing candidate: PairingPayload) throws {
        guard matches(candidate), payload != updated else { return }
        try PairingKeychain.save(JSONEncoder().encode(updated), account: Self.profileAccount)
        payload = updated
        rootName = updated.rootName
    }
}

// MARK: - App & Modern Views

@main
struct BrowserApp: App {
    var body: some Scene {
        WindowGroup {
            MainTabContainerView()
        }
    }
}

private struct MainTabContainerView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = BrowserModel()
    @State private var showPairingSheet = false

    private let brandTint = Color(red: 0.16, green: 0.48, blue: 0.36)

    var body: some View {
        TabView(selection: $model.activeTab) {
            SharedLibraryTabView(model: model, showPairingSheet: $showPairingSheet)
                .tabItem {
                    Label("共享媒体", systemImage: "play.tv")
                }
                .tag(AppTab.shared)

            LocalLibraryTabView(model: model)
                .tabItem {
                    Label("本地视频", systemImage: "arrow.down.circle")
                }
                .badge(model.activeDownloadBadgeCount)
                .tag(AppTab.local)
        }
        .tint(brandTint)
        .task {
            model.restore()
            if !model.hasPairing && model.localVideos.isEmpty {
                showPairingSheet = true
            }
        }
        .sheet(isPresented: $showPairingSheet) {
            PairingSheetView(model: model)
        }
        .fullScreenCover(isPresented: $model.isPresentingPlayer, onDismiss: {
            model.closePlayer()
        }) {
            if let playback = model.activePlayback {
                let currentRemotePath: [String]? = {
                    if case .remote(let path, _) = model.currentPlayingItem { return path }
                    return nil
                }()
                let currentDownloadTask = currentRemotePath.flatMap { model.downloadTask(forPath: $0) }
                CinemaPlayerView(
                    playback: playback,
                    transferRate: model.transferRate,
                    errorMessage: model.playerErrorMessage,
                    canGoPrevious: model.canPlayPrevious,
                    canGoNext: model.canPlayNext,
                    isAlreadyDownloaded: model.localDownloadedNames.contains(playback.filename),
                    isDownloadingCurrent: currentDownloadTask != nil,
                    onPrevious: { model.playPreviousInPlaylist() },
                    onNext: { model.playNextInPlaylist() },
                    onDownload: { model.enqueueCurrentPlayingRemoteVideo() },
                    onRetry: { model.retryCurrentPlayback() },
                    onClose: { model.closePlayer() }
                )
            } else {
                ZStack {
                    Color.black.ignoresSafeArea()
                    VStack(spacing: 14) {
                        if let error = model.playerErrorMessage {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.largeTitle)
                                .foregroundStyle(.orange)
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                            HStack(spacing: 12) {
                                Button("重试") { model.retryCurrentPlayback() }
                                    .buttonStyle(.borderedProminent)
                                Button("关闭") { model.closePlayer() }
                                    .buttonStyle(.bordered)
                                    .tint(.white)
                            }
                        } else {
                            ProgressView()
                                .tint(.white)
                        }
                    }
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                model.handleSceneBackground()
            case .active:
                model.handleSceneForeground()
            default:
                break
            }
        }
    }
}

// MARK: - Tab 1: 共享媒体页

private struct SharedLibraryTabView: View {
    @ObservedObject var model: BrowserModel
    @Binding var showPairingSheet: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !model.breadcrumbs.isEmpty {
                    breadcrumbBar
                }

                if let error = model.errorMessage, model.hasPairing {
                    HStack(spacing: 10) {
                        Image(systemName: "wifi.exclamationmark")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer()
                        Button("重试") {
                            model.loadDirectory(forceNetwork: true)
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color(.secondarySystemGroupedBackground))
                }

                contentBody
            }
            .navigationTitle(model.hasPairing ? model.currentFolderTitle : "共享媒体")
            .navigationBarTitleDisplayMode(.large)
            .searchable(
                text: $model.sharedSearchText,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "搜索当前文件夹中的视频"
            )
            .toolbar {
                if !model.breadcrumbs.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            model.navigateToBreadcrumb(depth: max(0, model.breadcrumbs.count - 1))
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left")
                                    .font(.body.weight(.semibold))
                                Text("上一级")
                            }
                        }
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showPairingSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(model.isConnected ? Color.green : (model.hasPairing ? Color.orange : Color.gray))
                                .frame(width: 8, height: 8)
                            Text(model.hasPairing ? model.status : "配对 Mac")
                                .font(.subheadline.weight(.medium))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(.secondarySystemFill), in: Capsule())
                    }
                }
            }
        }
    }

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button {
                    model.navigateToBreadcrumb(depth: 0)
                } label: {
                    Label(model.rootName, systemImage: "externaldrive.connected.to.line.below")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                }
                .buttonStyle(.plain)

                ForEach(Array(model.breadcrumbs.enumerated()), id: \.offset) { index, crumb in
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    Button {
                        model.navigateToBreadcrumb(depth: index + 1)
                    } label: {
                        Text(crumb)
                            .font(.caption.weight(index == model.breadcrumbs.count - 1 ? .semibold : .regular))
                            .foregroundStyle(index == model.breadcrumbs.count - 1 ? .primary : .secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                index == model.breadcrumbs.count - 1
                                    ? Color.accentColor.opacity(0.14)
                                    : Color(.tertiarySystemFill),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(Color(.systemBackground))
        .overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder
    private var contentBody: some View {
        if !model.hasPairing {
            ContentUnavailableView {
                Label("尚未绑定 Mac", systemImage: "laptopcomputer.and.iphone")
            } description: {
                Text("将 Mac 与 iPhone 连接到同一 Wi-Fi，在 Mac 打开“近映”并扫描二维码即可直接播放原画视频。")
            } actions: {
                Button("扫码连接 Mac") {
                    showPairingSheet = true
                }
                .buttonStyle(.borderedProminent)
            }
        } else if model.isLoadingDirectory && model.entries.isEmpty {
            VStack(spacing: 12) {
                Spacer()
                ProgressView()
                Text("正在读取视频目录…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else if model.filteredSharedEntries.isEmpty {
            ContentUnavailableView(
                model.sharedSearchText.isEmpty ? "此目录暂无视频" : "未找到匹配条目",
                systemImage: model.sharedSearchText.isEmpty ? "film.stack" : "magnifyingglass",
                description: Text(model.sharedSearchText.isEmpty ? "可下拉刷新，或在 Mac 端添加视频文件。" : "请尝试其他搜索关键词。")
            )
        } else {
            List {
                ForEach(model.filteredSharedEntries) { entry in
                    SharedEntryRow(
                        entry: entry,
                        isDownloaded: !entry.isDirectory && model.localDownloadedNames.contains(entry.name),
                        downloadTask: entry.isDirectory ? nil : model.downloadTask(forPath: model.entriesPath + [entry.name]),
                        onOpen: { model.openSharedEntry(entry) },
                        onDownload: {
                            model.enqueueDownload(
                                name: entry.name,
                                pathComponents: model.entriesPath + [entry.name],
                                knownSize: entry.size
                            )
                        },
                        onPauseDownload: { id in model.pauseDownload(id: id) },
                        onResumeDownload: { id in model.resumeDownload(id: id) },
                        onCancelDownload: { id in model.cancelDownload(id: id) }
                    )
                }
            }
            .listStyle(.plain)
            .refreshable {
                await model.refreshCurrentDirectory()
            }
        }
    }
}

private struct SharedEntryRow: View {
    let entry: DirectoryEntry
    let isDownloaded: Bool
    let downloadTask: DownloadTaskRecord?
    let onOpen: () -> Void
    let onDownload: () -> Void
    let onPauseDownload: (UUID) -> Void
    let onResumeDownload: (UUID) -> Void
    let onCancelDownload: (UUID) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    iconBadge

                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.name)
                            .font(.body.weight(entry.isDirectory ? .medium : .regular))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if !entry.isDirectory {
                            HStack(spacing: 6) {
                                Text(VideoCatalog.formatBadge(for: entry.name))
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 4))

                                if let size = entry.size {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                if let task = downloadTask {
                                    Text(statusLabel(for: task))
                                        .font(.caption)
                                        .foregroundStyle(Color.accentColor)
                                } else if isDownloaded {
                                    Text("已离线保存")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                }
                            }
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if entry.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            } else {
                trailingVideoAction
            }
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !entry.isDirectory && !isDownloaded && downloadTask == nil {
                Button {
                    onDownload()
                } label: {
                    Label("缓存到本地", systemImage: "arrow.down.to.line")
                }
                .tint(.accentColor)
            }
        }
        .contextMenu {
            Button {
                onOpen()
            } label: {
                Label(entry.isDirectory ? "打开文件夹" : "立即播放", systemImage: entry.isDirectory ? "folder" : "play.fill")
            }
            if !entry.isDirectory && !isDownloaded && downloadTask == nil {
                Button {
                    onDownload()
                } label: {
                    Label("缓存到本地", systemImage: "arrow.down.circle")
                }
            }
        }
    }

    private var iconBadge: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .fill(entry.isDirectory ? Color.accentColor.opacity(0.14) : Color(.secondarySystemFill))
                .frame(width: 42, height: 42)
            Image(systemName: entry.isDirectory ? "folder.fill" : "play.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(entry.isDirectory ? Color.accentColor : .primary)
        }
    }

    @ViewBuilder
    private var trailingVideoAction: some View {
        if let task = downloadTask {
            Menu {
                if task.state == .downloading || task.state == .queued {
                    Button {
                        onPauseDownload(task.id)
                    } label: {
                        Label("暂停下载", systemImage: "pause.circle")
                    }
                } else {
                    Button {
                        onResumeDownload(task.id)
                    } label: {
                        Label("继续下载", systemImage: "play.circle")
                    }
                }
                Button(role: .destructive) {
                    onCancelDownload(task.id)
                } label: {
                    Label("取消下载", systemImage: "trash")
                }
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color(.tertiarySystemFill), lineWidth: 2.5)
                        .frame(width: 28, height: 28)
                    Circle()
                        .trim(from: 0, to: max(0.06, task.fraction))
                        .stroke(task.state == .failed ? Color.orange : Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 28, height: 28)
                    Image(systemName: task.state == .paused ? "pause.fill" : (task.state == .failed ? "exclamationmark" : "arrow.down"))
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(task.state == .failed ? .orange : Color.accentColor)
                }
            }
        } else if isDownloaded {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.green)
                .accessibilityLabel("已下载到本地")
        } else {
            Button(action: onDownload) {
                Image(systemName: "arrow.down.circle")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("下载到本地")
        }
    }

    private func statusLabel(for task: DownloadTaskRecord) -> String {
        let pct = Int((task.fraction * 100).rounded())
        return switch task.state {
        case .queued: "排队中"
        case .downloading: "下载中 \(pct)%"
        case .paused: "已暂停 \(pct)%"
        case .failed: "可续传 \(pct)%"
        }
    }
}

// MARK: - Tab 2: 本地视频与下载队列页

private struct LocalLibraryTabView: View {
    @ObservedObject var model: BrowserModel

    var body: some View {
        NavigationStack {
            Group {
                if model.downloadTasks.isEmpty && model.localVideos.isEmpty {
                    ContentUnavailableView(
                        "暂无离线视频",
                        systemImage: "arrow.down.doc",
                        description: Text("在“共享媒体”中点视频右侧的下载按钮，即可将原视频保存到手机离线观看。")
                    )
                } else {
                    List {
                        if !model.downloadTasks.isEmpty {
                            Section("下载队列（支持断点续传）") {
                                ForEach(model.downloadTasks) { task in
                                    DownloadTaskRow(
                                        task: task,
                                        onPause: { model.pauseDownload(id: task.id) },
                                        onResume: { model.resumeDownload(id: task.id) },
                                        onCancel: { model.cancelDownload(id: task.id) }
                                    )
                                }
                            }
                        }

                        Section {
                            if model.filteredLocalVideos.isEmpty {
                                Text(model.localSearchText.isEmpty ? "暂无已完成的本地视频" : "没有匹配的本地视频")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .padding(.vertical, 8)
                            } else {
                                ForEach(model.filteredLocalVideos) { item in
                                    LocalVideoRow(
                                        item: item,
                                        onPlay: { model.openLocalVideo(item) },
                                        onDelete: { model.deleteLocalVideo(item) }
                                    )
                                }
                            }
                        } header: {
                            Text("已保存视频（\(model.localVideos.count)）")
                        } footer: {
                            storageFooter
                        }
                    }
                    .listStyle(.insetGrouped)
                    .refreshable {
                        model.reloadLocalVideos()
                    }
                }
            }
            .navigationTitle("本地视频")
            .searchable(
                text: $model.localSearchText,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "搜索已下载的本地视频"
            )
        }
    }

    private var storageFooter: some View {
        let used = ByteCountFormatter.string(fromByteCount: model.totalLocalBytes, countStyle: .file)
        if let avail = model.availableDiskBytes {
            let free = ByteCountFormatter.string(fromByteCount: avail, countStyle: .file)
            return Text("已占用 \(used) · 手机剩余可用空间 \(free)。文件同时可在系统“文件”App 的“近映 iOS”目录中查看。")
        }
        return Text("已占用 \(used)。")
    }
}

private struct DownloadTaskRow: View {
    let task: DownloadTaskRecord
    let onPause: () -> Void
    let onResume: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                Text(task.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                Spacer(minLength: 8)
                HStack(spacing: 12) {
                    if task.state == .downloading || task.state == .queued {
                        Button(action: onPause) {
                            Image(systemName: "pause.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button(action: onResume) {
                            Image(systemName: "arrow.clockwise.circle.fill")
                                .font(.title3)
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                    }

                    Button(role: .destructive, action: onCancel) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.red.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                }
            }

            ProgressView(value: task.fraction)
                .tint(task.state == .failed ? .orange : .accentColor)

            HStack {
                Text(progressSizeText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text(stateStatusText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(task.state == .failed ? .orange : .secondary)
            }

            if let err = task.errorDescription, task.state == .failed {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
    }

    private var progressSizeText: String {
        let written = ByteCountFormatter.string(fromByteCount: task.bytesWritten, countStyle: .file)
        if let total = task.expectedBytes, total > 0 {
            let all = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            return "\(written) / \(all)"
        }
        return written
    }

    private var stateStatusText: String {
        let pct = Int((task.fraction * 100).rounded())
        switch task.state {
        case .queued:
            return "等待下载"
        case .downloading:
            let speed = ByteCountFormatter.string(fromByteCount: Int64(max(0, task.bytesPerSecond)), countStyle: .file)
            return "\(speed)/s · \(pct)%"
        case .paused:
            return "已暂停 · \(pct)%"
        case .failed:
            return "网络中断，点右侧按钮续传"
        }
    }
}

private struct LocalVideoRow: View {
    let item: LocalVideoItem
    let onPlay: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlay) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.accentColor.opacity(0.14))
                            .frame(width: 42, height: 42)
                        Image(systemName: "play.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        HStack(spacing: 6) {
                            Text(VideoCatalog.formatBadge(for: item.name))
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 4))

                            Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Text("·")
                                .font(.caption)
                                .foregroundStyle(.tertiary)

                            Text(item.modifiedAt.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            ShareLink(item: item.url) {
                Image(systemName: "square.and.arrow.up")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 3)
        .swipeActions(edge: .trailing) {
            Button("删除", systemImage: "trash", role: .destructive, action: onDelete)
        }
        .contextMenu {
            Button(action: onPlay) {
                Label("离线播放", systemImage: "play.fill")
            }
            ShareLink(item: item.url) {
                Label("导出或分享", systemImage: "square.and.arrow.up")
            }
            Divider()
            Button(role: .destructive, action: onDelete) {
                Label("删除本地文件", systemImage: "trash")
            }
        }
    }
}

// MARK: - 配对与连接管理弹窗

private struct PairingSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: BrowserModel
    @State private var showScanner = false
    @State private var scannerError: String?

    var body: some View {
        NavigationStack {
            Form {
                if model.hasPairing {
                    Section("当前绑定状态") {
                        HStack {
                            Label(model.rootName, systemImage: "desktopcomputer")
                            Spacer()
                            Text(model.isConnected ? "在线" : model.status)
                                .font(.subheadline)
                                .foregroundStyle(model.isConnected ? .green : .orange)
                        }
                        Button("立即刷新连接") {
                            Task {
                                await model.refreshCurrentDirectory()
                                if model.isConnected { dismiss() }
                            }
                        }
                        Button("解除当前 Mac 绑定", role: .destructive) {
                            model.unpairCurrentMac()
                        }
                    }
                }

                Section(model.hasPairing ? "更换或重新配对" : "扫码配对（推荐）") {
                    Button {
                        scannerError = nil
                        showScanner = true
                    } label: {
                        Label("扫描 Mac 上的二维码", systemImage: "qrcode.viewfinder")
                            .font(.body.weight(.medium))
                    }
                }

                Section("手动粘贴配对码") {
                    TextField("粘贴 NV2:... 配对码", text: $model.payloadText, axis: .vertical)
                        .lineLimit(3...6)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.footnote, design: .monospaced))

                    Button {
                        Task {
                            if await model.connect() {
                                dismiss()
                            }
                        }
                    } label: {
                        if model.isConnecting {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("正在建立加密连接…")
                            }
                        } else {
                            Text("连接并绑定")
                        }
                    }
                    .disabled(model.isConnecting || model.payloadText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let error = model.pairingErrorMessage {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Text("请确保 Mac 与 iPhone 连接同一个路由器的 Wi-Fi。一对一绑定完成后，密钥安全保存在手机钥匙串中，后续打开应用将自动重连。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("连接 Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .navigationDestination(isPresented: $showScanner) {
                ZStack(alignment: .bottom) {
                    PairingScannerView { result in
                        switch result {
                        case .success(let code):
                            model.payloadText = code
                            showScanner = false
                            Task {
                                if await model.connect(with: code) {
                                    dismiss()
                                }
                            }
                        case .failure(let error):
                            scannerError = error.localizedDescription
                        }
                    }
                    .ignoresSafeArea()

                    VStack(spacing: 8) {
                        if let scannerError {
                            Text(scannerError)
                                .font(.footnote)
                                .foregroundStyle(.white)
                                .padding(12)
                                .frame(maxWidth: .infinity)
                                .background(.red.opacity(0.88), in: RoundedRectangle(cornerRadius: 12))
                        }
                        Text("将 Mac 窗口中的完整二维码放入取景框内即可自动识别")
                            .font(.footnote)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                            .environment(\.colorScheme, .dark)
                    }
                    .padding(16)
                }
                .navigationTitle("扫描二维码")
                .navigationBarTitleDisplayMode(.inline)
            }
        }
    }
}
