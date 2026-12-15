import AVFoundation
import SwiftUI
import UIKit

// 宿主 target 必须配置 NSCameraUsageDescription。
@available(iOS 17.0, *)
@MainActor
struct PairingScannerView: UIViewControllerRepresentable {
    let onResult: (Result<String, Error>) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onResult: onResult)
    }

    func makeUIViewController(context: Context) -> UIViewController {
        ScannerViewController(coordinator: context.coordinator)
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        context.coordinator.onResult = onResult
    }

    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: Coordinator) {
        (uiViewController as? ScannerViewController)?.stopObservingCameraEvents()
        coordinator.cancel()
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency AVCaptureMetadataOutputObjectsDelegate {
        fileprivate let capture = ScannerCapture()
        fileprivate var isFinished = false
        fileprivate var onResult: ((Result<String, Error>) -> Void)?

        init(onResult: @escaping (Result<String, Error>) -> Void) {
            self.onResult = onResult
        }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            // delegate 固定在主队列执行，验证其 actor 隔离约束。
            assert(Thread.isMainThread)
            guard !isFinished,
                  let code = metadataObjects.first(where: { $0.type == .qr }) as? AVMetadataMachineReadableCodeObject else { return }
            guard let value = code.stringValue else {
                finish(.failure(ScannerError.emptyQRCode))
                return
            }
            // 原样交给上层；不校验 JSON，也不解释或执行扫码内容。
            finish(.success(value))
        }

        fileprivate func finish(_ result: Result<String, Error>) {
            guard !isFinished else { return }
            isFinished = true
            capture.stop { [self] in
                onResult?(result)
            }
        }

        fileprivate func cancel() {
            isFinished = true
            onResult = nil
            capture.stop()
        }
    }
}

// 配置仅在首次 start 前执行；运行和停止始终使用同一个串行队列。
private final class ScannerCapture: @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "PairingScanner.capture")

    func start() {
        queue.async { [self] in
            session.startRunning()
        }
    }

    func stop(completion: (@MainActor @Sendable () -> Void)? = nil) {
        queue.async { [self] in
            if session.isRunning {
                session.stopRunning()
            }
            if let completion {
                DispatchQueue.main.async(execute: completion)
            }
        }
    }
}

@available(iOS 17.0, *)
@MainActor
private final class ScannerViewController: UIViewController {
    private let coordinator: PairingScannerView.Coordinator
    private let preview: AVCaptureVideoPreviewLayer
    private var runtimeErrorObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?

    init(coordinator: PairingScannerView.Coordinator) {
        self.coordinator = coordinator
        preview = AVCaptureVideoPreviewLayer(session: coordinator.capture.session)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: coordinator.capture.session,
            queue: .main
        ) { [weak self] notification in
            let error = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
            let domain = error?.domain ?? "AVFoundation"
            let code = error?.code ?? 0
            let reason = error?.localizedDescription ?? "系统未提供详细原因"
            Task { @MainActor [weak self] in
                self?.coordinator.finish(.failure(ScannerError.cameraRuntime(domain, code, reason)))
            }
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: coordinator.capture.session,
            queue: .main
        ) { [weak self] notification in
            let reason = (notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue ?? 0
            Task { @MainActor [weak self] in
                self?.coordinator.finish(.failure(ScannerError.cameraInterrupted(reason)))
            }
        }
        Task { [weak self] in
            await self?.prepareCamera()
        }
    }

    func stopObservingCameraEvents() {
        for observer in [runtimeErrorObserver, interruptionObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
        runtimeErrorObserver = nil
        interruptionObserver = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview.frame = view.bounds
    }

    private func prepareCamera() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                coordinator.finish(.failure(ScannerError.permissionDenied))
                return
            }
        case .denied:
            coordinator.finish(.failure(ScannerError.permissionDenied))
            return
        case .restricted:
            coordinator.finish(.failure(ScannerError.permissionRestricted))
            return
        @unknown default:
            coordinator.finish(.failure(ScannerError.unknownAuthorization))
            return
        }
        guard !coordinator.isFinished else { return }

        let session = coordinator.capture.session
        do {
            guard let camera = AVCaptureDevice.default(for: .video) else {
                throw ScannerError.noCamera
            }
            let input = try AVCaptureDeviceInput(device: camera)
            let output = AVCaptureMetadataOutput()
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            guard session.canAddInput(input) else { throw ScannerError.cannotAddInput }
            session.addInput(input)
            guard session.canAddOutput(output) else { throw ScannerError.cannotAddOutput }
            session.addOutput(output)
            guard output.availableMetadataObjectTypes.contains(.qr) else {
                throw ScannerError.unsupportedQRCode
            }
            output.setMetadataObjectsDelegate(coordinator, queue: .main)
            output.metadataObjectTypes = [.qr]
        } catch {
            coordinator.finish(.failure(error))
            return
        }
        coordinator.capture.start()
    }
}

private enum ScannerError: LocalizedError, Sendable {
    case permissionDenied, permissionRestricted, unknownAuthorization, noCamera, cannotAddInput, cannotAddOutput
    case unsupportedQRCode, emptyQRCode, cameraRuntime(String, Int, String), cameraInterrupted(Int)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "相机权限被拒绝，请在系统设置中允许使用相机。"
        case .permissionRestricted:
            return "相机访问受到系统限制，无法扫码。"
        case .unknownAuthorization:
            return "无法识别相机权限状态，已停止扫码。"
        case .noCamera:
            return "此设备没有可用的相机。"
        case .cannotAddInput:
            return "无法连接相机输入。"
        case .cannotAddOutput:
            return "无法配置扫码输出。"
        case .unsupportedQRCode:
            return "此相机不支持二维码识别。"
        case .emptyQRCode:
            return "相机识别到二维码图案，但无法读取其中内容。请提高 Mac 屏幕亮度、擦拭镜头并调整距离。"
        case .cameraRuntime(let domain, let code, let reason):
            return "相机运行失败：\(reason)（\(domain) \(code)）。请关闭占用相机的应用后重试。"
        case .cameraInterrupted(let reason):
            let detail = switch reason {
            case 1: "应用切到后台时，相机被 iOS 暂停"
            case 2: "系统暂时占用了音频设备（例如来电）"
            case 3: "另一应用正在使用相机"
            case 4: "多任务分屏模式暂时无法使用相机"
            case 5: "设备温度或系统负载过高，相机被暂停"
            case 6: "iOS 暂停了相机画面以处理敏感内容"
            default: "iOS 暂停了相机，原因代码 \(reason)"
            }
            return "\(detail)。请关闭其他相机应用；如果刚切到后台，请重新打开扫码页后重试。"
        }
    }
}
