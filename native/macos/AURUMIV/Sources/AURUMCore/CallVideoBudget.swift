import Foundation

import CoreImage

/// One outstanding frame, with independent link and encoder limits.
public final class CallVideoBudget: @unchecked Sendable {
    public struct Slot: Sendable {
        fileprivate let id = UUID()
        fileprivate let start = ContinuousClock.now
        public let fps: Int
        public let height: Int
    }
    private let lock = NSLock()
    private var connected = false
    private var screen = false
    private var busy: UUID?
    private var fps = 30
    private var good = 0
    private var link = 0
    private var local = 0
    private var stable = 0
    private var fast = 0
    public var height: Int { lock.withLock { target } }
    private var target: Int { [1080,720,480][max(link,local)] }

    // Leave room for the ICE offer and candidates while WSS also carries media.
    func beginRelay() {
        lock.withLock { link = 2; stable = 0 }
    }

    func resetLink() {
        lock.withLock { link = 0; stable = 0 }
    }

    func observeLink(loss: Double, rtt: Duration) {
        lock.withLock {
            guard connected else { return }
            if loss >= 0.08 || rtt >= .milliseconds(500) {
                link = 2; stable = 0
            } else if loss >= 0.03 || rtt >= .milliseconds(220) {
                link = max(1,link); stable = 0
            } else if loss < 0.015 && rtt < .milliseconds(160) {
                stable += 1
                if stable >= 5 { link = max(0,link - 1); stable = 0 }
            } else { stable = 0 }
        }
    }

    func configure(connected: Bool, screen: Bool) {
        lock.withLock {
            if !connected || self.screen != screen { busy = nil }
            if !connected { fps = 30; good = 0; local = 0; link = 0; fast = 0; stable = 0 }
            self.connected = connected
            self.screen = screen
        }
    }

    var cameraReady: Bool { lock.withLock { connected && !screen && busy == nil } }

    public func reserve(screen: Bool, elapsed: TimeInterval) -> Slot? {
        lock.withLock {
            guard connected, self.screen == screen, busy == nil, elapsed >= 0.94 / Double(min(fps,[30,24,15][link])) else { return nil }
            let slot = Slot(fps: min(fps,[30,24,15][link]), height: target)
            busy = slot.id
            return slot
        }
    }

    func owns(_ slot: Slot) -> Bool { lock.withLock { busy == slot.id } }

    public func finish(_ slot: Slot, success: Bool, elapsed: Duration? = nil) {
        lock.withLock {
            guard busy == slot.id else { return }
            busy = nil
            let duration = elapsed ?? slot.start.duration(to: .now)
            if !success || duration > .milliseconds(50) {
                lower()
            } else if duration < .milliseconds(25) {
                fast += 1
                if fast >= 48 { local = max(0,local - 1); fast = 0 }
                good += 1
                if good == 8 { fps = fps == 8 ? 15 : 30; good = 0 }
            } else { good = 0; fast = 0 }
        }
    }

    func observeAudio(_ duration: Duration) {
        lock.withLock { if connected && duration > .milliseconds(35) { lower() } }
    }

    private func lower() { local = min(2,local+1); fast = 0; fps = fps == 30 ? 15 : 8; good = 0 }
}

extension CallVideoBudget.Slot {
    private static let context = CIContext(options:[.cacheIntermediates:false])
    /// Preserve aspect ratio, fit in either orientation and never upscale.
    public func scale(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        let factor = min(Double(height) / Double(min(w,h)), Double(height)*16/9 / Double(max(w,h)))
        if factor >= 1 && w % 2 == 0 && h % 2 == 0 { return source }
        let x = Int((Double(w)*min(1,factor)/2).rounded())*2
        let y = Int((Double(h)*min(1,factor)/2).rounded())*2
        var dest: CVPixelBuffer?
        guard x > 0, y > 0, CVPixelBufferCreate(nil,x,y,kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,&dest) == noErr, let dest else { return nil }
        let image = CIImage(cvPixelBuffer:source)
        Self.context.render(image.transformed(by:CGAffineTransform(scaleX:CGFloat(x)/CGFloat(w),
            y:CGFloat(y)/CGFloat(h))),to:dest)
        return dest
    }
}
