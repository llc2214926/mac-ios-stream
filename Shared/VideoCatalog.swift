import CryptoKit
import Foundation

struct VideoCatalog: Codable, Sendable {
    struct Entry: Codable, Equatable, Identifiable, Sendable {
        let name: String
        let isDirectory: Bool
        let size: UInt64?
        var id: String { name }
    }

    enum DirectoryReadFailure: LocalizedError, Sendable {
        case changed, tooLarge, invalidResponse

        var shouldRetryDirectory: Bool {
            if case .changed = self { return true }
            return false
        }

        var errorDescription: String? {
            switch self {
            case .changed: "读取期间 Mac 的目录发生了变化，请重试。"
            case .tooLarge: "此目录索引仍过大，请将文件分到子文件夹后重试。"
            case .invalidResponse: "服务器响应格式无效。"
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

    // 与随包 dufs 版本绑定；升级 helper 时需一起验证其自定义资源路由。
    static let assetsPath = ["__dufs_v0.47.0__", "nearview-index-v1"]
    static let maximumBytes = 16 * 1_024 * 1_024
    static let maximumDirectoryBytes = 64 * 1_024 * 1_024
    static let pageSize = 4_096
    static let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "avi", "webm", "wmv", "asf", "flv", "f4v",
        "mpg", "mpeg", "mpe", "m2v", "mpv", "ts", "mts", "m2ts", "m2t", "vob",
        "3gp", "3g2", "ogv", "rm", "rmvb", "divx", "mxf", "hevc", "h264", "h265"
    ]

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") &&
            !name.contains("\\") && !name.utf8.contains(0)
    }

    static func isVideo(_ name: String) -> Bool {
        validName(name) && videoExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    static func fileName(for path: String, offset: Int = 0) -> String {
        SHA256.hash(data: associatedData(for: path, offset: offset)).map { String(format: "%02x", $0) }.joined() + ".bin"
    }

    static func associatedData(for path: String, offset: Int = 0) -> Data {
        Data((offset == 0 ? path : path + "\u{0}" + String(offset)).utf8)
    }

    static func url(payload: PairingPayload, components: [String], offset: Int? = nil) -> URL? {
        guard components.allSatisfy(validName), offset.map({ $0 >= 0 && $0 % pageSize == 0 }) ?? true else { return nil }
        if payload.version == 2 {
            var query = [URLQueryItem(name: "path", value: components.joined(separator: "/"))]
            if let offset { query.append(URLQueryItem(name: "offset", value: String(offset))) }
            return payload.url(pathComponents: ["__nearview_catalog"], query: query)
        }
        return payload.url(pathComponents: assetsPath + [fileName(for: components.joined(separator: "/"))],
                           query: [URLQueryItem(name: "fresh", value: UUID().uuidString)])
    }

    static func key(for payload: PairingPayload) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(payload.credential.utf8)),
                              salt: Data(payload.serviceID.utf8), info: Data("nearview-video-index-v1".utf8),
                              outputByteCount: 32)
    }

    func encrypted(using key: SymmetricKey, path: String, offset: Int = 0) throws -> Data {
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.maximumBytes, offset >= 0, offset % Self.pageSize == 0 else { throw CocoaError(.fileReadTooLarge) }
        guard let sealed = try AES.GCM.seal(data, using: key, authenticating: Self.associatedData(for: path, offset: offset)).combined else {
            throw CocoaError(.coderInvalidValue)
        }
        return sealed
    }

    static func decrypt(_ data: Data, payload: PairingPayload, components: [String], offset: Int = 0) throws -> VideoCatalog {
        try decrypt(data, key: key(for: payload), components: components, offset: offset)
    }

    static func decrypt(_ data: Data, key: SymmetricKey, components: [String], offset: Int = 0) throws -> VideoCatalog {
        guard data.count <= maximumBytes + 28, components.allSatisfy(validName), offset >= 0, offset % pageSize == 0 else {
            throw CocoaError(.coderReadCorrupt)
        }
        let plaintext = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key,
                                         authenticating: associatedData(for: components.joined(separator: "/"), offset: offset))
        return try decode(plaintext, components: components, offset: offset)
    }

    @MainActor
    static func loadDirectory<Profile>(version: Int, key: SymmetricKey, path: [String], profile: Profile,
                                       fetch: @MainActor (Profile, Int) async throws -> (Data, Profile)) async throws -> ([Entry], Profile) {
        var endpoint = profile
        var offset = 0
        var totalBytes = 0
        var snapshotID: UUID?
        var entries: [Entry] = []
        while true {
            let (data, resolved) = try await fetch(endpoint, offset)
            endpoint = resolved
            guard data.count <= maximumDirectoryBytes - totalBytes else { throw DirectoryReadFailure.tooLarge }
            totalBytes += data.count
            let page = try version == 2
                ? decode(data, components: path, offset: offset)
                : decrypt(data, key: key, components: path, offset: offset)
            if let pageSnapshot = page.snapshotID {
                guard snapshotID == nil || snapshotID == pageSnapshot else { throw DirectoryReadFailure.changed }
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
        guard data.count <= maximumBytes, components.allSatisfy(validName), offset >= 0, offset % pageSize == 0 else {
            throw CocoaError(.coderReadCorrupt)
        }
        let catalog = try JSONDecoder().decode(Self.self, from: data)
        let validNextOffset = catalog.nextOffset.map {
            offset <= Int.max - catalog.entries.count && catalog.entries.count == pageSize &&
                $0 == offset + catalog.entries.count && catalog.snapshotID != nil
        } ?? true
        // Older Macs return one bounded catalog without page fields.
        let legacySinglePage = offset == 0 && catalog.nextOffset == nil && catalog.snapshotID == nil
        guard catalog.version == 1, validNextOffset, catalog.entries.count <= pageSize || legacySinglePage,
              catalog.entries.allSatisfy({ validName($0.name) && ($0.isDirectory || isVideo($0.name)) }),
              Set(catalog.entries.map { $0.name }).count == catalog.entries.count else {
            throw CocoaError(.coderReadCorrupt)
        }
        return catalog
    }
}
