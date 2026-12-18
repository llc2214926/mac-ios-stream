import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

@MainActor
private final class NearviewAppDelegate: NSObject, NSApplicationDelegate {
    let service = DufsService()

    func applicationDidFinishLaunching(_ notification: Notification) {
        DufsService.logInfo("Application started", category: "app")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        service.stop { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

@main
struct NearviewMacApp: App {
    @NSApplicationDelegateAdaptor(NearviewAppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("近映", id: "sharing") {
            ShareWindow(service: appDelegate.service)
                .frame(minWidth: 600, minHeight: 620)
        }
        .defaultSize(width: 640, height: 820)
        MenuBarExtra("近映", systemImage: "play.rectangle.on.rectangle.fill") {
            MenuBarView(service: appDelegate.service)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
private struct MenuBarView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var service: DufsService

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(service.status).font(.headline).lineLimit(2)
            Button("打开近映") {
                DufsService.logInfo("Open sharing window requested", category: "ui")
                openWindow(id: "sharing")
                DispatchQueue.main.async {
                    NSApp.activate(ignoringOtherApps: true)
                    let windows = NSApp.windows.filter { $0.title == "近映" }
                    if let window = windows.first {
                        window.makeKeyAndOrderFront(nil)
                        DufsService.logInfo("Open sharing window completed found=true visible=\(window.isVisible) key=\(window.isKeyWindow) count=\(windows.count)", category: "ui")
                    } else {
                        let titles = NSApp.windows.map(\.title).filter { !$0.isEmpty }.joined(separator: "|")
                        DufsService.logError("Open sharing window completed found=false windowTitles=\(titles)", category: "ui")
                    }
                }
            }
            if service.pairingPayload != nil {
                Button("停止共享", role: .destructive) {
                    DufsService.logInfo("Stop sharing requested from menu", category: "ui")
                    service.stop()
                }
            }
            Divider()
            Button("打开日志文件夹") {
                let opened = NSWorkspace.shared.open(DufsService.logDirectoryURL)
                DufsService.logInfo("Open log folder requested result=\(opened)", category: "ui")
            }
            Text(DufsService.currentLogFileURL.path)
                .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            Button("退出近映", role: .destructive) {
                DufsService.logInfo("Application termination requested from menu", category: "ui")
                NSApp.terminate(nil)
            }
        }
        .padding()
        .frame(width: 260)
    }
}

@MainActor
private struct ShareWindow: View {
    @ObservedObject var service: DufsService
    @State private var selectedRoot: URL?
    @State private var hasSecurityScope = false
    @State private var errorMessage: String?
    @State private var isStarting = false
    @State private var isRecoveringKeychain = false
    @State private var restoredFolder = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                folderCard
                statusCard
                if service.keychainRecoveryNeeded { keychainRecoveryCard }
                devicesCard
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if service.pairingPayload != nil {
                    pairingCard
                }
                footer
            }
            .padding(28)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task { restoreFolder() }
        .onDisappear(perform: releaseFolderScope)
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

    private var keychainRecoveryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("钥匙串访问未获授权", systemImage: "key.horizontal")
                .font(.headline)
            Text("如果刚才点了“拒绝”，可在此重新请求访问。")
                .font(.caption).foregroundStyle(.secondary)
            Button(isRecoveringKeychain ? "正在请求权限…" : "重新确认钥匙串权限", action: retryKeychainAccess)
                .disabled(isRecoveringKeychain)
            Text("若仍无法授权，请在“钥匙串访问”中搜索 app.nearview.pairing，检查 mac-devices-v1 和 mac-server-key-v1 的“访问控制”，允许近映访问后返回重试。")
                .font(.caption).foregroundStyle(.secondary)
            Button("打开钥匙串访问") {
                if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.keychainaccess") {
                    NSWorkspace.shared.open(app)
                }
            }
            .buttonStyle(.link)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary, lineWidth: 1))
    }

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("连接 iPhone").font(.headline)
                    Text(service.invitationPending ? "供一台 iPhone 配对；请勿公开分享。" : "此配对码已被使用。添加新手机请生成新的配对码。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let image = qrImage {
                    image
                        .interpolation(.none)
                        .padding(24)
                        .accessibilityLabel("近映配对二维码")
                        .background(.white, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            DisclosureGroup("手动配对") {
                Text(pairingText)
                    .font(.system(.caption2, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
            }
            HStack {
                Button("复制配对信息") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(pairingText, forType: .string)
                }
                .disabled(pairingText.isEmpty)
                Spacer()
                Button("生成新配对码") {
                    do { try service.newInvitation() } catch { errorMessage = record(error, operation: "create invitation") }
                }
                .help("替换未使用的配对码，已授权的 iPhone 仍可继续连接。")
            }
        }
        .padding(18)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary, lineWidth: 1))
    }

    private var devicesCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("授权设备", systemImage: "iphone") .font(.headline)
                Spacer()
                Picker("设备上限", selection: Binding(get: { service.maximumDevices }, set: { value in
                    do { try service.setMaximumDevices(value) } catch { errorMessage = record(error, operation: "set device limit") }
                })) {
                    ForEach(1...5, id: \.self) { Text("\($0) 台").tag($0) }
                }
                .frame(width: 170)
            }
            if service.devices.isEmpty { Text("尚未配对设备").foregroundStyle(.secondary) }
            ForEach(service.devices) { device in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(device.name).font(.body.weight(.medium))
                        if let seen = device.lastSeen {
                            Text("最近访问：\(seen.formatted(date: .omitted, time: .standard))").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("已记住此设备").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("断开并作废", role: .destructive) {
                        do { try service.revokeDevice(device.id) } catch { errorMessage = record(error, operation: "revoke device") }
                    }
                }
            }
            Text("停止共享会保留设备授权。断开设备会立即停止传输，并使旧授权和当前配对码作废；重新连接需生成并扫描新配对码。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary, lineWidth: 1))
    }

    private var pairingText: String {
        service.pairingPayload?.pairingCode ?? ""
    }

    private var qrImage: Image? {
        guard !pairingText.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(pairingText.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scale = max(1, floor(320 / output.extent.width))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return Image(decorative: cgImage, scale: 1)
    }

    private var footer: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text("原文件按需读取，Mac 不会转码或压缩视频。性能、实际片源兼容性和 iPhone 播放仍需实机验证。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func retryKeychainAccess() {
        isRecoveringKeychain = true
        Task {
            defer { isRecoveringKeychain = false }
            do {
                try await service.retryKeychainAccess()
                errorMessage = nil
            } catch {
                errorMessage = record(error, operation: "reauthorize keychain access")
            }
        }
    }

    private func record(_ error: Error, operation: String) -> String {
        let value = error as NSError
        var details = "\(value.domain) \(value.code): \(value.localizedDescription)"
        if let reason = value.localizedFailureReason, !reason.isEmpty { details += "; reason=\(reason)" }
        DufsService.logError("\(operation) failed [\(details)]", category: "window")
        return error.localizedDescription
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
            errorMessage = record(CocoaError(.fileReadNoPermission), operation: "access selected folder")
            return
        }
        hasSecurityScope = true
        selectedRoot = selected
        DufsService.logInfo("Folder selected name=\(selected.lastPathComponent)", category: "window")
        do {
            let bookmark = try selected.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmark, forKey: "shared-folder-bookmark")
        } catch { errorMessage = "已选择文件夹，但无法记住位置：" + record(error, operation: "save folder bookmark") }
    }

    private func restoreFolder() {
        guard !restoredFolder else { return }
        restoredFolder = true
        guard let data = UserDefaults.standard.data(forKey: "shared-folder-bookmark") else { return }
        do {
            var stale = false
            let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
            guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
            hasSecurityScope = true
            selectedRoot = url
            if stale {
                UserDefaults.standard.set(try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil), forKey: "shared-folder-bookmark")
            }
        } catch { errorMessage = "请重新选择共享文件夹：" + record(error, operation: "restore folder bookmark") }
    }

    private func startSharing() {
        guard let selectedRoot else { return }
        if !hasSecurityScope {
            guard selectedRoot.startAccessingSecurityScopedResource() else {
                errorMessage = record(CocoaError(.fileReadNoPermission), operation: "restore folder access")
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
                DufsService.logInfo("Start sharing UI completed", category: "window")
            } catch {
                errorMessage = record(error, operation: "start sharing")
            }
        }
    }

    private func releaseFolderScope() {
        if hasSecurityScope {
            selectedRoot?.stopAccessingSecurityScopedResource()
            hasSecurityScope = false
        }
    }

    private func stopSharing() {
        DufsService.logInfo("Stop sharing requested from main window", category: "window")
        service.stop()
        releaseFolderScope()
    }
}
