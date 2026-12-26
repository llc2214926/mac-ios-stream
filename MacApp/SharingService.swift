import Combine
import Darwin
import Foundation
import OSLog
import SystemConfiguration

private struct NearviewLogger: Sendable {
    private static let fileQueue = DispatchQueue(label: "app.nearview.mac.file-logger", qos: .utility)
    private static let systemLogger = Logger(subsystem: "app.nearview.mac", category: "nearview")
    private static let maximumTextLogBytes: UInt64 = 10 * 1_024 * 1_024
    private static let textLogRetention: TimeInterval = 30 * 24 * 60 * 60
    private nonisolated(unsafe) static var lastPruneDate = Date.distantPast

    let category: String

    static var logDirectoryURL: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("Nearview", isDirectory: true)
    }

    static var currentLogFileURL: URL {
        logFileURL(for: Date())
    }

    func info(_ message: String) {
        Self.append(level: "INFO", category: category, message: message)
    }

    func error(_ message: String) {
        Self.append(level: "ERROR", category: category, message: message)
    }

    private static func append(level: String, category: String, message: String) {
        let now = Date()
        if level == "ERROR" {
            systemLogger.error("[\(category, privacy: .public)] \(message, privacy: .public)")
        } else {
            systemLogger.info("[\(category, privacy: .public)] \(message, privacy: .public)")
        }
        fileQueue.async {
            do {
                let manager = FileManager.default
                let timestamp = formattedTimestamp(now)
                let directory = logDirectoryURL
                let file = directory.appendingPathComponent("\(timestamp.prefix(10)).txt")
                try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                if now.timeIntervalSince(lastPruneDate) > 3_600 {
                    lastPruneDate = now
                    pruneOldLogs(in: directory, before: now.addingTimeInterval(-textLogRetention), keeping: file)
                }
                if !manager.fileExists(atPath: file.path) {
                    guard manager.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                }
                let attributes = try manager.attributesOfItem(atPath: file.path)
                let currentSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
                guard currentSize < maximumTextLogBytes else { return }
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.seekToEnd()
                let oneLine = message.replacingOccurrences(of: "\r", with: "\\r")
                    .replacingOccurrences(of: "\n", with: "\\n")
                let bytes = Data("\(timestamp) [\(level)] [\(category)] \(oneLine)\n".utf8)
                let remaining = Int(min(UInt64(bytes.count), maximumTextLogBytes - currentSize))
                try handle.write(contentsOf: Data(bytes.prefix(remaining)))
            } catch {
                systemLogger.error("Text log write failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    static func flush() {
        fileQueue.sync {}
    }

    private static func pruneOldLogs(in directory: URL, before cutoff: Date, keeping current: URL) {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for file in files where file.pathExtension == "txt" && file != current {
            guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
                  let date = values.contentModificationDate, date < cutoff else { continue }
            try? manager.removeItem(at: file)
        }
    }

    private static func logFileURL(for date: Date) -> URL {
        let timestamp = formattedTimestamp(date)
        return logDirectoryURL.appendingPathComponent("\(timestamp.prefix(10)).txt")
    }

    private static func formattedTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS Z"
        return formatter.string(from: date)
    }
}

struct LANEndpoint: Sendable {
    let interfaceName: String
    let isWiFi: Bool
    let address: String
    let netmask: UInt32
    let allPrivateAddresses: [String]
}

enum AutoStopOption: Int, CaseIterable, Identifiable, Sendable {
    case unlimited = 0
    case oneHour = 3_600
    case twoHours = 7_200
    case threeHours = 10_800

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .unlimited:
            "不限时"
        case .oneHour:
            "1 小时"
        case .twoHours:
            "2 小时"
        case .threeHours:
            "3 小时"
        }
    }

    var durationInterval: TimeInterval? {
        rawValue > 0 ? TimeInterval(rawValue) : nil
    }
}

@MainActor
final class SharingService: ObservableObject {
    @Published private(set) var status = "已停止"
    @Published private(set) var rootURL: URL?
    @Published private(set) var activeAddress: String?
    @Published private(set) var pairingPayload: PairingPayload?
    @Published private(set) var pairedDevice: PairedDeviceInfo?
    @Published private(set) var invitationActive = true
    @Published private(set) var keychainRecoveryNeeded = false
    @Published private(set) var autoStopOption: AutoStopOption = .unlimited
    @Published private(set) var autoStopRemainingSeconds: Int?

    var isRunning: Bool { gateway != nil && rootURL != nil }
    var hasActiveResources: Bool {
        stopInProgress || gateway != nil || videoIndex != nil || launchTask != nil || sessionDirectory != nil
    }

    private var registry: DeviceRegistry?
    private let logger = NearviewLogger(category: "sharing")
    private var registryError: Error?
    private var sessionDirectory: URL?
    private var launchTask: Task<Void, Error>?
    private var videoIndex: VideoIndex?
    private var gateway: PairingGateway?
    private var endpoint: (host: String, pin: String)?
    private var generation = UUID()
    private var isRecoveringKeychain = false
    private var stopInProgress = false
    private var activeStopToken: UUID?
    private var stopCompletions: [@MainActor @Sendable () -> Void] = []
    private var autoStopDeadline: Date?
    private var autoStopTimer: Timer?
    private var sharingActivityToken: NSObjectProtocol?

    init() {
        do {
            registry = try DeviceRegistry()
            refreshState()
            logger.info("Device registry initialized paired=\(pairedDevice != nil) invitationActive=\(invitationActive)")
        } catch {
            registry = nil
            registryError = error
            keychainRecoveryNeeded = PairingKeychain.isAuthorizationError(error)
            status = error.localizedDescription
            logFailure(error, operation: "initialize device registry")
        }
    }

    private func logFailure(_ error: Error, operation: String) {
        let value = error as NSError
        var details = "\(value.domain) \(value.code): \(value.localizedDescription)"
        if let reason = value.localizedFailureReason, !reason.isEmpty {
            details += "; reason=\(reason)"
        }
        logger.error("\(operation) failed [\(details)]")
    }

    private func requireRegistry() throws -> DeviceRegistry {
        guard let registry else { throw registryError ?? DeviceRegistry.Failure.invalidState }
        return registry
    }

    private func refreshState() {
        guard let registry else { return }
        pairedDevice = registry.pairedDevice
        invitationActive = registry.isInvitationActive
        if let endpoint, let rootURL {
            pairingPayload = registry.invitationPayload(
                host: endpoint.host,
                pin: endpoint.pin,
                rootName: rootURL.lastPathComponent
            )
        } else {
            pairingPayload = nil
        }
    }

    func beginReplacementPairing() throws {
        try trackKeychainAuthorization { try requireRegistry().beginPairingInvitation() }
        refreshState()
    }

    func cancelReplacementPairing() throws {
        try trackKeychainAuthorization { try requireRegistry().cancelReplacementInvitation() }
        refreshState()
    }

    func unpairDevice() throws {
        let revokedID = try trackKeychainAuthorization { try requireRegistry().unpair() }
        gateway?.disconnect(revokedID)
        refreshState()
    }

    private func trackKeychainAuthorization<T>(_ operation: () throws -> T) throws -> T {
        do {
            return try operation()
        } catch {
            keychainRecoveryNeeded = keychainRecoveryNeeded || PairingKeychain.isAuthorizationError(error)
            throw error
        }
    }

    func start(rootURL: URL) async throws {
        guard !isRecoveringKeychain else { throw SharingError.keychainRecoveryInProgress }
        await withCheckedContinuation { continuation in stop { continuation.resume() } }
        logger.info("Sharing startup requested root=\(rootURL.lastPathComponent)")
        let launchID = UUID()
        generation = launchID
        let task = Task { @MainActor in try await launch(rootURL: rootURL, launchID: launchID) }
        launchTask = task
        do {
            try await task.value
            guard generation == launchID else { return }
            launchTask = nil
            keychainRecoveryNeeded = false
        } catch {
            guard generation == launchID else { return }
            logFailure(error, operation: "start sharing")
            keychainRecoveryNeeded = keychainRecoveryNeeded || PairingKeychain.isAuthorizationError(error)
            stop()
            throw error
        }
    }

    func retryKeychainAccess() async throws {
        guard !isRecoveringKeychain else { return }
        isRecoveringKeychain = true
        defer { isRecoveringKeychain = false }
        let needsRegistry = registry == nil
        let restoredRegistry = try await Task.detached(priority: .userInitiated) {
            _ = try PairingKeychain.load("mac-devices-v1")
            _ = try PairingKeychain.load("mac-server-key-v1")
            return needsRegistry ? try DeviceRegistry() : nil
        }.value
        if let restoredRegistry { registry = restoredRegistry }
        registryError = nil
        keychainRecoveryNeeded = false
        status = gateway == nil ? "钥匙串访问已恢复；请重新开启共享。" : "钥匙串访问已恢复；共享仍在运行。"
        refreshState()
        logger.info("Keychain access confirmed")
    }

    private func launch(rootURL: URL, launchID: UUID) async throws {
        let registry = try requireRegistry()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw SharingError.invalidRoot
        }
        status = "正在检测局域网 Wi-Fi…"
        guard let lan = Self.detectWiFiOrLANEndpoint() else {
            throw SharingError.noNetworkAddress
        }
        logger.info("Startup phase: LAN endpoint selected iface=\(lan.interfaceName) wifi=\(lan.isWiFi) address=\(lan.address)")

        let directory = try Self.privateDirectory()
        sessionDirectory = directory
        var gatewayStarted = false
        var createdIndex: VideoIndex?
        defer {
            if !gatewayStarted {
                if let createdIndex {
                    createdIndex.stop { Self.removePrivateDirectory(directory) }
                } else {
                    Self.removePrivateDirectory(directory)
                }
                if sessionDirectory == directory {
                    sessionDirectory = nil
                    videoIndex = nil
                }
            }
        }

        status = "正在准备 TLS 安全证书…"
        let lanAddresses = lan.allPrivateAddresses
        let identity = try await Task.detached(priority: .userInitiated) {
            try ServerIdentity.prepare(in: directory, addresses: lanAddresses)
        }.value

        let index = VideoIndex(root: rootURL) { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.generation == launchID else { return }
                self.stop()
                self.status = message + "；请重新开启共享。"
                self.logger.error("Video index update failed: \(message)")
            }
        }
        createdIndex = index
        videoIndex = index
        status = "正在扫描视频目录…"
        try await index.start()
        try Task.checkCancellation()
        guard generation == launchID else { throw SharingError.stoppedDuringStart }

        let previousPort = registry.port
        let port = try await Self.acquirePort(address: lan.address, preferred: previousPort)
        if port != previousPort {
            logger.info("Port reassigned old=\(previousPort) new=\(port) (previous port busy)")
        }
        try registry.setPort(port)
        let gatewayLogger = logger
        let gateway = PairingGateway(
            registry: registry,
            identity: identity,
            address: lan.address,
            netmask: lan.netmask,
            rootName: rootURL.lastPathComponent,
            videoIndex: index,
            onChange: { [weak self] in
                Task { @MainActor [weak self] in self?.refreshState() }
            },
            onDiagnostic: { [gatewayLogger] message in
                gatewayLogger.info("gateway: \(message)")
            },
            onFailure: { [weak self] message in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == launchID else { return }
                    self.stop()
                    self.status = message
                    self.logger.error("Pairing gateway failed: \(message)")
                }
            }
        )
        self.gateway = gateway
        status = "正在启动流媒体服务…"
        try await gateway.start()
        try Task.checkCancellation()
        guard generation == launchID else { throw SharingError.stoppedDuringStart }

        gatewayStarted = true
        endpoint = (lan.address, identity.publicKeySHA256)
        activeAddress = "\(lan.address):\(port)"
        self.rootURL = rootURL
        beginSharingActivityAssertion()
        refreshState()
        status = "正在共享：\(rootURL.lastPathComponent)"
        scheduleAutoStopIfNeeded()
        logger.info("Sharing started root=\(rootURL.lastPathComponent) address=\(lan.address) port=\(port) autoStop=\(autoStopOption.rawValue)s")
    }

    func setAutoStopOption(_ option: AutoStopOption) {
        autoStopOption = option
        if isRunning {
            scheduleAutoStopIfNeeded()
            logger.info("Auto-stop updated while running option=\(option.rawValue)s")
        } else {
            cancelAutoStopTimer()
        }
    }

    private func scheduleAutoStopIfNeeded() {
        cancelAutoStopTimer()
        guard isRunning, let interval = autoStopOption.durationInterval else { return }
        let deadline = Date().addingTimeInterval(interval)
        autoStopDeadline = deadline
        autoStopRemainingSeconds = max(1, Int(ceil(interval)))
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickAutoStopTimer()
            }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        autoStopTimer = timer
    }

    private func tickAutoStopTimer() {
        guard isRunning, let deadline = autoStopDeadline else {
            cancelAutoStopTimer()
            return
        }
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 {
            let selectedTitle = autoStopOption.title
            logger.info("Auto-stop timer expired (\(selectedTitle)), stopping sharing service completely")
            stop(finalStatus: "已按定时自动停止（\(selectedTitle)）")
        } else {
            autoStopRemainingSeconds = max(1, Int(ceil(remaining)))
        }
    }

    private func cancelAutoStopTimer() {
        autoStopTimer?.invalidate()
        autoStopTimer = nil
        autoStopDeadline = nil
        autoStopRemainingSeconds = nil
    }

    private func beginSharingActivityAssertion() {
        endSharingActivityAssertion()
        sharingActivityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "近映正在向局域网 iPhone 共享视频流"
        )
    }

    private func endSharingActivityAssertion() {
        if let token = sharingActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            sharingActivityToken = nil
        }
    }

    static func formatCountdown(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let h = clamped / 3_600
        let m = (clamped % 3_600) / 60
        let s = clamped % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private func finishStop(token: UUID, timedOut: Bool = false) {
        guard stopInProgress, activeStopToken == token else { return }
        if timedOut {
            logger.error("Sharing stop cleanup timed out; releasing stop lock")
        }
        activeStopToken = nil
        stopInProgress = false
        let completions = stopCompletions
        stopCompletions.removeAll()
        completions.forEach { $0() }
    }

    func stop(finalStatus: String = "已停止", completion: @escaping @MainActor @Sendable () -> Void = {}) {
        cancelAutoStopTimer()
        endSharingActivityAssertion()
        if !hasActiveResources {
            status = finalStatus
            completion()
            return
        }
        stopCompletions.append(completion)
        if stopInProgress {
            if finalStatus != "已停止" {
                status = finalStatus
            }
            return
        }
        stopInProgress = true
        let token = UUID()
        activeStopToken = token
        let wasActive = gateway != nil || launchTask != nil || pairingPayload != nil
        generation = UUID()
        launchTask?.cancel()
        launchTask = nil
        pairingPayload = nil
        rootURL = nil
        activeAddress = nil
        endpoint = nil

        let stoppedDirectory = sessionDirectory
        let stoppedIndex = videoIndex
        let stoppedGateway = gateway
        sessionDirectory = nil
        videoIndex = nil
        gateway = nil

        status = finalStatus
        if wasActive {
            logger.info("Sharing stopped status=\(finalStatus)")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1_200)) { [weak self] in
            MainActor.assumeIsolated {
                self?.finishStop(token: token, timedOut: true)
            }
        }

        let completeOnMain: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.finishStop(token: token)
                }
            }
        }

        let cleanupAll: @Sendable () -> Void = {
            let removeDir: @Sendable () -> Void = {
                if let stoppedDirectory { Self.removePrivateDirectory(stoppedDirectory) }
                completeOnMain()
            }
            if let stoppedIndex {
                stoppedIndex.stop(cleanup: removeDir)
            } else {
                removeDir()
            }
        }
        if let stoppedGateway {
            stoppedGateway.stop(completion: cleanupAll)
        } else {
            cleanupAll()
        }
    }

    private static func privateDirectory() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let parent = base.appendingPathComponent("nearview", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let directory = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }

    nonisolated private static func removePrivateDirectory(_ directory: URL) {
        try? FileManager.default.removeItem(at: directory)
    }

    /// 优先识别 macOS Wi-Fi（IEEE 802.11）网卡的私有 IPv4 地址与子网掩码；若使用有线连接同一路由器则平滑回退到 en* 网卡。
    private static func detectWiFiOrLANEndpoint() -> LANEndpoint? {
        var wifiInterfaces = Set<String>()
        if let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] {
            for item in all {
                if SCNetworkInterfaceGetInterfaceType(item) == kSCNetworkInterfaceTypeIEEE80211,
                   let bsdName = SCNetworkInterfaceGetBSDName(item) as String? {
                    wifiInterfaces.insert(bsdName)
                }
            }
        }

        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }

        struct Candidate {
            let name: String
            let isWiFi: Bool
            let address: String
            let netmask: UInt32
        }

        var candidates: [Candidate] = []
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let item = current {
            defer { current = item.pointee.ifa_next }
            let entry = item.pointee
            guard let name = entry.ifa_name.map({ String(cString: $0) }),
                  name.hasPrefix("en"),
                  let address = entry.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  (entry.ifa_flags & UInt32(IFF_UP | IFF_RUNNING)) == UInt32(IFF_UP | IFF_RUNNING),
                  (entry.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else {
                continue
            }
            var sinAddr = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sinAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let ipLen = buffer.firstIndex(of: 0) ?? buffer.endIndex
            let ipString = String(decoding: buffer[..<ipLen].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard PairingPayload.isPrivateIPv4(ipString) else { continue }

            let mask: UInt32
            if let netmaskPtr = entry.ifa_netmask, netmaskPtr.pointee.sa_family == UInt8(AF_INET) {
                let rawMask = netmaskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                mask = UInt32(bigEndian: rawMask)
            } else {
                mask = 0xFFFF_FF00
            }
            candidates.append(Candidate(
                name: name,
                isWiFi: wifiInterfaces.contains(name),
                address: ipString,
                netmask: mask == 0 ? 0xFFFF_FF00 : mask
            ))
        }

        let sorted = candidates.sorted { lhs, rhs in
            if lhs.isWiFi != rhs.isWiFi { return lhs.isWiFi }
            return lhs.name < rhs.name
        }
        guard let best = sorted.first else { return nil }
        return LANEndpoint(
            interfaceName: best.name,
            isWiFi: best.isWiFi,
            address: best.address,
            netmask: best.netmask,
            allPrivateAddresses: Array(Set(sorted.map(\.address)))
        )
    }

    private static func acquirePort(address: String, preferred: Int?) async throws -> Int {
        if let preferred, (1...65_535).contains(preferred) {
            for attempt in 0..<8 {
                if let exact = try? bindExactOrEphemeral(address: address, port: preferred) {
                    return exact
                }
                if attempt < 7 {
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        }
        return try bindExactOrEphemeral(address: address, port: 0)
    }

    private static func bindExactOrEphemeral(address: String, port: Int) throws -> Int {
        guard (0...65_535).contains(port) else { throw SharingError.noPort }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SharingError.noPort }
        defer { close(fd) }
        var reuse: CInt = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<CInt>.size)) == 0 else {
            throw SharingError.noPort
        }
        var socketAddress = sockaddr_in()
        socketAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        socketAddress.sin_family = sa_family_t(AF_INET)
        socketAddress.sin_addr = in_addr(s_addr: inet_addr(address))
        socketAddress.sin_port = UInt16(port).bigEndian
        let result = withUnsafePointer(to: &socketAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw SharingError.noPort }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafeMutablePointer(to: &actual, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }) == 0 else {
            throw SharingError.noPort
        }
        return Int(UInt16(bigEndian: actual.sin_port))
    }
}

private enum SharingError: LocalizedError {
    case invalidRoot
    case noNetworkAddress
    case noPort
    case stoppedDuringStart
    case keychainRecoveryInProgress

    var errorDescription: String? {
        switch self {
        case .invalidRoot:
            "请选择一个真实存在的本地文件夹。"
        case .noNetworkAddress:
            "未检测到可用的局域网 Wi-Fi IPv4 地址，请先连接路由器 Wi-Fi。"
        case .noPort:
            "无法分配可用的本地网络端口。"
        case .stoppedDuringStart:
            "共享服务在启动期间被停止。"
        case .keychainRecoveryInProgress:
            "钥匙串权限确认仍在进行，请稍候。"
        }
    }
}

extension SharingService {
    static var logDirectoryURL: URL { NearviewLogger.logDirectoryURL }
    static var currentLogFileURL: URL { NearviewLogger.currentLogFileURL }

    static func logInfo(_ message: String, category: String) {
        NearviewLogger(category: category).info(message)
    }

    static func logError(_ message: String, category: String) {
        NearviewLogger(category: category).error(message)
    }

    static func flushLogs() {
        NearviewLogger.flush()
    }
}
