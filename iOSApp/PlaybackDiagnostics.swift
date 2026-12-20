import AVFoundation
import Foundation

enum LocalVideoError: LocalizedError {
    case invalidName, unavailable

    var errorDescription: String? {
        switch self {
        case .invalidName: "本地视频文件名无效。"
        case .unavailable: "本地视频不存在或无法播放。"
        }
    }
}

enum BrowserError: LocalizedError {
    case invalidPairing, invalidPath, invalidResponse, listingTooLarge, http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidPairing: "配对信息无效，请重新扫描 Mac 上的二维码。"
        case .invalidPath: "服务器返回了无效的文件路径。"
        case .invalidResponse: "服务器响应格式无效。"
        case .listingTooLarge: "此目录索引仍过大，请将文件分到子文件夹后重试。"
        case .http(401): "设备授权已失效，请扫描 Mac 上新的配对码。"
        case .http(409): "Mac 的授权设备已达上限，请调高上限或断开已有设备后重试。"
        case .http(404): "视频索引不可用或目录已移除，请确认两端均已更新，并在 Mac 重新开启共享。"
        case .http(413): "此目录需更新 iOS App 才能分段读取。"
        case .http(let status): "无法读取视频目录（HTTP \(status)），请确认 Mac 仍在共享。"
        }
    }
}

enum BrowserDiagnostics {
    static func failureMessage(_ error: Error) -> String {
        if let error = error as? BrowserError { return error.localizedDescription }
        let value = error as NSError
        if value.domain == NSCocoaErrorDomain, value.code == CocoaError.coderReadCorrupt.rawValue {
            return "配对信息或服务器目录数据不完整。重新扫描 Mac 当前显示的配对码；如果错误发生在读取目录时，请在 Mac 重新开启共享。\n诊断码：\(value.domain) (\(value.code))"
        }
        if value.domain == NSURLErrorDomain {
            let message: String
            switch value.code {
            case -1001: message = "连接超时。确认两端连接同一 Wi-Fi/局域网，Mac 共享仍开启，且没有访客网络隔离。"
            case -1003: message = "无法找到 Mac 的网络地址。确认 Mac 和 iPhone 在同一局域网后重试。"
            case -1004: message = "无法连接到 Mac 的共享服务。检查 Mac 是否仍在共享，或重新开启共享。"
            case -1005: message = "局域网连接中断。检查 Wi-Fi 信号后重试。"
            case -1009: message = "网络当前不可用。连接到与 Mac 相同的 Wi-Fi/局域网后重试。"
            case -1011: message = "Mac 返回了无效的网络响应。请更新两端应用并重新开启共享。"
            case -1022: message = "iOS 网络安全策略阻止了连接。请更新应用，并确认连接使用近映提供的安全地址。"
            case -1206...(-1200): message = "Mac 的安全身份验证失败。确认扫描的是当前 Mac 配对码、Mac 时间正确，并重新开启共享后再配对。"
            default: message = value.localizedDescription
            }
            return "\(message)\n诊断码：\(value.domain) (\(value.code))"
        }
        if value.domain == AVFoundationErrorDomain {
            let message: String
            switch value.code {
            case -11828: message = "iOS 播放器无法识别此视频容器。请使用 MP4（H.264 视频、AAC 音频）格式。"
            case -11829: message = "视频容器或索引无法解析。文件可能不完整或格式不受 iOS 支持。"
            case -11833: message = "iOS 没有可用的解码器处理此视频/音频编码。请将副本转换为 H.264 视频和 AAC 音频。"
            case -11821: message = "视频数据解码失败。文件可能损坏，或使用了 iOS 不支持的编码/参数。"
            case -11849: message = "播放器无法读取媒体数据。检查 Mac 共享、局域网连接及文件是否可完整读取。"
            case -11863: message = "视频源已不可用。确认文件未被移动或删除，并重新开启 Mac 共享。"
            default: message = value.localizedDescription
            }
            let reason = value.localizedFailureReason.map { "\n原因：\($0)" } ?? ""
            let underlying = (value.userInfo[NSUnderlyingErrorKey] as? NSError).map {
                "\n底层错误：\($0.localizedDescription)（\($0.domain) \($0.code)）"
            } ?? ""
            return "\(message)\(reason)\(underlying)\n诊断码：\(value.domain) (\(value.code))"
        }
        let reason = value.localizedFailureReason.map { "\n原因：\($0)" } ?? ""
        let underlying = (value.userInfo[NSUnderlyingErrorKey] as? NSError).map {
            "\n底层错误：\($0.localizedDescription)（\($0.domain) \($0.code)）"
        } ?? ""
        return "\(value.localizedDescription)\(reason)\(underlying)\n诊断码：\(value.domain) (\(value.code))"
    }
}
