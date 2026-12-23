import Foundation

import CoreImage
import AVFoundation

public enum CallCameraTiming {
    // Session presets may allow the exposure controller to choose 25 Hz in low light.
    public static func preferThirty(_ device: AVCaptureDevice) {
        do { try device.lockForConfiguration() } catch { return }
        defer { device.unlockForConfiguration() }
        let frame = CMTime(value:1,timescale:30)
        guard device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
            CMTimeCompare($0.minFrameDuration,frame) <= 0 && CMTimeCompare(frame,$0.maxFrameDuration) <= 0
        }) else { return }
        device.activeVideoMinFrameDuration = frame
        device.activeVideoMaxFrameDuration = frame
    }

    public static func elapsed(_ pts: Double, after last: Double) -> Double {
        guard last > 0, pts.isFinite, pts > last else { return .infinity }
        return pts - last
    }
}

/// One outstanding frame, with independent link and encoder limits.
public final class CallVideoBudget: @unchecked Sendable {
    public struct Slot: Sendable {
        fileprivate let id = UUID()
        fileprivate let start = ContinuousClock.now
        public let forceKeyFrame: Bool
        public let fps: Int
        public let height: Int
        public let bitRateLimit: Int?
    }
    private let lock = NSLock()
    private var connected = false
    private var screen = false
    private var busy: UUID?
    private var refreshPending = true
    private var lastRefresh: ContinuousClock.Instant?
    func requestRefresh() { lock.withLock { refreshPending = true } }
    private var fps = 30
    private var good = 0
    private var constrained = false
    private var viaRTC = false
    private var samples = [Duration]()
    private var lastFeedback: ContinuousClock.Instant?
    private var elevated = false
    // AIMD encoder ceiling. Quantize updates to limit VideoToolbox resets.
    private var ceiling = 1_600_000
    private var quiet = 0
    private var pressureEvents = 0
    var fullVideoBackup: Bool { lock.withLock { pressureEvents == 0 } }
    // Probe faster only while climbing a datagram path. Leave headroom for
    // the peer's 400 ms echo limiter and back off while congested.
    var probeInterval: Duration {
        lock.withLock { viaRTC && link > 0 && pressureEvents == 0 ? .milliseconds(550) : .seconds(1) }
    }
    private var clean = 0
    func resetBaseline() { lock.withLock { samples.removeAll(); elevated = false; lastFeedback = nil; stable = 0; clean = 0; quiet = 0 } }
    private var link = 0
    private var local = 0
    private var stable = 0
    private var fast = 0
    private var previousRate = 0
    private var carry = 0.0
    private var slow = 0
    public var height: Int { lock.withLock { target } }
    private var target: Int { [1080,720,480][max(link,local)] }

    // Leave room for the ICE offer and candidates while WSS also carries media.
    func beginRelay(rtc:Bool = false) {
        lock.withLock {
            ceiling = 1_600_000
            quiet = 0
            pressureEvents = 0
            constrained = true
            viaRTC = rtc
            samples.removeAll(); elevated = false; lastFeedback = nil
            link = 2
            clean = 0
            stable = 0
        }
    }

    func resetLink() {
        lock.withLock { constrained = false; viaRTC = false; samples.removeAll(); elevated = false; lastFeedback = nil; link = 0; stable = 0; clean = 0 }
    }

    func observeLink(loss: Double, rtt: Duration) {
        lock.withLock {
            guard connected else { return }
            // A long, steady propagation time does not imply a growing queue.
            // Only give RTC this headroom. Reliable WSS can hide packet loss.
            var pressure = rtt
            if viaRTC && rtt < .milliseconds(1250) {
                // Forget a previous route's minimum after twelve feedback intervals.
                let now = ContinuousClock.now
                if let lastFeedback, lastFeedback.duration(to:now) > .seconds(3) {
                    samples.removeAll()
                    stable = 0
                    elevated = false
                }
                lastFeedback = now
                samples.append(rtt)
                if samples.count > 12 { samples.removeFirst() }
                let ordered = samples.sorted()
                // Reject an isolated low outlier on a variable long-haul path.
                let floor = ordered[ordered.count >= 8 && ordered[0] >= .milliseconds(350) ? 1 : 0]
                pressure = max(.zero, rtt - floor)
                // On distant links cut bitrate immediately, but wait for a
                // second moderate spike before requesting a resolution change.
                // Severe queue growth and actual loss still act immediately.
            }
            if constrained {
                if pressure >= .milliseconds(220) || loss >= 0.03 {
                    quiet = 0
                    pressureEvents = 3
                    ceiling = max(320_000,ceiling * 7 / 10)
                } else if loss < 0.015 && pressure < .milliseconds(160) {
                    pressureEvents = max(0,pressureEvents - 1)
                    quiet += 1
                    if quiet >= 2 {
                        ceiling = min(1_600_000,ceiling + 160_000)
                        quiet = 0
                    }
                } else { quiet = 0 }
            }
            let isolated = viaRTC && rtt >= .milliseconds(700) && pressure >= .milliseconds(220)
                && pressure < .milliseconds(500) && samples.count >= 8 && (samples.min() ?? .zero) >= .milliseconds(700) && loss < 0.015 && !elevated && link == 0
            elevated = pressure >= .milliseconds(220)
            if isolated { stable = 0; clean = 0; return }
            let rapid = viaRTC && loss == 0 && rtt < .milliseconds(150)
                && pressure < .milliseconds(60) && pressureEvents == 0
            clean = rapid ? min(3,clean + 1) : 0
            if loss >= 0.08 || pressure >= .milliseconds(500) {
                link = 2; stable = 0
            } else if loss >= 0.03 || pressure >= .milliseconds(220) {
                link = max(1,link); stable = 0
            } else if loss < 0.015 && pressure < .milliseconds(160) {
                stable += 1
                if stable >= 5 || clean == 3 {
                    link = max(0,link - 1)
                    stable = 0
                    clean = 0
                }
            } else { stable = 0 }
        }
    }

    func configure(connected: Bool, screen: Bool) {
        lock.withLock {
            if !connected || self.screen != screen { refreshPending = true; lastRefresh = nil; busy = nil; carry = 0; slow = 0 }
            if !connected { fps = 30; good = 0; local = 0; link = constrained ? 2 : 0; fast = 0; stable = 0; clean = 0 }
            self.connected = connected
            self.screen = screen
        }
    }

    var cameraReady: Bool { lock.withLock { connected && !screen && busy == nil } }

    public func reserve(screen: Bool, elapsed: TimeInterval) -> Slot? {
        lock.withLock {
            guard connected, self.screen == screen, busy == nil else {return nil}
            let rate = min(fps,[30,24,15][link])
            if previousRate != rate { previousRate = rate; carry = 0 }
            let period = 1.0 / Double(rate)
            // A short capture interval followed by a longer one should not drop
            // every second frame. Bound the timing debt to avoid bursts.
            if rate == 30 {
                guard elapsed + carry >= 0.80 * period else { return nil }
                carry = elapsed < 1.25 * period ? min(0.15 * period,elapsed + carry - period) : 0
            } else {
                guard elapsed + carry >= 0.94 * period else {return nil}
                carry = elapsed <= period * 2 && rate == 24 ? max(0,elapsed + carry - period) : 0
            }
            // Coalesce rapid route changes without losing a request made mid-encode.
            let now = ContinuousClock.now
            let refresh = refreshPending && (lastRefresh.map { $0.duration(to:now) >= .milliseconds(240) } ?? true)
            if refresh { refreshPending = false; lastRefresh = now }
            let slot = Slot(forceKeyFrame:refresh, fps: min(fps,[30,24,15][link]), height: target,
                            bitRateLimit: constrained ? min(ceiling / 160_000 * 160_000,[1_600_000,900_000,420_000][max(link,local)]) : nil)
            busy = slot.id
            return slot
        }
    }

    func owns(_ slot: Slot) -> Bool { lock.withLock { busy == slot.id } }

    public func finish(_ slot: Slot, success: Bool, elapsed: Duration? = nil) {
        lock.withLock {
            guard busy == slot.id else { return }
            busy = nil
            if !success { refreshPending = true }
            let duration = elapsed ?? slot.start.duration(to: .now)
            slow = duration > .milliseconds(50) ? slow + 1 : 0
            if !success || duration > .milliseconds(120) || slow >= 2 {
                slow = 0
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
