import Foundation

/// Local encoding and send pressure only. Not a measurement of remote bandwidth.
public final class CallVideoBudget: @unchecked Sendable {
    public struct Slot: Sendable {
        fileprivate let id = UUID()
        fileprivate let start = ContinuousClock.now
        public let fps: Int
    }
    private let lock = NSLock()
    private var connected = false
    private var screen = false
    private var busy: UUID?
    private var fps = 8
    private var good = 0

    func configure(connected: Bool, screen: Bool) {
        lock.withLock {
            if !connected || self.screen != screen { busy = nil }
            if !connected { fps = 8; good = 0 }
            self.connected = connected
            self.screen = screen
        }
    }

    var cameraReady: Bool { lock.withLock { connected && !screen && busy == nil } }

    public func reserve(screen: Bool, elapsed: TimeInterval) -> Slot? {
        lock.withLock {
            guard connected, self.screen == screen, busy == nil, elapsed >= 1 / Double(fps) else { return nil }
            let slot = Slot(fps: fps)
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
            if !success || duration > .milliseconds(125) {
                lower()
            } else if duration < .milliseconds(60) {
                good += 1
                if good == 8 { fps = min(8, fps * 2); good = 0 }
            } else { good = 0 }
        }
    }

    func observeAudio(_ duration: Duration) {
        lock.withLock { if connected && duration > .milliseconds(35) { lower() } }
    }

    private func lower() { fps = max(2, fps / 2); good = 0 }
}
