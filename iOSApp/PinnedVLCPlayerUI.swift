#if canImport(UIKit)
import AVFoundation
import AVKit
import SwiftUI
import UIKit

/// 原生硬件解码渲染视图（AVPlayerLayer，自动开启 HDR/EDR 动态范围自适应）。
@MainActor
private final class NativePlayerLayerUIView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
        if #available(iOS 26.0, *) {
            playerLayer.preferredDynamicRange = .automatic
        }
    }

    required init?(coder: NSCoder) { nil }
}

/// 单一持久视频容器控制器：在整个全屏播放生命周期内保持同一个 VLC drawable UIView，横竖屏切换仅调整布局尺寸，绝不中途解绑/切换 drawable。
@MainActor
private final class UnifiedVideoStageViewController: UIViewController {
    var playback: PinnedVLCPlayback
    private let avView = NativePlayerLayerUIView()
    private let vlcView = UIView()
    private weak var trackedScene: UIWindowScene?
    private var initialOrientation: UIInterfaceOrientationMask = .portrait

    init(playback: PinnedVLCPlayback) {
        self.playback = playback
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        avView.translatesAutoresizingMaskIntoConstraints = false
        vlcView.translatesAutoresizingMaskIntoConstraints = false
        vlcView.backgroundColor = .black

        view.addSubview(vlcView)
        view.addSubview(avView)

        NSLayoutConstraint.activate([
            avView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            avView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            avView.topAnchor.constraint(equalTo: view.topAnchor),
            avView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            vlcView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            vlcView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            vlcView.topAnchor.constraint(equalTo: view.topAnchor),
            vlcView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        syncEngineViews()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        syncEngineViews()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if trackedScene == nil, let scene = view.window?.windowScene {
            trackedScene = scene
            switch scene.interfaceOrientation {
            case .landscapeLeft: initialOrientation = .landscapeLeft
            case .landscapeRight: initialOrientation = .landscapeRight
            default: initialOrientation = .portrait
            }
        }
        syncEngineViews()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        trackedScene?.requestGeometryUpdate(.iOS(interfaceOrientations: initialOrientation))
    }

    func updatePlayback(_ next: PinnedVLCPlayback) {
        if playback !== next {
            playback.unbindVLCContainer(vlcView)
            avView.playerLayer.player = nil
            playback = next
        }
        if isViewLoaded {
            syncEngineViews()
        }
    }

    func syncEngineViews() {
        switch playback.engine {
        case .nativeAVPlayer:
            avView.isHidden = false
            vlcView.isHidden = true
            if avView.playerLayer.player !== playback.avPlayerInstance {
                avView.playerLayer.player = playback.avPlayerInstance
            }
        case .vlc:
            avView.isHidden = true
            vlcView.isHidden = false
            avView.playerLayer.player = nil
            playback.bindVLCContainer(vlcView)
        }
    }

    func toggleOrientation() {
        guard let scene = view.window?.windowScene else { return }
        let isLandscape = scene.interfaceOrientation.isLandscape
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: isLandscape ? .portrait : .landscapeRight))
    }

    func cleanup() {
        avView.playerLayer.player = nil
        playback.unbindVLCContainer(vlcView)
    }
}

@MainActor
private struct UnifiedVideoStageRepresentable: UIViewControllerRepresentable {
    @ObservedObject var playback: PinnedVLCPlayback
    let orientationTrigger: Int

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UnifiedVideoStageViewController {
        let controller = UnifiedVideoStageViewController(playback: playback)
        context.coordinator.controller = controller
        return controller
    }

    func updateUIViewController(_ controller: UnifiedVideoStageViewController, context: Context) {
        controller.updatePlayback(playback)
        if context.coordinator.lastOrientationTrigger != orientationTrigger {
            context.coordinator.lastOrientationTrigger = orientationTrigger
            controller.toggleOrientation()
        }
    }

    static func dismantleUIViewController(_ controller: UnifiedVideoStageViewController, coordinator: Coordinator) {
        controller.cleanup()
    }

    final class Coordinator {
        weak var controller: UnifiedVideoStageViewController?
        var lastOrientationTrigger = 0
    }
}

/// AirPlay 投屏按钮封装
@MainActor
private struct AirPlayPickerButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = .systemGreen
        picker.prioritizesVideoDevices = true
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// 沉浸式全屏影院播放器（不会挤压目录列表，支持双击快进退、防抖进度拖拽、上下集切换、音轨/字幕/倍速控制与一键缓存）。
@MainActor
struct CinemaPlayerView: View {
    @ObservedObject var playback: PinnedVLCPlayback
    let transferRate: Double
    let errorMessage: String?
    let canGoPrevious: Bool
    let canGoNext: Bool
    let isAlreadyDownloaded: Bool
    let isDownloadingCurrent: Bool
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onDownload: () -> Void
    let onRetry: () -> Void
    let onClose: () -> Void

    @State private var controlsVisible = true
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var orientationTrigger = 0
    @State private var skipIndicatorText: String?
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geo in
            let isCompact = geo.size.width < 430
            ZStack {
                Color.black.ignoresSafeArea()

                UnifiedVideoStageRepresentable(
                    playback: playback,
                    orientationTrigger: orientationTrigger
                )
                .ignoresSafeArea()

                // 手势交互层：单击显隐控制栏，左右两侧双击快退/快进 10 秒
                HStack(spacing: 0) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { triggerSkip(-10) }
                        .onTapGesture(count: 1) { toggleControls() }
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { triggerSkip(10) }
                        .onTapGesture(count: 1) { toggleControls() }
                }
                .ignoresSafeArea()

                if let skipIndicatorText {
                    Text(skipIndicatorText)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .environment(\.colorScheme, .dark)
                        .transition(.scale.combined(with: .opacity))
                }

                if playback.isBuffering && errorMessage == nil {
                    VStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.large)
                            .tint(.white)
                        Text(playback.status)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.85))
                            .multilineTextAlignment(.center)
                    }
                    .padding(20)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
                }

                if let errorMessage {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.largeTitle)
                            .foregroundStyle(.orange)
                        Text("无法播放此视频")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.82))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                        HStack(spacing: 14) {
                            Button("重试播放", action: onRetry)
                                .buttonStyle(.borderedProminent)
                            Button("返回列表", action: onClose)
                                .buttonStyle(.bordered)
                                .tint(.white)
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: min(max(geo.size.width - 40, 240), 420))
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
                    .environment(\.colorScheme, .dark)
                }

                if controlsVisible {
                    VStack(spacing: 0) {
                        topBar(isCompact: isCompact)
                        Spacer(minLength: 0)
                        bottomControls(isCompact: isCompact)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .transition(.opacity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .statusBarHidden(!controlsVisible)
        .persistentSystemOverlays(controlsVisible ? .automatic : .hidden)
        .onAppear { scheduleAutoHide() }
        .onChange(of: playback.isPlaying) { _, _ in scheduleAutoHide() }
        .onDisappear { hideTask?.cancel() }
    }

    private func topBar(isCompact: Bool) -> some View {
        let btnSize: CGFloat = isCompact ? 34 : 36
        return HStack(spacing: isCompact ? 8 : 12) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: btnSize, height: btnSize)
                    .background(.white.opacity(0.16), in: Circle())
            }
            .accessibilityLabel("关闭播放器")

            VStack(alignment: .leading, spacing: 2) {
                Text(playback.filename)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(playback.engine == .nativeAVPlayer ? "系统硬解" : "VLC 解码")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.18), in: Capsule())
                    if playback.isRemote {
                        Text(Self.formatRate(transferRate))
                            .font(.caption2.monospacedDigit())
                            .lineLimit(1)
                    } else {
                        Text("本地离线")
                            .font(.caption2)
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(.white.opacity(0.8))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: isCompact ? 6 : 10) {
                if playback.engine == .nativeAVPlayer {
                    AirPlayPickerButton()
                        .frame(width: btnSize, height: btnSize)
                }

                if !playback.audioTracks.isEmpty || !playback.subtitleTracks.isEmpty {
                    trackMenu(size: btnSize)
                }

                if playback.isRemote {
                    Button(action: {
                        onDownload()
                        scheduleAutoHide()
                    }) {
                        Image(systemName: isAlreadyDownloaded ? "checkmark.circle.fill" : (isDownloadingCurrent ? "arrow.down.circle.dotted" : "arrow.down.to.line.circle"))
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(isAlreadyDownloaded ? .green : .white)
                            .frame(width: btnSize, height: btnSize)
                            .background(.white.opacity(0.16), in: Circle())
                    }
                    .disabled(isAlreadyDownloaded || isDownloadingCurrent)
                    .accessibilityLabel("缓存到本地")
                }

                Button {
                    orientationTrigger &+= 1
                    scheduleAutoHide()
                } label: {
                    Image(systemName: "rotate.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: btnSize, height: btnSize)
                        .background(.white.opacity(0.16), in: Circle())
                }
                .accessibilityLabel("切换横竖屏")
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, isCompact ? 14 : 18)
        .padding(.top, 10)
        .padding(.bottom, 16)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.78), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
        )
    }

    private func trackMenu(size: CGFloat) -> some View {
        Menu {
            if !playback.audioTracks.isEmpty {
                Section("音轨") {
                    ForEach(playback.audioTracks) { track in
                        Button {
                            playback.selectAudioTrack(track.id)
                        } label: {
                            if track.id == playback.selectedAudioTrackID {
                                Label(track.title, systemImage: "checkmark")
                            } else {
                                Text(track.title)
                            }
                        }
                    }
                }
            }
            if !playback.subtitleTracks.isEmpty {
                Section("字幕") {
                    ForEach(playback.subtitleTracks) { sub in
                        Button {
                            playback.selectSubtitleTrack(sub.id)
                        } label: {
                            if sub.id == playback.selectedSubtitleTrackID {
                                Label(sub.title, systemImage: "checkmark")
                            } else {
                                Text(sub.title)
                            }
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "captions.bubble")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(.white.opacity(0.16), in: Circle())
        }
        .accessibilityLabel("音轨与字幕")
    }

    private func bottomControls(isCompact: Bool) -> some View {
        let displayedTime = isScrubbing ? scrubValue : playback.currentTime
        let maxTime = max(playback.duration, 1)

        return VStack(spacing: 12) {
            HStack(spacing: 8) {
                Text(Self.formatDuration(displayedTime))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(minWidth: 42, alignment: .leading)

                Slider(
                    value: Binding(
                        get: { min(max(0, displayedTime), maxTime) },
                        set: { newValue in
                            scrubValue = newValue
                        }
                    ),
                    in: 0...maxTime
                ) { editing in
                    isScrubbing = editing
                    if editing {
                        scrubValue = playback.currentTime
                        hideTask?.cancel()
                    } else {
                        playback.seek(to: scrubValue)
                        scheduleAutoHide()
                    }
                }
                .tint(.white)
                .disabled(!playback.canControl || playback.duration <= 0)

                Text(playback.duration > 0 ? Self.formatDuration(playback.duration) : "--:--")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(minWidth: 42, alignment: .trailing)
            }

            HStack(spacing: 0) {
                Menu {
                    ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                        Button {
                            playback.setPlaybackRate(rate)
                        } label: {
                            let label = String(format: "%.3gx", rate)
                            if abs(playback.playbackRate - rate) < 0.01 {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    Text(String(format: "%.3gx", playback.playbackRate))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.16), in: Capsule())
                }
                .frame(width: 52, alignment: .leading)

                Spacer(minLength: 6)

                HStack(spacing: isCompact ? 18 : 26) {
                    Button(action: { onPrevious(); scheduleAutoHide() }) {
                        Image(systemName: "backward.end.fill")
                            .font(isCompact ? .body : .title3)
                    }
                    .disabled(!canGoPrevious)
                    .opacity(canGoPrevious ? 1 : 0.35)

                    Button {
                        playback.skip(by: -15)
                        scheduleAutoHide()
                    } label: {
                        Image(systemName: "gobackward.15")
                            .font(isCompact ? .title3 : .title2)
                    }
                    .disabled(!playback.canControl)

                    Button {
                        playback.togglePlayback()
                        scheduleAutoHide()
                    } label: {
                        Image(systemName: playback.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: isCompact ? 42 : 46))
                    }
                    .disabled(!playback.canControl)

                    Button {
                        playback.skip(by: 15)
                        scheduleAutoHide()
                    } label: {
                        Image(systemName: "goforward.15")
                            .font(isCompact ? .title3 : .title2)
                    }
                    .disabled(!playback.canControl)

                    Button(action: { onNext(); scheduleAutoHide() }) {
                        Image(systemName: "forward.end.fill")
                            .font(isCompact ? .body : .title3)
                    }
                    .disabled(!canGoNext)
                    .opacity(canGoNext ? 1 : 0.35)
                }

                Spacer(minLength: 6)

                // 对称占位保持中部传输按钮严格居中，且不产生多余固定间距
                Color.clear.frame(width: 52, height: 28)
            }
            .foregroundStyle(.white)
        }
        .padding(.horizontal, isCompact ? 16 : 20)
        .padding(.vertical, 14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22))
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, isCompact ? 12 : 16)
        .padding(.bottom, 12)
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) {
            controlsVisible.toggle()
        }
        if controlsVisible {
            scheduleAutoHide()
        } else {
            hideTask?.cancel()
        }
    }

    private func triggerSkip(_ delta: Double) {
        guard playback.canControl else { return }
        playback.skip(by: delta)
        withAnimation(.spring(duration: 0.25)) {
            skipIndicatorText = delta > 0 ? "+\(Int(delta)) 秒" : "\(Int(delta)) 秒"
        }
        Task {
            try? await Task.sleep(for: .milliseconds(750))
            withAnimation(.easeOut(duration: 0.2)) {
                skipIndicatorText = nil
            }
        }
        if controlsVisible {
            scheduleAutoHide()
        }
    }

    private func scheduleAutoHide() {
        hideTask?.cancel()
        guard playback.isPlaying, !isScrubbing, errorMessage == nil else { return }
        hideTask = Task {
            try? await Task.sleep(for: .seconds(3.8))
            guard !Task.isCancelled, playback.isPlaying, !isScrubbing else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                controlsVisible = false
            }
        }
    }

    static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private static func formatRate(_ bytesPerSec: Double) -> String {
        let bytes = Int64(max(0, bytesPerSec))
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) + "/s"
    }
}
#endif
