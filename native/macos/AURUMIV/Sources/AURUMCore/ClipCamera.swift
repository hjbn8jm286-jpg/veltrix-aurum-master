import AVFoundation
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// One instance per draft. All session and output mutations run on the capture queue.
final class ClipCamera: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    enum Event { case ready, recording, finished(ClipFile), failed }
    private let queue = DispatchQueue(label: "com.veltrix.aurum.clip.capture", qos: .userInitiated)
    let session = AVCaptureSession()
    private let output = AVCaptureMovieFileOutput()
    private var draft: ClipFile?
    private var closed = false
    private var notify: (@MainActor @Sendable (Event) -> Void)?
    static let limit = 120
    static let bytes = 256 * 1024 * 1024

    static func permitsPreview(error: Error?, duration: Double, size: Int) -> Bool {
        guard duration.isFinite, (1...Double(limit)).contains(duration), (1...bytes).contains(size) else { return false }
        guard let err = error as NSError? else { return true }
        return err.domain == AVFoundationErrorDomain && err.code == AVError.maximumDurationReached.rawValue &&
            err.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true
    }

    static func validateRecording(_ file: ClipFile, error: Error?) async throws {
        let size = try ClipFile.size(file.url, limit: bytes)
        let duration = try await ClipFile.asset(file.url).load(.duration).seconds
        guard permitsPreview(error: error, duration: duration, size: size) else { throw ClipError.invalid }
    }

    private func emit(_ event: Event) {
        guard !closed, let notify else { return }
        Task { @MainActor in notify(event) }
    }

    func open(_ callback: @escaping @MainActor @Sendable (Event) -> Void) {
        queue.async { [self] in
            guard !closed else { return }
            notify = callback
            do {
                for type in [AVMediaType.video, .audio] {
                    guard AVCaptureDevice.authorizationStatus(for: type) == .authorized,
                          let device = AVCaptureDevice.default(for: type) else { throw ClipError.invalid }
                    let input = try AVCaptureDeviceInput(device: device)
                    guard session.canAddInput(input) else { throw ClipError.invalid }
                    session.addInput(input)
                }
                if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
                guard session.canAddOutput(output) else { throw ClipError.invalid }
                session.addOutput(output)
                output.maxRecordedDuration = CMTime(seconds: Double(Self.limit), preferredTimescale: 600)
                output.maxRecordedFileSize = Int64(Self.bytes)
                session.startRunning()
                guard session.isRunning else { throw ClipError.invalid }
                emit(.ready)
            } catch {
                emit(.failed)
                shutdown()
            }
        }
    }

    func record(orientation: AVCaptureVideoOrientation) {
        queue.async { [self] in
            guard !closed, session.isRunning, draft == nil,
                  let file = try? ClipFile(suffix: "mov") else { emit(.failed); return }
            draft = file
            #if os(iOS)
            if let connection = output.connection(with: .video), connection.isVideoOrientationSupported {
                connection.videoOrientation = orientation
            }
            #endif
            output.startRecording(to: file.url, recordingDelegate: self)
        }
    }

    func finish() {
        queue.async { [self] in
            if output.isRecording { output.stopRecording() }
        }
    }

    func cancel() { queue.async { [self] in shutdown() } }

    private func shutdown() {
        guard !closed else { return }
        closed = true
        notify = nil
        if output.isRecording { output.stopRecording() }
        if session.isRunning { session.stopRunning() }
        draft = nil
    }

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection]) {
        queue.async { [self] in emit(.recording) }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        queue.async { [self] in
            guard !closed, let draft, draft.url == url, let callback = notify else {
                emit(.failed)
                shutdown()
                return
            }
            shutdown()
            // Read the finalized file. The output resets its duration after recording.
            Task {
                do {
                    try await Self.validateRecording(draft, error: error)
                    await callback(.finished(draft))
                } catch {
                    await callback(.failed)
                }
            }
        }
    }
}

#if os(iOS)
private final class CameraSurface: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let connection = preview.connection, connection.isVideoOrientationSupported,
              let raw = window?.windowScene?.interfaceOrientation.rawValue,
              let orientation = AVCaptureVideoOrientation(rawValue: raw) else { return }
        connection.videoOrientation = orientation
    }
}
private struct CameraPreview: UIViewRepresentable {
    let camera: ClipCamera
    func makeUIView(context: Context) -> CameraSurface {
        let view = CameraSurface()
        view.preview.session = camera.session
        view.preview.videoGravity = .resizeAspect
        return view
    }
    func updateUIView(_ view: CameraSurface, context: Context) { view.setNeedsLayout() }
}
#else
private struct CameraPreview: NSViewRepresentable {
    let camera: ClipCamera
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: camera.session)
        layer.videoGravity = .resizeAspect
        view.layer = layer
        view.wantsLayer = true
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}
#endif

struct CaptureDraft: View {
    let result: (ClipFile?, String?) -> Void
    @Environment(\.scenePhase) private var phase
    @State private var camera = ClipCamera()
    @State private var ready = false
    @State private var recordingSince: Date?
    @State private var waiting = false
    @State private var closed = false

    private func close(_ file: ClipFile? = nil, _ error: String? = nil) {
        guard !closed else { return }
        closed = true
        camera.cancel()
        result(file, error)
    }

    var body: some View {
        VStack(spacing: 14) {
            if ready {
                CameraPreview(camera: camera).frame(height: 250).background(Color.black)
                if let start = recordingSince {
                    Text(start, style: .timer).monospacedDigit()
                    Button("停止并预览") { waiting = true; camera.finish() }
                        .buttonStyle(.borderedProminent).disabled(waiting)
                } else {
                    Text("录制 1–120 秒，预览后确认发送").font(.callout)
                    Button("开始拍摄") {
                        waiting = true
                        #if os(iOS)
                        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                            .first { $0.activationState == .foregroundActive }
                        camera.record(orientation: AVCaptureVideoOrientation(rawValue: scene?.interfaceOrientation.rawValue ?? 1) ?? .portrait)
                        #else
                        camera.record(orientation: .landscapeRight)
                        #endif
                    }.buttonStyle(.borderedProminent).disabled(waiting || phase != .active)
                }
            } else {
                ProgressView("正在准备相机…")
            }
            Button("放弃拍摄") { close() }
        }
        .task { @MainActor in
            for kind in [AVMediaType.video, .audio] {
                let allowed = await AVCaptureDevice.requestAccess(for: kind)
                guard !Task.isCancelled, !closed else { return }
                guard allowed else { close(nil, "拍摄需要相机和麦克风权限，也可以选择视频文件。"); return }
            }
            while phase == .inactive && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled, !closed, phase == .active else { return }
            camera.open { event in
                guard !closed else { return }
                switch event {
                case .ready: ready = true
                case .recording: recordingSince = Date(); waiting = false
                case .finished(let file): close(file)
                case .failed: close(nil, "未能完成拍摄，请检查设备并录制至少 1 秒。")
                }
            }
        }
        .onChange(of: phase) { next in
            if next == .background || (ready && next != .active) { close() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVCaptureSessionWasInterrupted, object: camera.session)) { _ in
            close(nil, "拍摄被中断，已丢弃未完成的视频。")
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVCaptureSessionRuntimeError, object: camera.session)) { _ in
            close(nil, "相机不可用，请稍后再试。")
        }
        .onDisappear { closed = true; camera.cancel() }
    }
}
