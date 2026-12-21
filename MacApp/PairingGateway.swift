import CryptoKit
import Foundation
import Network
struct GatewayRequest {
    let method: String
    let target: String
    let headers: [String: String]
    let body: Data

    var basic: (String, String)? {
        guard let value = headers["authorization"], value.hasPrefix("Basic "),
              let data = Data(base64Encoded: String(value.dropFirst(6))),
              let text = String(data: data, encoding: .utf8), let colon = text.firstIndex(of: ":") else { return nil }
        return (String(text[..<colon]), String(text[text.index(after: colon)...]))
    }

    // 一条连接只接受一个固定长度请求，拒绝重复报头、分块请求及流水线数据。
    static func parse(_ data: Data) throws -> GatewayRequest? {
        guard data.count <= 20_480 else { throw GatewayError.badRequest }
        guard let marker = data.range(of: Data([13, 10, 13, 10])) else {
            guard data.count <= 16_384 else { throw GatewayError.badRequest }
            return nil
        }
        guard marker.upperBound <= 16_384,
              let text = String(data: data[..<marker.lowerBound], encoding: .ascii) else { throw GatewayError.badRequest }
        let lines = text.components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: false)
        guard first.count == 3, first[2] == "HTTP/1.1" || first[2] == "HTTP/1.0",
              ["GET", "HEAD", "POST"].contains(String(first[0])), first[1].hasPrefix("/"), !first[1].hasPrefix("//"),
              !first[1].contains("#"), first[1].utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { throw GatewayError.badRequest }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw GatewayError.badRequest }
            let name = String(line[..<colon]).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  value.utf8.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 < 127) }), headers[name] == nil else { throw GatewayError.badRequest }
            headers[name] = value
        }
        guard headers["transfer-encoding"] == nil, headers["expect"] == nil else { throw GatewayError.badRequest }
        let length: Int
        if let value = headers["content-length"] {
            guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }), let count = Int(value), count <= 4_096 else { throw GatewayError.badRequest }
            length = count
        } else { length = 0 }
        guard first[0] == "POST" || length == 0 else { throw GatewayError.badRequest }
        let expected = marker.upperBound + length
        guard data.count <= expected else { throw GatewayError.badRequest }
        guard data.count == expected else { return nil }
        return GatewayRequest(method: String(first[0]), target: String(first[1]), headers: headers, body: Data(data[marker.upperBound...]))
    }
}

enum GatewayError: LocalizedError {
    case badRequest, unavailable
    var errorDescription: String? {
        switch self {
        case .badRequest: "请求格式无效。"
        case .unavailable: "视频共享服务暂时不可用。"
        }
    }
}

final class PairingGateway: @unchecked Sendable {
    // Five paired phones can use 24 range requests each without filling the shared 128 slots.
    private static let maximumConnectionsPerHost = 24
    private static let maximumIncompleteConnectionsPerHost = 8

    private final class Client: @unchecked Sendable {
        let id = UUID()
        let connection: NWConnection
        var backend: NWConnection?
        var header = Data()
        var deviceID: String?
        var lastActivity = Date()
        var parsed = false
        var closed = false
        var sourceValidator: String?
        var sourceTarget: String?
        var responseHeader = Data()
        var responseHeaderSent = false
        var remoteHost: String {
            guard case let .hostPort(host, _) = connection.endpoint else { return "unknown" }
            return String(describing: host)
        }
        init(_ connection: NWConnection) { self.connection = connection }
    }
    private let queue = DispatchQueue(label: "nearview.device-gateway", qos: .userInitiated)
    private let registry: DeviceRegistry
    private let identity: ServerIdentity
    private let address: String
    private let rootName: String
    private let rootURL: URL
    private let backendPort: UInt16
    private let backendAuth: String
    private let indexDirectory: URL
    private let indexKey: SymmetricKey
    private let onChange: @Sendable () -> Void
    private let onDiagnostic: @Sendable (String) -> Void
    private let onFailure: @Sendable (String) -> Void
    private var listener: NWListener?
    private var clients: [UUID: Client] = [:]
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var lastNotification = Date.distantPast
    private var startContinuation: CheckedContinuation<Void, Error>?

    init(registry: DeviceRegistry, identity: ServerIdentity, address: String, rootName: String, rootURL: URL,
         backendPort: UInt16, backendCredential: DeviceRegistry.Credential, indexDirectory: URL,
         indexPayload: PairingPayload, onChange: @escaping @Sendable () -> Void,
         onDiagnostic: @escaping @Sendable (String) -> Void,
         onFailure: @escaping @Sendable (String) -> Void) {
        self.registry = registry
        self.identity = identity
        self.address = address
        self.rootName = rootName
        self.rootURL = rootURL
        self.backendPort = backendPort
        backendAuth = Data("\(backendCredential.username):\(backendCredential.password)".utf8).base64EncodedString()
        self.indexDirectory = indexDirectory
        indexKey = VideoCatalog.key(for: indexPayload)
        self.onChange = onChange
        self.onDiagnostic = onDiagnostic
        self.onFailure = onFailure
    }

    func start() async throws {
        try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    guard !self.stopped else { throw CancellationError() }
                    let tls = NWProtocolTLS.Options()
                    sec_protocol_options_set_local_identity(tls.securityProtocolOptions, self.identity.identity)
                    sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
                    let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
                    parameters.allowLocalEndpointReuse = true
                    parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(self.address), port: NWEndpoint.Port(rawValue: UInt16(self.registry.port))!)
                    let listener = try NWListener(using: parameters)
                    listener.service = NWListener.Service(name: self.registry.serviceID.uuidString, type: "_nearview._tcp",
                                                          txtRecord: NetService.data(fromTXTRecord: ["ipv4": Data(self.address.utf8)]))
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
                            if self.startContinuation != nil { self.finishStarting(error) }
                            else if !self.stopped { self.onFailure(error.localizedDescription) }
                        case .cancelled:
                            if !self.stopped { self.onDiagnostic("TLS listener cancelled unexpectedly") }
                            self.finishStarting(CancellationError())
                        default: break
                        }
                    }
                    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                    listener.start(queue: self.queue)
                    self.queue.asyncAfter(deadline: .now() + 10) { [weak self] in
                        guard let self, self.startContinuation != nil else { return }
                        self.onDiagnostic("TLS listener startup timed out")
                        self.finishStarting(GatewayError.unavailable)
                        self.stop()
                    }
                    let timer = DispatchSource.makeTimerSource(queue: self.queue)
                    timer.schedule(deadline: .now() + 2, repeating: 2)
                    timer.setEventHandler { [weak self] in
                        guard let self else { return }
                        // 大文件弱网传输可能短暂停顿，已解析的流允许 2 分钟无数据。
                        for client in Array(self.clients.values) where Date().timeIntervalSince(client.lastActivity) > (client.parsed ? 120 : 10) { self.close(client) }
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

    func stop(completion: @escaping @Sendable () -> Void = {}) {
        queue.async {
            self.stopped = true
            self.finishStarting(CancellationError())
            self.listener?.cancel()
            self.listener = nil
            self.timer?.cancel()
            self.timer = nil
            for client in Array(self.clients.values) { self.close(client) }
            completion()
        }
    }

    func disconnect(_ id: String) {
        queue.async { self.disconnectNow(id) }
    }

    private func disconnectNow(_ id: String) {
        for client in Array(clients.values) where client.deviceID == id { close(client) }
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped else { connection.cancel(); return }
        guard clients.count < 128 else {
            onDiagnostic("connection rejected: client limit reached")
            connection.cancel()
            return
        }
        let client = Client(connection)
        let sameHost = clients.values.filter { $0.remoteHost == client.remoteHost }
        guard sameHost.count < Self.maximumConnectionsPerHost else {
            onDiagnostic("connection rejected: client limit reached for source")
            connection.cancel()
            return
        }
        guard sameHost.filter({ !$0.parsed }).count < Self.maximumIncompleteConnectionsPerHost else {
            onDiagnostic("connection rejected: incomplete request limit reached for source")
            connection.cancel()
            return
        }
        clients[client.id] = client
        connection.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .ready: self.readRequest(client)
            case .failed(let error):
                self.onDiagnostic("device connection failed [\(error.localizedDescription)]")
                self.close(client)
            case .cancelled: self.close(client)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func close(_ client: Client) {
        guard !client.closed else { return }
        client.closed = true
        client.connection.stateUpdateHandler = nil
        client.backend?.stateUpdateHandler = nil
        client.backend?.cancel()
        client.connection.cancel()
        clients.removeValue(forKey: client.id)
    }

    private func readRequest(_ client: Client) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { [weak self, weak client] data, _, complete, error in
            guard let self, let client, !client.closed else { return }
            if let data { client.header.append(data) }
            do {
                if let request = try GatewayRequest.parse(client.header) {
                    client.parsed = true
                    client.header.removeAll()
                    self.route(request, client: client)
                } else if complete || error != nil {
                    if let error { self.onDiagnostic("device request receive failed [\(error.localizedDescription)]") }
                    self.close(client)
                } else { self.readRequest(client) }
            } catch {
                self.onDiagnostic("request parse failed [\(error.localizedDescription)]")
                self.reply(client, status: 400, body: Data("请求格式无效。".utf8))
            }
        }
    }

    private func reply(_ client: Client, status: Int = 200, body: Data, head: Bool = false) {
        guard !client.closed else { return }
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 409: "Conflict", 413: "Payload Too Large", 503: "Service Unavailable"][status] ?? "Error"
        var data = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Length: \(body.count)\r\nContent-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        if !head { data.append(body) }
        client.connection.send(content: data, completion: .contentProcessed { [weak self, weak client] error in
            guard let self, let client else { return }
            if let error { self.onDiagnostic("HTTP reply send failed [\(error.localizedDescription)]") }
            self.close(client)
        })
    }

    private func route(_ request: GatewayRequest, client: Client) {
        guard let components = URLComponents(string: "http://localhost" + request.target),
              components.path.hasPrefix(registry.pathPrefix + "/"),
              !components.path.contains("\\"), !components.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let (username, secret) = request.basic else {
            onDiagnostic("request rejected: invalid path or missing authorization")
            reply(client, status: 401, body: Data("授权已失效，请重新配对。".utf8))
            return
        }
        let suffix = String(components.path.dropFirst(registry.pathPrefix.count + 1))
        if suffix == "__nearview_telemetry" {
            reportDiagnostic(request, client: client, username: username, secret: secret)
            return
        }
        do {
            if suffix == "__nearview_pair", request.method == "POST" {
                let claim = try JSONDecoder().decode(PairingClaim.self, from: request.body)
                let result = try registry.claim(claim, username: username, password: secret, host: address,
                                                pin: identity.publicKeySHA256, rootName: rootName)
                if let id = result.replaced { disconnectNow(id) }
                onChange()
                reply(client, body: try JSONEncoder().encode(result.payload))
                return
            }
            guard request.method == "GET" || request.method == "HEAD" else { throw GatewayError.badRequest }
            guard let id = registry.authorize(username: username, password: secret) else {
                onDiagnostic("request rejected: authorization failed")
                reply(client, status: 401, body: Data("授权已失效，请重新配对。".utf8))
                return
            }
            client.deviceID = id
            if Date().timeIntervalSince(lastNotification) >= 5 { lastNotification = Date(); onChange() }
            if suffix == "__nearview_status" {
                reply(client, body: try JSONEncoder().encode(SharedServerStatus(rootName: rootName)), head: request.method == "HEAD")
            } else if suffix == "__nearview_catalog" {
                let items = components.queryItems ?? []
                let paths = items.filter { $0.name == "path" }
                let offsets = items.filter { $0.name == "offset" }
                guard (items.count == 1 || items.count == 2), paths.count == 1,
                      offsets.count == items.count - 1,
                      items.allSatisfy({ $0.name == "path" || $0.name == "offset" }),
                      let relative = paths[0].value,
                      relative.isEmpty || relative.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ VideoCatalog.validName(String($0)) }) else {
                    throw GatewayError.badRequest
                }
                let offset: Int
                if let value = offsets.first?.value {
                    guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
                          let parsed = Int(value), parsed >= 0, parsed % VideoCatalog.pageSize == 0 else { throw GatewayError.badRequest }
                    offset = parsed
                } else { offset = 0 }
                let location = indexDirectory.appendingPathComponent(VideoCatalog.fileName(for: relative, offset: offset))
                guard let size = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= VideoCatalog.maximumBytes + 28 else { throw GatewayError.badRequest }
                let encrypted = try Data(contentsOf: location)
                let data = try AES.GCM.open(AES.GCM.SealedBox(combined: encrypted), using: indexKey,
                                            authenticating: VideoCatalog.associatedData(for: relative, offset: offset))
                let components = relative.isEmpty ? [] : relative.split(separator: "/").map(String.init)
                let page = try VideoCatalog.decode(data, components: components, offset: offset)
                if offsets.isEmpty, page.nextOffset != nil {
                    reply(client, status: 413, body: Data("此目录需要新版 iOS App 才能分段读取。".utf8), head: request.method == "HEAD")
                    return
                }
                reply(client, body: data, head: request.method == "HEAD")
            } else {
                guard !suffix.isEmpty, VideoCatalog.isVideo((suffix as NSString).lastPathComponent) else { reply(client, status: 404, body: Data()); return }
                proxy(request, client: client)
            }
        } catch DeviceRegistry.Failure.limitReached {
            onDiagnostic("request rejected: device limit reached")
            reply(client, status: 409, body: Data(DeviceRegistry.Failure.limitReached.localizedDescription.utf8))
        } catch DeviceRegistry.Failure.unauthorized {
            onDiagnostic("request rejected: registry authorization failed")
            reply(client, status: 401, body: Data(DeviceRegistry.Failure.unauthorized.localizedDescription.utf8))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            onDiagnostic("request failed: catalog file not found")
            reply(client, status: 404, body: Data("视频目录已移除或暂时不可用。".utf8))
        } catch {
            onDiagnostic("request failed [\(error.localizedDescription)]")
            reply(client, status: 400, body: Data(error.localizedDescription.utf8))
        }
    }

    private func proxy(_ request: GatewayRequest, client: Client) {
        let backend = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: backendPort)!, using: .tcp)
        client.backend = backend
        client.sourceTarget = request.target
        let currentValidator = NearviewSourceVersion.forFile(rootURL: rootURL, pathPrefix: registry.pathPrefix, target: request.target)
        if let expected = request.headers[NearviewSourceVersion.header.lowercased()], expected != currentValidator {
            reply(client, status: 409, body: Data("视频文件已变化，请重新播放。".utf8))
            return
        }
        client.sourceValidator = currentValidator
        var header = "\(request.method) \(request.target) HTTP/1.1\r\nHost: 127.0.0.1:\(backendPort)\r\nAuthorization: Basic \(backendAuth)\r\nConnection: close\r\n"
        for name in ["range", "if-range", "if-none-match", "if-modified-since", "accept"] {
            if let value = request.headers[name] { header += "\(name): \(value)\r\n" }
        }
        header += "\r\n"
        let bytes = Data(header.utf8)
        backend.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client, !client.closed else { return }
            switch state {
            case .ready:
                backend.send(content: bytes, completion: .contentProcessed { [weak self, weak client] error in
                    guard let self, let client, !client.closed else { return }
                    if let error {
                        self.onDiagnostic("dufs request send failed [\(error.localizedDescription)]")
                        self.close(client)
                    } else {
                        self.pipe(client)
                    }
                })
            case .failed(let error):
                self.onDiagnostic("dufs backend connection failed [\(error.localizedDescription)]")
                self.close(client)
            case .cancelled: self.close(client)
            default: break
            }
        }
        backend.start(queue: queue)
    }
}

private extension PairingGateway {
    private func reportDiagnostic(_ request: GatewayRequest, client: Client, username: String, secret: String) {
        guard request.method == "POST" else {
            reply(client, status: 400, body: Data("请求格式无效。".utf8))
            return
        }
        guard let id = registry.authorize(username: username, password: secret) else {
            onDiagnostic("request rejected: authorization failed")
            reply(client, status: 401, body: Data("授权已失效，请重新配对。".utf8))
            return
        }
        do {
            let report = try JSONDecoder().decode(DeviceDiagnosticReport.self, from: request.body)
            guard validDiagnostic(report) else { throw GatewayError.badRequest }
            client.deviceID = id
            if Date().timeIntervalSince(lastNotification) >= 5 { lastNotification = Date(); onChange() }
            let message = String(report.message.unicodeScalars.prefix(256).map {
                CharacterSet.controlCharacters.contains($0) ? " " : String($0)
            }.joined())
            onDiagnostic("iOS error device=\(id) event=\(report.eventID.uuidString) operation=\(report.operation) " +
                         "domain=\(report.errorDomain) code=\(report.errorCode) message=\(message)")
            reply(client, body: Data())
        } catch {
            onDiagnostic("iOS telemetry rejected: invalid report")
            reply(client, status: 400, body: Data("诊断记录无效。".utf8))
        }
    }

    private func validDiagnostic(_ report: DeviceDiagnosticReport) -> Bool {
        let domainCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let operationCharacters = domainCharacters.union(CharacterSet(charactersIn: " "))
        return !report.operation.isEmpty && report.operation.utf8.count <= 64 &&
            report.operation.unicodeScalars.allSatisfy(operationCharacters.contains) &&
            !report.errorDomain.isEmpty && report.errorDomain.utf8.count <= 128 &&
            report.errorDomain.unicodeScalars.allSatisfy(domainCharacters.contains) && report.message.utf8.count <= 1_024
    }

    private func pipe(_ client: Client) {
        client.backend?.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, weak client] data, _, complete, error in
            guard let self, let client, !client.closed else { return }
            client.lastActivity = Date()
            guard let data, !data.isEmpty else {
                if let error { self.onDiagnostic("dufs response read failed [\(error.localizedDescription)]") }
                self.close(client)
                return
            }
            if let expected = client.sourceValidator, let target = client.sourceTarget,
               NearviewSourceVersion.forFile(rootURL: self.rootURL, pathPrefix: self.registry.pathPrefix, target: target) != expected {
                if client.responseHeaderSent { self.close(client) }
                else { self.reply(client, status: 409, body: Data("视频文件已变化，请重新播放。".utf8)) }
                return
            }
            let output: Data
            if !client.responseHeaderSent {
                client.responseHeader.append(data)
                guard let marker = client.responseHeader.range(of: Data("\r\n\r\n".utf8)) else {
                    self.pipe(client)
                    return
                }
                var header = Data(client.responseHeader[..<marker.lowerBound])
                if let validator = client.sourceValidator {
                    header.append(Data("\r\nX-Nearview-Source-Version: \(validator)".utf8))
                }
                header.append(Data("\r\n\r\n".utf8))
                header.append(client.responseHeader[marker.upperBound...])
                client.responseHeader.removeAll(keepingCapacity: false)
                client.responseHeaderSent = true
                output = header
            } else {
                output = data
            }
            client.connection.send(content: output, completion: .contentProcessed { [weak self, weak client] sendError in
                guard let self, let client, !client.closed else { return }
                if let sendError { self.onDiagnostic("device response send failed [\(sendError.localizedDescription)]") }
                if let error { self.onDiagnostic("dufs response stream failed [\(error.localizedDescription)]") }
                if complete || error != nil || sendError != nil { self.close(client) }
                else { self.pipe(client) }
            })
        }
    }
}
