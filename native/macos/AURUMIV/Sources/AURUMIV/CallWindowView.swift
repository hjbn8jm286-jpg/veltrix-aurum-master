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
    @ObservedObject private var route = InternetCall.shared
    @ObservedObject private var mediaBridge = AurumCallMediaBridge.shared
    @ObservedObject private var screenCapture = AurumScreenCapture.shared

    @State private var cameraEnabled: Bool = false
    private var muted: Bool { mediaBridge.isMuted }
    @State private var screenSharing: Bool = false
    @State private var activeCameraPosition: String = "front"
    @State private var cameraPermissionNote: String = "正在初始化原生 AVFoundation 视频采集…"
    private let callState = AurumPrivateCallStateMachine()

    private var callPostureLine: String {
        guard mediaBridge.active, !mediaBridge.peerEndpoint.isEmpty else {
            return aurumText(store.language, "等待对方连接", "Waiting for the other person")
        }
        if mediaBridge.mediaKeyVersion == "v3" {
            return aurumText(store.language, "收发密钥已分离 · 端到端加密尚未独立验证",
                             "Separate sending and receiving keys · end-to-end encryption not independently verified")
        }
        return aurumText(store.language, "旧版通话模式 · 未分离收发密钥，请勿传输敏感信息",
                         "Legacy call mode · shared sending and receiving key. Avoid sensitive content.")
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header with honest encryption posture
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("1:1 私人通话 · \(store.peerDisplayName)")
                        .font(.headline)
                    Text(aurumText(
                        store.language,
                        "仅限绑定双方参与 · 不自动录制",
                        "Only the two bound people · no automatic recording"
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !mediaBridge.qualityLine.isEmpty { Text(mediaBridge.qualityLine).font(.caption) }
                    Text(callPostureLine)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    if !mediaBridge.recoveryLine.isEmpty {
                        Text(mediaBridge.recoveryLine).foregroundStyle(.orange)
                    }
                    if mediaBridge.active && mediaBridge.peerEndpoint.isEmpty,
                       let ip = AurumCallMediaBridge.primaryLANAddress() {
                        Text("在对方 iPad 上输入本机地址 " + ip).font(.caption).textSelection(.enabled)
                    }
                    Text(mediaBridge.statusLine)
                        .font(.caption2.monospaced())
                        .foregroundStyle(mediaBridge.plaintextSeenOnWire ? .red : .secondary)
                        .textSelection(.enabled)
                    HStack {
                        Button {
                            mediaBridge.setRemoteSoundEnabled(!mediaBridge.remoteSoundEnabled)
                        } label: {
                            Label(mediaBridge.remoteSoundEnabled ? mediaBridge.playbackLine : "已关闭对方声音",
                                  systemImage: mediaBridge.remoteSoundEnabled ? "speaker.wave.2" : "speaker.slash")
                        }
                        .controlSize(.small)
                        .help(mediaBridge.remoteSoundEnabled ? "关闭对方声音" : "开启对方声音")
                        Text(mediaBridge.micStateLine)
                            .font(.caption)
                            .foregroundStyle(mediaBridge.physicalMicActive ? .green : .orange)
                            .textSelection(.enabled)
                        if mediaBridge.active && !muted && !mediaBridge.physicalMicActive && !mediaBridge.peerEndpoint.isEmpty {
                            Button("重试麦克风") { mediaBridge.retryMicrophone() }.controlSize(.small)
                        }
                    }
                    Text(mediaBridge.continuumStatusLine)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if screenCapture.active || !screenCapture.statusLine.contains("未启动") {
                        Text(screenCapture.statusLine)
                            .font(.caption2.monospaced())
                            .foregroundStyle(screenCapture.active ? .green : .orange)
                            .textSelection(.enabled)
                    }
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

            // Main stage: screen share OR camera preview + remote SFrame-decoded PiP
            ZStack {
                Color.black
                if screenCapture.active, let screen = screenCapture.previewImage {
                    Image(decorative: screen, scale: 1.0)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(alignment: .topLeading) {
                            Text("本机屏幕 · ScreenCaptureKit → SFrame")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(6)
                                .background(.black.opacity(0.55))
                                .padding(10)
                        }
                } else if cameraEnabled {
                    NativeCameraPreview(
                        statusText: $cameraPermissionNote,
                        cameraPosition: $activeCameraPosition
                    )
                } else if let remote = mediaBridge.remotePreviewImage {
                    Image(decorative: remote, scale: 1.0)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "video.slash")
                            .font(.system(size: 40))
                            .foregroundStyle(AurumColors.gold)
                        Text("摄像头已关闭（纯语音模式）")
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }

                if let remote = mediaBridge.remotePreviewImage {
                    VStack {
                        HStack {
                            Spacer()
                            Image(decorative: remote, scale: 1.0)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 168, height: 120)
                                .clipped()
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(AurumColors.gold.opacity(0.85), lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(alignment: .bottomLeading) {
                                    Text("远端 · SFrame")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(4)
                                        .background(.black.opacity(0.55))
                                }
                                .padding(12)
                        }
                        Spacer()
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

            Button { CallPanel.shared.show() } label: { Label("画中画", systemImage: "pip.enter") }
                .disabled(!mediaBridge.active)
            // Native call controls
            HStack(spacing: 10) {
                Button {
                    let next = !mediaBridge.isMuted
                    mediaBridge.setMuted(next)
                    if route.current == nil { Task { await store.toggleCallMute(next) } }
                } label: {
                    Label(muted ? "取消静音" : "静音", systemImage: muted ? "mic.slash.fill" : "mic.fill")
                }
                .buttonStyle(.bordered)

                Button {
                    cameraEnabled.toggle()
                    mediaBridge.setCameraEnabled(cameraEnabled)
                    if route.current == nil { Task { await store.toggleCallCamera(cameraEnabled) } }
                } label: {
                    Label(cameraEnabled ? "关闭摄像头" : "开启摄像头", systemImage: cameraEnabled ? "video.fill" : "video.slash.fill")
                }
                .buttonStyle(.bordered)

                Button {
                    // Flip label + drive real AVCaptureDevice reconfigure via binding.
                    activeCameraPosition = callState.switchCamera()
                } label: {
                    Label("切换镜头(\(activeCameraPosition))", systemImage: "arrow.triangle.2.circlepath.camera")
                }
                .buttonStyle(.bordered)
                .help("在可用摄像头间真实切换（前置/后置/Continuity/外接）")

                Button {
                    let next = !screenCapture.active
                    screenSharing = next
                    Task {
                        if route.current != nil {
                            if next { await screenCapture.start() } else { await screenCapture.stop() }
                        } else { await store.toggleCallScreenShare(next) }
                        screenSharing = screenCapture.active
                        if screenCapture.active {
                            cameraPermissionNote = screenCapture.statusLine
                        }
                    }
                } label: {
                    Label(
                        screenCapture.active ? "停止屏幕共享" : "屏幕共享",
                        systemImage: "rectangle.inset.filled.and.person.filled"
                    )
                }
                .buttonStyle(.bordered)
                .tint(screenCapture.active ? AurumColors.accent(for: scheme) : nil)
                .help("ScreenCaptureKit 采集主屏 → H.264 → SFrame（需屏幕录制权限；非 SFU）")

                if route.current != nil {
                    Button(route.waiting ? "等待接听" : "转到另一台设备") { route.move() }.disabled(route.waiting)
                } else {
                Menu {
                    let roster = Set(mediaBridge.continuumRosterDevices)
                    let fromStore = store.devices.filter { $0.status == "active" }.map(\.deviceId)
                    let ids = Array(roster.intersection(fromStore)).filter { $0 != store.identity?.deviceId }.sorted()
                    if mediaBridge.awaitingHandoff {
                        Button("取消接力，留在本机") {
                            mediaBridge.cancelHandoff()
                            mediaBridge.continuumStatusLine = "已取消接力，本机继续通话"
                        }
                    } else if ids.isEmpty {
                        Button("广播名册 / 等待对端设备…") {
                            AurumCallMediaBridge.shared.announceContinuumRoster()
                        }
                    } else {
                        ForEach(ids, id: \.self) { did in
                            Button("接力到 \(did)") {
                                _ = store.continuumHandoff(toDeviceId: did)
                            }
                        }
                    }
                    Button("刷新 CONTINUUM 名册") {
                        AurumCallMediaBridge.shared.announceContinuumRoster()
                    }
                } label: {
                    Label("CONTINUUM 接力", systemImage: "arrow.triangle.branch")
                }
                .help("仅限已授权且版本兼容的设备。等待确认时保留本机通话。")
                }

                Spacer()

                Button(role: .destructive) {
                    Task {
                        if route.current != nil { await route.hangUp() }
                        else { await store.endPrivateCall() }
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
        .onAppear {
            cameraEnabled = route.current == nil && (store.rtcSession?.videoEnabled ?? (store.rtcSession?.mediaKind == "video"))
            mediaBridge.setCameraEnabled(cameraEnabled)
        }
        .onChange(of:route.current) { id in
            if id == nil { cameraEnabled = false; dismiss() }
        }
        .onDisappear {
            CallPanel.shared.close()
            Task {
                await AurumCallMediaBridge.shared.stop()
                await AurumScreenCapture.shared.stop()
            }
        }
    }
}

/// Real AppKit NSView wrapping AVFoundation AVCaptureVideoPreviewLayer (zero WebRTC-in-browser).
struct NativeCameraPreview: NSViewRepresentable {
    @Binding var statusText: String
    @Binding var cameraPosition: String

    func makeNSView(context: Context) -> CameraContainerView {
        let view = CameraContainerView()
        view.startCapture(preferredPosition: cameraPosition) { msg in
            DispatchQueue.main.async { statusText = msg }
        }
        return view
    }

    func updateNSView(_ nsView: CameraContainerView, context: Context) {
        nsView.applyCameraPosition(cameraPosition) { msg in
            DispatchQueue.main.async { statusText = msg }
        }
    }

    static func dismantleNSView(_ nsView: CameraContainerView, coordinator: ()) {
        nsView.stopCapture()
    }
}

final class CameraContainerView: NSView, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private let videoQueue = DispatchQueue(label: "aurum.camera.sframe")
    private var videoOutput: AVCaptureVideoDataOutput?
    private var currentInput: AVCaptureDeviceInput?
    private var appliedPosition: String = "front"
    private let h264Encoder = AurumH264Encoder()
    private var lastVideoSendAt: CFAbsoluteTime = 0
    private let videoBudget = AurumCallMediaBridge.shared.videoBudget
    private var statusHandler: ((String) -> Void)?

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

    func startCapture(preferredPosition: String, onStatus: @escaping (String) -> Void) {
        statusHandler = onStatus
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        switch auth {
        case .authorized:
            configureSession(preferredPosition: preferredPosition, onStatus: onStatus)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                if granted {
                    DispatchQueue.main.async {
                        self?.configureSession(preferredPosition: preferredPosition, onStatus: onStatus)
                    }
                } else {
                    onStatus("未授予摄像头权限（可在 macOS 系统设置 -> 隐私与安全性中开启）")
                }
            }
        default:
            onStatus("摄像头权限未开启 · 仍可进行语音通话")
        }
    }

    func applyCameraPosition(_ position: String, onStatus: @escaping (String) -> Void) {
        statusHandler = onStatus
        guard session.isRunning || currentInput != nil else { return }
        guard position != appliedPosition else { return }
        switchToCamera(preferredPosition: position, onStatus: onStatus)
    }

    private func videoDevices() -> [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .externalUnknown]
        if #available(macOS 14.0, *) {
            types.append(.continuityCamera)
        }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: types,
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices
    }

    private func pickDevice(preferredPosition: String, excluding uniqueID: String? = nil) -> AVCaptureDevice? {
        let devices = videoDevices().filter { $0.uniqueID != uniqueID }
        guard !devices.isEmpty else { return AVCaptureDevice.default(for: .video) }

        let wantBack = preferredPosition.lowercased().contains("back")
            || preferredPosition.lowercased().contains("rear")
        let wantFront = preferredPosition.lowercased().contains("front")

        if wantBack, let back = devices.first(where: { $0.position == .back }) {
            return back
        }
        if wantFront, let front = devices.first(where: { $0.position == .front }) {
            return front
        }
        // Cycle: next device after current when position labels don't map (common on Mac).
        if let current = currentInput?.device.uniqueID,
           let idx = devices.firstIndex(where: { $0.uniqueID == current }) {
            return devices[(idx + 1) % devices.count]
        }
        if let currentExcluded = uniqueID,
           let idx = videoDevices().firstIndex(where: { $0.uniqueID == currentExcluded }) {
            let all = videoDevices()
            return all[(idx + 1) % all.count]
        }
        return devices.first
    }

    private func configureSession(preferredPosition: String, onStatus: @escaping (String) -> Void) {
        guard let device = pickDevice(preferredPosition: preferredPosition) else {
            onStatus("未检测到本机摄像头硬件 · 原生 AVFoundation 已就绪")
            return
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            session.beginConfiguration()
            session.sessionPreset = session.canSetSessionPreset(.hd1920x1080) ? .hd1920x1080 :
                (session.canSetSessionPreset(.hd1280x720) ? .hd1280x720 : .medium)
            if let old = currentInput {
                session.removeInput(old)
            }
            if session.canAddInput(input) {
                session.addInput(input)
                currentInput = input
            }

            if videoOutput == nil {
                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                ]
                output.setSampleBufferDelegate(self, queue: videoQueue)
                if session.canAddOutput(output) {
                    session.addOutput(output)
                    videoOutput = output
                }
            }
            session.commitConfiguration()
            appliedPosition = preferredPosition

            if previewLayer == nil {
                let layer = AVCaptureVideoPreviewLayer(session: session)
                layer.videoGravity = .resizeAspectFill
                layer.frame = bounds
                self.layer?.addSublayer(layer)
                self.previewLayer = layer
            }

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.session.startRunning()
                let pos = device.position == .back ? "back" : (device.position == .front ? "front" : "external")
                onStatus("真实摄像头 \(pos)：\(device.localizedName) · 可用 \(self?.videoDevices().count ?? 0) 路")
            }
        } catch {
            onStatus("AVFoundation 初始化失败：\(error.localizedDescription)")
        }
    }

    private func switchToCamera(preferredPosition: String, onStatus: @escaping (String) -> Void) {
        let excluding = currentInput?.device.uniqueID
        guard let device = pickDevice(preferredPosition: preferredPosition, excluding: excluding) else {
            onStatus("无其他可用摄像头可切换（仅检测到一路采集设备）")
            appliedPosition = preferredPosition
            return
        }
        if device.uniqueID == currentInput?.device.uniqueID {
            onStatus("仅一路摄像头：\(device.localizedName)（无法物理切换）")
            appliedPosition = preferredPosition
            return
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            session.beginConfiguration()
            if let old = currentInput {
                session.removeInput(old)
            }
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                onStatus("无法接入摄像头：\(device.localizedName)")
                return
            }
            session.addInput(input)
            currentInput = input
            session.commitConfiguration()
            appliedPosition = preferredPosition
            videoQueue.sync { h264Encoder.reset() }
            let pos = device.position == .back ? "back" : (device.position == .front ? "front" : "external")
            onStatus("已切换真实摄像头 \(pos)：\(device.localizedName)")
        } catch {
            onStatus("切换摄像头失败：\(error.localizedDescription)")
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer),
              let slot = videoBudget.reserve(screen: false, elapsed: now - lastVideoSendAt) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard let scaled = slot.scale(pixels), let packet = h264Encoder.encode(scaled, time: pts, framesPerSecond: slot.fps, bitRateLimit: slot.bitRateLimit) else {
            videoBudget.finish(slot, success: false)
            return
        }
        lastVideoSendAt = now
        Task { @MainActor in
            AurumCallMediaBridge.shared.sendEncodedVideoFrame(packet, slot: slot)
        }
    }

    func stopCapture() {
        videoOutput?.setSampleBufferDelegate(nil, queue: nil)
        videoOutput = nil
        currentInput = nil
        videoQueue.sync { h264Encoder.reset() }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            if self?.session.isRunning == true {
                self?.session.stopRunning()
            }
        }
    }
}

@MainActor private final class CallPanel {
    static let shared = CallPanel()
    private let panel = NSPanel(contentRect:NSRect(x:0,y:0,width:360,height:220),
        styleMask:[.titled,.closable,.resizable,.nonactivatingPanel],backing:.buffered,defer:true)
    private init() {
        panel.title = "AURUM IV · 私人通话"
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.center()
    }
    func show() {
        panel.contentView = NSHostingView(rootView:FloatingCall())
        panel.orderFrontRegardless()
    }
    func close() { panel.close(); panel.contentView = nil }
}

private struct FloatingCall: View {
    @ObservedObject var bridge = AurumCallMediaBridge.shared
    var body: some View {
        ZStack {
            Color.black
            if let remote = bridge.remotePreviewImage {
                Image(decorative:remote,scale:1).resizable().scaledToFit()
            } else { Label("语音通话",systemImage:"waveform").foregroundColor(.white) }
        }
        .frame(minWidth:200,minHeight:112)
        .onChange(of:bridge.active) { if !$0 { CallPanel.shared.close() } }
    }
}
