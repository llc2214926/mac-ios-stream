import AVFoundation
import AVKit
import Combine
import Foundation
import OSLog
import SwiftUI

private typealias DirectoryEntry = VideoCatalog.Entry

private enum BrowserError: LocalizedError {
    case invalidPairing, invalidPath, invalidResponse, listingTooLarge, http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidPairing: "配对信息无效，请重新扫描 Mac 上的二维码。"
        case .invalidPath: "服务器返回了无效的文件路径。"
        case .invalidResponse: "服务器响应格式无效。"
        case .listingTooLarge: "此目录的文件列表过大，请将文件分到子文件夹后重试。"
        case .http(401): "设备授权已失效，请扫描 Mac 上新的配对码。"
        case .http(409): "Mac 的授权设备已达上限，请调高上限或断开已有设备后重试。"
        case .http(404): "视频索引不可用或目录已移除，请确认两端均已更新，并在 Mac 重新开启共享。"
        case .http(let status): "无法读取视频目录（HTTP \(status)），请确认 Mac 仍在共享。"
        }
    }
}

private enum BrowserDiagnostics {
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

    static func playbackFailure(_ error: Error) -> String {
        failureMessage(error)
    }
}

@MainActor
private final class BrowserModel: ObservableObject {
    @Published var payloadText = ""
    @Published private(set) var entries: [DirectoryEntry] = []
    @Published private(set) var breadcrumbs: [String] = []
    @Published private(set) var selectedFile: String?
    @Published private(set) var player: AVPlayer?
    @Published private(set) var vlcPlayback: PinnedVLCPlayback?
    @Published private(set) var transferRate = 0.0
    @Published private(set) var rootName = "近映"
    @Published private(set) var status = "未连接"
    @Published private(set) var errorMessage: String?
    @Published private(set) var isLoading = false
    @Published private(set) var isConnecting = false
    @Published private(set) var hasPairing = false

    private var payload: PairingPayload?
    private var pinnedPlayer: PinnedAssetPlayer?
    private var playerStatus: AnyCancellable?
    private var directoryTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var playbackID = UUID()
    private var connectionID = UUID()
    private var didRestore = false
    private var directoryNeedsRetry = false
    private static let profileAccount = "ios-pairing-v2"
    private let logger = Logger(subsystem: "app.nearview.ios", category: "browser")

    deinit { directoryTask?.cancel(); heartbeatTask?.cancel() }

    func restore() {
        guard !didRestore else { return }
        didRestore = true
        do {
            guard let data = try PairingKeychain.load(Self.profileAccount) else { return }
            let saved = try JSONDecoder().decode(PairingPayload.self, from: data)
            guard saved.baseURL != nil else { throw BrowserError.invalidPairing }
            useProfile(saved)
        } catch { logFailure(error, operation: "restore pairing"); errorMessage = BrowserDiagnostics.failureMessage(error) }
    }

    @discardableResult
    func connect() async -> Bool {
        guard !isConnecting else { return false }
        isConnecting = true
        heartbeatTask?.cancel()
        errorMessage = nil
        defer { isConnecting = false }
        do {
            let decoded = try PairingPayload.decode(payloadText)
            let connected: PairingPayload
            if decoded.version == 2 {
                let body = try JSONEncoder().encode(deviceClaim())
                let (data, endpoint) = try await read(decoded, url: { $0.url(pathComponents: ["__nearview_pair"]) }, method: "POST", body: body)
                connected = try JSONDecoder().decode(PairingPayload.self, from: data)
                guard connected.baseURL != nil, connected.version == 2,
                      connected.serviceID == endpoint.serviceID, connected.pathPrefix == endpoint.pathPrefix,
                      connected.certificateSHA256 == endpoint.certificateSHA256,
                      connected.host == endpoint.host, connected.port == endpoint.port,
                      !connected.rootName.isEmpty, connected.rootName.utf8.count <= 1_024 else { throw BrowserError.invalidResponse }
            } else { connected = decoded }
            try Task.checkCancellation()
            try PairingKeychain.save(JSONEncoder().encode(connected), account: Self.profileAccount)
            useProfile(connected)
            return true
        } catch {
            logFailure(error, operation: "pairing")
            errorMessage = BrowserDiagnostics.failureMessage(error)
            if payload != nil { startHeartbeat() }
            return false
        }
    }

    private func useProfile(_ connected: PairingPayload) {
        connectionID = UUID()
        directoryTask?.cancel()
        heartbeatTask?.cancel()
        closePlayer()
        payload = connected
        payloadText = connected.pairingCode ?? ""
        hasPairing = true
        rootName = connected.rootName
        breadcrumbs = []
        entries = []
        loadDirectory()
        startHeartbeat()
    }

    private func read(_ candidate: PairingPayload, url: (PairingPayload) -> URL?, method: String = "GET", body: Data? = nil,
                      maximumBytes: Int = 4_096) async throws -> (Data, PairingPayload) {
        do { return (try await fetch(candidate, url: url(candidate), method: method, body: body, maximumBytes: maximumBytes), candidate) }
        catch {
            guard (error as NSError).domain == NSURLErrorDomain, !Task.isCancelled, candidate.version == 2,
                  let discovered = await PeerDiscovery().resolve(candidate) else { throw error }
            try Task.checkCancellation()
            return (try await fetch(discovered, url: url(discovered), method: method, body: body, maximumBytes: maximumBytes), discovered)
        }
    }

    private func fetch(_ candidate: PairingPayload, url: URL?, method: String, body: Data?, maximumBytes: Int) async throws -> Data {
        guard let url else { throw BrowserError.invalidPairing }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 20
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config,
                                 delegate: PinnedSessionDelegate(pin: candidate.certificateSHA256, origin: url, pinsPublicKey: candidate.version == 2), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue("Basic \(Data("\(candidate.username):\(candidate.credential)".utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw BrowserError.invalidResponse }
        guard http.statusCode == 200 else { throw BrowserError.http(http.statusCode) }
        guard response.expectedContentLength <= maximumBytes else { throw BrowserError.listingTooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw BrowserError.listingTooLarge }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }

    func open(_ entry: DirectoryEntry) {
        guard let payload,
              payload.url(pathComponents: breadcrumbs + [entry.name]) != nil else {
            errorMessage = BrowserError.invalidPath.localizedDescription
            return
        }
        closePlayer()
        errorMessage = nil
        if entry.isDirectory {
            breadcrumbs.append(entry.name)
            loadDirectory()
        } else {
            selectedFile = entry.name
            if (entry.name as NSString).pathExtension.lowercased() == "mkv" {
                openVLCPlayer()
            } else {
                openPlayer()
            }
        }
    }

    func go(to depth: Int) {
        guard depth >= 0, depth <= breadcrumbs.count else { return }
        closePlayer()
        breadcrumbs = Array(breadcrumbs.prefix(depth))
        loadDirectory()
    }

    private func closePlayer() {
        playbackID = UUID()
        playerStatus = nil
        pinnedPlayer?.stop()
        pinnedPlayer = nil
        vlcPlayback?.stop()
        vlcPlayback = nil
        player = nil
        transferRate = 0
        selectedFile = nil
    }

    private func openPlayer() {
        guard let payload, let file = selectedFile else { return }
        guard (file as NSString).pathExtension.lowercased() != "mkv" else {
            openVLCPlayer()
            return
        }
        playerStatus = nil
        pinnedPlayer?.stop()
        let id = UUID()
        playbackID = id
        transferRate = 0
        let pinned = PinnedAssetPlayer(payload, pathSegments: breadcrumbs + [file]) { [weak self] rate in
            Task { @MainActor [weak self] in
                guard let self, self.playbackID == id else { return }
                self.transferRate = rate
            }
        }
        pinnedPlayer = pinned
        player = pinned.player
        status = "正在加载视频…"
        guard let item = player?.currentItem else {
            status = "播放失败"
            errorMessage = "无法建立安全的播放连接。"
            return
        }
        playerStatus = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] value in
                guard let self else { return }
                switch value {
                case .readyToPlay:
                    self.status = "播放就绪"
                case .failed:
                    self.status = "播放失败"
                    if let error = item?.error {
                        self.errorMessage = BrowserDiagnostics.failureMessage(error)
                        self.logFailure(error, operation: "playback")
                    } else {
                        self.errorMessage = "播放器报告失败，但没有提供系统错误详情。请重试，并检查文件格式与 Mac 共享。"
                    }
                    self.pinnedPlayer?.stop()
                default:
                    self.status = "正在加载视频…"
                }
            }
    }

    private func openVLCPlayer() {
        guard let candidate = payload, let file = selectedFile,
              let url = candidate.url(pathComponents: breadcrumbs + [file]) else {
            errorMessage = BrowserError.invalidPath.localizedDescription
            status = "播放失败"
            return
        }
        playerStatus = nil
        pinnedPlayer?.stop()
        pinnedPlayer = nil
        vlcPlayback?.stop()
        vlcPlayback = nil
        player = nil
        let id = UUID()
        playbackID = id
        transferRate = 0
        do {
            let playback = try PinnedVLCPlayback(originURL: url, payload: candidate, onError: { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, self.playbackID == id else { return }
                    if PinnedVLCPlayback.requiresReauthorization(error) {
                        self.reject(candidate)
                        return
                    }
                    self.logFailure(error, operation: "MKV playback")
                    self.errorMessage = BrowserDiagnostics.failureMessage(error)
                    self.status = "播放失败"
                    self.vlcPlayback?.stop()
                }
            }, onTransferRate: { [weak self] rate in
                Task { @MainActor [weak self] in
                    guard let self, self.playbackID == id else { return }
                    self.transferRate = rate
                }
            })
            vlcPlayback = playback
            status = "正在加载视频…"
            Task {
                do {
                    try await playback.start()
                    guard playbackID == id else { playback.stop(); return }
                    status = playback.status
                } catch {
                    guard playbackID == id else { playback.stop(); return }
                    logFailure(error, operation: "start MKV playback")
                    errorMessage = BrowserDiagnostics.failureMessage(error)
                    status = "播放失败"
                    playback.stop()
                }
            }
        } catch {
            logFailure(error, operation: "create MKV player")
            errorMessage = BrowserDiagnostics.failureMessage(error)
            status = "播放失败"
        }
    }

    private func loadDirectory() {
        directoryTask?.cancel()
        let path = breadcrumbs
        let id = connectionID
        guard let candidate = payload else { return }
        directoryNeedsRetry = false
        isLoading = true
        status = "正在读取目录…"
        errorMessage = nil
        entries = []
        directoryTask = Task {
            defer { if !Task.isCancelled, connectionID == id { isLoading = false } }
            do {
                let (data, endpoint) = try await read(candidate, url: { VideoCatalog.url(payload: $0, components: path) }, maximumBytes: VideoCatalog.maximumBytes + 28)
                let listing = try candidate.version == 2 ? VideoCatalog.decode(data, components: path) : VideoCatalog.decrypt(data, payload: candidate, components: path)
                try Task.checkCancellation()
                guard connectionID == id else { return }
                try rememberEndpoint(endpoint, replacing: candidate)
                entries = listing.entries.sorted { lhs, rhs in
                    if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
                status = "已连接"
            } catch {
                guard !Task.isCancelled, connectionID == id else { return }
                if case BrowserError.http(401) = error { reject(candidate) }
                else {
                    status = "读取目录失败"
                    directoryNeedsRetry = (error as NSError).domain == NSURLErrorDomain
                    logFailure(error, operation: "directory listing")
                    errorMessage = BrowserDiagnostics.failureMessage(error)
                }
            }
        }
    }

    private func refreshStatus(_ candidate: PairingPayload, id: UUID) async throws {
        let (data, endpoint) = try await read(candidate, url: { $0.url(pathComponents: ["__nearview_status"]) })
        let server = try JSONDecoder().decode(SharedServerStatus.self, from: data)
        guard !server.rootName.isEmpty, server.rootName.utf8.count <= 1_024 else { throw BrowserError.invalidResponse }
        try Task.checkCancellation()
        guard connectionID == id else { return }
        let changedRoot = rootName != server.rootName
        try rememberEndpoint(endpoint.endpoint(host: endpoint.host, port: endpoint.port, rootName: server.rootName), replacing: candidate)
        if changedRoot { go(to: 0) }
        else if directoryNeedsRetry, !isLoading { loadDirectory() }
        if status == "等待 Mac 开启共享" { status = "已连接"; errorMessage = nil }
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        guard payload?.version == 2 else { return }
        let id = connectionID
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self, self.connectionID == id, let candidate = self.payload else { return }
                do { try await self.refreshStatus(candidate, id: id) }
                catch {
                    guard !Task.isCancelled, self.connectionID == id else { return }
                    if case BrowserError.http(401) = error { self.reject(candidate); return }
                    self.logFailure(error, operation: "heartbeat")
                    self.errorMessage = BrowserDiagnostics.failureMessage(error)
                    if !self.isLoading { self.status = "等待 Mac 开启共享" }
                }
            }
        }
    }

    private func reject(_ candidate: PairingPayload) {
        guard matches(candidate) else { return }
        connectionID = UUID()
        heartbeatTask?.cancel()
        directoryTask?.cancel()
        closePlayer()
        payload = nil
        hasPairing = false
        isLoading = false
        entries = []
        breadcrumbs = []
        rootName = "近映"
        status = "设备授权已失效"
        errorMessage = "Mac 已断开此设备或替换了配对。请扫描新的配对码。"
        do { try PairingKeychain.delete(Self.profileAccount) }
        catch { logFailure(error, operation: "clear revoked pairing"); errorMessage = "设备授权已失效；" + BrowserDiagnostics.failureMessage(error) }
    }
}

extension BrowserModel {
    func retry() {
        errorMessage = nil
        guard let file = selectedFile, let candidate = payload else { loadDirectory(); return }
        let id = connectionID
        Task {
            do {
                if candidate.version == 2 { try await refreshStatus(candidate, id: id) }
                guard connectionID == id, selectedFile == file else { return }
                openPlayer()
            } catch {
                guard connectionID == id else { return }
                if case BrowserError.http(401) = error { reject(candidate) }
                else { logFailure(error, operation: "retry"); errorMessage = BrowserDiagnostics.failureMessage(error); status = "连接失败" }
            }
        }
    }
}

private extension BrowserModel {
    func logFailure(_ error: Error, operation: String) {
        let value = error as NSError
        logger.error("\(operation, privacy: .public) failed: \(value.domain, privacy: .public) (\(value.code)) \(value.localizedDescription, privacy: .private)")
    }

    func deviceClaim() throws -> PairingClaim {
        let identity: PairingClaim
        if let data = try PairingKeychain.load("ios-phone-v1") {
            identity = try JSONDecoder().decode(PairingClaim.self, from: data)
            guard UUID(uuidString: identity.deviceID) != nil, PairingSecrets.validHex(identity.deviceSecret, bytes: 32) else {
                throw BrowserError.invalidPairing
            }
        } else {
            identity = PairingClaim(deviceID: UUID().uuidString, deviceName: "iPhone", deviceSecret: try PairingSecrets.randomHex(bytes: 32))
            try PairingKeychain.save(JSONEncoder().encode(identity), account: "ios-phone-v1")
        }
        var name = UIDevice.current.name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        while String(String.UnicodeScalarView(name)).utf8.count > 160 { name.removeLast() }
        let label = String(String.UnicodeScalarView(name)).trimmingCharacters(in: .whitespacesAndNewlines)
        return PairingClaim(deviceID: identity.deviceID, deviceName: label.isEmpty ? "iPhone" : label, deviceSecret: identity.deviceSecret)
    }

    func matches(_ candidate: PairingPayload) -> Bool {
        payload?.serviceID == candidate.serviceID && payload?.username == candidate.username && payload?.credential == candidate.credential
    }

    func rememberEndpoint(_ updated: PairingPayload, replacing candidate: PairingPayload) throws {
        guard matches(candidate), payload != updated else { return }
        try PairingKeychain.save(JSONEncoder().encode(updated), account: Self.profileAccount)
        payload = updated
        rootName = updated.rootName
    }
}

@main
struct BrowserApp: App {
    var body: some Scene {
        WindowGroup { BrowserView() }
    }
}

private struct BrowserView: View {
    @StateObject private var model = BrowserModel()
    @State private var showPairing = false
    @State private var showScanner = false
    @State private var scannerError: String?
    @State private var showFullscreen = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Circle().fill(model.errorMessage == nil ? .green : .orange).frame(width: 8, height: 8)
                    Text(model.status).font(.subheadline)
                    Spacer()
                    Button("重试", action: model.retry).disabled(model.isLoading)
                    Button("配对", systemImage: "qrcode") { showPairing = true }
                }
                .padding(.horizontal)
                if let error = model.errorMessage {
                    Text(error).font(.footnote).foregroundStyle(.red).padding(.horizontal)
                }
                if let file = model.selectedFile {
                    HStack {
                        Text(file).font(.headline).lineLimit(2)
                        Spacer()
                        Button("全屏横屏", systemImage: "arrow.up.left.and.arrow.down.right") {
                            showFullscreen = true
                        }
                        .disabled(model.player == nil && model.vlcPlayback == nil)
                    }
                    .padding(.horizontal)
                    if let playback = model.vlcPlayback {
                        VLCVideoSurface(playback: playback).frame(height: 240)
                    } else {
                        VideoPlayer(player: model.player).frame(height: 240)
                    }
                    Text("接收速率 \(Int64(model.transferRate).formatted(.byteCount(style: .file, spellsOutZero: false)))/s")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing).padding(.horizontal)
                    if let playback = model.vlcPlayback {
                        VLCPlaybackControls(playback: playback).padding(.horizontal)
                    }
                    Button("返回目录") { model.go(to: model.breadcrumbs.count) }.padding(.horizontal)
                }
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        Button("根目录") { model.go(to: 0) }
                        ForEach(Array(model.breadcrumbs.enumerated()), id: \.offset) { index, crumb in
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                            Button(crumb) { model.go(to: index + 1) }
                        }
                    }
                    .font(.subheadline)
                    .padding(.horizontal)
                }
                List(model.entries) { entry in
                    Button { model.open(entry) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: entry.isDirectory ? "folder.fill" : "play.rectangle")
                                .foregroundStyle(.tint)
                            Text(entry.name).foregroundStyle(.primary).lineLimit(2)
                            Spacer()
                            if !entry.isDirectory, let size = entry.size {
                                Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(model.isLoading)
                }
                .listStyle(.plain)
                .overlay {
                    if model.isLoading { ProgressView() }
                    else if model.entries.isEmpty && model.errorMessage == nil {
                        ContentUnavailableView("暂无视频", systemImage: "play.rectangle")
                    }
                }
            }
            .padding(.top)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("<") {
                        let depth = model.selectedFile == nil ? max(0, model.breadcrumbs.count - 1) : model.breadcrumbs.count
                        model.go(to: depth)
                    }
                    .disabled(model.selectedFile == nil && model.breadcrumbs.isEmpty)
                    .accessibilityLabel("返回上一级目录")
                }
            }
            .navigationTitle(model.rootName)
            .sheet(isPresented: $showPairing) { pairingForm }
            .fullScreenCover(isPresented: $showFullscreen) {
                if let playback = model.vlcPlayback {
                    VLCFullscreenPlayback(playback: playback) { showFullscreen = false }
                } else if let player = model.player {
                    ZStack(alignment: .topLeading) {
                        FullscreenVideoPlayer(player: player).ignoresSafeArea()
                        fullscreenCloseButton
                    }
                    .background(.black)
                }
            }
        }
        .tint(Color(red: 0.23, green: 0.40, blue: 0.32))
        .task { model.restore(); showPairing = !model.hasPairing }
        .onChange(of: model.hasPairing) { _, paired in if !paired { showPairing = true } }
        .onChange(of: model.selectedFile) { _, file in if file == nil { showFullscreen = false } }
    }

    private var fullscreenCloseButton: some View {
        Button { showFullscreen = false } label: {
            Image(systemName: "xmark").font(.headline)
                .foregroundStyle(.white).padding(12)
                .background(.black.opacity(0.65), in: Circle())
        }
        .padding(20)
        .accessibilityLabel("退出全屏")
    }

    private var pairingForm: some View {
        NavigationStack {
            Form {
                Section {
                    Button("扫描 Mac 上的二维码", systemImage: "qrcode.viewfinder") {
                        scannerError = nil
                        showScanner = true
                    }
                }
                Section("或粘贴配对信息") {
                    TextEditor(text: $model.payloadText)
                        .frame(minHeight: 130)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("配对信息")
                    Button("连接") { Task { if await model.connect() { showPairing = false } } }
                        .disabled(model.isConnecting)
                    if model.isConnecting { ProgressView("正在配对…") }
                    if let error = model.errorMessage { Text(error).font(.footnote).foregroundStyle(.red) }
                }
                Section {
                    Text("Mac 与 iPhone 需在同一局域网。配对会安全保存在本机，下次自动连接。新手机需使用 Mac 生成的新配对码。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("连接 Mac")
            .navigationDestination(isPresented: $showScanner) {
                ZStack(alignment: .bottom) {
                    VStack(spacing: 0) {
                        PairingScannerView { result in
                            switch result {
                            case .success(let value):
                                model.payloadText = value
                                showScanner = false
                                Task { if await model.connect() { showPairing = false } }
                            case .failure(let error):
                                scannerError = error.localizedDescription
                            }
                        }
                        VStack(spacing: 4) {
                            Text("请让完整二维码和白边进入画面，调亮 Mac 屏幕并调整距离至清晰对焦。")
                            Text("扫码成功后取景页会关闭；若随后出现连接错误，表示扫码已成功，请按提示检查配对或网络。")
                        }
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(12)
                        .frame(maxWidth: .infinity)
                        .background(.black.opacity(0.78))
                    }
                    if let scannerError {
                        Text(scannerError).font(.footnote).foregroundStyle(.white)
                            .padding().frame(maxWidth: .infinity).background(.red.opacity(0.85))
                    }
                }
                .navigationTitle("扫描二维码")
                .navigationBarTitleDisplayMode(.inline)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { showPairing = false } }
            }
        }
    }
}


@MainActor
private struct FullscreenVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> LandscapePlayerViewController {
        let controller = LandscapePlayerViewController()
        controller.player = player
        return controller
    }

    func updateUIViewController(_ controller: LandscapePlayerViewController, context: Context) {
        controller.player = player
    }

    static func dismantleUIViewController(_ controller: LandscapePlayerViewController, coordinator: ()) {
        controller.player = nil
    }
}

private final class LandscapePlayerViewController: AVPlayerViewController {
    private weak var playbackScene: UIWindowScene?
    private var previousOrientation: UIInterfaceOrientationMask = .portrait

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard playbackScene == nil, let scene = view.window?.windowScene else { return }
        playbackScene = scene
        switch scene.interfaceOrientation {
        case .landscapeLeft: previousOrientation = .landscapeLeft
        case .landscapeRight: previousOrientation = .landscapeRight
        case .portraitUpsideDown: previousOrientation = .portraitUpsideDown
        default: previousOrientation = .portrait
        }
        setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape))
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        playbackScene?.requestGeometryUpdate(.iOS(interfaceOrientations: previousOrientation))
        playbackScene = nil
    }
}
