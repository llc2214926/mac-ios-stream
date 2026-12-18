#if canImport(UIKit)
import SwiftUI
import UIKit

@MainActor
private final class VLCVideoContainer: UIView {
    weak var playback: PinnedVLCPlayback?

    override func layoutSubviews() {
        super.layoutSubviews()
        playback?.setInlineContainer(self)
    }
}

@MainActor
struct VLCVideoSurface: UIViewRepresentable {
    let playback: PinnedVLCPlayback

    func makeCoordinator() -> Coordinator { Coordinator(playback) }

    func makeUIView(context: Context) -> UIView {
        let view = VLCVideoContainer()
        view.backgroundColor = .black
        view.playback = playback
        playback.setInlineContainer(view)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        if context.coordinator.playback !== playback {
            context.coordinator.playback.clearInlineContainer(view)
            context.coordinator.playback = playback
            (view as? VLCVideoContainer)?.playback = playback
        }
        playback.setInlineContainer(view)
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.playback.clearInlineContainer(view)
    }

    @MainActor
    final class Coordinator {
        var playback: PinnedVLCPlayback
        init(_ playback: PinnedVLCPlayback) { self.playback = playback }
    }
}

@MainActor
struct VLCPlaybackControls: View {
    @ObservedObject var playback: PinnedVLCPlayback

    var body: some View {
        VStack(spacing: 8) {
            Slider(value: Binding(get: { playback.currentTime }, set: { playback.seek(to: $0) }),
                   in: 0...max(playback.duration, 1))
                .disabled(!playback.canControl || playback.duration <= 0)
                .accessibilityLabel("播放进度")
            HStack {
                Text(playback.currentTime.formatted(.number.precision(.fractionLength(0))))
                Spacer()
                Text(playback.status).lineLimit(1)
                Spacer()
                Text(playback.duration.formatted(.number.precision(.fractionLength(0))))
                Button(playback.isPlaying ? "暂停" : "播放") { playback.togglePlayback() }
                    .disabled(!playback.canControl)
                    .accessibilityLabel(playback.isPlaying ? "暂停播放" : "继续播放")
            }
            .font(.caption.monospacedDigit())
        }
    }
}

@MainActor
struct VLCFullscreenPlayback: View {
    let playback: PinnedVLCPlayback
    let onClose: () -> Void

    var body: some View {
        VLCFullscreenSurface(playback: playback)
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) {
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.headline)
                        .foregroundStyle(.white).padding(12)
                        .background(.black.opacity(0.65), in: Circle())
                }
                .padding(20)
                .accessibilityLabel("退出全屏")
            }
            .overlay(alignment: .bottom) {
                VLCPlaybackControls(playback: playback)
                    .padding(.horizontal, 28).padding(.bottom, 24)
                    .foregroundStyle(.white)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
            }
            .background(.black)
    }
}

@MainActor
private struct VLCFullscreenSurface: UIViewControllerRepresentable {
    let playback: PinnedVLCPlayback

    func makeUIViewController(context: Context) -> VLCFullscreenViewController {
        VLCFullscreenViewController(playback: playback)
    }

    func updateUIViewController(_ controller: VLCFullscreenViewController, context: Context) {
        controller.setPlayback(playback)
    }

    static func dismantleUIViewController(_ controller: VLCFullscreenViewController, coordinator: ()) {
        controller.detach()
    }
}

@MainActor
private final class VLCFullscreenViewController: UIViewController {
    var playback: PinnedVLCPlayback
    private weak var playbackScene: UIWindowScene?
    private var previousOrientation: UIInterfaceOrientationMask = .portrait

    init(playback: PinnedVLCPlayback) {
        self.playback = playback
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func loadView() {
        let view = UIView()
        view.backgroundColor = .black
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        attach()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        attach()
    }

    func setPlayback(_ playback: PinnedVLCPlayback) {
        guard self.playback !== playback else {
            attach()
            return
        }
        if isViewLoaded { self.playback.clearFullscreenContainer(view) }
        self.playback = playback
        attach()
    }

    func attach() {
        playback.setFullscreenContainer(view)
    }

    func detach() {
        if isViewLoaded { playback.clearFullscreenContainer(view) }
    }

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
        detach()
    }
}
#endif
