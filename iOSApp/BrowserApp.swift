import AVKit
import Combine
import Foundation
import SwiftUI

private struct DirectoryEntry: Decodable, Identifiable {
    let name: String
    let pathType: String
    let size: UInt64?
    var id: String { name }
    var isDirectory: Bool { pathType == "Dir" || pathType == "SymlinkDir" }

    enum CodingKeys: String, CodingKey {
        case name, size
        case pathType = "path_type"
    }
}

private struct DirectoryResponse: Decodable {
    let paths: [DirectoryEntry]
}

private enum BrowserError: LocalizedError {
    case invalidPairing, invalidPath, invalidResponse, listingTooLarge, http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidPairing: "配对信息无效，请重新扫描 Mac 上的二维码。"
        case .invalidPath: "服务器返回了无效的文件路径。"
        case .invalidResponse: "服务器响应格式无效。"
        case .listingTooLarge: "此目录的文件列表过大，请将文件分到子文件夹后重试。"
        case .http(let status): "无法读取目录（HTTP \(status)），请确认 Mac 仍在共享。"
        }
    }
}

@MainActor
private final class BrowserModel: ObservableObject {
    @Published var payloadText = ""
    @Published private(set) var entries: [DirectoryEntry] = []
    @Published private(set) var breadcrumbs: [String] = []
    @Published private(set) var selectedFile: String?
    @Published private(set) var player: AVPlayer?
    @Published private(set) var rootName = "近映"
    @Published private(set) var status = "未连接"
    @Published private(set) var errorMessage: String?
    @Published private(set) var isLoading = false

    private var payload: PairingPayload?
    private var pinnedPlayer: PinnedAssetPlayer?
    private var playerStatus: AnyCancellable?
    private var directoryTask: Task<Void, Never>?

    @discardableResult
    func connect() -> Bool {
        do {
            guard payloadText.utf8.count <= 8_192 else { throw BrowserError.invalidPairing }
            let text = payloadText.trimmingCharacters(in: .whitespacesAndNewlines)
            let json = text.hasPrefix("{") ? Data(text.utf8) : (Data(base64Encoded: text) ?? Data())
            let decoded = try JSONDecoder().decode(PairingPayload.self, from: json)
            guard decoded.baseURL != nil else { throw BrowserError.invalidPairing }
            directoryTask?.cancel()
            closePlayer()
            payload = decoded
            rootName = decoded.rootName
            breadcrumbs = []
            entries = []
            loadDirectory()
            return true
        } catch {
            errorMessage = BrowserError.invalidPairing.localizedDescription
            return false
        }
    }

    func open(_ entry: DirectoryEntry) {
        guard let payload,
              payload.url(pathComponents: breadcrumbs + [entry.name]) != nil else {
            errorMessage = BrowserError.invalidPath.localizedDescription
            return
        }
        guard entry.pathType != "SymlinkDir" else {
            errorMessage = "当前版本不进入目录符号链接。"
            return
        }
        closePlayer()
        errorMessage = nil
        if entry.isDirectory {
            breadcrumbs.append(entry.name)
            loadDirectory()
        } else {
            selectedFile = entry.name
            openPlayer()
        }
    }

    func go(to depth: Int) {
        guard depth >= 0, depth <= breadcrumbs.count else { return }
        closePlayer()
        breadcrumbs = Array(breadcrumbs.prefix(depth))
        loadDirectory()
    }

    func retry() {
        errorMessage = nil
        if selectedFile != nil { openPlayer() } else { loadDirectory() }
    }

    private func closePlayer() {
        playerStatus = nil
        pinnedPlayer?.stop()
        pinnedPlayer = nil
        player = nil
        selectedFile = nil
    }

    private func openPlayer() {
        guard let payload, let file = selectedFile else { return }
        playerStatus = nil
        pinnedPlayer?.stop()
        let pinned = PinnedAssetPlayer(payload, pathSegments: breadcrumbs + [file])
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
                    self.errorMessage = item?.error?.localizedDescription ?? "此文件无法播放。"
                    self.pinnedPlayer?.stop()
                default:
                    self.status = "正在加载视频…"
                }
            }
    }

    private func loadDirectory() {
        directoryTask?.cancel()
        guard let payload,
              let url = payload.url(pathComponents: breadcrumbs, query: [URLQueryItem(name: "json", value: nil)], isDirectory: true) else { return }
        isLoading = true
        status = "正在读取目录…"
        errorMessage = nil
        entries = []
        directoryTask = Task {
            defer { if !Task.isCancelled { isLoading = false } }
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            let session = URLSession(configuration: config,
                                     delegate: PinnedSessionDelegate(pin: payload.certificateSHA256, origin: url), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            do {
                var request = URLRequest(url: url)
                let auth = Data("\(payload.username):\(payload.credential)".utf8).base64EncodedString()
                request.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse else { throw BrowserError.invalidResponse }
                guard http.statusCode == 200 else { throw BrowserError.http(http.statusCode) }
                var data = Data()
                for try await byte in bytes {
                    if data.count >= 16 * 1_024 * 1_024 { throw BrowserError.listingTooLarge }
                    data.append(byte)
                }
                try Task.checkCancellation()
                let listing = try JSONDecoder().decode(DirectoryResponse.self, from: data)
                entries = listing.paths.filter { payload.url(pathComponents: [$0.name]) != nil }
                    .sorted { lhs, rhs in
                        if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                    }
                status = "已连接"
            } catch {
                guard !Task.isCancelled else { return }
                status = "连接失败"
                errorMessage = error.localizedDescription
            }
        }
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
    @State private var showPairing = true
    @State private var showScanner = false
    @State private var scannerError: String?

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
                    Text(file).font(.headline).padding(.horizontal)
                    VideoPlayer(player: model.player).frame(height: 240)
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
                    else if model.entries.isEmpty { ContentUnavailableView("暂无文件", systemImage: "folder") }
                }
            }
            .padding(.top)
            .navigationTitle(model.rootName)
            .sheet(isPresented: $showPairing) { pairingForm }
        }
        .tint(Color(red: 0.23, green: 0.40, blue: 0.32))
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
                    Button("连接") { if model.connect() { showPairing = false } }
                        .disabled(model.isLoading)
                    if let error = model.errorMessage { Text(error).font(.footnote).foregroundStyle(.red) }
                }
                Section {
                    Text("Mac 与 iPhone 需在同一局域网。只扫描你信任的 Mac；配对信息只保存在本次运行的内存中。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("连接 Mac")
            .navigationDestination(isPresented: $showScanner) {
                ZStack(alignment: .bottom) {
                    PairingScannerView { result in
                        switch result {
                        case .success(let value):
                            model.payloadText = value
                            showScanner = false
                            if model.connect() { showPairing = false }
                        case .failure(let error):
                            scannerError = error.localizedDescription
                        }
                    }
                    if let scannerError {
                        Text(scannerError).font(.footnote).foregroundStyle(.white)
                            .padding().frame(maxWidth: .infinity).background(.black.opacity(0.75))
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
