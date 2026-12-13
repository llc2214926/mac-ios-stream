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
        coordinator.cancel()
    }

    @MainActor
    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        fileprivate let capture = ScannerCapture()
        fileprivate var isFinished = false
        fileprivate var onResult: ((Result<String, Error>) -> Void)?

        init(onResult: @escaping (Result<String, Error>) -> Void) {
            self.onResult = onResult
        }

        func captureOutput(
            _ output: AVCaptureOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            // delegate 固定在主队列执行，验证其 actor 隔离约束。
            assert(Thread.isMainThread)
            guard !isFinished,
                  let code = metadataObjects.first(where: { $0.type == .qr }) as? AVMetadataMachineReadableCodeObject,
                  let value = code.stringValue else { return }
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
        Task { [weak self] in
            await self?.prepareCamera()
        }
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

private enum ScannerError: LocalizedError {
    case permissionDenied
    case permissionRestricted
    case unknownAuthorization
    case noCamera
    case cannotAddInput
    case cannotAddOutput
    case unsupportedQRCode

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
        }
    }
}
