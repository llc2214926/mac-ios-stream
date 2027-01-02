import Foundation
import OSLog

/// iOS 本地持久化运行诊断日志（自动滚动写入 Library/Logs/Nearview/ios-YYYY-MM-DD.txt，兼顾系统 OSLog）。
enum NearviewDiagnosticLog {
    private static let queue = DispatchQueue(label: "app.nearview.ios.diag-log", qos: .utility)
    private static let osLogger = Logger(subsystem: "app.nearview.ios", category: "diagnostics")
    private static let maxFileBytes: UInt64 = 5 * 1_024 * 1_024

    static func info(_ category: String, _ message: String) {
        osLogger.info("[\(category, privacy: .public)] \(message, privacy: .public)")
        append(level: "INFO", category: category, message: message)
    }

    static func error(_ category: String, _ message: String) {
        osLogger.error("[\(category, privacy: .public)] \(message, privacy: .public)")
        append(level: "ERROR", category: category, message: message)
    }

    private static func append(level: String, category: String, message: String) {
        let now = Date()
        queue.async {
            do {
                let fm = FileManager.default
                let dir = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Logs", isDirectory: true)
                    .appendingPathComponent("Nearview", isDirectory: true)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let stamp = formatTimestamp(now)
                let file = dir.appendingPathComponent("ios-\(stamp.prefix(10)).txt")
                if !fm.fileExists(atPath: file.path) {
                    _ = fm.createFile(atPath: file.path, contents: nil)
                }
                let size = ((try? fm.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.uint64Value ?? 0
                guard size < maxFileBytes else { return }
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.seekToEnd()
                let clean = message.replacingOccurrences(of: "\r", with: "\\r")
                    .replacingOccurrences(of: "\n", with: "\\n")
                if let data = "\(stamp) [\(level)] [\(category)] \(clean)\n".data(using: .utf8) {
                    try handle.write(contentsOf: data)
                }
            } catch {}
        }
    }

    private static func formatTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS Z"
        return formatter.string(from: date)
    }
}

enum LocalVideoError: LocalizedError {
    case invalidName
    case unavailable
    case subtitleNameConflict
    case recoveryRequired(String)

    var errorDescription: String? {
        switch self {
        case .invalidName: "本地视频文件名无效。"
        case .unavailable: "本地视频不存在或无法读取。"
        case .subtitleNameConflict: "多份字幕保存后会重名，请在 Mac 上为它们添加不同的语言或版本后缀后重试。"
        case .recoveryRequired(let location): "部分文件未能恢复，已保留在：\(location)。请先检查文件。"
        }
    }
}

enum BrowserError: LocalizedError {
    case invalidPairing
    case invalidPath
    case invalidResponse
    case listingTooLarge
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidPairing:
            "配对信息无效，请重新扫描 Mac 上的二维码。"
        case .invalidPath:
            "文件路径无效。"
        case .invalidResponse:
            "Mac 返回的响应格式无效。"
        case .listingTooLarge:
            "当前目录包含过多条目，请分到子文件夹后重试。"
        case .http(401):
            "配对授权已失效或已在 Mac 端解除绑定，请重新扫码配对。"
        case .http(404):
            "该目录或视频已不存在，请下拉刷新目录。"
        case .http(409):
            "Mac 端资源状态已变更，请刷新后重试。"
        case .http(413):
            "此目录条目较多，请确认两端均为最新版本。"
        case .http(let status):
            "请求失败（HTTP \(status)），请确认 Mac 仍在开启共享。"
        }
    }
}

enum BrowserDiagnostics {
    static func failureMessage(_ error: Error) -> String {
        if let error = error as? BrowserError { return error.localizedDescription }
        if let error = error as? PinnedDownloadError { return error.localizedDescription }
        if let error = error as? StreamProxyError { return error.localizedDescription }
        if let error = error as? LocalVideoError { return error.localizedDescription }

        let value = error as NSError
        if value.domain == NSCocoaErrorDomain, value.code == CocoaError.coderReadCorrupt.rawValue {
            return "配对码或目录数据不完整，请重新扫描 Mac 当前显示的二维码。"
        }
        if value.domain == NSURLErrorDomain {
            switch value.code {
            case -1001:
                return "连接 Mac 超时。请确认 Mac 与 iPhone 连接同一 Wi-Fi，且未开启访客网络/AP 隔离。"
            case -1003, -1004:
                return "无法连接到 Mac 共享服务。请确认 Mac 已点击“开启共享”并处于同一 Wi-Fi 网段。"
            case -1005:
                return "Wi-Fi 连接中断，请检查信号后重试。"
            case -1009:
                return "当前无局域网连接，请先连接与 Mac 相同的 Wi-Fi。"
            case -1206...(-1200):
                return "TLS 安全校验未通过。请确认系统时间正常，或重新扫描最新配对码。"
            default:
                return "\(value.localizedDescription)（网络错误 \(value.code)）"
            }
        }
        return value.localizedDescription
    }
}
