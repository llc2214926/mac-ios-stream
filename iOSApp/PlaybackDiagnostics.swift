import Foundation

enum LocalVideoError: LocalizedError {
    case invalidName
    case unavailable

    var errorDescription: String? {
        switch self {
        case .invalidName: "本地视频文件名无效。"
        case .unavailable: "本地视频不存在或无法读取。"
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
