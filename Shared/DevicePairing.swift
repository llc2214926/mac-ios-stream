import Foundation
import Security

struct PairingClaim: Codable, Sendable {
    let deviceID: String
    let deviceName: String
    let deviceSecret: String
}

struct SharedServerStatus: Codable, Equatable, Sendable {
    static let catalogHeader = "X-Nearview-Catalog-Status"
    static let rootHeader = "X-Nearview-Root-ID"

    let rootName: String
    let catalogRevision: UInt64
    // 会话随每次开启共享而变化；同一个文件夹重启共享时仍可续传。
    let catalogSessionID: UUID?
    let rootID: String?

    init(rootName: String, catalogRevision: UInt64 = 0, catalogSessionID: UUID? = nil, rootID: String? = nil) {
        self.rootName = rootName
        self.catalogRevision = catalogRevision
        self.catalogSessionID = catalogSessionID
        self.rootID = rootID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        rootName = try container.decode(String.self, forKey: .rootName)
        catalogRevision = try container.decodeIfPresent(UInt64.self, forKey: .catalogRevision) ?? 0
        catalogSessionID = try container.decodeIfPresent(UUID.self, forKey: .catalogSessionID)
        rootID = try container.decodeIfPresent(String.self, forKey: .rootID)
        guard !rootName.isEmpty, rootName.utf8.count <= 1_024,
              rootID.map({ !$0.isEmpty && $0.utf8.count <= 128 && $0.utf8.allSatisfy { $0 == 45 || (48...57).contains($0) } }) ?? true else {
            throw CocoaError(.coderReadCorrupt)
        }
    }
}

struct DeviceDiagnosticReport: Codable, Sendable {
    let eventID: UUID
    let operation: String
    let errorDomain: String
    let errorCode: Int
    let message: String
}

enum PairingSecrets {
    static func randomHex(bytes: Int) throws -> String {
        var data = [UInt8](repeating: 0, count: bytes)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes, &data) == errSecSuccess else {
            throw CocoaError(.coderInvalidValue)
        }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    static func validHex(_ value: String, bytes: Int) -> Bool {
        value.utf8.count == bytes * 2 &&
            value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func equal(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8), right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

enum PairingKeychain {
    private static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.nearview.pairing",
            kSecAttrAccount as String: account
        ]
    }

    static func load(_ account: String) throws -> Data? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw error(status) }
        return data
    }

    static func save(_ data: Data, account: String) throws {
        let query = query(account)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw error(added) }
        } else if status != errSecSuccess {
            throw error(status)
        }
    }

    static func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw error(status) }
    }

    static func isAuthorizationError(_ error: Error) -> Bool {
        let value = error as NSError
        return value.domain == NSOSStatusErrorDomain &&
            [Int(errSecAuthFailed), Int(errSecInteractionNotAllowed), Int(errSecUserCanceled)].contains(value.code)
    }

    private static func error(_ status: OSStatus) -> NSError {
        NSError(
            domain: NSOSStatusErrorDomain,
            code: Int(status),
            userInfo: [NSLocalizedDescriptionKey: "无法安全保存或读取配对信息（钥匙串 \(status)）。"]
        )
    }
}
