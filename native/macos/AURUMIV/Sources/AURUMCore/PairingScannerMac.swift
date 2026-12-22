#if os(macOS)
import AVFoundation
import SwiftUI
import Vision
import os

struct PairingScanner: View {
    let title: String
    let cancel: String
    @Binding var scanning: Bool
    let complete: (String?) -> Void
    @StateObject private var capture = PairingCapture()

    static func permitted() async -> Bool {
        guard AVCaptureDevice.default(for: .video) != nil else { return false }
        return await AVCaptureDevice.requestAccess(for: .video)
    }

    var body: some View {
        VStack {
            Text(title).font(.headline)
            CameraPreview(capture: capture)
                .frame(width: 480, height: 360)
            Button(cancel, action: dismissScanner).keyboardShortcut(.cancelAction)
        }
        .padding()
        .onAppear {
            guard NSApp.isActive else { dismissScanner(); return }
            capture.start(complete)
        }
        .onDisappear { capture.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            dismissScanner()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            guard let window = event.object as? NSWindow,
                  window === capture.view?.window || window === capture.view?.window?.sheetParent else { return }
            dismissScanner()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.runtimeErrorNotification,
                                                        object: capture.session).receive(on: DispatchQueue.main)) { _ in
            capture.finish(nil)
        }
    }

    private func dismissScanner() {
        capture.cancel()
        scanning = false
    }
}

private struct CameraPreview: NSViewRepresentable {
    let capture: PairingCapture

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let preview = AVCaptureVideoPreviewLayer(session: capture.session)
        preview.videoGravity = .resizeAspect
        view.layer = preview
        view.wantsLayer = true
        capture.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

// Cancellation can race with camera setup and a Vision result.
final class PairingScanGate: Sendable {
    private let active = OSAllocatedUnfairLock(initialState: true)

    var isActive: Bool { active.withLock { $0 } }

    @discardableResult
    func end() -> Bool {
        active.withLock { scanning in
            defer { scanning = false }
            return scanning
        }
    }
}

// UI state is main-actor isolated. Only the session queue changes capture
// configuration, and only the serial frame queue uses the Vision request.
private final class PairingCapture: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let gate = PairingScanGate()
    private let frames = DispatchQueue(label: "aurum.pairing.frames")
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "aurum.pairing.capture")
    private let output = AVCaptureVideoDataOutput()
    private lazy var request: VNDetectBarcodesRequest = {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        return request
    }()
    @MainActor weak var view: NSView?
    @MainActor private var completion: ((String?) -> Void)?

    @MainActor func start(_ complete: @escaping (String?) -> Void) {
        completion = complete
        queue.async { [self] in
            guard gate.isActive else { return }
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else { deliver(nil); return }
            session.addInput(input)
            guard session.canAddOutput(output) else { deliver(nil); return }
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: frames)
            session.addOutput(output)
            guard gate.isActive else { return }
            session.startRunning()
            if !session.isRunning { deliver(nil) }
        }
    }

    @MainActor func cancel() {
        completion = nil
        if gate.end() { stop() }
    }

    @MainActor func finish(_ payload: String?) {
        let callback = completion
        cancel()
        callback?(payload)
    }

    private func stop() {
        queue.async { [self] in
            output.setSampleBufferDelegate(nil, queue: nil)
            if session.isRunning { session.stopRunning() }
        }
    }

    private func deliver(_ payload: String?) {
        guard gate.end() else { return }
        stop()
        queue.async { [self] in
            DispatchQueue.main.async { [weak self] in self?.finish(payload) }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard gate.isActive else { return }
        do {
            try VNImageRequestHandler(cmSampleBuffer: sampleBuffer, options: [:]).perform([request])
            if let payload = request.results?.lazy.compactMap({ $0.payloadStringValue }).first {
                deliver(payload)
            }
        } catch {
            deliver(nil)
        }
    }
}
#endif
