import Foundation

struct PairingPayload: Codable, Equatable, Sendable {
    let version: Int
    let serviceID: String
    let host: String
    let port: Int
    let pathPrefix: String
    let certificateSHA256: String
    let username: String
    let credential: String
    let rootName: String

    init(
        serviceID: UUID,
        host: String,
        port: Int,
        pathPrefix: String,
        certificateSHA256: String,
        username: String,
        credential: String,
        rootName: String,
        version: Int = 2
    ) {
        self.version = version
        self.serviceID = serviceID.uuidString
        self.host = host
        self.port = port
        self.pathPrefix = pathPrefix
        self.certificateSHA256 = certificateSHA256.lowercased()
        self.username = username.lowercased()
        self.credential = credential.lowercased()
        self.rootName = rootName
    }

    var pairingCode: String? {
        guard baseURL != nil, let id = UUID(uuidString: serviceID) else { return nil }
        var data = Data([UInt8(version)])
        data.append(contentsOf: host.split(separator: ".").compactMap { UInt8($0) })
        data.append(contentsOf: [UInt8(port >> 8), UInt8(port & 255)])
        withUnsafeBytes(of: id.uuid) { data.append(contentsOf: $0) }
        for hex in [String(pathPrefix.dropFirst()), certificateSHA256, username, credential] {
            let characters = Array(hex)
            for offset in stride(from: 0, to: characters.count, by: 2) {
                guard let byte = UInt8(String(characters[offset...offset + 1]), radix: 16) else { return nil }
                data.append(byte)
            }
        }
        data.append(contentsOf: rootName.utf8)
        let code = "NV\(version):" + data.base64EncodedString()
        return code.utf8.count <= 8_192 ? code : nil
    }

    static func decode(_ rawText: String) throws -> PairingPayload {
        guard rawText.utf8.count <= 8_192 else { throw CocoaError(.coderReadCorrupt) }
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload: PairingPayload
        if text.hasPrefix("NV2:") || text.hasPrefix("NV1:") {
            guard let data = Data(base64Encoded: String(text.dropFirst(4))), data.count >= 119 else {
                throw CocoaError(.coderReadCorrupt)
            }
            let bytes = Array(data)
            guard (bytes[0] == 1 || bytes[0] == 2), text.hasPrefix("NV\(bytes[0]):"),
                  let name = String(bytes: bytes.dropFirst(119), encoding: .utf8) else {
                throw CocoaError(.coderReadCorrupt)
            }
            func hex(_ range: Range<Int>) -> String {
                bytes[range].map { String(format: "%02x", $0) }.joined()
            }
            payload = PairingPayload(
                serviceID: NSUUID(uuidBytes: Array(bytes[7..<23])) as UUID,
                host: bytes[1..<5].map(String.init).joined(separator: "."),
                port: Int(bytes[5]) << 8 | Int(bytes[6]),
                pathPrefix: "/" + hex(23..<39),
                certificateSHA256: hex(39..<71),
                username: hex(71..<87),
                credential: hex(87..<119),
                rootName: name,
                version: 2
            )
        } else {
            let json = text.hasPrefix("{") ? Data(text.utf8) : (Data(base64Encoded: text) ?? Data())
            payload = try JSONDecoder().decode(PairingPayload.self, from: json)
        }
        guard payload.baseURL != nil else { throw CocoaError(.coderReadCorrupt) }
        return payload
    }

    var baseURL: URL? {
        guard (version == 1 || version == 2),
              (1...65_535).contains(port),
              Self.isPrivateIPv4(host),
              UUID(uuidString: serviceID) != nil,
              username.utf8.count == 32,
              credential.utf8.count == 64,
              certificateSHA256.utf8.count == 64,
              [username, credential, certificateSHA256].allSatisfy({ value in
                  value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
              }),
              pathPrefix.utf8.count == 33,
              pathPrefix.utf8.first == 47,
              pathPrefix.utf8.dropFirst().allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = port
        components.percentEncodedPath = pathPrefix + "/"
        return components.url
    }

    var basicAuthorizationHeader: String {
        "Basic " + Data("\(username):\(credential)".utf8).base64EncodedString()
    }

    static func ipv4UInt32(_ address: String) -> UInt32? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              parts.allSatisfy({ $0 == "0" || !$0.hasPrefix("0") }) else {
            return nil
        }
        var result: UInt32 = 0
        for part in parts {
            guard let octet = UInt8(part) else { return nil }
            result = (result << 8) | UInt32(octet)
        }
        return result
    }

    static func isPrivateIPv4(_ host: String) -> Bool {
        guard let raw = ipv4UInt32(host) else { return false }
        let first = UInt8((raw >> 24) & 0xFF)
        let second = UInt8((raw >> 16) & 0xFF)
        return first == 10 ||
            (first == 172 && (16...31).contains(second)) ||
            (first == 192 && second == 168)
    }

    static func inSameSubnet(_ lhs: String, _ rhs: String, netmask: UInt32) -> Bool {
        guard netmask != 0, let a = ipv4UInt32(lhs), let b = ipv4UInt32(rhs) else { return false }
        return (a & netmask) == (b & netmask)
    }

    func endpoint(host: String, port: Int, rootName: String? = nil) -> PairingPayload {
        PairingPayload(
            serviceID: UUID(uuidString: serviceID)!,
            host: host,
            port: port,
            pathPrefix: pathPrefix,
            certificateSHA256: certificateSHA256,
            username: username,
            credential: credential,
            rootName: rootName ?? self.rootName,
            version: 2
        )
    }

    func url(pathComponents: [String], query: [URLQueryItem] = [], isDirectory: Bool = false) -> URL? {
        guard pathComponents.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\\") && !$0.utf8.contains(0)
        }), var components = baseURL.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }) else {
            return nil
        }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/%?#")
        let suffix = pathComponents.compactMap { $0.addingPercentEncoding(withAllowedCharacters: allowed) }
        guard suffix.count == pathComponents.count else { return nil }
        components.percentEncodedPath += suffix.joined(separator: "/")
        if isDirectory && !components.percentEncodedPath.hasSuffix("/") {
            components.percentEncodedPath += "/"
        }
        components.queryItems = query.isEmpty ? nil : query
        return components.url
    }
}
