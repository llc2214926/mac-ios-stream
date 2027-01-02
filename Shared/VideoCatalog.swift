import Foundation

struct VideoCatalog: Codable, Sendable {
    struct Entry: Codable, Equatable, Identifiable, Hashable, Sendable {
        let name: String
        let isDirectory: Bool
        let size: UInt64?
        let modifiedAt: Int64?

        var id: String { (isDirectory ? "d:" : "f:") + name }

        init(name: String, isDirectory: Bool, size: UInt64?, modifiedAt: Int64? = nil) {
            self.name = name
            self.isDirectory = isDirectory
            self.size = size
            self.modifiedAt = modifiedAt
        }
    }

    enum DirectoryReadFailure: LocalizedError, Sendable {
        case changed, tooLarge, invalidResponse

        var shouldRetryDirectory: Bool {
            if case .changed = self { return true }
            return false
        }

        var errorDescription: String? {
            switch self {
            case .changed: "读取期间 Mac 的目录发生了变化，正在重试。"
            case .tooLarge: "此目录包含的视频条目过多，请拆分到子文件夹后重试。"
            case .invalidResponse: "服务器目录响应格式无效。"
            }
        }
    }

    let version: Int
    let entries: [Entry]
    let nextOffset: Int?
    let snapshotID: UUID?

    init(entries: [Entry], nextOffset: Int? = nil, snapshotID: UUID? = nil) {
        version = 1
        self.entries = entries
        self.nextOffset = nextOffset
        self.snapshotID = snapshotID
    }

    static let maximumBytes = 16 * 1_024 * 1_024
    static let maximumDirectoryBytes = 64 * 1_024 * 1_024
    static let pageSize = 4_096

    static let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "avi", "webm", "wmv", "asf", "flv", "f4v",
        "mpg", "mpeg", "mpe", "m2v", "mpv", "ts", "mts", "m2ts", "m2t", "vob",
        "3gp", "3g2", "ogv", "rm", "rmvb", "divx", "mxf", "hevc", "h264", "h265"
    ]

    static let subtitleExtensions: Set<String> = [
        "srt", "ass", "ssa", "vtt", "sub", "idx", "smi", "sami", "ttml", "dfxp", "scc", "stl", "sup", "mks"
    ]

    /// iOS AVFoundation 原生硬解容器集合；其余容器（MKV/AVI/FLV/TS/RMVB 等）直接走 VLC，免除探测耗时。
    static let nativeAVFoundationExtensions: Set<String> = [
        "mp4", "m4v", "mov", "3gp", "3g2"
    ]

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && name != "." && name != ".." &&
            !name.contains("/") && !name.contains("\\") && !name.utf8.contains(0)
    }

    static func validEntryName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." &&
            !name.contains("/") && !name.contains("\\") && !name.utf8.contains(0)
    }

    static func isVideo(_ name: String) -> Bool {
        validEntryName(name) && !name.hasPrefix("._") &&
            videoExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    static func isSubtitle(_ name: String) -> Bool {
        validName(name) && subtitleExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    static func subtitleVariantSuffix(videoName: String, subtitleName: String) -> String? {
        guard isVideo(videoName), isSubtitle(subtitleName) else { return nil }
        let videoStem = (videoName as NSString).deletingPathExtension
        let subtitleStem = (subtitleName as NSString).deletingPathExtension
        guard let prefix = subtitleStem.range(of: videoStem, options: [.anchored, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX")) else {
            return nil
        }
        let suffix = String(subtitleStem[prefix.upperBound...])
        guard suffix.isEmpty || Set(" ._-([{ ").contains(suffix.first!) else { return nil }
        return suffix
    }

    static func renamedSubtitleName(_ subtitleName: String, matching videoName: String, as renamedVideoName: String) -> String? {
        guard let suffix = subtitleVariantSuffix(videoName: videoName, subtitleName: subtitleName), isVideo(renamedVideoName) else {
            return nil
        }
        let newName = "\((renamedVideoName as NSString).deletingPathExtension)\(suffix).\(subtitleExtension(subtitleName))"
        return isSubtitle(newName) ? newName : nil
    }

    static func subtitleURL(payload: PairingPayload, videoPath: [String], name: String) -> URL? {
        guard let video = videoPath.last, isVideo(video), videoPath.allSatisfy(validName), isSubtitle(name) else { return nil }
        let path = (videoPath.dropLast() + [name]).joined(separator: "/")
        return payload.url(pathComponents: ["__nearview_subtitle"], query: [URLQueryItem(name: "path", value: path)])
    }

    fileprivate static func playableSubtitleNames(_ names: [String]) -> [String] {
        let subStems = Set(names.filter { subtitleExtension($0) == "sub" }.map(normalizedSubtitleStem))
        let idxStems = Set(names.filter { subtitleExtension($0) == "idx" }.map(normalizedSubtitleStem))
        return names.filter { name in
            let ext = subtitleExtension(name)
            let stem = normalizedSubtitleStem(name)
            if ext == "idx" { return subStems.contains(stem) }
            return ext != "sub" || !idxStems.contains(stem)
        }
    }

    /// Match a sidecar only when its stem is exact or adds a conventional language/variant suffix.
    static func matchingSubtitleNames(videoName: String, subtitleNames: [String]) -> [String] {
        guard isVideo(videoName) else { return [] }
        let videoStem = normalizedSubtitleStem(videoName)
        let matches = subtitleNames.filter { subtitleVariantSuffix(videoName: videoName, subtitleName: $0) != nil }
        return playableSubtitleNames(matches).sorted { lhs, rhs in
            let lhsExact = normalizedSubtitleStem(lhs) == videoStem
            let rhsExact = normalizedSubtitleStem(rhs) == videoStem
            if lhsExact != rhsExact { return lhsExact }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
    }

    static func subtitleCompanionName(for name: String, among names: [String]) -> String? {
        guard subtitleExtension(name) == "idx" else { return nil }
        let stem = normalizedSubtitleStem(name)
        return names.first {
            isSubtitle($0) && subtitleExtension($0) == "sub" && normalizedSubtitleStem($0) == stem
        }
    }

    private static func subtitleExtension(_ name: String) -> String {
        (name as NSString).pathExtension.lowercased()
    }

    private static func normalizedSubtitleStem(_ name: String) -> String {
        ((name as NSString).deletingPathExtension)
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    static func prefersNativeAVPlayer(_ name: String) -> Bool {
        nativeAVFoundationExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    static func formatBadge(for name: String) -> String {
        let ext = (name as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "VIDEO" : ext
    }

    static func url(payload: PairingPayload, components: [String], offset: Int? = nil) -> URL? {
        guard components.allSatisfy(validEntryName),
              offset.map({ $0 >= 0 && $0 % pageSize == 0 }) ?? true else { return nil }
        var query = [URLQueryItem(name: "path", value: components.joined(separator: "/"))]
        if let offset {
            query.append(URLQueryItem(name: "offset", value: String(offset)))
        }
        return payload.url(pathComponents: ["__nearview_catalog"], query: query)
    }

    @MainActor
    static func loadDirectory<Profile>(
        path: [String],
        profile: Profile,
        fetch: @MainActor (Profile, Int) async throws -> (Data, Profile)
    ) async throws -> ([Entry], Profile) {
        var endpoint = profile
        var offset = 0
        var totalBytes = 0
        var snapshotID: UUID?
        var entries: [Entry] = []
        while true {
            let (data, resolved) = try await fetch(endpoint, offset)
            endpoint = resolved
            guard data.count <= maximumDirectoryBytes - totalBytes else {
                throw DirectoryReadFailure.tooLarge
            }
            totalBytes += data.count
            let page = try decode(data, components: path, offset: offset)
            if let pageSnapshot = page.snapshotID {
                guard snapshotID == nil || snapshotID == pageSnapshot else {
                    throw DirectoryReadFailure.changed
                }
                snapshotID = pageSnapshot
            } else if offset > 0 || page.nextOffset != nil {
                throw DirectoryReadFailure.invalidResponse
            }
            entries.append(contentsOf: page.entries)
            guard let nextOffset = page.nextOffset else { return (entries, endpoint) }
            offset = nextOffset
        }
    }

    static func decode(_ data: Data, components: [String], offset: Int = 0) throws -> VideoCatalog {
        guard data.count <= maximumBytes,
              components.allSatisfy(validEntryName),
              offset >= 0,
              offset % pageSize == 0 else {
            throw CocoaError(.coderReadCorrupt)
        }
        let catalog = try JSONDecoder().decode(Self.self, from: data)
        let validNextOffset = catalog.nextOffset.map {
            offset <= Int.max - catalog.entries.count &&
                catalog.entries.count == pageSize &&
                $0 == offset + catalog.entries.count &&
                catalog.snapshotID != nil
        } ?? true
        let legacySinglePage = offset == 0 && catalog.nextOffset == nil && catalog.snapshotID == nil
        guard catalog.version == 1,
              validNextOffset,
              catalog.entries.count <= pageSize || legacySinglePage,
              catalog.entries.allSatisfy({ validEntryName($0.name) && ($0.isDirectory || isVideo($0.name)) }),
              Set(catalog.entries.map { $0.id }).count == catalog.entries.count else {
            throw CocoaError(.coderReadCorrupt)
        }
        return catalog
    }
}

struct SubtitleCatalog: Codable, Sendable {
    struct Entry: Codable, Hashable, Sendable {
        let name: String
        let companionName: String?
    }

    let entries: [Entry]
    static let maximumEntries = 64
    static let maximumCandidateNames = 256
    static let maximumEncodedBytes = 64 * 1_024
    static let maximumFileBytes: Int64 = 256 * 1_024 * 1_024

    /// Match only exact video stems or explicit language/variant suffixes.
    static func matching(videoName: String, siblingNames: [String]) -> SubtitleCatalog {
        let names = VideoCatalog.matchingSubtitleNames(videoName: videoName, subtitleNames: siblingNames)
        return makeCatalog(names: names, siblingNames: siblingNames)
    }

    // 本地文件已按归属标记核实；在“文件”中仅改视频名不会改变其字幕归属。
    static func owned(fileNames: [String]) -> SubtitleCatalog {
        let names = fileNames.filter(VideoCatalog.isSubtitle)
        return makeCatalog(names: VideoCatalog.playableSubtitleNames(names), siblingNames: names)
    }

    private static func makeCatalog(names: [String], siblingNames: [String]) -> SubtitleCatalog {
        var entries = names.prefix(maximumEntries).map { name in
            Entry(name: name, companionName: VideoCatalog.subtitleCompanionName(for: name, among: siblingNames))
        }
        while !entries.isEmpty {
            guard let data = try? JSONEncoder().encode(SubtitleCatalog(entries: entries)) else { return SubtitleCatalog(entries: []) }
            if data.count <= maximumEncodedBytes { break }
            entries.removeLast()
        }
        return SubtitleCatalog(entries: entries)
    }

    static func decode(_ data: Data, videoName: String) throws -> SubtitleCatalog {
        guard data.count <= maximumEncodedBytes else { throw CocoaError(.coderReadCorrupt) }
        let catalog = try JSONDecoder().decode(Self.self, from: data)
        guard catalog.entries.count <= maximumEntries,
              Set(catalog.entries.map(\.name)).count == catalog.entries.count,
              Set(catalog.fileNames).count == catalog.fileNames.count,
              catalog.entries.allSatisfy({ entry in
                  guard VideoCatalog.isSubtitle(entry.name) else { return false }
                  if let companion = entry.companionName {
                      return VideoCatalog.subtitleCompanionName(for: entry.name, among: [entry.name, companion]) == companion
                  }
                  return (entry.name as NSString).pathExtension.lowercased() != "idx"
              }),
              catalog.entries.allSatisfy({ VideoCatalog.matchingSubtitleNames(videoName: videoName, subtitleNames: [$0.name] + ($0.companionName.map { [$0] } ?? [])).contains($0.name) }) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return catalog
    }

    var fileNames: [String] {
        entries.flatMap { [$0.name] + ($0.companionName.map { [$0] } ?? []) }
    }
}
