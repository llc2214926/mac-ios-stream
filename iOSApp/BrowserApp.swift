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
    var sourceKey: String? = nil

    var id: String { name }
}

private enum LocalVideoStore {
    private struct Ownership: Codable {
        let token: String
        let names: [String]
        let sourceKey: String?
    }

    private struct Manifest: Codable {
        let version: Int
        var videos: [String: Ownership]
    }

    private typealias MovedFile = (source: URL, destination: URL)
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
        // 文件名可能被用户修改或复用；清单不可读时仍展示所有本地视频。
        var sourcesByToken: [String: String] = [:]
        if let manifest = try? readManifest() {
            for owner in manifest.videos.values { sourcesByToken[owner.token] = owner.sourceKey }
        }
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
                modifiedAt: values.contentModificationDate ?? .distantPast,
                sourceKey: sourcesByToken.isEmpty ? nil : ownerToken(at: url).flatMap { sourcesByToken[$0] }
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
        let manifest = try readManifest()
        guard let ownership = resolveOwnership(of: video, in: manifest) else { return [] }
        let directory = video.deletingLastPathComponent()
        return ownership.names.filter { subtitle in
            guard VideoCatalog.isSubtitle(subtitle) else { return false }
            let url = directory.appendingPathComponent(subtitle, isDirectory: false)
            return isRegularFile(url, maximumSize: SubtitleCatalog.maximumFileBytes) && ownerToken(at: url) == ownership.token
        }
    }

    static func validateSubtitleNames(_ names: [String], for videoName: String) throws {
        guard VideoCatalog.isVideo(videoName) else { throw LocalVideoError.invalidName }
        var destinations = Set<String>()
        for name in names {
            guard let target = VideoCatalog.renamedSubtitleName(name, matching: videoName, as: videoName) else {
                throw LocalVideoError.invalidName
            }
            // 同一组字幕共用视频前缀，给视频追加序号无法消除组内重名。
            let key = target.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            guard destinations.insert(key).inserted else { throw LocalVideoError.subtitleNameConflict }
        }
    }

    static func bundleDestinations(videoName: String, subtitleNames: [String]) throws -> (video: URL, subtitles: [String: URL]) {
        try validateSubtitleNames(subtitleNames, for: videoName)
        let directory = try directory()
        let source = URL(fileURLWithPath: videoName)
        let base = source.deletingPathExtension().lastPathComponent
        let ext = source.pathExtension
        var candidate = videoName
        var suffix = 2
        while true {
            let videoURL = directory.appendingPathComponent(candidate, isDirectory: false)
            if !FileManager.default.fileExists(atPath: videoURL.path) {
                var subtitles: [String: URL] = [:]
                for name in subtitleNames {
                    guard let target = VideoCatalog.renamedSubtitleName(name, matching: videoName, as: candidate) else {
                        throw LocalVideoError.invalidName
                    }
                    subtitles[name] = directory.appendingPathComponent(target, isDirectory: false)
                }
                if subtitles.values.allSatisfy({ !FileManager.default.fileExists(atPath: $0.path) }) {
                    return (videoURL, subtitles)
                }
            }
            candidate = "\(base) (\(suffix)).\(ext)"
            suffix += 1
        }
    }

    static func installDownloadedBundle(
        videoPart: URL, videoName: String, stagedSubtitles: [String: URL], sourceKey: String? = nil
    ) throws -> URL {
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
        var moved: [MovedFile] = []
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
            if sourceKey != nil || !stagedSubtitles.isEmpty {
                try setOwnerToken(token, at: bundle.video)
                for subtitle in bundle.subtitles.values { try setOwnerToken(token, at: subtitle) }
                var manifest = try readManifest()
                let name = bundle.video.lastPathComponent
                if manifest.videos[name] != nil {
                    try reindexRenamedVideos(in: &manifest, directory: bundle.video.deletingLastPathComponent())
                }
                manifest.videos[name] = Ownership(
                    token: token,
                    names: bundle.subtitles.values.map(\.lastPathComponent).sorted(),
                    sourceKey: sourceKey
                )
                try writeManifest(manifest)
            }
            return bundle.video
        } catch {
            try rollback(moved)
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
        let ownership = resolveOwnership(of: video, in: manifest)
        let companions = (ownership?.names ?? []).filter { subtitle in
            guard VideoCatalog.isSubtitle(subtitle) else { return false }
            let url = directory.appendingPathComponent(subtitle, isDirectory: false)
            return isRegularFile(url, maximumSize: nil) && ownership.map { ownerToken(at: url) == $0.token } == true
        }
        let quarantine = directory.appendingPathComponent(".nearview-remove-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var moved: [MovedFile] = []
        do {
            let videoTarget = quarantine.appendingPathComponent(name, isDirectory: false)
            try FileManager.default.moveItem(at: video, to: videoTarget)
            moved.append((video, videoTarget))
            guard isRegularFile(videoTarget, maximumSize: nil),
                  ownership == nil || ownerToken(at: videoTarget) == ownership?.token else {
                throw LocalVideoError.unavailable
            }
            for subtitle in companions {
                let source = directory.appendingPathComponent(subtitle, isDirectory: false)
                let target = quarantine.appendingPathComponent(subtitle, isDirectory: false)
                try FileManager.default.moveItem(at: source, to: target)
                moved.append((source, target))
                guard isRegularFile(target, maximumSize: nil), ownerToken(at: target) == ownership?.token else {
                    throw LocalVideoError.unavailable
                }
            }
            if let ownership {
                manifest.videos = manifest.videos.filter { $0.value.token != ownership.token }
                try writeManifest(manifest)
            }
        } catch {
            try rollback(moved, quarantine: quarantine)
            throw error
        }

        // 清单提交后只清除本次移入的文件，不递归删除隔离区中的其他内容。
        for item in moved {
            guard unlink(item.destination.path) == 0 else { throw LocalVideoError.recoveryRequired(quarantine.path) }
        }
        guard rmdir(quarantine.path) == 0 else { throw LocalVideoError.recoveryRequired(quarantine.path) }
    }

    private static func rollback(_ moved: [MovedFile], quarantine: URL? = nil) throws {
        var retained: [String] = []
        for item in moved.reversed() {
            do {
                try FileManager.default.moveItem(at: item.destination, to: item.source)
            } catch {
                retained.append(item.destination.path)
            }
        }
        if let quarantine {
            guard retained.isEmpty, rmdir(quarantine.path) == 0 else {
                throw LocalVideoError.recoveryRequired(quarantine.path)
            }
        } else if !retained.isEmpty {
            throw LocalVideoError.recoveryRequired(retained.joined(separator: "\n"))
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

    private static func resolveOwnership(of video: URL, in manifest: Manifest) -> Ownership? {
        guard let token = ownerToken(at: video) else { return nil }
        if let current = manifest.videos[video.lastPathComponent], current.token == token { return current }
        return manifest.videos.values.first { $0.token == token }
    }

    // 只有新下载复用清单中的旧文件名时才需要重新索引。先收集再更新，避免互换文件名时覆盖记录。
    private static func reindexRenamedVideos(in manifest: inout Manifest, directory: URL) throws {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var namesByToken: [String: String] = [:]
        for file in files where VideoCatalog.isVideo(file.lastPathComponent) {
            if let token = ownerToken(at: file) { namesByToken[token] = file.lastPathComponent }
        }
        let previous = manifest.videos
        manifest.videos = previous.filter { namesByToken[$0.value.token] == nil }
        for owner in previous.values {
            if let name = namesByToken[owner.token] { manifest.videos[name] = owner }
        }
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
              Set(manifest.videos.values.map(\.token)).count == manifest.videos.count,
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
    var sourceID: String? = nil

    var relativeKey: String { pathComponents.joined(separator: "/") }
    var sourceKey: String? { sourceID.map { $0 + "/" + relativeKey } }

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

    @Published private(set) var entriesPath: [String] = []
    @Published private(set) var downloadStorageError: String?
    @Published var localFileError: String?
    @Published private var serverStatus: SharedServerStatus?
    private var directoryCache: [String: [DirectoryEntry]] = [:]
    private var downloadedSourceKeys = Set<String>()
    private var didRestoreDownloads = false

    private let sessionPool = PinnedSessionPool(requestTimeout: 4.5, resourceTimeout: 12)
    private var payload: PairingPayload?
    private var activeSourceID: String? {
        guard let payload, let serverStatus else { return nil }
        let root = serverStatus.rootID.map { "id:\($0)" } ?? "name:\(serverStatus.rootName)"
        return payload.serviceID + ":" + root
    }
    private var directoryTask: Task<Void, Never>?
    private var directoryRequestID = UUID()
    private var heartbeatTask: Task<Void, Never>?
    private var playbackID = UUID()
    private var connectionID = UUID()
    private var didRestore = false
    private var directoryNeedsRetry = false

    // 同一任务每次续传都有不同的轮次，旧回调不能改动新轮次。
    private struct DownloadRun: Equatable, Sendable {
        let taskID: UUID
        let attempt = UUID()
    }
    private var runningDownload: DownloadRun?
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

    func isDownloaded(path: [String]) -> Bool {
        guard let activeSourceID else { return false }
        return downloadedSourceKeys.contains(activeSourceID + "/" + path.joined(separator: "/"))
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
            let (data, endpoint, _) = try await requestRemote(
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
        serverStatus = nil
        if case .remote = currentPlayingItem { closePlayer() }
        if let run = runningDownload { pauseDownload(id: run.taskID) }
        payload = connected
        payloadText = ""
        pairingErrorMessage = nil
        rootName = connected.rootName
        hasPairing = true
        isConnected = false
        status = "正在连接 Mac"
        breadcrumbs = []
        entries = []
        entriesPath = []
        directoryCache.removeAll()
        NearviewDiagnosticLog.info("browser", "Activated profile endpoint=\(connected.host):\(connected.port) root=\(connected.rootName)")
        loadDirectory(forceNetwork: true)
        startHeartbeat()
    }

    private func requestRemote(
        _ candidate: PairingPayload,
        url: (PairingPayload) -> URL?,
        method: String = "GET",
        body: Data? = nil,
        maximumBytes: Int = 16_384,
        expectedRootID: String? = nil
    ) async throws -> (Data, PairingPayload, HTTPURLResponse) {
        func send(_ endpoint: PairingPayload) async throws -> (Data, PairingPayload, HTTPURLResponse) {
            let (data, response) = try await performHTTP(endpoint, url: url(endpoint), method: method, body: body,
                                                        maximumBytes: maximumBytes, expectedRootID: expectedRootID)
            return (data, endpoint, response)
        }
        do {
            return try await send(candidate)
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
                return try await send(discovered)
            }
            // 若 mDNS 组播被路由器限流，但原单播地址仅因旧半开连接复位 (-1005) 失败，使用重置后的新连接快速重试一次
            if nsErr.code == NSURLErrorNetworkConnectionLost {
                try Task.checkCancellation()
                return try await send(candidate)
            }
            throw error
        }
    }

    private func performHTTP(
        _ candidate: PairingPayload,
        url: URL?,
        method: String,
        body: Data?,
        maximumBytes: Int,
        expectedRootID: String?
    ) async throws -> (Data, HTTPURLResponse) {
        guard let url else { throw BrowserError.invalidPairing }
        let session = sessionPool.session(for: candidate)
        var request = URLRequest(url: url)
        request.setValue(expectedRootID, forHTTPHeaderField: SharedServerStatus.rootHeader)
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
        return (data, http)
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
        entries = directoryCache[targetPath.joined(separator: "/")] ?? []
        loadDirectory(forceNetwork: forceNetwork)
    }

    func refreshCurrentDirectory() async {
        loadDirectory(forceNetwork: true)
        await directoryTask?.value
    }

    func loadDirectory(forceNetwork: Bool = false) {
        // 即使命中缓存，也必须同步作废上一次导航或手动下拉刷新。
        directoryTask?.cancel()
        directoryTask = nil
        let requestID = UUID()
        directoryRequestID = requestID
        let path = breadcrumbs
        directoryNeedsRetry = false
        isLoadingDirectory = false
        errorMessage = nil
        guard let candidate = payload else { return }
        if !forceNetwork, let cached = directoryCache[path.joined(separator: "/")] {
            entries = cached
            entriesPath = path
            return
        }
        isLoadingDirectory = true
        directoryTask = Task { [weak self] in
            guard !Task.isCancelled, let self, self.directoryRequestID == requestID else { return }
            await self.performDirectoryLoad(path: path, candidate: candidate, requestID: requestID)
        }
    }

    private func performDirectoryLoad(path: [String], candidate: PairingPayload, requestID: UUID) async {
        let id = connectionID
        let cacheKey = path.joined(separator: "/")
        let startTime = ProcessInfo.processInfo.systemUptime
        defer {
            if connectionID == id, directoryRequestID == requestID {
                isLoadingDirectory = false
            }
        }

        do {
            var pageStatus: SharedServerStatus?
            let (allEntries, endpoint) = try await VideoCatalog.loadDirectory(
                path: path,
                profile: candidate
            ) { profile, offset in
                do {
                    let (data, resolved, response) = try await self.requestRemote(
                        profile,
                        url: { VideoCatalog.url(payload: $0, components: path, offset: offset) },
                        maximumBytes: VideoCatalog.maximumBytes
                    )
                    let metadata = try response.value(forHTTPHeaderField: SharedServerStatus.catalogHeader).map { encoded in
                        guard let bytes = Data(base64Encoded: encoded) else { throw BrowserError.invalidResponse }
                        return try JSONDecoder().decode(SharedServerStatus.self, from: bytes)
                    }
                    if offset == 0 { pageStatus = metadata }
                    else if pageStatus != metadata { throw VideoCatalog.DirectoryReadFailure.changed }
                    return (data, resolved)
                } catch BrowserError.http(404) where offset > 0 {
                    throw VideoCatalog.DirectoryReadFailure.changed
                }
            }
            try Task.checkCancellation()
            guard connectionID == id, directoryRequestID == requestID, breadcrumbs == path else { return }
            if let pageStatus {
                let rootChanged = try acceptStatus(pageStatus, endpoint: endpoint, replacing: candidate)
                if rootChanged && !path.isEmpty {
                    switchToDirectory([], forceNetwork: true)
                    return
                }
            } else {
                try rememberEndpoint(endpoint, replacing: candidate)
            }
            // 新版 Mac 已按文件夹优先、自然文件名排序；旧版没有随页版本，不复用它的缓存。
            let sorted = pageStatus != nil ? allEntries : allEntries.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            entries = sorted
            entriesPath = path
            if let pageStatus, pageStatus.catalogRevision > 0 { directoryCache[cacheKey] = sorted }
            isConnected = true
            status = "已连接"
            errorMessage = nil
            let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - startTime) * 1_000)
            NearviewDiagnosticLog.info("browser", "Catalog loaded path=/\(cacheKey) items=\(sorted.count) ms=\(elapsedMs)")
            if serverStatus == nil {
                Task { try? await pollStatusOnce(endpoint, id: id) }
            } else {
                pumpDownloadQueue()
            }
        } catch {
            guard !Task.isCancelled, connectionID == id, directoryRequestID == requestID, breadcrumbs == path else { return }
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
                    switchToDirectory(Array(path.dropLast()), forceNetwork: true)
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

    private func acceptStatus(_ server: SharedServerStatus, endpoint: PairingPayload, replacing candidate: PairingPayload) throws -> Bool {
        let previousSource = activeSourceID
        let rootChanged = rootName != server.rootName || (serverStatus != nil && serverStatus?.rootID != server.rootID)
        try rememberEndpoint(endpoint.endpoint(host: endpoint.host, port: endpoint.port, rootName: server.rootName), replacing: candidate)
        if serverStatus != server {
            directoryCache.removeAll()
            serverStatus = server
        }
        if previousSource != activeSourceID {
            if case .remote = currentPlayingItem { closePlayer() }
            pauseDownloadsFromOtherSources()
        }
        return rootChanged
    }

    private func pollStatusOnce(_ candidate: PairingPayload, id: UUID) async throws {
        guard connectionID == id else { return }
        let previous = serverStatus
        let (data, endpoint, _) = try await requestRemote(
            candidate,
            url: { $0.url(pathComponents: ["__nearview_status"]) }
        )
        let server = try JSONDecoder().decode(SharedServerStatus.self, from: data)
        try Task.checkCancellation()
        // 请求期间若已收到别的目录快照，不用迟到的心跳覆盖它。
        guard connectionID == id, serverStatus == previous else { return }
        let rootChanged = try acceptStatus(server, endpoint: endpoint, replacing: candidate)
        let reconnecting = !isConnected
        isConnected = true
        status = "已连接"
        if rootChanged {
            switchToDirectory([], forceNetwork: true)
        } else if previous != server || (!isLoadingDirectory && (directoryNeedsRetry || reconnecting)) {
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
        activePlayback?.handleSceneForeground()
        reloadLocalVideos()
        suspendedDownloadsForBackground = false
        if let candidate = payload {
            let id = connectionID
            // 先确认当前共享来源，再唤醒后台暂停的队列。
            Task { try? await pollStatusOnce(candidate, id: id) }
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
            let videos = try LocalVideoStore.items()
            downloadedSourceKeys = Set(videos.compactMap(\.sourceKey))
            localVideos = videos
        } catch {
            localFileError = BrowserDiagnostics.failureMessage(error)
            logFailure(error, operation: "list local videos")
        }
    }

    func deleteLocalVideo(_ item: LocalVideoItem) {
        if let current = currentPlayingItem, case .local(let active) = current, active.id == item.id {
            closePlayer()
        }
        do {
            try LocalVideoStore.remove(named: item.name)
        } catch {
            logFailure(error, operation: "delete local video")
            localFileError = BrowserDiagnostics.failureMessage(error)
        }
        reloadLocalVideos()
    }

    func downloadTask(forPath pathComponents: [String]) -> DownloadTaskRecord? {
        guard let activeSourceID else { return nil }
        return downloadTasks.first { $0.sourceID == activeSourceID && $0.pathComponents == pathComponents }
    }

    func enqueueDownload(name: String, pathComponents: [String], knownSize: UInt64? = nil) {
        guard let activeSourceID else {
            errorMessage = "正在确认 Mac 的共享文件夹，请稍后重试。"
            return
        }
        guard didRestoreDownloads, downloadStorageError == nil else {
            errorMessage = downloadStorageError
            return
        }
        guard !isDownloaded(path: pathComponents) else { return }
        if let task = downloadTask(forPath: pathComponents) {
            if task.state == .paused || task.state == .failed { resumeDownload(id: task.id) }
            return
        }

        if let knownSize, let available = LocalVideoStore.availableDiskBytes(),
           Int64(clamping: knownSize) > available - 64 * 1_024 * 1_024 {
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
            errorDescription: nil,
            sourceID: activeSourceID
        )
        downloadTasks.append(record)
        if persistDownloads() { pumpDownloadQueue() }
    }

    func enqueueCurrentPlayingRemoteVideo() {
        guard let item = currentPlayingItem, case .remote(let pathComponents, let name) = item else { return }
        enqueueDownload(name: name, pathComponents: pathComponents)
    }

    func pauseDownload(id: UUID) {
        guard let index = downloadTasks.firstIndex(where: { $0.id == id }) else { return }
        downloadTasks[index].state = .paused
        downloadTasks[index].bytesPerSecond = 0
        if runningDownload?.taskID == id { runningDownloadSwiftTask?.cancel() }
        persistDownloads()
    }

    private func pauseDownloadsFromOtherSources() {
        guard let activeSourceID else { return }
        var changed = false
        for index in downloadTasks.indices {
            let task = downloadTasks[index]
            guard task.sourceID != activeSourceID, task.state == .queued || task.state == .downloading else { continue }
            if runningDownload?.taskID == task.id { runningDownloadSwiftTask?.cancel() }
            downloadTasks[index].state = .paused
            downloadTasks[index].bytesPerSecond = 0
            downloadTasks[index].errorDescription = PinnedDownloadError.differentSource.localizedDescription
            changed = true
        }
        if changed { persistDownloads() }
    }

    func resumeDownload(id: UUID) {
        guard let index = downloadTasks.firstIndex(where: { $0.id == id }) else { return }
        let task = downloadTasks[index]
        guard task.state == .paused || task.state == .failed else { return }
        guard let activeSourceID, task.sourceID == nil || task.sourceID == activeSourceID else {
            localFileError = PinnedDownloadError.differentSource.localizedDescription
            return
        }
        if task.bytesWritten > 0, task.validator == nil {
            localFileError = PinnedDownloadError.unverifiedPartial.localizedDescription
            return
        }
        if task.sourceID == nil, downloadTask(forPath: task.pathComponents) != nil {
            localFileError = "当前共享中已存在同路径的下载任务。"
            return
        }
        downloadTasks[index].sourceID = activeSourceID
        downloadTasks[index].state = .queued
        downloadTasks[index].errorDescription = nil
        if persistDownloads() { pumpDownloadQueue() }
    }

    func cancelDownload(id: UUID) {
        guard let index = downloadTasks.firstIndex(where: { $0.id == id }) else { return }
        let removed = downloadTasks.remove(at: index)
        guard persistDownloads() else {
            downloadTasks.insert(removed, at: index)
            return
        }
        if runningDownload?.taskID == id {
            runningDownloadSwiftTask?.cancel()
        } else {
            LocalVideoStore.removeDownloadArtifacts(for: id)
        }
    }

    private func cancelAllActiveDownloadsOnUnpair() {
        serverStatus = nil
        runningDownloadSwiftTask?.cancel()
        let removed = downloadTasks
        downloadTasks.removeAll()
        if persistDownloads() {
            for task in removed where task.id != runningDownload?.taskID {
                LocalVideoStore.removeDownloadArtifacts(for: task.id)
            }
        }
        endBackgroundDownloadAssertion()
    }

    private func pumpDownloadQueue() {
        guard runningDownload == nil else { return }
        guard !suspendedDownloadsForBackground, didRestoreDownloads, downloadStorageError == nil,
              isConnected, let candidate = payload, let source = activeSourceID,
              let index = downloadTasks.firstIndex(where: { $0.state == .queued && $0.sourceID == source }) else {
            endBackgroundDownloadAssertion()
            return
        }
        downloadTasks[index].state = .downloading
        downloadTasks[index].errorDescription = nil
        guard persistDownloads() else {
            downloadTasks[index].state = .queued
            endBackgroundDownloadAssertion()
            return
        }
        let record = downloadTasks[index]
        let run = DownloadRun(taskID: record.id)
        let rootID = serverStatus?.rootID
        runningDownload = run
        beginBackgroundDownloadAssertion()
        runningDownloadSwiftTask = Task { [weak self] in
            await self?.runSingleDownload(record: record, run: run, initialPayload: candidate, rootID: rootID)
        }
    }

    private func stageSubtitleFiles(
        _ catalog: SubtitleCatalog,
        for record: DownloadTaskRecord,
        using payload: PairingPayload,
        rootID: String?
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
                using: endpoint,
                rootID: rootID
            )
            files[name] = destination
        }
        return files
    }

    private func downloadSubtitleSidecar(
        named name: String,
        pathComponents: [String],
        to destination: URL,
        using payload: PairingPayload,
        rootID: String?
    ) async throws -> PairingPayload {
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw PinnedDownloadError.invalidResponse }
        var endpoint = payload
        var triedBonjour = false
        while true {
            try Task.checkCancellation()
            guard let url = VideoCatalog.subtitleURL(payload: endpoint, videoPath: pathComponents, name: name) else {
                throw BrowserError.invalidPath
            }
            var session = sessionPool.session(for: endpoint)
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue(rootID, forHTTPHeaderField: SharedServerStatus.rootHeader)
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
                try Task.checkCancellation()
                // HEAD 等待期间其他请求可能已更换连接池。
                session = sessionPool.session(for: endpoint)
                let (temporaryURL, response) = try await session.download(for: request)
                defer { try? FileManager.default.removeItem(at: temporaryURL) }
                guard let http = response as? HTTPURLResponse, http.url == url else {
                    throw PinnedDownloadError.invalidResponse
                }
                guard http.statusCode == 200 else { throw PinnedDownloadError.httpStatus(http.statusCode) }
                let attrs = try FileManager.default.attributesOfItem(atPath: temporaryURL.path)
                guard (attrs[.size] as? NSNumber)?.int64Value == expectedSize else {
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

    private func remoteSubtitleCatalog(for record: DownloadTaskRecord, using payload: PairingPayload, rootID: String?) async throws -> (SubtitleCatalog, PairingPayload) {
        let (data, endpoint, _) = try await requestRemote(
            payload,
            url: { candidate in
                candidate.url(
                    pathComponents: ["__nearview_subtitles"],
                    query: [URLQueryItem(name: "path", value: record.relativeKey)]
                )
            },
            maximumBytes: SubtitleCatalog.maximumEncodedBytes,
            expectedRootID: rootID
        )
        let catalog = try SubtitleCatalog.decode(data, videoName: record.name)
        try LocalVideoStore.validateSubtitleNames(catalog.fileNames, for: record.name)
        return (catalog, endpoint)
    }

    private func activeDownloadIndex(_ run: DownloadRun) -> Int? {
        guard runningDownload == run, runningDownloadSwiftTask?.isCancelled == false else { return nil }
        return downloadTasks.firstIndex { $0.id == run.taskID && $0.state == .downloading && $0.sourceID == activeSourceID }
    }

    private func finishDownloadRun(_ run: DownloadRun) {
        guard runningDownload == run else { return }
        // 等旧下载器关闭分片后才允许下一轮打开同一文件。
        runningDownload = nil
        runningDownloadSwiftTask = nil
        if let index = downloadTasks.firstIndex(where: { $0.id == run.taskID }) {
            if downloadTasks[index].state == .downloading { downloadTasks[index].state = .queued }
            downloadTasks[index].bytesPerSecond = 0
            if let path = try? partFileURL(for: run.taskID).path,
               let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let bytes = (attrs[.size] as? NSNumber)?.int64Value {
                downloadTasks[index].bytesWritten = bytes
            }
            persistDownloads()
        } else if persistDownloads() {
            LocalVideoStore.removeDownloadArtifacts(for: run.taskID)
        }
        pumpDownloadQueue()
    }

    private func runSingleDownload(record: DownloadTaskRecord, run: DownloadRun, initialPayload: PairingPayload, rootID: String?) async {
        defer { finishDownloadRun(run) }
        do {
            try Task.checkCancellation()
            guard let sourceKey = record.sourceKey, activeDownloadIndex(run) != nil else { return }
            let partURL = try partFileURL(for: record.id)
            let (catalog, endpoint) = try await remoteSubtitleCatalog(for: record, using: initialPayload, rootID: rootID)
            try Task.checkCancellation()
            guard let originURL = endpoint.url(pathComponents: record.pathComponents) else { throw BrowserError.invalidPath }
            let downloader = PinnedRangeDownload(
                originURL: originURL,
                payload: endpoint,
                partFileURL: partURL,
                initialValidator: record.validator,
                expectedLength: record.expectedBytes,
                expectedRootID: rootID,
                onMetadata: { [weak self] validator, total in
                    guard let self, let index = self.activeDownloadIndex(run) else { throw CancellationError() }
                    guard self.downloadTasks[index].validator != validator || self.downloadTasks[index].expectedBytes != total else { return }
                    self.downloadTasks[index].validator = validator
                    self.downloadTasks[index].expectedBytes = total
                    guard self.persistDownloads() else { throw CocoaError(.fileWriteUnknown) }
                }
            ) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, let index = self.activeDownloadIndex(run) else { return }
                    if let available = LocalVideoStore.availableDiskBytes(),
                       progress.expectedBytes - progress.bytesWritten > available - 32 * 1_024 * 1_024 {
                        self.downloadTasks[index].state = .failed
                        self.downloadTasks[index].errorDescription = PinnedDownloadError.insufficientDiskSpace.localizedDescription
                        self.runningDownloadSwiftTask?.cancel()
                        return
                    }
                    self.downloadTasks[index].bytesWritten = progress.bytesWritten
                    self.downloadTasks[index].bytesPerSecond = progress.bytesPerSecond
                }
            }
            let finalSize = try await downloader.run()
            try Task.checkCancellation()
            let attrs = try FileManager.default.attributesOfItem(atPath: partURL.path)
            guard (attrs[.size] as? NSNumber)?.int64Value == finalSize, finalSize > 0 else {
                throw LocalVideoError.unavailable
            }
            let staged = try await stageSubtitleFiles(catalog, for: record, using: endpoint, rootID: rootID)
            // 等待字幕时用户可能取消了排在前面的任务。此处重新定位，直到移除都不再挂起。
            guard let index = activeDownloadIndex(run) else { return }
            _ = try LocalVideoStore.installDownloadedBundle(videoPart: partURL, videoName: record.name,
                                                           stagedSubtitles: staged, sourceKey: sourceKey)
            downloadTasks.remove(at: index)
            reloadLocalVideos()
        } catch {
            guard let index = activeDownloadIndex(run) else { return }
            switch error {
            case PinnedDownloadError.httpStatus(401), BrowserError.http(401):
                handleRevokedAuthorization(initialPayload)
                return
            case PinnedDownloadError.httpStatus(409), BrowserError.http(409):
                downloadTasks[index].state = .paused
                downloadTasks[index].errorDescription = PinnedDownloadError.differentSource.localizedDescription
            default:
                downloadTasks[index].state = .failed
                downloadTasks[index].errorDescription = BrowserDiagnostics.failureMessage(error)
                if case LocalVideoError.recoveryRequired = error { localFileError = error.localizedDescription }
                logFailure(error, operation: "download")
            }
        }
    }

    private func beginBackgroundDownloadAssertion() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "NearviewVideoDownload") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.backgroundTaskID != .invalid else { return }
                self.endBackgroundDownloadAssertion()
                guard UIApplication.shared.applicationState != .active else { return }
                self.suspendDownloadsForBackground()
            }
        }
    }

    private func suspendDownloadsForBackground() {
        suspendedDownloadsForBackground = true
        if let run = runningDownload, let index = activeDownloadIndex(run) {
            downloadTasks[index].state = .queued
            downloadTasks[index].bytesPerSecond = 0
            runningDownloadSwiftTask?.cancel()
            persistDownloads()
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

    @discardableResult
    private func persistDownloads() -> Bool {
        guard didRestoreDownloads else { return false }
        do {
            let data = try JSONEncoder().encode(downloadTasks)
            try data.write(to: downloadsMetadataURL(), options: .atomic)
            downloadStorageError = nil
            return true
        } catch {
            downloadStorageError = "无法保存下载队列，已暂停调度。请检查剩余空间后重试。"
            return false
        }
    }

    func retryDownloadStorage() {
        if didRestoreDownloads { persistDownloads() }
        else { restorePersistedDownloads() }
        pauseDownloadsFromOtherSources()
        pumpDownloadQueue()
    }

    private func restorePersistedDownloads() {
        do {
            let url = try downloadsMetadataURL()
            let decoded: [DownloadTaskRecord]
            do {
                decoded = try JSONDecoder().decode([DownloadTaskRecord].self, from: Data(contentsOf: url))
            } catch CocoaError.fileReadNoSuchFile {
                decoded = []
            }
            var restored: [DownloadTaskRecord] = []
            var ids = Set<UUID>()
            for var item in decoded {
                guard ids.insert(item.id).inserted, item.name == item.pathComponents.last,
                      VideoCatalog.isVideo(item.name), item.pathComponents.allSatisfy(VideoCatalog.validName) else {
                    throw CocoaError(.coderReadCorrupt)
                }
                let partURL = url.deletingLastPathComponent().appendingPathComponent("\(item.id.uuidString).part")
                let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path)
                item.bytesWritten = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                item.bytesPerSecond = 0
                if let key = item.sourceKey, downloadedSourceKeys.contains(key), item.bytesWritten == 0 { continue }
                if item.bytesWritten > 0 && item.validator == nil {
                    item.state = .failed
                    item.errorDescription = PinnedDownloadError.unverifiedPartial.localizedDescription
                } else if item.sourceID == nil {
                    item.state = .paused
                    item.errorDescription = "旧版任务未记录来源，请确认当前 Mac 和共享文件夹无误后再继续。"
                } else if item.state == .downloading {
                    item.state = .queued
                }
                restored.append(item)
            }
            // 只在完成或明确取消时按任务 ID 清理，不依据缺失或过期的清单删除分片。
            downloadTasks = restored
            didRestoreDownloads = true
            downloadStorageError = nil
        } catch {
            didRestoreDownloads = false
            downloadStorageError = "无法读取下载队列，原文件和分片已保留。请重试。"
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
                    isAlreadyDownloaded: currentRemotePath.map { model.isDownloaded(path: $0) } ?? false,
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
                        isDownloaded: !entry.isDirectory && model.isDownloaded(path: model.entriesPath + [entry.name]),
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
            .safeAreaInset(edge: .top) {
                if let error = model.downloadStorageError {
                    HStack {
                        Text(error).font(.caption).foregroundStyle(.orange)
                        Spacer()
                        Button("重试") { model.retryDownloadStorage() }
                            .buttonStyle(.bordered)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(.regularMaterial)
                }
            }
            .alert("本地文件提示", isPresented: Binding(
                get: { model.localFileError != nil },
                set: { if !$0 { model.localFileError = nil } }
            )) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text(model.localFileError ?? "")
            }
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

            if let err = task.errorDescription, task.state == .failed || task.state == .paused {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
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
            return "下载失败 · \(pct)%"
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
