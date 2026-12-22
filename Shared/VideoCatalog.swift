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
