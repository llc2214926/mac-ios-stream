import Darwin
import Foundation

enum NearviewSourceVersion {
    struct Validator: Codable, Equatable, Sendable {
        let value: String
        let requestHeader: String
    }

    static let header = "X-Nearview-Source-Version"

    /// 仅基于设备号、inode、文件字节数与内容修改时间生成校验值，避免 macOS Spotlight / Finder 更新扩展属性（ctime）导致流或下载被误判中断。
    static func fromStat(_ info: stat) -> String {
        let modified = info.st_mtimespec
        return "\"nv-\(info.st_dev)-\(info.st_ino)-\(info.st_size)-\(modified.tv_sec)-\(modified.tv_nsec)\""
    }

    static func validator(_ response: HTTPURLResponse) -> Validator? {
        if let value = response.value(forHTTPHeaderField: header), !value.isEmpty {
            return Validator(value: value, requestHeader: header)
        }
        if let etag = response.value(forHTTPHeaderField: "ETag"), !etag.isEmpty, !etag.hasPrefix("W/") {
            return Validator(value: etag, requestHeader: "If-Range")
        }
        if let modified = response.value(forHTTPHeaderField: "Last-Modified"), !modified.isEmpty {
            return Validator(value: modified, requestHeader: "If-Range")
        }
        return nil
    }

    static func apply(_ validator: Validator?, to request: inout URLRequest) {
        guard let validator else { return }
        request.setValue(validator.value, forHTTPHeaderField: validator.requestHeader)
    }
}
