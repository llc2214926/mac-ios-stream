import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

@MainActor
private final class NearviewAppDelegate: NSObject, NSApplicationDelegate {
    let service = SharingService()
    var openMainWindowHandler: (@MainActor () -> Void)?
    private weak var mainWindow: NSWindow?
    private var windowObservers: [NSObjectProtocol] = []
    private var terminationPending = false
    private var terminationReplied = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        SharingService.logInfo("Application started", category: "app")
        syncDockIconVisibility()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func registerMainWindow(_ window: NSWindow) {
        if mainWindow !== window {
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            windowObservers.removeAll()
            mainWindow = window
            window.identifier = NSUserInterfaceItemIdentifier("sharing")

            let notifications: [Notification.Name] = [
                NSWindow.willCloseNotification,
                NSWindow.didBecomeKeyNotification,
                NSWindow.didDeminiaturizeNotification,
                NSWindow.didMiniaturizeNotification
            ]
            for name in notifications {
                let obs = NotificationCenter.default.addObserver(
                    forName: name,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        // 等窗口可见状态更新完毕后，同步切换 Dock 图标显示与隐藏
                        DispatchQueue.main.async { [weak self] in
                            self?.syncDockIconVisibility()
                        }
                    }
                }
                windowObservers.append(obs)
            }
        }
        syncDockIconVisibility()
    }

    func showMainWindow(requestOpenIfNeeded: Bool = true) {
        if NSApp.activationPolicy() != .regular {
            _ = NSApp.setActivationPolicy(.regular)
        }
        if let window = mainWindow {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            syncDockIconVisibility()
            return
        }
        if requestOpenIfNeeded {
            openMainWindowHandler?()
        }
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            if let found = NSApp.windows.first(where: {
                $0.identifier?.rawValue == "sharing" || ($0.title == "近映" && $0.canBecomeMain)
            }) {
                self?.registerMainWindow(found)
                if found.isMiniaturized {
                    found.deminiaturize(nil)
                }
                found.makeKeyAndOrderFront(nil)
            }
            self?.syncDockIconVisibility()
        }
    }

    func syncDockIconVisibility() {
        guard !terminationPending else { return }
        let isMainVisible: Bool
        if let window = mainWindow {
            isMainVisible = window.isVisible || window.isMiniaturized
        } else {
            isMainVisible = NSApp.windows.contains {
                ($0.identifier?.rawValue == "sharing" || ($0.title == "近映" && $0.canBecomeMain))
                    && ($0.isVisible || $0.isMiniaturized)
            }
        }
        let targetPolicy: NSApplication.ActivationPolicy = isMainVisible ? .regular : .accessory
        if NSApp.activationPolicy() != targetPolicy {
            _ = NSApp.setActivationPolicy(targetPolicy)
            if targetPolicy == .regular {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    func requestQuit() {
        guard !terminationPending else { return }
        terminationPending = true
        terminationReplied = false
        SharingService.logInfo("Explicit quit requested active=\(service.hasActiveResources)", category: "app")

        // 先收起窗口并切回 accessory，确保界面第一时间响应消失，不出现“点了没反应”
        for window in NSApp.windows {
            window.orderOut(nil)
        }

        if !service.hasActiveResources {
            SharingService.logInfo("Application exiting immediately (idle)", category: "app")
            SharingService.flushLogs()
            Darwin.exit(0)
        }

        // 兜底硬退出守护：即使网络套接字或外置磁盘句柄释放阻塞，最多等待 800ms 也保证进程必定退出
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(800)) {
            SharingService.logError("Explicit quit hard watchdog triggered; forcing exit(0)", category: "app")
            SharingService.flushLogs()
            Darwin.exit(0)
        }

        service.stop {
            SharingService.logInfo("Application exiting cleanly after stop", category: "app")
            SharingService.flushLogs()
            Darwin.exit(0)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        SharingService.logInfo("Application termination requested active=\(service.hasActiveResources)", category: "app")
        guard service.hasActiveResources else {
            SharingService.flushLogs()
            return .terminateNow
        }
        guard !terminationPending else {
            return .terminateLater
        }
        terminationPending = true
        terminationReplied = false

        // 全局队列双重看门狗：防止 NSApp 退出模态循环阻塞主队列或取消进程退出
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(900)) {
            SharingService.logError("Application termination hard watchdog triggered; forcing exit(0)", category: "app")
            SharingService.flushLogs()
            Darwin.exit(0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(700)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.terminationReplied else { return }
                SharingService.logError("Application termination watchdog triggered", category: "app")
                self.completeTermination()
            }
        }
        service.stop { [weak self] in
            self?.completeTermination()
        }
        return .terminateLater
    }

    private func completeTermination() {
        guard !terminationReplied else { return }
        terminationReplied = true
        SharingService.logInfo("Application termination completed", category: "app")
        SharingService.flushLogs()
        NSApplication.shared.reply(toApplicationShouldTerminate: true)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(200)) {
            Darwin.exit(0)
        }
    }
}

@MainActor
private struct MainWindowAccessor: NSViewRepresentable {
    let onResolve: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onWindowChanged = onResolve
        return view
    }

    func updateNSView(_ nsView: TrackingView, context: Context) {
        nsView.onWindowChanged = onResolve
        if let window = nsView.window {
            onResolve(window)
        }
    }

    final class TrackingView: NSView {
        var onWindowChanged: (@MainActor (NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                onWindowChanged?(window)
            }
        }
    }
}

@main
struct NearviewMacApp: App {
    @NSApplicationDelegateAdaptor(NearviewAppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("近映", id: "sharing") {
            ShareWindow(service: appDelegate.service, appDelegate: appDelegate)
                .frame(minWidth: 560, minHeight: 560)
        }
        .defaultSize(width: 600, height: 700)

        MenuBarExtra("近映", systemImage: "play.rectangle.on.rectangle.fill") {
            MenuBarView(service: appDelegate.service, appDelegate: appDelegate)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
private struct MenuBarView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var service: SharingService
    let appDelegate: NearviewAppDelegate

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(service.isRunning ? Color.green : Color.gray.opacity(0.5))
                    .frame(width: 8, height: 8)
                Text(service.status)
                    .font(.headline)
                    .lineLimit(2)
            }
            if service.isRunning, let remaining = service.autoStopRemainingSeconds {
                Label("剩余 \(SharingService.formatCountdown(remaining)) 后自动停止", systemImage: "timer")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let device = service.pairedDevice {
                Text("已绑定：\(device.name)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Menu {
                ForEach(AutoStopOption.allCases) { option in
                    Button {
                        service.setAutoStopOption(option)
                    } label: {
                        if service.autoStopOption == option {
                            Label(option.title, systemImage: "checkmark")
                        } else {
                            Text(option.title)
                        }
                    }
                }
            } label: {
                Label("定时停止：\(service.autoStopOption.title)", systemImage: "timer")
            }
            Button("打开主窗口") {
                appDelegate.openMainWindowHandler = { [openWindow] in
                    openWindow(id: "sharing")
                }
                openWindow(id: "sharing")
                appDelegate.showMainWindow(requestOpenIfNeeded: false)
            }
            if service.isRunning {
                Button("停止共享", role: .destructive) {
                    service.stop()
                }
            }
            Divider()
            Button("打开日志目录") {
                try? FileManager.default.createDirectory(at: SharingService.logDirectoryURL, withIntermediateDirectories: true)
                _ = NSWorkspace.shared.open(SharingService.logDirectoryURL)
            }
            Button("退出近映", role: .destructive) {
                appDelegate.requestQuit()
            }
        }
        .padding(14)
        .frame(width: 248)
        .onAppear {
            appDelegate.openMainWindowHandler = { [openWindow] in
                openWindow(id: "sharing")
            }
        }
    }
}

@MainActor
private struct ShareWindow: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var service: SharingService
    let appDelegate: NearviewAppDelegate
    @State private var selectedRoot: URL?
    @State private var hasSecurityScope = false
    @State private var errorMessage: String?
    @State private var copiedToast = false
    @State private var isStarting = false
    @State private var isRecoveringKeychain = false
    @State private var restoredFolder = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                folderCard
                statusCard
                if service.keychainRecoveryNeeded { keychainRecoveryCard }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                }
                deviceAndPairingCard
                footer
            }
            .padding(26)
        }
        .background(
            MainWindowAccessor { window in
                appDelegate.registerMainWindow(window)
            }
        )
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            appDelegate.openMainWindowHandler = { [openWindow] in
                openWindow(id: "sharing")
            }
            appDelegate.syncDockIconVisibility()
        }
        .task { restoreFolder() }
        .onChange(of: service.isRunning) { _, running in
            if !running {
                releaseFolderScopeIfStopped()
            }
        }
        .onDisappear {
            releaseFolderScopeIfStopped()
            DispatchQueue.main.async {
                appDelegate.syncDockIconVisibility()
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "play.rectangle.on.rectangle.fill")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(Color(red: 0.20, green: 0.48, blue: 0.36))
            VStack(alignment: .leading, spacing: 4) {
                Text("近映")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                Text("同网段 Wi-Fi 一对一直连，在 iPhone 上流畅点播与离线缓存原画视频。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private var folderCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("共享文件夹", systemImage: "folder.fill")
                    .font(.headline)
                Spacer()
                Button("选择文件夹…", action: chooseFolder)
                    .disabled(isStarting)
            }
            if let selectedRoot {
                VStack(alignment: .leading, spacing: 4) {
                    Text(selectedRoot.lastPathComponent)
                        .font(.body.weight(.semibold))
                    Text(selectedRoot.path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            } else {
                Text("尚未选择要共享的视频目录")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Label("只读访问所选文件夹，不转码、不改动任何本地原文件。", systemImage: "lock.shield")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary, lineWidth: 1))
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Circle()
                    .fill(service.isRunning ? Color.green : Color.gray.opacity(0.45))
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 4) {
                    Text(service.status)
                        .font(.body.weight(.medium))
                    if let addr = service.activeAddress {
                        Text("局域网地址：\(addr)（HTTPS 加密直连）")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("请确保 Mac 与 iPhone 连接同一个路由器的 Wi-Fi。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if service.isRunning, let remaining = service.autoStopRemainingSeconds {
                        Label("定时停止倒计时：\(SharingService.formatCountdown(remaining)) 后完全停止共享", systemImage: "timer")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color(red: 0.20, green: 0.48, blue: 0.36))
                    }
                }
                Spacer()
                if !service.isRunning {
                    Button(isStarting ? "正在启动…" : "开启共享", action: startSharing)
                        .buttonStyle(.borderedProminent)
                        .disabled(selectedRoot == nil || isStarting)
                } else {
                    Button("停止共享", role: .destructive, action: stopSharing)
                        .buttonStyle(.bordered)
                }
            }

            Divider()

            HStack(spacing: 12) {
                Label("定时停止", systemImage: "timer")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Picker(
                    "定时停止",
                    selection: Binding(
                        get: { service.autoStopOption },
                        set: { service.setAutoStopOption($0) }
                    )
                ) {
                    ForEach(AutoStopOption.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 280)
            }
        }
        .padding(18)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary, lineWidth: 1))
    }

    private var keychainRecoveryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("需要钥匙串访问权限", systemImage: "key.horizontal.fill")
                .font(.headline)
            Text("用于保存本机固定 TLS 私钥与一对一配对授权信息。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button(isRecoveringKeychain ? "正在请求…" : "重新授权钥匙串", action: retryKeychainAccess)
                    .disabled(isRecoveringKeychain)
                Button("打开钥匙串访问") {
                    if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.keychainaccess") {
                        NSWorkspace.shared.open(app)
                    }
                }
                .buttonStyle(.link)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary, lineWidth: 1))
    }

    private var deviceAndPairingCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("一对一绑定 iPhone", systemImage: "iphone.gen3")
                    .font(.headline)
                Spacer()
                if service.pairedDevice != nil {
                    Text("已绑定")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.12), in: Capsule())
                } else {
                    Text("待配对")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.5), in: Capsule())
                }
            }

            if let device = service.pairedDevice {
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.title2)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(device.name)
                            .font(.body.weight(.semibold))
                        if let seen = device.lastSeen {
                            Text("最近活跃：\(seen.formatted(date: .omitted, time: .standard))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("已记住配对，开启共享后 iPhone 将自动重连")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if !service.invitationActive {
                        Button("更换设备") {
                            do { try service.beginReplacementPairing() }
                            catch { errorMessage = record(error, operation: "begin replacement pairing") }
                        }
                    } else {
                        Button("取消更换") {
                            do { try service.cancelReplacementPairing() }
                            catch { errorMessage = record(error, operation: "cancel replacement pairing") }
                        }
                    }
                    Button("解除配对", role: .destructive) {
                        do { try service.unpairDevice() }
                        catch { errorMessage = record(error, operation: "unpair device") }
                    }
                }
                .padding(12)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
            }

            if service.invitationActive {
                if service.isRunning, let qrImage {
                    Divider()
                    HStack(alignment: .center, spacing: 20) {
                        qrImage
                            .interpolation(.none)
                            .padding(16)
                            .background(.white, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary, lineWidth: 1))

                        VStack(alignment: .leading, spacing: 10) {
                            Text(service.pairedDevice == nil ? "使用 iPhone 扫描二维码完成绑定" : "扫描新二维码以替换为另一台 iPhone")
                                .font(.subheadline.weight(.semibold))
                            Text("在 iPhone 打开“近映”，点击右上角连接按钮扫描此二维码。配对信息将安全存入钥匙串，后续在同一 Wi-Fi 下会自动重连。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            HStack(spacing: 10) {
                                Button(copiedToast ? "已复制配对码" : "复制配对码") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(pairingText, forType: .string)
                                    copiedToast = true
                                    Task {
                                        try? await Task.sleep(for: .seconds(2))
                                        copiedToast = false
                                    }
                                }
                                .disabled(pairingText.isEmpty)

                                Button("刷新二维码") {
                                    do { try service.beginReplacementPairing() }
                                    catch { errorMessage = record(error, operation: "refresh invitation") }
                                }
                            }

                            DisclosureGroup("查看文本配对码") {
                                Text(pairingText)
                                    .font(.system(.caption2, design: .monospaced))
                                    .textSelection(.enabled)
                                    .padding(.top, 4)
                            }
                            .font(.caption)
                        }
                    }
                } else if !service.isRunning {
                    Text(service.pairedDevice == nil
                         ? "先选择共享文件夹并点击“开启共享”，此处将显示配对二维码。"
                         : "开启共享后，将显示新配对二维码以更换设备。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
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
        let scale = max(1, floor(220 / output.extent.width))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return Image(decorative: cgImage, scale: 1)
    }

    private var footer: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "wifi")
                .foregroundStyle(.secondary)
            Text("专为同网段 Wi-Fi 一对一场景优化：支持 HTTP Keep-Alive 持久流传输、秒开定位与断点离线缓存。关闭窗口不会停止后台共享，可随时从顶部菜单栏控制。")
                .font(.caption)
                .foregroundStyle(.secondary)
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
        SharingService.logError("\(operation) failed [\(value.domain) \(value.code): \(value.localizedDescription)]", category: "window")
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
        let wasRunning = service.isRunning
        service.stop()
        if hasSecurityScope {
            selectedRoot?.stopAccessingSecurityScopedResource()
            hasSecurityScope = false
        }
        selectedRoot = nil
        guard selected.startAccessingSecurityScopedResource() else {
            errorMessage = record(CocoaError(.fileReadNoPermission), operation: "access selected folder")
            return
        }
        hasSecurityScope = true
        selectedRoot = selected
        do {
            let bookmark = try selected.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmark, forKey: "shared-folder-bookmark")
        } catch {
            errorMessage = "已选择文件夹，但无法保存书签：" + record(error, operation: "save folder bookmark")
        }
        if wasRunning {
            startSharing()
        }
    }

    private func restoreFolder() {
        guard !restoredFolder else { return }
        restoredFolder = true
        guard let data = UserDefaults.standard.data(forKey: "shared-folder-bookmark") else { return }
        do {
            var stale = false
            let url = try URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
            guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
            hasSecurityScope = true
            selectedRoot = url
            if stale {
                let updated = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                UserDefaults.standard.set(updated, forKey: "shared-folder-bookmark")
            }
        } catch {
            errorMessage = "请重新选择共享文件夹：" + record(error, operation: "restore folder bookmark")
        }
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
            } catch {
                errorMessage = record(error, operation: "start sharing")
            }
        }
    }

    private func releaseFolderScopeIfStopped() {
        guard !service.isRunning else { return }
        if hasSecurityScope {
            selectedRoot?.stopAccessingSecurityScopedResource()
            hasSecurityScope = false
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
