import AVFoundation
import EchoBeanCore
import SwiftUI
import UIKit

/// SwiftUI QR scanner powered by `AVCaptureSession` for scanning Mac EchoBean pairing codes.
struct QRScannerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    let onCodeScanned: (String) -> Void

    @State private var authorizationStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var isTorchOn = false
    @State private var scannerError: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                switch authorizationStatus {
                case .authorized:
                    #if targetEnvironment(simulator)
                    simulatorFallbackView
                    #else
                    QRScannerCameraRepresentable(
                        isTorchOn: $isTorchOn,
                        onCodeScanned: { code in
                            if let route = try? URLSchemeParser.parse(code), case .pair = route {
                                scannerError = nil
                                onCodeScanned(code)
                                dismiss()
                                return true
                            }
                            scannerError = "该二维码不是 Echooooo 电脑配对码，请对准 Mac 端配对二维码"
                            return false
                        },
                        onError: { message in
                            scannerError = message
                        }
                    )
                    .ignoresSafeArea()
                    scannerOverlay
                    #endif

                case .notDetermined:
                    ProgressView("正在请求相机权限…")
                        .tint(.white)
                        .foregroundStyle(.white)
                        .task {
                            let granted = await AVCaptureDevice.requestAccess(for: .video)
                            authorizationStatus = granted ? .authorized : .denied
                        }

                default:
                    permissionDeniedView
                }

                if let scannerError {
                    VStack {
                        Spacer()
                        Text(scannerError)
                            .font(.footnote)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.red.opacity(0.85), in: Capsule())
                            .padding(.horizontal, 20)
                            .padding(.bottom, 32)
                    }
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    authorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
                }
            }
            .navigationTitle("扫描配对二维码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if authorizationStatus == .authorized {
                        Button {
                            isTorchOn.toggle()
                        } label: {
                            Image(systemName: isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                        }
                    }
                }
            }
        }
    }

    private var scannerOverlay: some View {
        VStack(spacing: 24) {
            Spacer()
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color(red: 0.08, green: 0.72, blue: 0.65), Color(red: 0.96, green: 0.62, blue: 0.04)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 3
                )
                .frame(width: 240, height: 240)
                .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 24, style: .continuous))

            Text("将电脑上的 Echooooo 二维码放入框内即可配对")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())

            Spacer()
        }
        .padding()
    }

    private var permissionDeniedView: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("未开启相机权限")
                .font(.headline)
                .foregroundStyle(.white)
            Text("请在「系统设置 → Echooooo」中开启相机权限，或返回设置页的「高级连接与识别设置」手动连接。")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Label("前往系统设置", systemImage: "gearshape")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(EchoBeanTheme.teal, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 6)
        }
    }

    private var simulatorFallbackView: some View {
        VStack(spacing: 14) {
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 48))
                .foregroundStyle(.teal)
            Text("模拟器不支持实时相机")
                .font(.headline)
                .foregroundStyle(.white)
            Text("请在真机上扫码，或在设置页展开「高级连接与识别设置」手动连接。")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
    }
}

private struct QRScannerCameraRepresentable: UIViewControllerRepresentable {
    @Binding var isTorchOn: Bool
    /// Returns `true` when the scanned QR code was accepted and scanning should stop.
    let onCodeScanned: (String) -> Bool
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerViewController {
        let controller = ScannerViewController()
        controller.onCodeScanned = onCodeScanned
        controller.onError = onError
        return controller
    }

    func updateUIViewController(_ uiViewController: ScannerViewController, context: Context) {
        uiViewController.setTorch(enabled: isTorchOn)
    }

    final class ScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCodeScanned: ((String) -> Bool)?
        var onError: ((String) -> Void)?

        private let session = AVCaptureSession()
        private let sessionQueue = DispatchQueue(label: "com.echobean.qr.session")
        private var previewLayer: AVCaptureVideoPreviewLayer?
        private var didEmitResult = false
        private var isSessionConfigured = false
        private var lastRejectedScanUptime: TimeInterval = 0

        deinit {
            let captureSession = session
            sessionQueue.async {
                if captureSession.isRunning {
                    captureSession.stopRunning()
                }
            }
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black

            let preview = AVCaptureVideoPreviewLayer(session: session)
            preview.videoGravity = .resizeAspectFill
            preview.frame = view.bounds
            view.layer.addSublayer(preview)
            self.previewLayer = preview

            configureSession()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            previewLayer?.frame = view.bounds
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            sessionQueue.async { [weak self] in
                guard let self, self.isSessionConfigured, !self.session.isRunning else { return }
                self.session.startRunning()
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            sessionQueue.async { [weak self] in
                guard let self, self.session.isRunning else { return }
                self.session.stopRunning()
            }
        }

        func setTorch(enabled: Bool) {
            sessionQueue.async {
                guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
                do {
                    try device.lockForConfiguration()
                    defer { device.unlockForConfiguration() }
                    device.torchMode = enabled ? .on : .off
                } catch {
                    // Ignore if camera torch is temporarily locked by the system.
                }
            }
        }

        private func configureSession() {
            sessionQueue.async { [weak self] in
                guard let self else { return }
                self.session.beginConfiguration()
                defer { self.session.commitConfiguration() }

                guard let device = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: device),
                      self.session.canAddInput(input) else {
                    self.isSessionConfigured = false
                    Task { @MainActor in
                        self.onError?("无法初始化摄像头输入设备。")
                    }
                    return
                }
                self.session.addInput(input)

                let output = AVCaptureMetadataOutput()
                guard self.session.canAddOutput(output) else {
                    self.isSessionConfigured = false
                    Task { @MainActor in
                        self.onError?("无法添加二维码识别输出。")
                    }
                    return
                }
                self.session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
                output.metadataObjectTypes = [.qr]
                self.isSessionConfigured = true
            }
        }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard !didEmitResult,
                  let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  let value = readable.stringValue,
                  !value.isEmpty else {
                return
            }

            let now = ProcessInfo.processInfo.systemUptime
            let accepted = onCodeScanned?(value) ?? false
            if accepted {
                didEmitResult = true
                let generator = UINotificationFeedbackGenerator()
                generator.notificationOccurred(.success)
            } else if now - lastRejectedScanUptime >= 1.5 {
                lastRejectedScanUptime = now
                let generator = UINotificationFeedbackGenerator()
                generator.notificationOccurred(.warning)
            }
        }
    }
}
