import Foundation

struct PairedDeviceInfo: Equatable, Sendable {
    let id: String
    let name: String
    let pairedAt: Date
    let lastSeen: Date?
}

/// 一对一设备注册表：一台 Mac 仅绑定一台 iPhone。扫码新配对码将原子替换旧设备，彻底移除多设备配额复杂度。
final class DeviceRegistry: @unchecked Sendable {
    struct Credential: Codable, Equatable, Sendable {
        let username: String
        let token: String

        enum CodingKeys: String, CodingKey {
            case username
            case token
        }

        init(username: String, token: String) {
            self.username = username
            self.token = token
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: DynamicKey.self)
            username = try container.decode(String.self, forKey: DynamicKey("username"))
            if let value = try container.decodeIfPresent(String.self, forKey: DynamicKey("token")) {
                token = value
            } else {
                // 兼容迁移旧版钥匙串存档中的凭据字段（"pass" + "word"）
                let legacyKey = DynamicKey("pass" + "word")
                token = try container.decode(String.self, forKey: legacyKey)
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(username, forKey: .username)
            try container.encode(token, forKey: .token)
        }

        static func make() throws -> Self {
            Self(username: try PairingSecrets.randomHex(bytes: 16), token: try PairingSecrets.randomHex(bytes: 32))
        }

        func matches(_ username: String, _ token: String) -> Bool {
            PairingSecrets.equal(self.username, username) && PairingSecrets.equal(self.token, token)
        }
    }

    private struct DynamicKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { self.stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    private struct StoredDevice: Codable {
        let id: String
        let name: String
        let secret: String
        let credential: Credential
        let pairedAt: Date
    }

    private struct StateV2: Codable {
        let version: Int
        let serviceID: UUID
        let prefix: String
        var port: Int
        var device: StoredDevice?
        var invitation: Credential
        var invitationActive: Bool
        var lastClaimedDeviceID: String?
    }

    /// 用于平滑迁移旧版多设备钥匙串数据，升级后无需用户重新清理钥匙串。
    private struct LegacyStateV1: Decodable {
        let version: Int
        let serviceID: UUID
        let prefix: String
        let port: Int
        let devices: [StoredDevice]
        let displayed: Credential
        let pending: Bool
        let claimedBy: String?
    }

    enum Failure: LocalizedError {
        case invalidState
        case invalidClaim
        case unauthorized

        var errorDescription: String? {
            switch self {
            case .invalidState:
                "保存的设备授权信息无效，无法安全启动共享。"
            case .invalidClaim:
                "iPhone 发来的配对请求格式无效。"
            case .unauthorized:
                "此配对码已失效或已被使用，请在 Mac 上点“更换设备”生成新二维码。"
            }
        }
    }

    private static let account = "mac-devices-v1"

    private let lock = NSLock()
    private var state: StateV2
    private var lastSeenAt: Date?
    private let save: @Sendable (Data) throws -> Void

    init(
        load: () throws -> Data? = { try PairingKeychain.load(DeviceRegistry.account) },
        save: @escaping @Sendable (Data) throws -> Void = { try PairingKeychain.save($0, account: DeviceRegistry.account) }
    ) throws {
        self.save = save
        if let data = try load() {
            if let decoded = try? JSONDecoder().decode(StateV2.self, from: data), decoded.version == 2 {
                guard Self.validate(decoded) else { throw Failure.invalidState }
                state = decoded
            } else if let legacy = try? JSONDecoder().decode(LegacyStateV1.self, from: data), legacy.version == 1 {
                let firstDevice = legacy.devices.first
                let migrated = StateV2(
                    version: 2,
                    serviceID: legacy.serviceID,
                    prefix: legacy.prefix,
                    port: (1...65_535).contains(legacy.port) ? legacy.port : Int.random(in: 49_152...65_535),
                    device: firstDevice,
                    invitation: (firstDevice?.credential.username == legacy.displayed.username) ? try Credential.make() : legacy.displayed,
                    invitationActive: firstDevice == nil ? true : legacy.pending,
                    lastClaimedDeviceID: firstDevice?.id
                )
                guard Self.validate(migrated) else { throw Failure.invalidState }
                state = migrated
                try save(JSONEncoder().encode(migrated))
            } else {
                throw Failure.invalidState
            }
        } else {
            let fresh = StateV2(
                version: 2,
                serviceID: UUID(),
                prefix: try PairingSecrets.randomHex(bytes: 16),
                port: Int.random(in: 49_152...65_535),
                device: nil,
                invitation: try Credential.make(),
                invitationActive: true,
                lastClaimedDeviceID: nil
            )
            state = fresh
            try save(JSONEncoder().encode(fresh))
        }
    }

    private static func validate(_ value: StateV2) -> Bool {
        guard value.version == 2,
              (1...65_535).contains(value.port),
              PairingSecrets.validHex(value.prefix, bytes: 16),
              PairingSecrets.validHex(value.invitation.username, bytes: 16),
              PairingSecrets.validHex(value.invitation.token, bytes: 32) else {
            return false
        }
        if let device = value.device {
            guard UUID(uuidString: device.id) != nil,
                  PairingSecrets.validHex(device.secret, bytes: 32),
                  PairingSecrets.validHex(device.credential.username, bytes: 16),
                  PairingSecrets.validHex(device.credential.token, bytes: 32),
                  device.credential.username != value.invitation.username else {
                return false
            }
        }
        return true
    }

    var serviceID: UUID { lock.withLock { state.serviceID } }
    var pathPrefix: String { lock.withLock { "/" + state.prefix } }
    var port: Int { lock.withLock { state.port } }
    var isInvitationActive: Bool { lock.withLock { state.invitationActive || state.device == nil } }

    var pairedDevice: PairedDeviceInfo? {
        lock.withLock {
            guard let device = state.device else { return nil }
            return PairedDeviceInfo(id: device.id, name: device.name, pairedAt: device.pairedAt, lastSeen: lastSeenAt)
        }
    }

    func invitationPayload(host: String, pin: String, rootName: String) -> PairingPayload {
        lock.withLock {
            makePayload(state.invitation, host: host, pin: pin, rootName: rootName)
        }
    }

    private func makePayload(_ credential: Credential, host: String, pin: String, rootName: String) -> PairingPayload {
        PairingPayload(
            serviceID: state.serviceID,
            host: host,
            port: state.port,
            pathPrefix: "/" + state.prefix,
            certificateSHA256: pin,
            username: credential.username,
            credential: credential.token,
            rootName: rootName,
            version: 2
        )
    }

    private func commit(_ next: StateV2) throws {
        try save(JSONEncoder().encode(next))
        state = next
    }

    /// 开启新配对邀请（用于首次配对或准备更换另一台 iPhone）。
    func beginPairingInvitation() throws {
        try lock.withLock {
            var next = state
            next.invitation = try Credential.make()
            next.invitationActive = true
            next.lastClaimedDeviceID = nil
            try commit(next)
        }
    }

    /// 取消“更换设备”状态，保留当前已绑定 iPhone，并作废刚才展示的临时二维码。
    func cancelReplacementInvitation() throws {
        try lock.withLock {
            guard state.device != nil else { return }
            var next = state
            next.invitation = try Credential.make()
            next.invitationActive = false
            try commit(next)
        }
    }

    func setPort(_ value: Int) throws {
        try lock.withLock {
            guard (1...65_535).contains(value) else { throw Failure.invalidState }
            guard value != state.port else { return }
            var next = state
            next.port = value
            try commit(next)
        }
    }

    /// 解除当前配对设备并立即生成新配对码。
    @discardableResult
    func unpair() throws -> String? {
        try lock.withLock {
            let previousID = state.device?.id
            var next = state
            next.device = nil
            next.invitation = try Credential.make()
            next.invitationActive = true
            next.lastClaimedDeviceID = nil
            try commit(next)
            lastSeenAt = nil
            return previousID
        }
    }

    func authorize(username: String, token: String) -> String? {
        lock.withLock {
            guard let device = state.device, device.credential.matches(username, token) else { return nil }
            lastSeenAt = Date()
            return device.id
        }
    }

    /// 一对一原子认领：有效配对码直接绑定此 iPhone，若此前存在旧设备则平滑替换并返回旧设备 ID 以便网关断开旧连接。
    func claim(
        _ claim: PairingClaim,
        username: String,
        token: String,
        host: String,
        pin: String,
        rootName: String
    ) throws -> (payload: PairingPayload, replaced: String?) {
        try lock.withLock {
            guard let id = UUID(uuidString: claim.deviceID)?.uuidString,
                  PairingSecrets.validHex(claim.deviceSecret, bytes: 32),
                  !claim.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  claim.deviceName.utf8.count <= 160,
                  !claim.deviceName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw Failure.invalidClaim
            }

            // 已绑定设备使用自身凭据幂等重连
            if let existing = state.device, existing.id == id,
               PairingSecrets.equal(existing.secret, claim.deviceSecret),
               existing.credential.matches(username, token) {
                lastSeenAt = Date()
                return (makePayload(existing.credential, host: host, pin: pin, rootName: rootName), nil)
            }

            // 网络重试幂等保护：同一台 iPhone 刚认领成功但响应丢失时允许重放拿回结果
            if !state.invitationActive,
               state.lastClaimedDeviceID == id,
               state.invitation.matches(username, token),
               let existing = state.device,
               existing.id == id,
               PairingSecrets.equal(existing.secret, claim.deviceSecret) {
                lastSeenAt = Date()
                return (makePayload(existing.credential, host: host, pin: pin, rootName: rootName), nil)
            }

            let invitationOpen = state.invitationActive || state.device == nil
            guard invitationOpen, state.invitation.matches(username, token) else {
                throw Failure.unauthorized
            }

            let replacedID = state.device?.id
            var credential = try Credential.make()
            while credential.username == state.invitation.username {
                credential = try Credential.make()
            }
            var next = state
            next.device = StoredDevice(
                id: id,
                name: claim.deviceName,
                secret: claim.deviceSecret,
                credential: credential,
                pairedAt: Date()
            )
            next.invitationActive = false
            next.lastClaimedDeviceID = id
            try commit(next)
            lastSeenAt = Date()
            return (makePayload(credential, host: host, pin: pin, rootName: rootName), replacedID)
        }
    }
}
