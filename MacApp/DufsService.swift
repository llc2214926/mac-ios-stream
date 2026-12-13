import Foundation
import Combine
import Security
import Darwin

@MainActor
final class DufsService: ObservableObject {
    @Published private(set) var status = "已停止"
    @Published private(set) var rootURL: URL?
    @Published private(set) var pairingPayload: PairingPayload?

    private var process: Process?
    private var sessionDirectory: URL?
    private var launchTask: Task<Void, Error>?
    private var generation = UUID()

    func start(rootURL: URL) async throws {
        stop()
        let launchID = generation
        let root = rootURL
        let task = Task { @MainActor in
            try await launch(rootURL: root, launchID: launchID)
        }
        launchTask = task
        try await task.value
    }

    private func launch(rootURL: URL, launchID: UUID) async throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw DufsError.invalidRoot
        }

        status = "正在准备安全共享…"
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/dufs-helper")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw DufsError.missingDufs }
        guard let openssl = ["/usr/bin/openssl", "/opt/local/bin/openssl", "/opt/homebrew/bin/openssl", "/usr/local/bin/openssl"].first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw DufsError.missingOpenSSL
        }
        guard let address = Self.activeIPv4Address() else { throw DufsError.noNetworkAddress }

        let directory = try Self.privateDirectory()
        sessionDirectory = directory
        var childProcessStarted = false
        defer {
            if !childProcessStarted {
                Self.removePrivateDirectory(directory)
                if sessionDirectory == directory { sessionDirectory = nil }
            }
        }
        let certificate = directory.appendingPathComponent("server.pem")
        let key = directory.appendingPathComponent("server-key.pem")
        let config = directory.appendingPathComponent("dufs.yaml")
        let pathPrefix = "/" + (try Self.randomHex(bytes: 16))
        let username = try Self.randomHex(bytes: 16)
        let credential = try Self.randomHex(bytes: 32)

        try Self.generateCertificate(openssl: openssl, address: address, certificate: certificate, key: key)
        try Self.writeSecureConfig("auth:\n  - \"\(username):\(credential)@/:ro\"\n", to: config)
        let certificateHash = try Self.certificateSHA256(openssl: openssl, certificate: certificate)
        let port = try Self.availablePort(address: address)

        let child = Process()
        child.executableURL = executable
        child.arguments = ["--config", config.path, "--bind", address, "--port", String(port), "--path-prefix", pathPrefix,
                          "--tls-cert", certificate.path, "--tls-key", key.path, rootURL.path]
        let nullDevice = FileHandle(forWritingAtPath: "/dev/null")!
        child.standardOutput = nullDevice
        child.standardError = nullDevice
        child.standardInput = FileHandle(forReadingAtPath: "/dev/null")!
        child.terminationHandler = { [weak self] _ in
            Self.removePrivateDirectory(directory)
            Task { @MainActor [weak self] in
                guard let self, self.generation == launchID else { return }
                if self.sessionDirectory == directory { self.sessionDirectory = nil }
                self.pairingPayload = nil
                self.rootURL = nil
                self.process = nil
                self.status = "服务已停止"
            }
        }
        try child.run()
        childProcessStarted = true
        process = child
        let newServiceID = UUID()
        status = "正在启动文件服务…"

        let payload = PairingPayload(serviceID: newServiceID, host: address, port: port, pathPrefix: pathPrefix,
                                     certificateSHA256: certificateHash, username: username, credential: credential,
                                     rootName: rootURL.lastPathComponent)
        do {
            try await Self.waitUntilReachable(payload: payload, process: child)
        } catch {
            if generation == launchID { stop() }
            throw error
        }
        guard generation == launchID, child.isRunning else { throw DufsError.stoppedDuringStart }
        self.rootURL = rootURL
        pairingPayload = payload
        status = "正在共享：\(rootURL.lastPathComponent)"
    }

    func stop() {
        generation = UUID()
        launchTask?.cancel()
        launchTask = nil
        pairingPayload = nil
        rootURL = nil
        let stoppedProcess = process
        let stoppedDirectory = sessionDirectory
        process = nil
        sessionDirectory = nil
        if let stoppedProcess, stoppedProcess.isRunning {
            stoppedProcess.terminate()
        } else if let stoppedDirectory {
            Self.removePrivateDirectory(stoppedDirectory)
        }
        status = "已停止"
    }

    private enum DufsError: LocalizedError {
        case invalidRoot, missingDufs, missingOpenSSL, noNetworkAddress, certificateFailed, configFailed, randomFailed, noPort, serverDidNotStart, stoppedDuringStart
        var errorDescription: String? {
            switch self {
            case .invalidRoot: return "请选择一个存在的文件夹。"
            case .missingDufs: return "应用内的 dufs 文件服务缺失或不可执行。"
            case .missingOpenSSL: return "在 MacPorts、Homebrew 或系统目录中找不到 OpenSSL。"
            case .noNetworkAddress: return "当前没有可用的私有局域网 Wi-Fi 或以太网 IPv4 地址。"
            case .certificateFailed: return "无法生成本地 TLS 证书。"
            case .configFailed: return "无法安全写入 dufs 配置。"
            case .randomFailed: return "无法生成安全的配对凭据。"
            case .noPort: return "无法分配可用的本地端口。"
            case .serverDidNotStart: return "dufs 文件服务未能启动。"
            case .stoppedDuringStart: return "共享服务启动期间已停止。"
            }
        }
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

    private static func generateCertificate(openssl: String, address: String, certificate: URL, key: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: openssl)
        process.arguments = ["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key.path]
        process.standardOutput = FileHandle(forWritingAtPath: "/dev/null")
        process.standardError = FileHandle(forWritingAtPath: "/dev/null")
        do {
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw DufsError.certificateFailed }
            try Self.createSelfSignedCertificate(openssl: openssl, address: address, key: key, certificate: certificate)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        } catch { throw DufsError.certificateFailed }
    }

    private static func createSelfSignedCertificate(openssl: String, address: String, key: URL, certificate: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: openssl)
        process.arguments = ["req", "-new", "-x509", "-key", key.path, "-out", certificate.path, "-days", "30",
                             "-subj", "/CN=nearview", "-addext", "subjectAltName=IP:\(address)",
                             "-addext", "extendedKeyUsage=serverAuth", "-addext", "keyUsage=digitalSignature",
                             "-addext", "basicConstraints=critical,CA:TRUE"]
        process.standardOutput = FileHandle(forWritingAtPath: "/dev/null")
        process.standardError = FileHandle(forWritingAtPath: "/dev/null")
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw DufsError.certificateFailed }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: certificate.path)
        } catch { throw DufsError.certificateFailed }
    }

    private static func certificateSHA256(openssl: String, certificate: URL) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: openssl)
        process.arguments = ["x509", "-in", certificate.path, "-noout", "-fingerprint", "-sha256"]
        process.standardOutput = output
        process.standardError = FileHandle(forWritingAtPath: "/dev/null")
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8),
                  let value = text.split(separator: "=").last else { throw DufsError.certificateFailed }
            return value.filter { $0.isHexDigit }.lowercased()
        } catch { throw DufsError.certificateFailed }
    }

    private static func randomHex(bytes: Int) throws -> String {
        var data = Data(count: bytes)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        guard status == errSecSuccess else { throw DufsError.randomFailed }
        return data.map { String(format: "%02x", $0) }.joined()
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

    private static func availablePort(address: String) throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DufsError.noPort }
        defer { close(fd) }
        var socketAddress = sockaddr_in()
        socketAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        socketAddress.sin_family = sa_family_t(AF_INET)
        socketAddress.sin_addr = in_addr(s_addr: inet_addr(address))
        socketAddress.sin_port = 0
        guard withUnsafePointer(to: &socketAddress, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 else {
            throw DufsError.noPort
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafeMutablePointer(to: &actual, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }) == 0 else {
            throw DufsError.noPort
        }
        return Int(UInt16(bigEndian: actual.sin_port))
    }

    private static func waitUntilReachable(payload: PairingPayload, process: Process) async throws {
        guard let url = payload.baseURL else { throw DufsError.serverDidNotStart }
        let session = URLSession(configuration: .ephemeral,
                                 delegate: PinnedSessionDelegate(pin: payload.certificateSHA256, origin: url), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        for _ in 0..<40 {
            try Task.checkCancellation()
            guard process.isRunning else { throw DufsError.serverDidNotStart }
            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 1
            request.setValue("Basic \(Data("\(payload.username):\(payload.credential)".utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
            if let (_, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 { return }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw DufsError.serverDidNotStart
    }
}
