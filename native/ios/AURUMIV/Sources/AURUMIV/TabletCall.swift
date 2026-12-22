import SwiftUI
import AVKit

/// Local network call. Participation always starts with an explicit tap.
struct TabletCall: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var route = InternetCall.shared
    @ObservedObject private var media = AurumCallMediaBridge.shared
    @ObservedObject private var share = AurumScreenCapture.shared
    @StateObject private var camera = TabletCamera(budget:AurumCallMediaBridge.shared.videoBudget)
    @StateObject private var pip = TabletPicture()
    @State private var video = false
    @State private var busy = false
    @State private var reason = ""
    @State private var host = ""
    @State private var generation = UUID()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    @State private var connectedSince: Date?
    private var connected: Bool { media.active && !media.peerEndpoint.isEmpty }
    private var display: CallDisplay {
        var view = CallDisplay(peer: store.peerName, connected: connected, camera: video, muted: media.isMuted,
                               speaker: media.remoteSoundEnabled, sharing: share.active)
        view.english = store.language == .en
        view.started = connectedSince
        view.startingShare = share.starting
        view.shareStatus = share.statusLine
        view.remote = media.remotePreviewImage.map { Image(decorative: $0, scale: 1) }
        view.path = route.current != nil ? route.mediaPath : view.text("局域网", "LAN")
        view.quality = media.qualityLine
        view.reconnect = media.recoveryLine
        if media.plaintextSeenOnWire { view.caution = media.statusLine }
        else if connected && media.mediaKeyVersion != "v3" {
            view.caution = view.text("旧版通话模式，请勿传输敏感信息", "Legacy call mode. Avoid sensitive content.")
        }
        view.cameraProblem = video && !share.active ? camera.note : ""
        view.micProblem = connected && !media.isMuted && !media.physicalMicActive
        view.handoffPending = route.current != nil && route.waiting
        view.canFloat = media.remotePreviewImage != nil
        view.detail = [("连接", media.statusLine), ("麦克风", media.micStateLine), ("播放", media.playbackLine),
                       ("摄像头", video ? camera.note : ""), ("共享", share.statusLine),
                       ("互联网通话", route.current == nil ? "" : route.line)]
        return view
    }

    private func perform(_ action: CallAction) {
        switch action {
        case .mute: media.setMuted(!media.isMuted)
        case .camera: setVideo(!video)
        case .audio: media.setRemoteSoundEnabled(!media.remoteSoundEnabled)
        case .pip: pip.toggle()
        case .flip: camera.flip()
        case .retryMic: media.retryMicrophone()
        case .share:
            if share.active { share.stop() } else { share.start() }
        case .end: end()
        }
    }

    var body: some View {
        Group {
            if media.active {
                CallStage(state: display, action: perform) {
                    CameraPreview(session: camera.session)
                } extras: {
                    if media.peerEndpoint.isEmpty {
                        Button("重新呼叫") { media.announceDedicatedSignal(destination:host) }
                    }
                    if route.current != nil {
                        Button("收起通话并关闭本机视频与共享") { dismiss() }
                        Button(route.waiting ? "等待接听" : "转到另一台设备") { route.move() }.disabled(route.waiting)
                    }
                }
                .overlay { PictureAnchor(pip:pip,frame:media.remotePreviewImage).allowsHitTesting(false) }
            } else if route.current == nil && (route.incoming != nil || route.waiting) {
                CallInvitation(peer:store.peerName, subtitle:route.line, english:store.language == .en,
                               answer:route.incoming != nil ? { CallWake.shared.answer() } : nil) {
                    if route.incoming != nil { route.reject() } else { Task { await route.hangUp() } }
                }
            } else {
                ScrollView {
                    VStack(spacing:15) {
                        Text("同一局域网可直接呼叫。跨网络请先连接通话服务。加密尚未独立核验。").font(.footnote)
                        RelaySettings(relationship:store.relationshipId,safety:store.safetyNumber)
                        Divider()
                        Text("局域网直连")
                        TextField("可选 · 对方局域网 IP",text:$host).keyboardType(.numbersAndPunctuation)
                        HStack {
                            Button("发起或接听语音") { begin(false) }
                            Button("视频通话") { begin(true) }
                        }.disabled(busy || route.waiting || route.incoming != nil || !store.bound || store.relationshipId.isEmpty || store.safetyNumber.isEmpty)
                        if !store.bound { Text("请先绑定对方。") }
                        Text(reason)
                    }.padding().buttonStyle(.bordered)
                }
            }
        }
        .navigationTitle(media.active ? "" : "私人通话")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !media.active && route.waiting == false && route.incoming == nil {
                ToolbarItem(placement:.cancellationAction) {
                    Button(store.language == .en ? "Close" : "关闭") { dismiss() }
                }
            }
        }
        .toolbar(media.active || route.incoming != nil || route.waiting ? .hidden : .visible, for:.navigationBar)
        .background((media.active ? Color.black : Color.clear).ignoresSafeArea())
        .onAppear { if connected { connectedSince = Date() } }
        .onChange(of: connected) { ready in
            if ready && connectedSince == nil { connectedSince = Date() }
        }
        .onChange(of:share.active) { active in
            if active { camera.stop() } else if video && media.active { camera.start() }
        }
        .onChange(of:store.relationshipId) { _ in end() }
        .onChange(of:phase) { state in
            if state == .background { setVideo(false); if share.active || share.starting { share.stop() } }
        }
        .onChange(of:media.active) { active in
            if !active {
                connectedSince = nil
                setVideo(false); pip.stop()
                if share.active || share.starting { share.stop() }
            }
        }
        .onDisappear {
            if route.current == nil { end() }
            else {
                setVideo(false); pip.stop()
                if share.active || share.starting { share.stop() }
            }
        }
    }
    private func setVideo(_ on: Bool) {
        video = on
        media.setCameraEnabled(on)
        if on { camera.start() } else { camera.stop() }
    }
    private func begin(_ on: Bool) {
        let id = UUID()
        generation = id
        busy = true
        Task { @MainActor in
            defer { busy = false }
            guard generation == id else { return }
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playAndRecord,mode:.videoChat,options:[.defaultToSpeaker,.allowBluetoothHFP])
                try session.setActive(true)
            } catch { reason = "无法打开音频设备"; return }
            media.setMuted(false)
            await media.start(relationshipId:store.relationshipId,safetyNumber:store.safetyNumber)
            guard generation == id else { return }
            guard media.active else {
                reason = media.statusLine
                try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
                return
            }
            setVideo(on)
            media.announceDedicatedSignal(destination:host)
        }
    }
    private func end() {
        generation = UUID()
        pip.stop()
        setVideo(false)
        if share.active || share.starting { share.stop() }
        busy = true
        Task { @MainActor in
            if route.current != nil { await route.hangUp() } else { await media.stop() }
            try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
            busy = false
        }
    }
}

private final class CameraPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
}
private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    func makeUIView(context: Context) -> CameraPreviewView {
        let view = CameraPreviewView()
        (view.layer as? AVCaptureVideoPreviewLayer)?.videoGravity = .resizeAspectFill
        (view.layer as? AVCaptureVideoPreviewLayer)?.session = session
        return view
    }
    func updateUIView(_ view: CameraPreviewView,context:Context) {}
}

private final class TabletCamera: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label:"aurum.tablet.camera")
    private let output = AVCaptureVideoDataOutput()
    private let encoder = AurumH264Encoder()
    private let budget: CallVideoBudget
    init(budget:CallVideoBudget) { self.budget = budget; super.init() }
    private var last: CFTimeInterval = 0
    @MainActor @Published private(set) var note = ""
    @MainActor private var request = UUID()
    @MainActor private var front = true
    @MainActor func flip() { front.toggle(); stop(); start() }
    @MainActor func start() {
        let id = UUID()
        request = id
        Task {
            let allowed = await AVCaptureDevice.requestAccess(for:.video)
            guard request == id else { return }
            guard allowed else { note = "未取得摄像头权限，语音仍可使用"; return }
            let position: AVCaptureDevice.Position = front ? .front : .back
            queue.async { [self] in
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera,for:.video,position:position),
                      let input = try? AVCaptureDeviceInput(device:device), session.canAddInput(input) else {
                    Task { @MainActor in self.note = "摄像头不可用" }; return
                }
                session.beginConfiguration()
                session.addInput(input)
                if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
                else if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self,queue:queue)
                if session.canAddOutput(output) { session.addOutput(output) }
                session.commitConfiguration()
                CallCameraTiming.preferThirty(device)
                session.startRunning()
                let running = session.isRunning && !session.outputs.isEmpty
                Task { @MainActor in self.note = running ? "" : "视频未启动" }
            }
        }
    }
    @MainActor func stop() {
        request = UUID()
        queue.async { [self] in
            output.setSampleBufferDelegate(nil,queue:nil)
            session.stopRunning()
            for input in session.inputs { session.removeInput(input) }
            for item in session.outputs { session.removeOutput(item) }
            encoder.reset()
        }
    }
    func captureOutput(_ output:AVCaptureOutput,didOutput sample:CMSampleBuffer,from connection:AVCaptureConnection) {
        let now = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        guard let source = CMSampleBufferGetImageBuffer(sample),
              let slot = budget.reserve(screen:false,elapsed:CallCameraTiming.elapsed(now,after:last)) else { return }
        last = now
        guard let image = slot.scale(source),let bytes = encoder.encode(image,time:CMSampleBufferGetPresentationTimeStamp(sample),framesPerSecond:slot.fps,bitRateLimit:slot.bitRateLimit,forceKeyFrame:slot.forceKeyFrame)
        else { budget.finish(slot,success:false); return }
        Task { @MainActor in AurumCallMediaBridge.shared.sendEncodedVideoFrame(bytes,slot:slot) }
    }
}

@MainActor private final class TabletPicture: ObservableObject {
    private var pip: AVPictureInPictureController?
    private let image = UIImageView()
    func attach(_ source: UIView) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let content = AVPictureInPictureVideoCallViewController()
        content.preferredContentSize = CGSize(width:640,height:360)
        image.contentMode = .scaleAspectFit
        image.frame = content.view.bounds
        image.autoresizingMask = [.flexibleWidth,.flexibleHeight]
        content.view.addSubview(image)
        pip = AVPictureInPictureController(contentSource:.init(activeVideoCallSourceView:source,contentViewController:content))
    }
    func update(_ frame:CGImage?) { image.image = frame.map { UIImage(cgImage:$0) } }
    func toggle() {
        guard let pip else { return }
        if pip.isPictureInPictureActive { pip.stopPictureInPicture() }
        else if pip.isPictureInPicturePossible { pip.startPictureInPicture() }
    }
    func stop() { pip?.stopPictureInPicture(); image.image = nil }
}
private struct PictureAnchor: UIViewRepresentable {
    let pip: TabletPicture
    let frame: CGImage?
    func makeUIView(context:Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        pip.attach(view)
        return view
    }
    func updateUIView(_ view:UIView,context:Context) { pip.update(frame) }
}
