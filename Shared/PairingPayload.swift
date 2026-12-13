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

    init(serviceID: UUID, host: String, port: Int, pathPrefix: String,
         certificateSHA256: String, username: String, credential: String, rootName: String) {
        self.version = 1
        self.serviceID = serviceID.uuidString
        self.host = host
        self.port = port
        self.pathPrefix = pathPrefix
        self.certificateSHA256 = certificateSHA256.lowercased()
        self.username = username
        self.credential = credential
        self.rootName = rootName
    }

    var baseURL: URL? {
        guard version == 1, (1...65_535).contains(port), Self.isPrivateIPv4(host),
              UUID(uuidString: serviceID) != nil,
              username.utf8.count == 32, credential.utf8.count == 64,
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

    private static func isPrivateIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              parts.allSatisfy({ $0 == "0" || !$0.hasPrefix("0") }),
              let first = UInt8(parts[0]), let second = UInt8(parts[1]),
              parts.allSatisfy({ UInt8($0) != nil }) else {
            return false
        }
        return first == 10 ||
            (first == 172 && (16...31).contains(second)) ||
            (first == 192 && second == 168)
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
        if isDirectory && !components.percentEncodedPath.hasSuffix("/") { components.percentEncodedPath += "/" }
        components.queryItems = query.isEmpty ? nil : query
        return components.url
    }
}
