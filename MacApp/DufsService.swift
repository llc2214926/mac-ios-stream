import Foundation
import Combine
import Darwin
import OSLog

private struct NearviewLogger: Sendable {
    private static let fileQueue = DispatchQueue(label: "app.nearview.mac.file-logger")
    private static let systemLogger = Logger(subsystem: "app.nearview.mac", category: "nearview")
    private static let maximumTextLogBytes: UInt64 = 10 * 1_024 * 1_024
    private static let textLogRetention: TimeInterval = 30 * 24 * 60 * 60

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
        fileQueue.sync {
            if level == "ERROR" {
                systemLogger.error("[\(category, privacy: .public)] \(message, privacy: .public)")
            } else {
                systemLogger.info("[\(category, privacy: .public)] \(message, privacy: .public)")
            }
            do {
                let manager = FileManager.default
                let now = Date()
                let timestamp = formattedTimestamp(now)
                let directory = logDirectoryURL
                let file = directory.appendingPathComponent("\(timestamp.prefix(10)).txt")
                try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
                try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                pruneOldLogs(in: directory, before: now.addingTimeInterval(-textLogRetention), keeping: file)
                if !manager.fileExists(atPath: file.path) {
                    guard manager.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                }
                let attributes = try manager.attributesOfItem(atPath: file.path)
                let currentSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
                guard currentSize < maximumTextLogBytes else { return }
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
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
                let failure = "Nearview could not write its text log: \(error.localizedDescription)\n"
                try? FileHandle.standardError.write(contentsOf: Data(failure.utf8))
            }
        }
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

@MainActor
final class DufsService: ObservableObject {
    @Published private(set) var status = "已停止"
    @Published private(set) var rootURL: URL?
    @Published private(set) var pairingPayload: PairingPayload?
    @Published private(set) var devices: [AuthorizedDevice] = []
    @Published private(set) var maximumDevices = 1
    @Published private(set) var invitationPending = true
    @Published private(set) var keychainRecoveryNeeded = false

    private var registry: DeviceRegistry?
    private let logger = NearviewLogger(category: "sharing")
    private var registryError: Error?
    private var process: Process?
    private var sessionDirectory: URL?
    private var launchTask: Task<Void, Error>?
    private var videoIndex: VideoIndex?
    private var gateway: PairingGateway?
    private var endpoint: (host: String, pin: String)?
    private var generation = UUID()
    private var isRecoveringKeychain = false
    private var stopInProgress = false
    private var stopCompletions: [@MainActor @Sendable () -> Void] = []

    init() {
        do {
            registry = try DeviceRegistry()
            refreshDevices()
            logger.info("Device registry initialized devices=\(devices.count) limit=\(maximumDevices) pending=\(invitationPending)")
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
        if let underlying = value.userInfo[NSUnderlyingErrorKey] as? NSError {
            details += "; underlying=\(underlying.domain) \(underlying.code): \(underlying.localizedDescription)"
        }
        logger.error("\(operation) failed [\(details)]")
    }

    private func requireRegistry() throws -> DeviceRegistry {
        guard let registry else { throw registryError ?? DeviceRegistry.Failure.invalidState }
        return registry
    }

    private func refreshDevices() {
        guard let registry else { return }
        devices = registry.devices
        maximumDevices = registry.maximumDevices
        invitationPending = registry.isPending
        if let endpoint, let rootURL {
            pairingPayload = registry.displayedPayload(host: endpoint.host, pin: endpoint.pin, rootName: rootURL.lastPathComponent)
        }
    }

    func newInvitation() throws {
        try trackKeychainAuthorization { try requireRegistry().newInvitation() }
        refreshDevices()
    }

    func setMaximumDevices(_ value: Int) throws {
        try trackKeychainAuthorization { try requireRegistry().setMaximumDevices(value) }
        refreshDevices()
    }

    func revokeDevice(_ id: String) throws {
        try trackKeychainAuthorization { try requireRegistry().revoke(id) }
        gateway?.disconnect(id)
        refreshDevices()
    }

    private func trackKeychainAuthorization<T>(_ operation: () throws -> T) throws -> T {
        do { return try operation() }
        catch {
            keychainRecoveryNeeded = keychainRecoveryNeeded || PairingKeychain.isAuthorizationError(error)
            throw error
        }
    }

    func start(rootURL: URL) async throws {
        guard !isRecoveringKeychain else { throw DufsError.keychainRecoveryInProgress }
        await withCheckedContinuation { continuation in stop { continuation.resume() } }
        logger.info("Sharing startup requested root=\(rootURL.lastPathComponent)")
        let launchID = generation
        let task = Task { @MainActor in try await launch(rootURL: rootURL, launchID: launchID) }
        launchTask = task
        do {
            try await task.value
            guard generation == launchID else { return }
            if let process {
                guard process.isRunning else {
                    throw DufsError.helperExited(processExitDescription(process.terminationReason, process.terminationStatus))
                }
            } else {
                throw DufsError.serverDidNotStart
            }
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
        refreshDevices()
        logger.info("Keychain access confirmed")
    }

    private func launch(rootURL: URL, launchID: UUID) async throws {
        let registry = try requireRegistry()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw DufsError.invalidRoot
        }
        logger.info("Startup phase: root validated name=\(rootURL.lastPathComponent)")
        status = "正在准备安全共享…"
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/dufs-helper")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw DufsError.missingDufs }
        guard let address = Self.activeIPv4Address() else { throw DufsError.noNetworkAddress }
        logger.info("Startup phase: local IPv4 selected address=\(address)")
        let directory = try Self.privateDirectory()
        sessionDirectory = directory
        var childStarted = false
        var createdIndex: VideoIndex?
        defer {
            if !childStarted {
                if let createdIndex { createdIndex.stop { Self.removePrivateDirectory(directory) } }
                else { Self.removePrivateDirectory(directory) }
                if sessionDirectory == directory { sessionDirectory = nil; videoIndex = nil }
            }
        }
        let identity = try ServerIdentity.prepare(in: directory, address: address)
        let backendCredential = try DeviceRegistry.Credential.make()
        let config = directory.appendingPathComponent("dufs.yaml")
        try Self.writeSecureConfig("auth:\n  - \"\(backendCredential.username):\(backendCredential.password)@/:ro\"\n", to: config)
        let indexPayload = PairingPayload(serviceID: registry.serviceID, host: address, port: registry.port,
                                          pathPrefix: registry.pathPrefix, certificateSHA256: identity.publicKeySHA256,
                                          username: backendCredential.username, credential: backendCredential.password,
                                          rootName: rootURL.lastPathComponent, version: 2)
        let assets = directory.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let index = VideoIndex(root: rootURL, assets: assets, payload: indexPayload) { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.generation == launchID else { return }
                self.stop()
                self.status = message + "；请重新开启共享。"
                self.logger.error("Video index update failed: \(message)")
            }
        }
        createdIndex = index
        videoIndex = index
        status = "正在建立视频目录索引…"
        logger.info("Startup phase: building video index")
        try await index.start()
        logger.info("Startup phase: video index ready")
        try Task.checkCancellation()
        guard generation == launchID else { throw DufsError.stoppedDuringStart }
        let backendPort = try Self.availablePort(address: "127.0.0.1")
        logger.info("Startup phase: launching dufs helper backendPort=\(backendPort)")
        let child = Process()
        child.executableURL = executable
        child.arguments = ["--config", config.path, "--bind", "127.0.0.1", "--port", String(backendPort),
                           "--path-prefix", registry.pathPrefix, rootURL.path]
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let childLogger = logger
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { childLogger.info("dufs stdout: \(text)") }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { childLogger.error("dufs stderr: \(text)") }
        }
        child.standardOutput = stdoutPipe
        child.standardError = stderrPipe
        child.standardInput = FileHandle(forReadingAtPath: "/dev/null")
        child.terminationHandler = { [weak self] terminatedProcess in
            let exitDetails = processExitDescription(terminatedProcess.terminationReason, terminatedProcess.terminationStatus)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let unexpected = self.generation == launchID && self.pairingPayload != nil
                if unexpected {
                    self.logger.error("dufs-helper exited unexpectedly (\(exitDetails))")
                    self.stop()
                    self.status = "文件服务意外退出（\(exitDetails)）。"
                } else {
                    self.logger.info("dufs-helper exited during a non-active state (\(exitDetails))")
                }
            }
        }
        try child.run()
        childStarted = true
        process = child
        logger.info("dufs-helper started pid=\(child.processIdentifier) backendPort=\(backendPort)")
        status = "正在启动文件服务…"
        try await Self.waitUntilReachable(port: backendPort, prefix: registry.pathPrefix, credential: backendCredential,
                                          process: child, logger: logger)
        try Task.checkCancellation()
        try verifyLaunchProcess(child, launchID: launchID)
        let port = try Self.availablePort(address: address, preferred: registry.port)
        try registry.setPort(port)
        let gatewayLogger = logger
        let gateway = PairingGateway(registry: registry, identity: identity, address: address, rootName: rootURL.lastPathComponent,
                                    rootURL: rootURL, backendPort: UInt16(backendPort), backendCredential: backendCredential,
                                    indexDirectory: assets.appendingPathComponent(VideoCatalog.assetsPath.last!, isDirectory: true),
                                    indexPayload: indexPayload, onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.refreshDevices() }
        }, onDiagnostic: { [gatewayLogger] message in
            gatewayLogger.error("gateway: \(message)")
        }, onFailure: { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.generation == launchID else { return }
                self.stop()
                self.status = message
                self.logger.error("Pairing gateway failed: \(message)")
            }
        })
        self.gateway = gateway
        try await gateway.start()
        logger.info("Startup phase: TLS gateway ready port=\(registry.port)")
        try Task.checkCancellation()
        try verifyLaunchProcess(child, launchID: launchID)
        endpoint = (address, identity.publicKeySHA256)
        self.rootURL = rootURL
        refreshDevices()
        status = "正在共享：\(rootURL.lastPathComponent)"
        logger.info("Sharing started root=\(rootURL.lastPathComponent) address=\(address) port=\(registry.port)")
    }

    private func finishStop() {
        let completions = stopCompletions
        stopCompletions.removeAll()
        stopInProgress = false
        completions.forEach { $0() }
    }

    func stop(completion: @escaping @MainActor @Sendable () -> Void = {}) {
        stopCompletions.append(completion)
        guard !stopInProgress else { return }
        stopInProgress = true
        let wasActive = process != nil || gateway != nil || launchTask != nil || pairingPayload != nil
        generation = UUID()
        launchTask?.cancel()
        launchTask = nil
        pairingPayload = nil
        rootURL = nil
        endpoint = nil
        let stoppedProcess = process
        let stoppedDirectory = sessionDirectory
        let stoppedIndex = videoIndex
        let stoppedGateway = gateway
        process = nil
        sessionDirectory = nil
        videoIndex = nil
        gateway = nil
        let finish: @Sendable () -> Void = {
            let terminateAndFinish: @Sendable () -> Void = {
                let removeDirectory: @Sendable () -> Void = {
                    if let stoppedDirectory { Self.removePrivateDirectory(stoppedDirectory) }
                    Task { @MainActor in self.finishStop() }
                }
                guard let stoppedProcess, stoppedProcess.isRunning else {
                    removeDirectory()
                    return
                }
                stoppedProcess.terminate()
                DispatchQueue.global(qos: .utility).async {
                    stoppedProcess.waitUntilExit()
                    removeDirectory()
                }
            }
            if let stoppedIndex { stoppedIndex.stop(cleanup: terminateAndFinish) }
            else { terminateAndFinish() }
        }
        if let stoppedGateway { stoppedGateway.stop(completion: finish) } else { finish() }
        status = "已停止"
        if wasActive { logger.info("Sharing stopped active=true") }
    }

    private static func privateDirectory() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let parent = base.appendingPathComponent("nearview", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        let directory = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }

    nonisolated private static func removePrivateDirectory(_ directory: URL) {
        // 只清理本应用本次生成的临时密钥和认证配置。
        try? FileManager.default.removeItem(at: directory)
    }

    private static func writeSecureConfig(_ contents: String, to url: URL) throws {
        do {
            try Data(contents.utf8).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { throw DufsError.configFailed }
    }


    private static func activeIPv4Address() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        var candidates: [(String, String, UInt32)] = []
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let item = current {
            defer { current = item.pointee.ifa_next }
            let entry = item.pointee
            guard let name = entry.ifa_name.map({ String(cString: $0) }), name.hasPrefix("en"),
                  let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  (entry.ifa_flags & UInt32(IFF_UP | IFF_RUNNING)) == UInt32(IFF_UP | IFF_RUNNING) else { continue }
            var sockaddr = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sockaddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let value = String(cString: buffer)
            guard isPrivateLANIPv4(value) else { continue }
            candidates.append((name, value, entry.ifa_flags))
        }
        return candidates.sorted { $0.0 < $1.0 }.first?.1
    }

    private static func isPrivateLANIPv4(_ address: String) -> Bool {
        let octets = address.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4 else { return false }
        return octets[0] == 10 ||
            (octets[0] == 172 && (16...31).contains(octets[1])) ||
            (octets[0] == 192 && octets[1] == 168)
    }

    private static func availablePort(address: String, preferred: Int? = nil) throws -> Int {
        if let preferred, !(1...65_535).contains(preferred) { throw DufsError.noPort }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DufsError.noPort }
        defer { close(fd) }
        var reuse: CInt = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<CInt>.size)) == 0 else { throw DufsError.noPort }
        var socketAddress = sockaddr_in()
        socketAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        socketAddress.sin_family = sa_family_t(AF_INET)
        socketAddress.sin_addr = in_addr(s_addr: inet_addr(address))
        func bindPort(_ port: Int) -> CInt {
            socketAddress.sin_port = UInt16(port).bigEndian
            return withUnsafePointer(to: &socketAddress) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        var result = bindPort(preferred ?? 0)
        if result != 0, preferred != nil, errno == EADDRINUSE { result = bindPort(0) }
        guard result == 0 else { throw DufsError.noPort }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafeMutablePointer(to: &actual, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }) == 0 else {
            throw DufsError.noPort
        }
        return Int(UInt16(bigEndian: actual.sin_port))
    }

    private static func waitUntilReachable(port: Int, prefix: String, credential: DeviceRegistry.Credential,
                                           process: Process, logger: NearviewLogger) async throws {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(prefix)/") else {
            logger.error("dufs health check could not create URL")
            throw DufsError.serverDidNotStart
        }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var lastFailure = "没有收到 HTTP 响应"
        for attempt in 1...40 {
            try Task.checkCancellation()
            guard process.isRunning else {
                let details = processExitDescription(process.terminationReason, process.terminationStatus)
                logger.error("dufs health check aborted: helper exited (\(details))")
                throw DufsError.helperExited(details)
            }
            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 1
            request.setValue("Basic \(Data("\(credential.username):\(credential.password)".utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
            do {
                let (_, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                if status == 200 {
                    logger.info("dufs health check passed attempt=\(attempt)")
                    return
                }
                lastFailure = "HTTP \(status)"
            } catch {
                let value = error as NSError
                lastFailure = "\(value.domain) \(value.code): \(value.localizedDescription)"
                if attempt == 1 { logger.error("dufs health check first attempt failed [\(lastFailure)]") }
            }
            if attempt < 40 { try await Task.sleep(for: .milliseconds(250)) }
        }
        logger.error("dufs health check timed out: \(lastFailure)")
        throw DufsError.serverDidNotStart
    }
}

private enum DufsError: LocalizedError {
    case invalidRoot, missingDufs, noNetworkAddress, configFailed, noPort, serverDidNotStart, helperExited(String), stoppedDuringStart, keychainRecoveryInProgress
    var errorDescription: String? {
        switch self {
        case .invalidRoot: "请选择一个存在的文件夹。"
        case .missingDufs: "应用内的 dufs 文件服务缺失或不可执行。"
        case .noNetworkAddress: "当前没有可用的私有局域网 Wi-Fi 或以太网 IPv4 地址。"
        case .configFailed: "无法安全写入 dufs 配置。"
        case .noPort: "无法分配可用的本地端口。"
        case .serverDidNotStart: "dufs 文件服务未能启动。"
        case .helperExited(let details): "dufs 文件服务在启动时退出（\(details)）。"
        case .stoppedDuringStart: "共享服务启动期间已停止。"
        case .keychainRecoveryInProgress: "钥匙串恢复仍在进行，请稍后再开启共享。"
        }
    }
}

private func processExitDescription(_ reason: Process.TerminationReason, _ status: Int32) -> String {
    reason == .exit ? "退出码 \(status)" : "信号 \(status)"
}

private extension DufsService {
    func verifyLaunchProcess(_ process: Process, launchID: UUID) throws {
        guard generation == launchID else { throw DufsError.stoppedDuringStart }
        guard process.isRunning else { throw DufsError.helperExited(processExitDescription(process.terminationReason, process.terminationStatus)) }
    }
}

extension DufsService {
    static var logDirectoryURL: URL { NearviewLogger.logDirectoryURL }
    static var currentLogFileURL: URL { NearviewLogger.currentLogFileURL }

    static func logInfo(_ message: String, category: String) {
        NearviewLogger(category: category).info(message)
    }

    static func logError(_ message: String, category: String) {
        NearviewLogger(category: category).error(message)
    }
}
