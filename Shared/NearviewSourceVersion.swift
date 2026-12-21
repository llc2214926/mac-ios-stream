import Darwin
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
        var info = stat()
        guard lstat(file.path, &info) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size >= 0 else { return nil }
        let modified = info.st_mtimespec
        let changed = info.st_ctimespec
        let identity = "\(info.st_size)-\(info.st_ino)"
        let timestamp = "\(modified.tv_sec)-\(modified.tv_nsec)-\(changed.tv_sec)-\(changed.tv_nsec)"
        return "\"nearview-\(identity)-\(timestamp)\""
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
