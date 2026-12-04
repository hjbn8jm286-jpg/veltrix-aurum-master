import AVFoundation
import AURUMCore
import SwiftUI

/// Native macOS AVFoundation 1:1 Private Call Window (Chapter 6).
/// Uses real AVFoundation AVCaptureSession + AVCaptureVideoPreviewLayer (zero browser / zero WebView).
/// Enforces VLensPrivateRTCBridge 1:1-only policy, blocks AI attendees/auto-minutes, and states
/// media encryption posture honestly.
struct CallWindowView: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    @State private var cameraEnabled: Bool = true
    @State private var muted: Bool = false
    @State private var screenSharing: Bool = false
    @State private var activeCameraPosition: String = "front"
    @State private var activeAudioRoute: String = "系统默认麦克风/扬声器"
    @State private var cameraPermissionNote: String = "正在初始化原生 AVFoundation 视频采集…"
    private let callState = AurumPrivateCallStateMachine()

    var body: some View {
        VStack(spacing: 0) {
            // Header with honest encryption posture
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("1:1 私人通话 · \(store.peerDisplayName)")
                        .font(.headline)
                    Text("仅允许当前唯一绑定双方参与 · AI 监听/自动录制永久禁用 · RFC 9605 SFrame (AES-256-GCM-SHA512-128) 帧加密已就绪（外部独立审计待签发）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if store.rtcSession?.recordingActive == true {
                    Label("双方已同意录制中", systemImage: "record.circle.fill")
                        .foregroundStyle(.red)
                        .font(.caption.weight(.semibold))
                }
            }
            .padding(14)
            .background(AurumColors.card(for: scheme))

            Divider()

            // Main native AVFoundation video preview stage
            ZStack {
                Color.black
                if cameraEnabled {
                    NativeCameraPreview(statusText: $cameraPermissionNote)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "video.slash")
                            .font(.system(size: 40))
                            .foregroundStyle(AurumColors.gold)
                        Text("摄像头已关闭（纯语音模式）")
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }

                VStack {
                    Spacer()
                    Text(cameraPermissionNote)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(.bottom, 12)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // Native call controls
            HStack(spacing: 18) {
                Button {
                    muted.toggle()
                    Task { await store.toggleCallMute(muted) }
                } label: {
                    Label(muted ? "取消静音" : "静音", systemImage: muted ? "mic.slash.fill" : "mic.fill")
                }
                .buttonStyle(.bordered)

                Button {
                    cameraEnabled.toggle()
                    Task { await store.toggleCallCamera(cameraEnabled) }
                } label: {
                    Label(cameraEnabled ? "关闭摄像头" : "开启摄像头", systemImage: cameraEnabled ? "video.fill" : "video.slash.fill")
                }
                .buttonStyle(.bordered)

                Button {
                    activeCameraPosition = callState.switchCamera()
                } label: {
                    Label("切换镜头(\(activeCameraPosition))", systemImage: "arrow.triangle.2.circlepath.camera")
                }
                .buttonStyle(.bordered)

                Button {
                    screenSharing.toggle()
                    Task { await store.toggleCallScreenShare(screenSharing) }
                } label: {
                    Label(screenSharing ? "停止屏幕共享" : "屏幕共享", systemImage: "rectangle.inset.filled.and.person.filled")
                }
                .buttonStyle(.bordered)

                Spacer()

                Button(role: .destructive) {
                    Task {
                        await store.endPrivateCall()
                        dismiss()
                    }
                } label: {
                    Label("挂断", systemImage: "phone.down.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
            .padding(14)
            .background(AurumColors.card(for: scheme))
        }
    }
}

/// Real AppKit NSView wrapping AVFoundation AVCaptureVideoPreviewLayer (zero WebRTC-in-browser).
struct NativeCameraPreview: NSViewRepresentable {
    @Binding var statusText: String

    func makeNSView(context: Context) -> CameraContainerView {
        let view = CameraContainerView()
        view.startCapture { msg in
            DispatchQueue.main.async { statusText = msg }
        }
        return view
    }

    func updateNSView(_ nsView: CameraContainerView, context: Context) {}

    static func dismantleNSView(_ nsView: CameraContainerView, coordinator: ()) {
        nsView.stopCapture()
    }
}

final class CameraContainerView: NSView {
    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    override func layout() {
        super.layout()
        previewLayer?.frame = bounds
    }

    func startCapture(onStatus: @escaping (String) -> Void) {
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        switch auth {
        case .authorized:
            configureSession(onStatus: onStatus)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                if granted {
                    DispatchQueue.main.async { self?.configureSession(onStatus: onStatus) }
                } else {
                    onStatus("未授予摄像头权限（可在 macOS 系统设置 -> 隐私与安全性中开启）")
                }
            }
        default:
            onStatus("摄像头权限未开启 · 仍可进行语音通话")
        }
    }

    private func configureSession(onStatus: @escaping (String) -> Void) {
        guard let device = AVCaptureDevice.default(for: .video) else {
            onStatus("未检测到本机摄像头硬件 · 原生 AVFoundation 已就绪")
            return
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            session.beginConfiguration()
            session.sessionPreset = .medium
            if session.canAddInput(input) { session.addInput(input) }
            session.commitConfiguration()

            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = bounds
            self.layer?.addSublayer(layer)
            self.previewLayer = layer

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.session.startRunning()
                onStatus("原生 AVFoundation 采集已启动：\(device.localizedName)")
            }
        } catch {
            onStatus("AVFoundation 初始化失败：\(error.localizedDescription)")
        }
    }

    func stopCapture() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            if self?.session.isRunning == true {
                self?.session.stopRunning()
            }
        }
    }
}
