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
    @Environment(\.scenePhase) private var phase

    var body: some View {
        ScrollView {
            VStack(spacing:15) {
                Text("同一局域网可直接呼叫。跨网络请先连接通话服务。加密尚未独立核验。")
                    .font(.footnote)
                if media.active {
                    ZStack {
                        Color.black
                        if let image = media.remotePreviewImage {
                            Image(decorative:image,scale:1).resizable().scaledToFit()
                        } else {
                            Label(media.peerEndpoint.isEmpty ? "等待对方加入" : "语音通话",systemImage:"waveform")
                                .foregroundColor(.white)
                        }
                        PictureAnchor(pip:pip,frame:media.remotePreviewImage)
                    }.aspectRatio(16/9,contentMode:.fit)
                    if video && !share.active { CameraPreview(session:camera.session).frame(width:144,height:108).clipped() }
                    Group {
                        Text(media.statusLine)
                        Text(media.micStateLine)
                        Text(media.qualityLine)
                        Text(media.recoveryLine)
                        if video { Text(camera.note) }
                        if share.active || !share.statusLine.isEmpty { Text(share.statusLine) }
                    }.font(.caption)
                    HStack {
                        Button(media.isMuted ? "解除静音" : "静音") { media.setMuted(!media.isMuted) }
                        Button(video ? "转语音" : "开视频") { setVideo(!video) }.disabled(share.active)
                        Button("翻转") { camera.flip() }.disabled(!video || share.active)
                    }
                    HStack {
                        Button(share.active ? "停止共享" : "共享本应用") {
                            if share.active { share.stop() } else { share.start() }
                        }.disabled(media.peerEndpoint.isEmpty || share.starting)
                        Button("画中画") { pip.toggle() }.disabled(media.remotePreviewImage == nil)
                    }
                    if media.peerEndpoint.isEmpty {
                        Button("重新呼叫") { media.announceDedicatedSignal(destination:host) }
                    }
                    if route.current != nil {
                        Button(route.waiting ? "等待接听" : "转到另一台设备") { route.move() }.disabled(route.waiting)
                        Text(route.line).font(.caption)
                    }
                    Button("挂断",role:.destructive) { end() }
                } else {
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
                }
            }.padding().buttonStyle(.bordered)
        }
        .navigationTitle("私人通话")
        .onChange(of:share.active) { active in
            if active { camera.stop() } else if video && media.active { camera.start() }
        }
        .onChange(of:store.relationshipId) { _ in end() }
        .onChange(of:phase) { state in
            if state == .background { setVideo(false); if share.active || share.starting { share.stop() } }
        }
        .onChange(of:media.active) { active in
            if !active {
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
        let now = CACurrentMediaTime()
        guard let source = CMSampleBufferGetImageBuffer(sample),
              let slot = budget.reserve(screen:false,elapsed:now-last) else { return }
        last = now
        guard let image = slot.scale(source),let bytes = encoder.encode(image,time:CMSampleBufferGetPresentationTimeStamp(sample),framesPerSecond:slot.fps,bitRateLimit:slot.bitRateLimit)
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
