import Darwin
import Foundation
import Network

struct GatewayRequest {
    let method: String
    let target: String
    let httpVersion: String
    let headers: [String: String]
    let body: Data
    let consumedBytes: Int

    var basic: (String, String)? {
        guard let raw = headers["authorization"]?.trimmingCharacters(in: .whitespaces),
              raw.count > 6,
              raw.prefix(6).lowercased() == "basic ",
              let data = Data(base64Encoded: String(raw.dropFirst(6)).trimmingCharacters(in: .whitespaces)),
              let text = String(data: data, encoding: .utf8),
              let colon = text.firstIndex(of: ":") else { return nil }
        return (String(text[..<colon]), String(text[text.index(after: colon)...]))
    }

    var prefersKeepAlive: Bool {
        let connection = headers["connection"]?.lowercased()
        if httpVersion == "HTTP/1.0" {
            return connection == "keep-alive"
        }
        return connection != "close"
    }

    static func parse(_ data: Data) throws -> GatewayRequest? {
        guard let marker = data.range(of: Data([13, 10, 13, 10])) else {
            guard data.count <= 16_384 else { throw GatewayError.badRequest }
            return nil
        }
        let headerByteCount = data.distance(from: data.startIndex, to: marker.lowerBound)
        let headerEndOffset = headerByteCount + 4
        guard headerEndOffset <= 16_384,
              let text = String(data: data[data.startIndex..<marker.lowerBound], encoding: .isoLatin1) else {
            throw GatewayError.badRequest
        }
        let lines = text.components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: false)
        guard first.count == 3,
              (first[2] == "HTTP/1.1" || first[2] == "HTTP/1.0"),
              ["GET", "HEAD", "POST"].contains(String(first[0])),
              first[1].hasPrefix("/"),
              !first[1].hasPrefix("//"),
              !first[1].contains("#"),
              first[1].utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else {
            throw GatewayError.badRequest
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { throw GatewayError.badRequest }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty,
                  name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }),
                  value.utf8.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 != 127) }) else {
                throw GatewayError.badRequest
            }
            if let existing = headers[name] {
                // Cookie / Accept 等标准多值头允许合并，认证与长度头禁止重复
                guard !["authorization", "content-length", "range", "if-range", "host"].contains(name) else {
                    throw GatewayError.badRequest
                }
                headers[name] = existing + ", " + value
            } else {
                headers[name] = value
            }
        }
        guard headers["transfer-encoding"] == nil else { throw GatewayError.badRequest }
        let length: Int
        if let value = headers["content-length"] {
            guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let count = Int(value), count <= 4_096 else {
                throw GatewayError.badRequest
            }
            length = count
        } else {
            length = 0
        }
        guard first[0] == "POST" || length == 0 else { throw GatewayError.badRequest }
        let expectedBytes = headerEndOffset + length
        guard data.count >= expectedBytes else {
            guard expectedBytes <= 20_480 else { throw GatewayError.badRequest }
            return nil
        }
        let bodyStart = marker.upperBound
        let bodyEnd = data.index(bodyStart, offsetBy: length)
        let body = Data(data[bodyStart..<bodyEnd])
        return GatewayRequest(
            method: String(first[0]),
            target: String(first[1]),
            httpVersion: String(first[2]),
            headers: headers,
            body: body,
            consumedBytes: expectedBytes
        )
    }
}

enum GatewayError: LocalizedError {
    case badRequest
    case unavailable

    var errorDescription: String? {
        switch self {
        case .badRequest: "请求格式无效。"
        case .unavailable: "视频共享服务暂时不可用。"
        }
    }
}

/// 原生单设备 Wi-Fi HTTPS 流媒体网关：
/// - 校验连接来源位于同一局域网子网；
/// - 支持 HTTP/1.1 Keep-Alive 持久连接，避免拖动进度条时反复进行 TLS 握手；
/// - 使用 `pread` 256 KiB 分块直读原视频并按网络背压发送，无需外部 dufs 子进程。
final class PairingGateway: @unchecked Sendable {
    private static let maximumConnections = 64
    private static let streamChunkSize = 256 * 1_024

    private final class ManagedFileDescriptor: @unchecked Sendable {
        let fd: Int32
        init(_ fd: Int32) { self.fd = fd }
        deinit {
            if fd >= 0 { Darwin.close(fd) }
        }
    }

    private final class Client: @unchecked Sendable {
        let id = UUID()
        let connection: NWConnection
        let remoteIPv4: String?
        var buffer = Data()
        var deviceID: String?
        var lastActivity = Date()
        var activeFile: ManagedFileDescriptor?
        var isHandlingRequest = false
        var isReceiving = false
        var peerClosedRead = false
        var requestCount = 0
        var closed = false

        init(_ connection: NWConnection, remoteIPv4: String?) {
            self.connection = connection
            self.remoteIPv4 = remoteIPv4
        }

        func consumePrefix(_ count: Int) {
            if count >= buffer.count {
                buffer = Data()
            } else {
                buffer = Data(buffer.dropFirst(count))
            }
        }

        func closeFileIfNeeded() {
            activeFile = nil
        }
    }

    private let queue = DispatchQueue(label: "nearview.device-gateway", qos: .userInitiated)
    private let diskQueue = DispatchQueue(label: "nearview.file-streamer", qos: .userInitiated, attributes: .concurrent)
    private let registry: DeviceRegistry
    private let identity: ServerIdentity
    private let address: String
    private let netmask: UInt32
    private let rootName: String
    private let videoIndex: VideoIndex
    private let onChange: @Sendable () -> Void
    private let onDiagnostic: @Sendable (String) -> Void
    private let onFailure: @Sendable (String) -> Void

    private var listener: NWListener?
    private var clients: [UUID: Client] = [:]
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var isCancellingListener = false
    private var lastNotification = Date.distantPast
    private var startContinuation: CheckedContinuation<Void, Error>?
    private var stopCompletions: [@Sendable () -> Void] = []

    deinit {
        let pending = stopCompletions
        stopCompletions.removeAll()
        for callback in pending {
            callback()
        }
    }

    init(
        registry: DeviceRegistry,
        identity: ServerIdentity,
        address: String,
        netmask: UInt32,
        rootName: String,
        videoIndex: VideoIndex,
        onChange: @escaping @Sendable () -> Void,
        onDiagnostic: @escaping @Sendable (String) -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.registry = registry
        self.identity = identity
        self.address = address
        self.netmask = netmask
        self.rootName = rootName
        self.videoIndex = videoIndex
        self.onChange = onChange
        self.onDiagnostic = onDiagnostic
        self.onFailure = onFailure
    }

    func start() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [weak self] in
                    guard let self else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        guard !self.stopped else { throw CancellationError() }
                        let tls = NWProtocolTLS.Options()
                        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, self.identity.identity)
                        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
                        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")

                        let tcp = NWProtocolTCP.Options()
                        tcp.noDelay = true
                        tcp.enableKeepalive = true
                        tcp.keepaliveIdle = 30

                        let parameters = NWParameters(tls: tls, tcp: tcp)
                        parameters.allowLocalEndpointReuse = true
                        parameters.requiredLocalEndpoint = .hostPort(
                            host: NWEndpoint.Host(self.address),
                            port: NWEndpoint.Port(rawValue: UInt16(self.registry.port))!
                        )
                        let listener = try NWListener(using: parameters)
                        listener.service = NWListener.Service(
                            name: self.registry.serviceID.uuidString,
                            type: "_nearview._tcp",
                            txtRecord: NetService.data(fromTXTRecord: ["ipv4": Data(self.address.utf8)])
                        )
                        self.listener = listener
                        self.startContinuation = continuation
                        listener.stateUpdateHandler = { [weak self] state in
                            guard let self else { return }
                            switch state {
                            case .ready:
                                self.onDiagnostic("TLS listener ready address=\(self.address) port=\(self.registry.port)")
                                self.finishStarting()
                            case .failed(let error):
                                self.onDiagnostic("TLS listener failed [\(error.localizedDescription)]")
                                self.listener = nil
                                if self.startContinuation != nil { self.finishStarting(error) }
                                else if !self.stopped { self.onFailure(error.localizedDescription) }
                                self.flushStopCompletions()
                            case .cancelled:
                                self.listener = nil
                                self.finishStarting(CancellationError())
                                self.flushStopCompletions()
                            default:
                                break
                            }
                        }
                        listener.newConnectionHandler = { [weak self] connection in
                            self?.accept(connection)
                        }
                        listener.start(queue: self.queue)

                        self.queue.asyncAfter(deadline: .now() + 10) { [weak self] in
                            guard let self, self.startContinuation != nil else { return }
                            self.onDiagnostic("TLS listener startup timed out")
                            self.finishStarting(GatewayError.unavailable)
                            self.stop()
                        }

                        let timer = DispatchSource.makeTimerSource(queue: self.queue)
                        timer.schedule(deadline: .now() + 5, repeating: 5)
                        timer.setEventHandler { [weak self] in
                            guard let self else { return }
                            let now = Date()
                            for client in Array(self.clients.values) {
                                let timeout: TimeInterval = client.isHandlingRequest ? 180 : 90
                                if now.timeIntervalSince(client.lastActivity) > timeout {
                                    self.onDiagnostic("closing idle/stalled client ip=\(client.remoteIPv4 ?? "unknown") handling=\(client.isHandlingRequest) reqs=\(client.requestCount)")
                                    self.close(client)
                                }
                            }
                        }
                        self.timer = timer
                        timer.resume()
                    } catch {
                        self.onDiagnostic("TLS listener setup failed [\(error.localizedDescription)]")
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: { self.stop() }
    }

    private func finishStarting(_ error: Error? = nil) {
        guard let continuation = startContinuation else { return }
        startContinuation = nil
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }

    private func flushStopCompletions() {
        isCancellingListener = false
        guard !stopCompletions.isEmpty else { return }
        let callbacks = stopCompletions
        stopCompletions.removeAll()
        for callback in callbacks {
            callback()
        }
    }

    func stop(completion: @escaping @Sendable () -> Void = {}) {
        queue.async { [self] in
            self.stopCompletions.append(completion)
            self.stopped = true
            self.finishStarting(CancellationError())
            self.timer?.cancel()
            self.timer = nil
            for client in Array(self.clients.values) {
                self.close(client)
            }
            if let activeListener = self.listener {
                self.listener = nil
                self.isCancellingListener = true
                activeListener.cancel()
                self.queue.asyncAfter(deadline: .now() + .milliseconds(400)) { [self] in
                    self.flushStopCompletions()
                }
            } else if !self.isCancellingListener {
                self.flushStopCompletions()
            }
        }
    }

    func disconnect(_ id: String?) {
        guard let id else { return }
        queue.async {
            self.disconnectNow(id)
        }
    }

    private func disconnectNow(_ id: String) {
        for client in Array(clients.values) where client.deviceID == id {
            close(client)
        }
    }

    private static func extractIPv4(from endpoint: NWEndpoint) -> String? {
        guard case let .hostPort(host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let addr):
            let raw = addr.rawValue
            guard raw.count == 4 else { return nil }
            return raw.withUnsafeBytes { ptr -> String in
                let b = ptr.bindMemory(to: UInt8.self)
                return "\(b[0]).\(b[1]).\(b[2]).\(b[3])"
            }
        default:
            let text = String(describing: host)
            let clean = text.split(separator: "%").first.map(String.init) ?? text
            return PairingPayload.isPrivateIPv4(clean) ? clean : nil
        }
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped else { connection.cancel(); return }
        guard clients.count < Self.maximumConnections else {
            connection.cancel()
            return
        }
        let remoteIP = Self.extractIPv4(from: connection.endpoint)
        // 仅允许同一 Wi-Fi 子网内的私有 IPv4 设备接入
        guard let remoteIP, PairingPayload.inSameSubnet(remoteIP, address, netmask: netmask) else {
            onDiagnostic("connection rejected: non-same-subnet peer \(remoteIP ?? "unknown")")
            connection.cancel()
            return
        }

        let client = Client(connection, remoteIPv4: remoteIP)
        clients[client.id] = client
        connection.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .ready:
                self.readNextRequest(client)
            case .failed, .cancelled:
                self.close(client)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func close(_ client: Client) {
        guard !client.closed else { return }
        client.closed = true
        client.closeFileIfNeeded()
        client.connection.stateUpdateHandler = nil
        client.connection.cancel()
        clients.removeValue(forKey: client.id)
    }

    private func readNextRequest(_ client: Client) {
        guard !stopped, !client.closed, !client.isHandlingRequest else { return }
        if !client.buffer.isEmpty {
            do {
                if let request = try GatewayRequest.parse(client.buffer) {
                    client.consumePrefix(request.consumedBytes)
                    client.isHandlingRequest = true
                    client.requestCount += 1
                    client.lastActivity = Date()
                    armReceiveIfNeeded(client)
                    route(request, client: client)
                    return
                }
            } catch {
                onDiagnostic("request parse failed buffered=\(client.buffer.count) reqs=\(client.requestCount) [\(error.localizedDescription)]")
                replyJSON(client, status: 400, body: Data("请求格式无效。".utf8), keepAlive: false)
                return
            }
        }
        if client.peerClosedRead {
            close(client)
            return
        }
        armReceiveIfNeeded(client)
    }

    private func armReceiveIfNeeded(_ client: Client) {
        guard !stopped, !client.closed, !client.isReceiving, !client.peerClosedRead else { return }
        client.isReceiving = true
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self, weak client] data, _, complete, error in
            guard let self, let client, !client.closed else { return }
            client.isReceiving = false
            if error != nil {
                self.close(client)
                return
            }
            if let data, !data.isEmpty {
                client.lastActivity = Date()
                if client.buffer.count + data.count > 32_768 {
                    self.onDiagnostic("client buffer overflow bytes=\(client.buffer.count + data.count) reqs=\(client.requestCount)")
                    self.close(client)
                    return
                }
                client.buffer.append(data)
            }
            if complete {
                client.peerClosedRead = true
                if client.activeFile != nil || (!client.isHandlingRequest && client.buffer.isEmpty) {
                    self.close(client)
                    return
                }
            }
            if !client.isHandlingRequest {
                self.readNextRequest(client)
            } else if !client.peerClosedRead {
                self.armReceiveIfNeeded(client)
            }
        }
    }

    private func finishRequest(_ client: Client, keepAlive: Bool) {
        guard !client.closed else { return }
        client.closeFileIfNeeded()
        client.isHandlingRequest = false
        client.lastActivity = Date()
        if keepAlive && !stopped && (!client.peerClosedRead || !client.buffer.isEmpty) {
            readNextRequest(client)
        } else {
            close(client)
        }
    }

    private func serverStatus(revision: UInt64) -> SharedServerStatus {
        SharedServerStatus(rootName: rootName, catalogRevision: revision, catalogSessionID: videoIndex.catalogSessionID, rootID: videoIndex.rootID)
    }

    private func replyJSON(
        _ client: Client,
        status: Int = 200,
        body: Data,
        head: Bool = false,
        keepAlive: Bool = true,
        catalogStatus: String? = nil
    ) {
        guard !client.closed else { return }
        let reason = Self.httpReason(for: status)
        let connectionHeader = keepAlive ? "keep-alive" : "close"
        var header = "HTTP/1.1 \(status) \(reason)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Content-Type: application/json; charset=utf-8\r\n"
        if let catalogStatus { header += "\(SharedServerStatus.catalogHeader): \(catalogStatus)\r\n" }
        header += "Cache-Control: no-store\r\n"
        header += "Connection: \(connectionHeader)\r\n"
        if keepAlive { header += "Keep-Alive: timeout=90\r\n" }
        header += "\r\n"

        var packet = Data(header.utf8)
        if !head { packet.append(body) }
        client.connection.send(content: packet, completion: .contentProcessed { [weak self, weak client] sendError in
            guard let self, let client else { return }
            if sendError != nil {
                self.close(client)
            } else {
                self.finishRequest(client, keepAlive: keepAlive)
            }
        })
    }

    private func route(_ request: GatewayRequest, client: Client) {
        guard let components = URLComponents(string: "http://localhost" + request.target),
              components.path.hasPrefix(registry.pathPrefix + "/"),
              !components.path.contains("\\"),
              !components.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let (username, secret) = request.basic else {
            replyJSON(client, status: 401, body: Data("授权已失效，请重新配对。".utf8), keepAlive: false)
            return
        }

        let keepAlive = request.prefersKeepAlive
        let suffix = String(components.path.dropFirst(registry.pathPrefix.count + 1))

        if suffix == "__nearview_telemetry" {
            reportDiagnostic(request, client: client, username: username, secret: secret, keepAlive: keepAlive)
            return
        }

        do {
            if suffix == "__nearview_pair", request.method == "POST" {
                let claim = try JSONDecoder().decode(PairingClaim.self, from: request.body)
                let result = try registry.claim(
                    claim,
                    username: username,
                    token: secret,
                    host: address,
                    pin: identity.publicKeySHA256,
                    rootName: rootName
                )
                if let replaced = result.replaced, replaced != claim.deviceID {
                    disconnectNow(replaced)
                }
                onChange()
                replyJSON(client, body: try JSONEncoder().encode(result.payload), keepAlive: keepAlive)
                return
            }

            guard request.method == "GET" || request.method == "HEAD" else {
                throw GatewayError.badRequest
            }
            guard let id = registry.authorize(username: username, token: secret) else {
                replyJSON(client, status: 401, body: Data("授权已失效，请重新配对。".utf8), keepAlive: false)
                return
            }
            client.deviceID = id
            if Date().timeIntervalSince(lastNotification) >= 5 {
                lastNotification = Date()
                onChange()
            }

            if let expectedRoot = request.headers[SharedServerStatus.rootHeader.lowercased()], expectedRoot != videoIndex.rootID {
                replyJSON(client, status: 409, body: Data("共享文件夹已切换。".utf8), head: request.method == "HEAD", keepAlive: keepAlive)
                return
            }
            if suffix == "__nearview_status" {
                let status = serverStatus(revision: videoIndex.revision)
                replyJSON(client, body: try JSONEncoder().encode(status), head: request.method == "HEAD", keepAlive: keepAlive)
            } else if suffix == "__nearview_catalog" {
                try serveCatalog(components: components, method: request.method, client: client, keepAlive: keepAlive)
            } else if suffix == "__nearview_subtitles" {
                serveSubtitleCatalog(components: components, method: request.method, client: client, keepAlive: keepAlive)
            } else if suffix == "__nearview_subtitle" {
                let items = components.queryItems ?? []
                guard items.count == 1, items[0].name == "path",
                      let path = items[0].value, !path.isEmpty else {
                    replyJSON(client, status: 400, body: Data("字幕请求路径无效。".utf8), head: request.method == "HEAD", keepAlive: keepAlive)
                    return
                }
                let pathParts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                guard let name = pathParts.last, VideoCatalog.isSubtitle(name),
                      pathParts.allSatisfy({ VideoCatalog.validEntryName($0) }) else {
                    replyJSON(client, status: 400, body: Data("字幕请求路径无效。".utf8), head: request.method == "HEAD", keepAlive: keepAlive)
                    return
                }
                serveSharedFile(pathParts: pathParts, isSubtitle: true, request: request, client: client, keepAlive: keepAlive)
            } else {
                let pathParts = suffix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                guard !pathParts.isEmpty else {
                    replyJSON(client, status: 404, body: Data(), head: request.method == "HEAD", keepAlive: keepAlive)
                    return
                }
                serveSharedFile(pathParts: pathParts, isSubtitle: false, request: request, client: client, keepAlive: keepAlive)
            }
        } catch DeviceRegistry.Failure.unauthorized {
            replyJSON(client, status: 401, body: Data(DeviceRegistry.Failure.unauthorized.localizedDescription.utf8), keepAlive: false)
        } catch {
            onDiagnostic("request failed [\(error.localizedDescription)]")
            replyJSON(client, status: 400, body: Data(error.localizedDescription.utf8), keepAlive: false)
        }
    }

    private func serveCatalog(
        components: URLComponents,
        method: String,
        client: Client,
        keepAlive: Bool
    ) throws {
        let items = components.queryItems ?? []
        let paths = items.filter { $0.name == "path" }
        let offsets = items.filter { $0.name == "offset" }
        guard (items.count == 1 || items.count == 2),
              paths.count == 1,
              offsets.count == items.count - 1,
              items.allSatisfy({ $0.name == "path" || $0.name == "offset" }),
              let relative = paths[0].value,
              relative.isEmpty || relative.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ VideoCatalog.validEntryName(String($0)) }) else {
            throw GatewayError.badRequest
        }
        let offset: Int
        if let value = offsets.first?.value {
            guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let parsed = Int(value), parsed >= 0, parsed % VideoCatalog.pageSize == 0 else {
                throw GatewayError.badRequest
            }
            offset = parsed
        } else {
            offset = 0
        }
        guard let result = videoIndex.catalogPage(path: relative, offset: offset, offsetProvided: !offsets.isEmpty) else {
            onDiagnostic("catalog miss status=404 path=\(relative.isEmpty ? "/" : relative) offset=\(offset) connReq=#\(client.requestCount)")
            replyJSON(client, status: 404, body: Data("视频目录不存在或已移除。".utf8), head: method == "HEAD", keepAlive: keepAlive)
            return
        }
        if result.requiresPaginationUpgrade {
            replyJSON(client, status: 413, body: Data("此目录需要新版 iOS App 分段读取。".utf8), head: method == "HEAD", keepAlive: keepAlive)
            return
        }
        if offset == 0 {
            onDiagnostic("catalog ok path=\(relative.isEmpty ? "/" : relative) bytes=\(result.data.count) rev=\(result.revision) connReq=#\(client.requestCount)")
        }
        // 状态随目录页返回，版本号与该页在同一个索引锁内取出。
        let metadata = try JSONEncoder().encode(serverStatus(revision: result.revision)).base64EncodedString()
        replyJSON(client, body: result.data, head: method == "HEAD", keepAlive: keepAlive, catalogStatus: metadata)
    }

    private func serveSubtitleCatalog(
        components: URLComponents,
        method: String,
        client: Client,
        keepAlive: Bool
    ) {
        let items = components.queryItems ?? []
        guard items.count == 1, items[0].name == "path",
              let path = items[0].value, !path.isEmpty else {
            replyJSON(client, status: 400, body: Data("字幕查询参数无效。".utf8), head: method == "HEAD", keepAlive: keepAlive)
            return
        }
        let pathParts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let videoName = pathParts.last, VideoCatalog.isVideo(videoName),
              pathParts.allSatisfy(VideoCatalog.validEntryName) else {
            replyJSON(client, status: 400, body: Data("字幕查询路径无效。".utf8), head: method == "HEAD", keepAlive: keepAlive)
            return
        }

        let index = videoIndex
        diskQueue.async { [weak self, weak client] in
            let result = Result {
                let catalog = try index.subtitleCatalog(forVideoComponents: pathParts)
                let data = try JSONEncoder().encode(catalog)
                guard data.count <= SubtitleCatalog.maximumEncodedBytes else { throw GatewayError.badRequest }
                return data
            }
            guard let self else { return }
            self.queue.async { [weak self, weak client] in
                guard let self, let client, !self.stopped, !client.closed else { return }
                switch result {
                case .success(let data):
                    self.replyJSON(client, body: data, head: method == "HEAD", keepAlive: keepAlive)
                case .failure:
                    self.replyJSON(
                        client,
                        status: 404,
                        body: Data("视频或匹配字幕不存在。".utf8),
                        head: method == "HEAD",
                        keepAlive: keepAlive
                    )
                }
            }
        }
    }

    private func serveSharedFile(
        pathParts: [String],
        isSubtitle: Bool,
        request: GatewayRequest,
        client: Client,
        keepAlive: Bool
    ) {
        let index = videoIndex
        let joinedPath = pathParts.joined(separator: "/")
        diskQueue.async { [weak self, weak client] in
            let openResult = Result {
                if isSubtitle {
                    return try index.openSubtitleFile(relativeComponents: pathParts)
                }
                return try index.openVideoFile(relativeComponents: pathParts)
            }
            guard let self else {
                if case .success(let opened) = openResult { Darwin.close(opened.descriptor) }
                return
            }
            self.queue.async { [weak self, weak client] in
                guard let self, let client, !self.stopped, !client.closed else {
                    if case .success(let opened) = openResult { Darwin.close(opened.descriptor) }
                    return
                }
                let opened: OpenedVideoFile
                switch openResult {
                case .success(let file):
                    opened = file
                case .failure:
                    self.onDiagnostic("stream miss status=404 method=\(request.method) path=\(joinedPath) connReq=#\(client.requestCount)")
                    self.replyJSON(client, status: 404, body: Data("视频文件不存在或已被移除。".utf8), head: request.method == "HEAD", keepAlive: keepAlive)
                    return
                }

                let managedFile = ManagedFileDescriptor(opened.descriptor)
                client.activeFile = managedFile

                // 显式源版本校验（若请求携带 X-Nearview-Source-Version 且不匹配，返回 409）
                if let expectedVersion = request.headers[NearviewSourceVersion.header.lowercased()],
                   expectedVersion != opened.etag {
                    self.onDiagnostic("stream version conflict status=409 path=\(joinedPath) expected=\(expectedVersion) actual=\(opened.etag)")
                    self.replyJSON(client, status: 409, body: Data("视频源文件已更新。".utf8), head: request.method == "HEAD", keepAlive: keepAlive)
                    return
                }

                // 处理 Range 与 If-Range（符合 RFC 9110）
                var rangeHeader = request.headers["range"]
                if let ifRange = request.headers["if-range"], ifRange != opened.etag {
                    rangeHeader = nil
                }

                let status: Int
                let lower: Int64
                let upper: Int64
                var contentRangeHeader: String?

                if let rangeHeader {
                    switch Self.parseByteRange(rangeHeader, fileSize: opened.size) {
                    case .satisfiable(let start, let end):
                        status = 206
                        lower = start
                        upper = end
                        contentRangeHeader = "bytes \(start)-\(end)/\(opened.size)"
                    case .multipartOrUnsupported:
                        // 对多段 Range 回退返回完整 200 OK，保证标准播放器兼容
                        status = 200
                        lower = 0
                        upper = opened.size - 1
                    case .unsatisfiable:
                        self.sendStreamHeaders(
                            client: client,
                            status: 416,
                            contentType: opened.contentType,
                            contentLength: 0,
                            etag: opened.etag,
                            contentRange: "bytes */\(opened.size)",
                            keepAlive: keepAlive
                        ) { [weak self, weak client] ok in
                            guard let self, let client else { return }
                            if ok { self.finishRequest(client, keepAlive: keepAlive) } else { self.close(client) }
                        }
                        return
                    }
                } else {
                    status = 200
                    lower = 0
                    upper = opened.size - 1
                }

                let contentLength = upper - lower + 1
                let isHead = request.method == "HEAD"
                if isHead || lower == 0 {
                    self.onDiagnostic("stream open method=\(request.method) path=\(joinedPath) range=\(rangeHeader ?? "full") status=\(status) size=\(opened.size) connReq=#\(client.requestCount)")
                }

                self.sendStreamHeaders(
                    client: client,
                    status: status,
                    contentType: opened.contentType,
                    contentLength: contentLength,
                    etag: opened.etag,
                    contentRange: contentRangeHeader,
                    keepAlive: keepAlive
                ) { [weak self, weak client] ok in
                    guard let self, let client, !client.closed else { return }
                    guard ok else { self.close(client); return }
                    if isHead {
                        self.finishRequest(client, keepAlive: keepAlive)
                    } else {
                        self.streamFileBody(client: client, file: managedFile, offset: lower, remaining: contentLength, keepAlive: keepAlive)
                    }
                }
            }
        }
    }

    private func sendStreamHeaders(
        client: Client,
        status: Int,
        contentType: String,
        contentLength: Int64,
        etag: String,
        contentRange: String?,
        keepAlive: Bool,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        let reason = Self.httpReason(for: status)
        var header = "HTTP/1.1 \(status) \(reason)\r\n"
        header += "Accept-Ranges: bytes\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(contentLength)\r\n"
        header += "ETag: \(etag)\r\n"
        header += "\(NearviewSourceVersion.header): \(etag)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n"
        if keepAlive { header += "Keep-Alive: timeout=90\r\n" }
        if let contentRange { header += "Content-Range: \(contentRange)\r\n" }
        header += "\r\n"

        client.connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard let self else { completion(false); return }
            self.queue.async {
                completion(error == nil)
            }
        })
    }

    private func streamFileBody(
        client: Client,
        file: ManagedFileDescriptor,
        offset: Int64,
        remaining: Int64,
        keepAlive: Bool
    ) {
        guard !stopped, !client.closed else { return }
        guard remaining > 0 else {
            finishRequest(client, keepAlive: keepAlive)
            return
        }
        let toRead = Int(min(Int64(Self.streamChunkSize), remaining))
        diskQueue.async { [weak self, weak client, file] in
            guard let self, let client else { return }
            var chunk = Data(count: toRead)
            let bytesRead = chunk.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let base = rawBuffer.baseAddress else { return -1 }
                while true {
                    let result = Darwin.pread(file.fd, base, toRead, off_t(offset))
                    if result < 0 && errno == EINTR { continue }
                    return result
                }
            }
            if bytesRead > 0 && bytesRead < toRead {
                chunk.removeSubrange(bytesRead..<toRead)
            }
            let payloadChunk = bytesRead > 0 ? chunk : nil
            self.queue.async { [weak self, weak client, file] in
                guard let self, let client, !client.closed, client.activeFile === file else { return }
                guard let payloadChunk, !payloadChunk.isEmpty else {
                    self.close(client)
                    return
                }
                client.lastActivity = Date()
                let nextOffset = offset + Int64(payloadChunk.count)
                let nextRemaining = remaining - Int64(payloadChunk.count)
                client.connection.send(content: payloadChunk, completion: .contentProcessed { [weak self, weak client] sendError in
                    guard let self, let client, !client.closed else { return }
                    if sendError != nil {
                        // 播放器探测文件头/尾后主动关闭连接属于正常 HTTP Range 行为，静默释放即可
                        self.close(client)
                    } else if nextRemaining == 0 {
                        self.finishRequest(client, keepAlive: keepAlive)
                    } else {
                        self.streamFileBody(client: client, file: file, offset: nextOffset, remaining: nextRemaining, keepAlive: keepAlive)
                    }
                })
            }
        }
    }

    private enum RangeParseResult {
        case satisfiable(Int64, Int64)
        case multipartOrUnsupported
        case unsatisfiable
    }

    private static func parseByteRange(_ header: String, fileSize: Int64) -> RangeParseResult {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > 6, trimmed.prefix(6).lowercased() == "bytes=" else { return .multipartOrUnsupported }
        let spec = trimmed.dropFirst(6)
        if spec.contains(",") { return .multipartOrUnsupported }
        guard let dash = spec.firstIndex(of: "-") else { return .unsatisfiable }
        let startPart = spec[..<dash].trimmingCharacters(in: .whitespaces)
        let endPart = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespaces)

        if startPart.isEmpty {
            guard let suffix = Int64(endPart), suffix > 0 else { return .unsatisfiable }
            let lower = max(0, fileSize - suffix)
            return .satisfiable(lower, fileSize - 1)
        }
        guard let lower = Int64(startPart), lower >= 0 else { return .unsatisfiable }
        guard lower < fileSize else { return .unsatisfiable }
        if endPart.isEmpty {
            return .satisfiable(lower, fileSize - 1)
        }
        guard let rawUpper = Int64(endPart), rawUpper >= lower else { return .unsatisfiable }
        return .satisfiable(lower, min(rawUpper, fileSize - 1))
    }

    private static func httpReason(for status: Int) -> String {
        switch status {
        case 200: "OK"
        case 206: "Partial Content"
        case 304: "Not Modified"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 409: "Conflict"
        case 413: "Payload Too Large"
        case 416: "Range Not Satisfiable"
        case 503: "Service Unavailable"
        default: "Error"
        }
    }

    private func reportDiagnostic(
        _ request: GatewayRequest,
        client: Client,
        username: String,
        secret: String,
        keepAlive: Bool
    ) {
        guard request.method == "POST" else {
            replyJSON(client, status: 400, body: Data("请求格式无效。".utf8), keepAlive: false)
            return
        }
        guard let id = registry.authorize(username: username, token: secret) else {
            replyJSON(client, status: 401, body: Data("授权已失效，请重新配对。".utf8), keepAlive: false)
            return
        }
        do {
            let report = try JSONDecoder().decode(DeviceDiagnosticReport.self, from: request.body)
            guard validDiagnostic(report) else { throw GatewayError.badRequest }
            client.deviceID = id
            if Date().timeIntervalSince(lastNotification) >= 5 {
                lastNotification = Date()
                onChange()
            }
            let message = String(report.message.unicodeScalars.prefix(256).map {
                CharacterSet.controlCharacters.contains($0) ? " " : String($0)
            }.joined())
            onDiagnostic(
                "iOS error device=\(id) event=\(report.eventID.uuidString) operation=\(report.operation) " +
                "domain=\(report.errorDomain) code=\(report.errorCode) message=\(message)"
            )
            replyJSON(client, body: Data(), keepAlive: keepAlive)
        } catch {
            replyJSON(client, status: 400, body: Data("诊断记录无效。".utf8), keepAlive: false)
        }
    }

    private func validDiagnostic(_ report: DeviceDiagnosticReport) -> Bool {
        let domainCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let operationCharacters = domainCharacters.union(CharacterSet(charactersIn: " "))
        return !report.operation.isEmpty && report.operation.utf8.count <= 64 &&
            report.operation.unicodeScalars.allSatisfy(operationCharacters.contains) &&
            !report.errorDomain.isEmpty && report.errorDomain.utf8.count <= 128 &&
            report.errorDomain.unicodeScalars.allSatisfy(domainCharacters.contains) &&
            report.message.utf8.count <= 1_024
    }
}
