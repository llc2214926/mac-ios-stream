import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

@main
struct NearviewMacApp: App {
    var body: some Scene {
        WindowGroup("近映") {
            ShareWindow()
                .frame(minWidth: 520, minHeight: 600)
        }
    }
}

@MainActor
private struct ShareWindow: View {
    @StateObject private var service = DufsService()
    @State private var selectedRoot: URL?
    @State private var hasSecurityScope = false
    @State private var errorMessage: String?
    @State private var isStarting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header
            folderCard
            statusCard
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if service.pairingPayload != nil {
                pairingCard
            }
            Spacer(minLength: 0)
            footer
        }
        .padding(28)
        .background(Color(nsColor: .windowBackgroundColor))
        .onDisappear(perform: stopSharing)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            stopSharing()
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "play.rectangle.on.rectangle.fill")
                .font(.system(size: 31, weight: .regular))
                .foregroundStyle(Color(red: 0.34, green: 0.47, blue: 0.36))
            VStack(alignment: .leading, spacing: 5) {
                Text("近映").font(.system(size: 28, weight: .semibold, design: .rounded))
                Text("只读共享一个文件夹，在 iPhone 上播放原文件。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private var folderCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("共享目录", systemImage: "folder")
                    .font(.headline)
                Spacer()
                Button("选择文件夹…", action: chooseFolder)
                    .disabled(isStarting)
            }
            if let selectedRoot {
                VStack(alignment: .leading, spacing: 5) {
                    Text(selectedRoot.lastPathComponent).font(.body.weight(.medium))
                    Text(selectedRoot.path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
            } else {
                Text("尚未选择文件夹")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                Image(systemName: "lock.fill").foregroundStyle(.secondary)
                Text("仅可读取所选目录及其子文件夹；不提供上传或删除。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary, lineWidth: 1))
    }

    private var statusCard: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(service.pairingPayload == nil ? Color.gray.opacity(0.55) : Color.green)
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 4) {
                Text(service.status.isEmpty ? "服务已停止" : service.status)
                    .font(.body.weight(.medium))
                Text("Mac 与 iPhone 需在同一局域网。此功能不需要互联网。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if service.pairingPayload == nil {
                Button(isStarting ? "正在启动…" : "开启共享", action: startSharing)
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedRoot == nil || isStarting)
            } else {
                Button("停止共享", role: .destructive, action: stopSharing)
                    .buttonStyle(.bordered)
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary, lineWidth: 1))
    }

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("连接 iPhone").font(.headline)
                    Text("仅扫描你信任的设备。二维码包含短时设备凭据，请勿公开分享。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let image = qrImage {
                    image
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 180, height: 180)
                        .padding(6)
                        .background(.white, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            ScrollView {
                Text(pairingText)
                    .font(.system(.caption2, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(7)
            }
            .frame(maxHeight: 96)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 9))
            HStack {
                Button("复制配对信息") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(pairingText, forType: .string)
                }
                .disabled(pairingText.isEmpty)
                Spacer()
                Text("配对数据只在本次服务期间有效。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary, lineWidth: 1))
    }

    private var pairingText: String {
        guard let payload = service.pairingPayload,
              let data = try? JSONEncoder().encode(payload) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private var qrImage: Image? {
        guard !pairingText.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(pairingText.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return Image(decorative: cgImage, scale: 1)
    }

    private var footer: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text("原文件按需读取，Mac 不会转码或压缩视频。性能、实际片源兼容性和 iPhone 播放仍需实机验证。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "选择共享文件夹"
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        errorMessage = nil
        service.stop()
        if hasSecurityScope {
            selectedRoot?.stopAccessingSecurityScopedResource()
            hasSecurityScope = false
        }
        selectedRoot = nil
        let hasAccess = selected.startAccessingSecurityScopedResource()
        guard hasAccess else {
            errorMessage = "无法获得所选目录的安全访问权限。"
            return
        }
        hasSecurityScope = true
        selectedRoot = selected
    }

    private func startSharing() {
        guard let selectedRoot else { return }
        if !hasSecurityScope {
            guard selectedRoot.startAccessingSecurityScopedResource() else {
                errorMessage = "无法获得所选目录的安全访问权限。"
                return
            }
            hasSecurityScope = true
        }
        isStarting = true
        errorMessage = nil
        Task {
            defer { isStarting = false }
            do {
                try await service.start(rootURL: selectedRoot)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func stopSharing() {
        service.stop()
        if hasSecurityScope {
            selectedRoot?.stopAccessingSecurityScopedResource()
            hasSecurityScope = false
        }
    }
}
