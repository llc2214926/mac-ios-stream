import Foundation

enum NearviewSourceVersion {
    struct Validator: Equatable, Sendable {
        let value: String
        let requestHeader: String
    }

    static let header = "X-Nearview-Source-Version"

    static func forFile(rootURL: URL, pathPrefix: String, target: String) -> String? {
        guard let path = URLComponents(string: "http://localhost" + target)?.path,
              path.hasPrefix(pathPrefix + "/") else { return nil }
        let relative = String(path.dropFirst(pathPrefix.count + 1))
        let file = rootURL.appendingPathComponent(relative)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let timestamp = Int64(modified.timeIntervalSince1970 * 1_000_000_000)
        return "\"nearview-\(size)-\(inode)-\(timestamp)\""
    }

    static func validator(_ response: HTTPURLResponse) -> Validator? {
        if let value = response.value(forHTTPHeaderField: header) {
            return Validator(value: value, requestHeader: header)
        }
        if let etag = response.value(forHTTPHeaderField: "ETag"), !etag.hasPrefix("W/") {
            return Validator(value: etag, requestHeader: "If-Range")
        }
        if let modified = response.value(forHTTPHeaderField: "Last-Modified") {
            return Validator(value: modified, requestHeader: "If-Range")
        }
        return nil
    }

    static func apply(_ validator: Validator?, to request: inout URLRequest) {
        guard let validator else { return }
        request.setValue(validator.value, forHTTPHeaderField: validator.requestHeader)
    }
}
