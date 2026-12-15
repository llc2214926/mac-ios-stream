import CryptoKit
import Foundation

struct VideoCatalog: Codable, Sendable {
    struct Entry: Codable, Equatable, Identifiable, Sendable {
        let name: String
        let isDirectory: Bool
        let size: UInt64?
        var id: String { name }
    }

    let version: Int
    let entries: [Entry]

    init(entries: [Entry]) {
        version = 1
        self.entries = entries
    }

    // 与随包 dufs 版本绑定；升级 helper 时需一起验证其自定义资源路由。
    static let assetsPath = ["__dufs_v0.47.0__", "nearview-index-v1"]
    static let maximumBytes = 16 * 1_024 * 1_024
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

    static func fileName(for path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined() + ".bin"
    }

    static func url(payload: PairingPayload, components: [String]) -> URL? {
        guard components.allSatisfy(validName) else { return nil }
        if payload.version == 2 {
            return payload.url(pathComponents: ["__nearview_catalog"], query: [URLQueryItem(name: "path", value: components.joined(separator: "/"))])
        }
        return payload.url(pathComponents: assetsPath + [fileName(for: components.joined(separator: "/"))],
                           query: [URLQueryItem(name: "fresh", value: UUID().uuidString)])
    }

    static func key(for payload: PairingPayload) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(payload.credential.utf8)),
                              salt: Data(payload.serviceID.utf8), info: Data("nearview-video-index-v1".utf8),
                              outputByteCount: 32)
    }

    func encrypted(using key: SymmetricKey, path: String) throws -> Data {
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.maximumBytes else { throw CocoaError(.fileReadTooLarge) }
        // dufs 自定义资源不校验 Basic 凭据，因此只公开与目录路径绑定的密文。
        guard let sealed = try AES.GCM.seal(data, using: key, authenticating: Data(path.utf8)).combined else {
            throw CocoaError(.coderInvalidValue)
        }
        return sealed
    }

    static func decrypt(_ data: Data, payload: PairingPayload, components: [String]) throws -> VideoCatalog {
        guard data.count <= maximumBytes + 28, components.allSatisfy(validName) else {
            throw CocoaError(.coderReadCorrupt)
        }
        let plaintext = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key(for: payload),
                                         authenticating: Data(components.joined(separator: "/").utf8))
        return try decode(plaintext, components: components)
    }

    static func decode(_ data: Data, components: [String]) throws -> VideoCatalog {
        guard data.count <= maximumBytes, components.allSatisfy(validName) else { throw CocoaError(.coderReadCorrupt) }
        let catalog = try JSONDecoder().decode(Self.self, from: data)
        guard catalog.version == 1,
              catalog.entries.allSatisfy({ validName($0.name) && ($0.isDirectory || isVideo($0.name)) }),
              Set(catalog.entries.map { $0.name }).count == catalog.entries.count else {
            throw CocoaError(.coderReadCorrupt)
        }
        return catalog
    }
}
