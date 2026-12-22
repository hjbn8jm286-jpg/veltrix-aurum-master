import AppKit
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Real macOS screen share: ScreenCaptureKit → H.264 (AurumH264Encoder) → SFrame via call media bridge.
/// Honesty: 1:1 private call only (no SFU/group); requires Screen Recording TCC; not Continuity Camera.
@MainActor
public final class AurumScreenCapture: ObservableObject {
    public static let shared = AurumScreenCapture()

    @Published public var active: Bool = false
    @Published public var statusLine: String = "屏幕共享未启动"
    @Published public var framesCaptured: Int = 0
    @Published public var framesSent: Int = 0
    @Published public var previewImage: CGImage?
    @Published public var displayName: String = ""

    private var request = UUID()
    private var starting = false
    fileprivate var stream: SCStream?
    private let encoder = AurumH264Encoder()
    private let sampleQueue = DispatchQueue(label: "com.veltrix.aurum.screen.capture", qos: .userInitiated)
    private var lastSendAt: CFAbsoluteTime = 0
    private let minInterval: CFAbsoluteTime = 0.030 // Allow capture jitter at 30 fps
    private var outputProxy: StreamOutputProxy?

    public init() {}

    public func start() async {
        if active || starting {
            statusLine = "屏幕共享已在进行"
            return
        }
        let id = UUID()
        request = id
        starting = true
        defer { if id == request { starting = false } }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard id == request else { return }
            guard let display = content.displays.first else {
                statusLine = "屏幕共享失败 · 无可用显示器"
                active = false
                return
            }
            displayName = "Display \(display.displayID) · \(display.width)×\(display.height)"
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            let maxW = 1920
            let scale = min(1.0, Double(maxW) / Double(max(display.width, 1)))
            config.width = max(640, Int(Double(display.width) * scale))
            config.height = max(360, Int(Double(display.height) * scale))
            config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            config.queueDepth = 3
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.showsCursor = true
            config.colorSpaceName = CGColorSpace.sRGB

            let proxy = StreamOutputProxy(owner: self)
            outputProxy = proxy
            let stream = SCStream(filter: filter, configuration: config, delegate: proxy)
            try stream.addStreamOutput(proxy, type: .screen, sampleHandlerQueue: sampleQueue)
            try await stream.startCapture()
            guard id == request else { try? await stream.stopCapture(); return }
            self.stream = stream
            active = true
            framesCaptured = 0
            framesSent = 0
            encoder.reset()
            AurumCallMediaBridge.shared.setScreenShareActive(true)
            statusLine = "屏幕共享中 · \(displayName) · SFrame H.264"
        } catch {
            guard id == request else { return }
            active = false
            stream = nil
            outputProxy = nil
            AurumCallMediaBridge.shared.setScreenShareActive(false)
            statusLine = "屏幕共享失败（需屏幕录制权限）：\(error.localizedDescription)"
        }
    }

    public func stop() async {
        request = UUID()
        starting = false
        let s = stream
        stream = nil
        outputProxy = nil
        encoder.reset()
        active = false
        previewImage = nil
        AurumCallMediaBridge.shared.setScreenShareActive(false)
        statusLine = "屏幕共享已停止"
        if let s { try? await s.stopCapture() }
    }

    fileprivate func handleSample(_ sampleBuffer: CMSampleBuffer) {
        framesCaptured += 1
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastSendAt >= minInterval else { return }
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        if let img = Self.makePreview(from: pixels) {
            previewImage = img
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let budget = AurumCallMediaBridge.shared.videoBudget
        guard let slot = budget.reserve(screen: true, elapsed: now - lastSendAt) else { return }
        guard let scaled = slot.scale(pixels), let packet = encoder.encode(scaled, time: pts, framesPerSecond: slot.fps, bitRateLimit: slot.bitRateLimit) else {
            budget.finish(slot, success: false)
            statusLine = "屏幕共享编码失败 · \(displayName)"
            return
        }
        lastSendAt = now
        framesSent += 1
        AurumCallMediaBridge.shared.sendEncodedVideoFrame(packet, slot: slot)
        if framesSent % 8 == 0 {
            statusLine = "屏幕共享上行 tx=\(framesSent) cap=\(framesCaptured) · \(displayName)"
        }
    }

    /// Encode a synthetic BGRA frame (XCT / offline proof without Screen Recording TCC).
    nonisolated public static func encodeSyntheticFrame(
        width: Int = 640,
        height: Int = 360,
        encoder: AurumH264Encoder = AurumH264Encoder()
    ) throws -> Data {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ] as CFDictionary,
            &pb
        )
        guard status == kCVReturnSuccess, let pixels = pb else {
            throw NSError(domain: "AURUM.ScreenCapture", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "CVPixelBufferCreate failed",
            ])
        }
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        if let base = CVPixelBufferGetBaseAddress(pixels) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixels)
            memset(base, 0x40, bytesPerRow * height)
        }
        let time = CMTime(value: 1, timescale: 8)
        guard let packet = encoder.encode(pixels, time: time, framesPerSecond: 8) else {
            throw NSError(domain: "AURUM.ScreenCapture", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "H.264 encode failed for synthetic screen frame",
            ])
        }
        return packet
    }

    private static func makePreview(from pixels: CVPixelBuffer) -> CGImage? {
        let ci = CIImage(cvPixelBuffer: pixels)
        let ctx = CIContext(options: nil)
        return ctx.createCGImage(ci, from: ci.extent)
    }
}

/// SCStream callbacks are not MainActor; hop to owner.
private final class StreamOutputProxy: NSObject, SCStreamOutput, SCStreamDelegate {
    weak var owner: AurumScreenCapture?

    init(owner: AurumScreenCapture) {
        self.owner = owner
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        Task { @MainActor [weak owner] in
            guard owner?.stream === stream else { return }
            owner?.handleSample(sampleBuffer)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak owner] in
            guard owner?.stream === stream else { return }
            await owner?.stop()
            owner?.statusLine = "屏幕共享中断：\(error.localizedDescription)"
        }
    }
}
