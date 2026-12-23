import AVFoundation
import AURUMCore
import SwiftUI

/// Native macOS AVFoundation 1:1 Private Call Window (Chapter 6).
/// Uses real AVFoundation AVCaptureSession + AVCaptureVideoPreviewLayer (zero browser / zero WebView).
/// Enforces VLensPrivateRTCBridge 1:1-only policy, blocks AI attendees/auto-minutes, and states
/// media encryption posture honestly.
struct CallWindowView: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var route = InternetCall.shared
    @ObservedObject private var mediaBridge = AurumCallMediaBridge.shared
    @ObservedObject private var screenCapture = AurumScreenCapture.shared

    @State private var cameraEnabled: Bool = false
    @State private var shareBusy = false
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

    @State private var connectedSince: Date?
    @State private var lanAddress: String?
    private var connected: Bool { mediaBridge.active && !mediaBridge.peerEndpoint.isEmpty }
    private var display: CallDisplay {
        let media = mediaBridge
        var view = CallDisplay(peer: store.peerDisplayName, connected: connected, camera: cameraEnabled,
                               muted: media.isMuted, speaker: media.remoteSoundEnabled, sharing: screenCapture.active)
        view.english = !store.language.isChinese
        view.started = connectedSince
        view.startingShare = shareBusy && !screenCapture.active
        view.shareStatus = screenCapture.statusLine
        view.recording = store.rtcSession?.recordingActive == true
        view.remote = media.remotePreviewImage.map { Image(decorative: $0, scale: 1) }
        view.path = route.current != nil ? route.mediaPath : view.text("局域网", "LAN")
        view.quality = media.qualityLine
        view.reconnect = media.recoveryLine
        if media.plaintextSeenOnWire { view.caution = media.statusLine }
        else if connected && media.mediaKeyVersion != "v3" { view.caution = callPostureLine }
        if !connected, route.current == nil, let ip = lanAddress {
            view.hint = view.text("在另一台设备上输入本机地址 ", "Enter this address on the other device  ") + ip
        }
        if cameraEnabled && !screenCapture.active && ["未授予", "摄像头权限未", "未检测到", "AVFoundation 初始化失败"].contains(where: cameraPermissionNote.hasPrefix) {
            view.cameraProblem = cameraPermissionNote
        }
        view.micProblem = connected && !media.isMuted && !media.physicalMicActive
        view.handoffPending = media.awaitingHandoff || (route.current != nil && route.waiting)
        view.canFloat = media.active
        view.detail = [("连接", media.statusLine), ("加密", callPostureLine),
                       ("麦克风", media.micStateLine), ("播放", media.playbackLine),
                       ("摄像头", cameraEnabled ? cameraPermissionNote : ""),
                       ("共享", screenCapture.statusLine), ("设备接力", media.continuumStatusLine),
                       ("互联网通话", route.current == nil ? "" : route.line)]
        return view
    }

    @ViewBuilder private var handoff: some View {
        if route.current != nil {
            Button(route.waiting ? "等待接听" : "转到另一台设备") { route.move() }.disabled(route.waiting)
        } else {
            Menu {
                let roster = Set(mediaBridge.continuumRosterDevices)
                let fromStore = store.devices.filter { $0.status == "active" }.map(\.deviceId)
                let ids = Array(roster.intersection(fromStore)).filter { $0 != store.identity?.deviceId }.sorted()
                if mediaBridge.awaitingHandoff {
                    Button(aurumText(store.language, "取消接力，留在本机", "Cancel handoff, stay here")) {
                        mediaBridge.cancelHandoff()
                        mediaBridge.continuumStatusLine = "已取消接力，本机继续通话"
                    }
                } else if ids.isEmpty {
                    Button("广播名册 / 等待对端设备…") {
                        AurumCallMediaBridge.shared.announceContinuumRoster()
                    }
                } else {
                    ForEach(ids, id: \.self) { did in
                        Button("转到 \(handoffDeviceName(did))") {
                            _ = store.continuumHandoff(toDeviceId: did)
                        }
                    }
                }
                Button("刷新 CONTINUUM 名册") {
                    AurumCallMediaBridge.shared.announceContinuumRoster()
                }
            } label: {
                Label(aurumText(store.language, "转到另一台设备", "Move to another device"), systemImage: "arrow.triangle.branch")
            }
            .help("仅限已授权且版本兼容的设备。等待确认时保留本机通话。")
        }

    }

    private func handoffDeviceName(_ deviceId: String) -> String {
        if let label = store.devices.first(where: { $0.deviceId == deviceId })?.deviceLabel?
            .trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        return aurumText(store.language, "另一台设备", "Another device")
    }

    private func perform(_ action: CallAction) {
        switch action {
        case .mute:
            let next = !mediaBridge.isMuted
            mediaBridge.setMuted(next)
            if route.current == nil { Task { await store.toggleCallMute(next) } }
        case .camera:
            let next = !cameraEnabled
            cameraEnabled = next
            mediaBridge.setCameraEnabled(next)
            if route.current == nil { Task { await store.toggleCallCamera(next) } }
        case .audio: mediaBridge.setRemoteSoundEnabled(!mediaBridge.remoteSoundEnabled)
        case .pip: CallPanel.shared.show()
        case .flip: activeCameraPosition = callState.switchCamera()
        case .retryMic: mediaBridge.retryMicrophone()
        case .share:
            guard !shareBusy else { return }
            shareBusy = true
            let next = !screenCapture.active
            Task {
                defer { shareBusy = false }
                if route.current != nil {
                    if next { await screenCapture.start() } else { await screenCapture.stop() }
                } else { await store.toggleCallScreenShare(next) }
            }
        case .end:
            Task {
                if route.current != nil { await route.hangUp() }
                else { await store.endPrivateCall() }
                dismiss()
            }
        }
    }

    var body: some View {
        CallStage(state: display, action: perform) {
            NativeCameraPreview(statusText: $cameraPermissionNote, cameraPosition: $activeCameraPosition)
        } extras: { handoff }
        .onChange(of: connected) { ready in
            if ready && connectedSince == nil { connectedSince = Date() }
        }
        .onAppear {
            if connected { connectedSince = Date() }
            if route.current == nil { lanAddress = AurumCallMediaBridge.primaryLANAddress() }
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

struct RelayCallLobby: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var route = InternetCall.shared

    var body: some View {
        Group {
            if !store.isLocked && store.isBound && route.current == nil && (route.incoming != nil || route.waiting) {
                CallInvitation(peer: store.peerDisplayName, subtitle: route.line, english: !store.language.isChinese,
                               answer: route.incoming != nil ? { route.accept() } : nil) {
                    if route.incoming != nil { route.reject(); dismiss() }
                    else { Task { await route.hangUp(); dismiss() } }
                }.frame(minWidth:440, minHeight:470)
            } else {
                RelaySettings(relationship:store.bindingStatus.binding?.relationshipId ?? "", safety:store.safetyNumber)
                    .padding(24).frame(minWidth:440, minHeight:280)
            }
        }
        .onChange(of: route.current) { id in if id != nil { dismiss() } }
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
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
        if #available(macOS 14.0, *) {
            types += [.external, .continuityCamera]
        } else {
            types.append(.externalUnknown)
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
            if currentInput === input { CallCameraTiming.preferThirty(device) }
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
            if currentInput === input { CallCameraTiming.preferThirty(device) }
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
        let now = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer),
              let slot = videoBudget.reserve(screen: false, elapsed: CallCameraTiming.elapsed(now,after:lastVideoSendAt)) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard let scaled = slot.scale(pixels), let packet = h264Encoder.encode(scaled, time: pts, framesPerSecond: slot.fps, bitRateLimit: slot.bitRateLimit, forceKeyFrame: slot.forceKeyFrame) else {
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
