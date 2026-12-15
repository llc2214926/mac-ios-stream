import Foundation

struct AuthorizedDevice: Identifiable, Sendable {
    let id: String
    let name: String
    let pairedAt: Date
    let lastSeen: Date?
}

final class DeviceRegistry: @unchecked Sendable {
    struct Credential: Codable, Sendable {
        let username: String
        let password: String
        static func make() throws -> Self {
            Self(username: try PairingSecrets.randomHex(bytes: 16), password: try PairingSecrets.randomHex(bytes: 32))
        }
        func matches(_ username: String, _ password: String) -> Bool {
            PairingSecrets.equal(self.username, username) && PairingSecrets.equal(self.password, password)
        }
    }
    private struct Device: Codable {
        let id: String
        let name: String
        let secret: String
        let credential: Credential
        let pairedAt: Date
    }
    private struct State: Codable {
        let version: Int
        let serviceID: UUID
        let prefix: String
        var port: Int
        var maximumDevices: Int
        var devices: [Device]
        var displayed: Credential
        var pending: Bool
        var claimedBy: String?
    }
    enum Failure: LocalizedError {
        case invalidState, invalidClaim, unauthorized, limitReached, reduceLimit
        var errorDescription: String? {
            switch self {
            case .invalidState: "保存的设备授权信息无效，无法安全启动共享。"
            case .invalidClaim: "设备配对请求无效。"
            case .unauthorized: "配对信息已失效，请在 Mac 上生成新的配对码。"
            case .limitReached: "已达到授权设备上限，请先在 Mac 调高上限或断开已有设备。"
            case .reduceLimit: "请先断开多余设备，再降低设备上限。"
            }
        }
    }

    private let lock = NSLock()
    private var state: State
    private var seen: [String: Date] = [:]
    private let save: @Sendable (Data) throws -> Void

    init(load: () throws -> Data? = { try PairingKeychain.load("mac-devices-v1") },
         save: @escaping @Sendable (Data) throws -> Void = { try PairingKeychain.save($0, account: "mac-devices-v1") }) throws {
        self.save = save
        if let data = try load() {
            state = try JSONDecoder().decode(State.self, from: data)
            guard state.version == 1, (1...5).contains(state.maximumDevices), state.devices.count <= state.maximumDevices,
                  (1...65_535).contains(state.port), PairingSecrets.validHex(state.prefix, bytes: 16),
                  Set(state.devices.map(\.id)).count == state.devices.count,
                  Set(state.devices.map { $0.credential.username }).count == state.devices.count,
                  state.devices.allSatisfy({ UUID(uuidString: $0.id) != nil && PairingSecrets.validHex($0.secret, bytes: 32) &&
                      PairingSecrets.validHex($0.credential.username, bytes: 16) && PairingSecrets.validHex($0.credential.password, bytes: 32) }),
                  PairingSecrets.validHex(state.displayed.username, bytes: 16), PairingSecrets.validHex(state.displayed.password, bytes: 32),
                  !state.devices.contains(where: { $0.credential.username == state.displayed.username }),
                  (state.pending && state.claimedBy == nil) || (!state.pending && state.devices.contains(where: { $0.id == state.claimedBy })) else {
                throw Failure.invalidState
            }
        } else {
            state = State(version: 1, serviceID: UUID(), prefix: try PairingSecrets.randomHex(bytes: 16),
                          port: Int.random(in: 49_152...65_535), maximumDevices: 1, devices: [],
                          displayed: try Credential.make(), pending: true, claimedBy: nil)
            try save(JSONEncoder().encode(state))
        }
    }

    var serviceID: UUID { lock.withLock { state.serviceID } }
    var pathPrefix: String { lock.withLock { "/" + state.prefix } }
    var port: Int { lock.withLock { state.port } }
    var maximumDevices: Int { lock.withLock { state.maximumDevices } }
    var isPending: Bool { lock.withLock { state.pending } }
    var devices: [AuthorizedDevice] {
        lock.withLock { state.devices.map { AuthorizedDevice(id: $0.id, name: $0.name, pairedAt: $0.pairedAt, lastSeen: seen[$0.id]) } }
    }

    func displayedPayload(host: String, pin: String, rootName: String) -> PairingPayload {
        lock.withLock { payload(state.displayed, host: host, pin: pin, rootName: rootName) }
    }

    private func payload(_ credential: Credential, host: String, pin: String, rootName: String) -> PairingPayload {
        PairingPayload(serviceID: state.serviceID, host: host, port: state.port, pathPrefix: "/" + state.prefix,
                       certificateSHA256: pin, username: credential.username, credential: credential.password,
                       rootName: rootName, version: 2)
    }

    private func commit(_ next: State) throws {
        try save(JSONEncoder().encode(next))
        state = next
    }

    func newInvitation() throws {
        try lock.withLock {
            var next = state
            next.displayed = try Credential.make()
            next.pending = true
            next.claimedBy = nil
            try commit(next)
        }
    }

    func setMaximumDevices(_ value: Int) throws {
        try lock.withLock {
            guard (1...5).contains(value) else { throw Failure.invalidState }
            guard state.devices.count <= value else { throw Failure.reduceLimit }
            var next = state
            next.maximumDevices = value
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

    func revoke(_ id: String) throws {
        try lock.withLock {
            guard state.devices.contains(where: { $0.id == id }) else { return }
            var next = state
            next.devices.removeAll { $0.id == id }
            next.displayed = try Credential.make()
            next.pending = true
            next.claimedBy = nil
            try commit(next)
            seen.removeValue(forKey: id)
        }
    }

    func authorize(username: String, password: String) -> String? {
        lock.withLock {
            guard let device = state.devices.first(where: { $0.credential.matches(username, password) }) else { return nil }
            seen[device.id] = Date()
            return device.id
        }
    }

    // 同一设备用持有的随机设备密钥证明身份，替换授权与容量检查在同一事务中完成。
    func claim(_ claim: PairingClaim, username: String, password: String,
               host: String, pin: String, rootName: String) throws -> (payload: PairingPayload, replaced: String?) {
        try lock.withLock {
            guard let id = UUID(uuidString: claim.deviceID)?.uuidString,
                  PairingSecrets.validHex(claim.deviceSecret, bytes: 32),
                  !claim.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  claim.deviceName.utf8.count <= 160,
                  !claim.deviceName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw Failure.invalidClaim }
            let current = state.devices.first { $0.id == id }
            if let current, !PairingSecrets.equal(current.secret, claim.deviceSecret) { throw Failure.unauthorized }
            if let current, current.credential.matches(username, password) {
                seen[id] = Date()
                return (payload(current.credential, host: host, pin: pin, rootName: rootName), nil)
            }
            if !state.pending, state.claimedBy == id, state.displayed.matches(username, password), let current {
                return (payload(current.credential, host: host, pin: pin, rootName: rootName), nil)
            }
            guard state.pending, state.displayed.matches(username, password) else { throw Failure.unauthorized }
            guard current != nil || state.devices.count < state.maximumDevices else { throw Failure.limitReached }
            let credential = try Credential.make()
            var next = state
            next.devices.removeAll { $0.id == id }
            next.devices.append(Device(id: id, name: claim.deviceName, secret: claim.deviceSecret,
                                       credential: credential, pairedAt: Date()))
            next.pending = false
            next.claimedBy = id
            try commit(next)
            seen[id] = Date()
            return (payload(credential, host: host, pin: pin, rootName: rootName), current?.id)
        }
    }
}
