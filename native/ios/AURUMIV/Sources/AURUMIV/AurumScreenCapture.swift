import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ReplayKit
import UIKit

/// Real iOS/iPadOS screen share: ReplayKit → H.264 (AurumH264Encoder) → RFC9605 SFrame UDP uplink.
/// Honesty: 1:1 private only (no SFU/Broadcast Extension group cast); requires screen recording consent;
/// Simulator often reports unavailable — status stays honest; synthetic encode proves codec path offline.
@MainActor
public final class AurumScreenCapture: ObservableObject {
    public static let shared = AurumScreenCapture()

    @Published public var active: Bool = false
    @Published public var statusLine: String = "屏幕共享未启动"
    @Published public var framesCaptured: Int = 0
    @Published public var framesSent: Int = 0
    @Published public var previewImage: UIImage?
    @Published public var displayName: String = ""

    @Published private(set) var starting = false
    private var generation = UUID()
    private let encoder = AurumH264Encoder()
    private var lastSendAt: CFAbsoluteTime = 0
    private let minInterval: CFAbsoluteTime = 0.030 // Allow capture jitter at 30 fps

    public init() {}

    public var recorderAvailable: Bool {
        RPScreenRecorder.shared().isAvailable
    }

    public func start() {
        if active || starting {
            statusLine = "屏幕共享已在进行"
            return
        }
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else {
            active = false
            statusLine = "屏幕共享不可用（模拟器或系统限制）· ReplayKit unavailable"
            return
        }
        starting = true
        let id = UUID()
        generation = id
        framesCaptured = 0
        framesSent = 0
        encoder.reset()
        displayName = UIDevice.current.name
        recorder.isMicrophoneEnabled = false // call mic path owns audio; screen share is video-only
        recorder.startCapture(handler: { [weak self] sampleBuffer, bufferType, error in
            if let error {
                Task { @MainActor in
                    guard self?.generation == id else { return }
                    self?.finishStop(error:error)
                    self?.statusLine = "屏幕共享中断：\(error.localizedDescription)"
                }
                return
            }
            guard bufferType == .video else { return }
            Task { @MainActor in
                guard self?.generation == id, self?.active == true else { return }
                self?.handleSample(sampleBuffer)
            }
        }, completionHandler: { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                guard self.generation == id else {
                    if error == nil { self.stop() }
                    return
                }
                self.starting = false
                if let error {
                    self.active = false
                    self.statusLine = "屏幕共享失败（需录屏许可）：\(error.localizedDescription)"
                    return
                }
                guard AurumCallMediaBridge.shared.shouldPushCameraFrames else { self.stop(); return }
                self.active = true
                AurumCallMediaBridge.shared.setScreenShareActive(true)
                let uplink = "通话上行"
                self.statusLine = "屏幕共享中 · ReplayKit · \(self.displayName) · \(uplink)"
            }
        })
    }

    public func stop() {
        generation = UUID()
        AurumCallMediaBridge.shared.setScreenShareActive(false)
        let recorder = RPScreenRecorder.shared()
        if recorder.isRecording {
            recorder.stopCapture { [weak self] error in
                Task { @MainActor in
                    self?.finishStop(error: error)
                }
            }
        } else {
            finishStop(error: nil)
        }
    }

    private func finishStop(error: Error?) {
        generation = UUID()
        starting = false
        AurumCallMediaBridge.shared.setScreenShareActive(false)
        encoder.reset()
        active = false
        previewImage = nil
        if let error {
            statusLine = "屏幕共享停止异常：\(error.localizedDescription)"
        } else {
            statusLine = "屏幕共享已停止"
        }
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
        let bridge = AurumCallMediaBridge.shared
        guard let slot = bridge.videoBudget.reserve(screen:true,elapsed:now-lastSendAt) else { return }
        guard let scaled = slot.scale(pixels), let packet = encoder.encode(scaled, time: pts, framesPerSecond: slot.fps, bitRateLimit: slot.bitRateLimit) else {
            bridge.videoBudget.finish(slot,success:false)
            statusLine = "屏幕共享编码失败 · \(displayName)"
            return
        }
        lastSendAt = now
        framesSent += 1
        bridge.sendEncodedVideoFrame(packet,slot:slot)
    }

    /// Encode a synthetic BGRA frame (XCT / offline proof without ReplayKit consent).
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

    private static func makePreview(from pixels: CVPixelBuffer) -> UIImage? {
        let ci = CIImage(cvPixelBuffer: pixels)
        let ctx = CIContext(options: nil)
        guard let cg = ctx.createCGImage(ci, from: ci.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
