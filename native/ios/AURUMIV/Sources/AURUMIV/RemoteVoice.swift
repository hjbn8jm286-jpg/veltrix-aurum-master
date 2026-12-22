import AVFoundation
import Foundation

struct CallAudioOutput {
    let engine: AVAudioEngine
    let player: AVAudioPlayerNode
}

/// 16 kHz, mono, signed PCM16LE. Only authenticated 20 ms packets reach the player.
@MainActor
final class RemoteVoice {
    struct Packet: Sendable {
        let bytes: Data
        let counter: UInt64
        var arrival: ContinuousClock.Instant = .now
    }

    private let offline: Bool
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    var captureOutput: (() -> CallAudioOutput?)?
    private var borrowed = false
    private var pending: Packet?
    private var lastCounter: UInt64?
    private var lastArrival: ContinuousClock.Instant?
    private var cutoff = ContinuousClock.now
    private var retryAfter = ContinuousClock.now
    private var generation = UUID()
    private var watchdog: Task<Void, Never>?
    private(set) var queued = 0
    private(set) var status = "等待对方语音" {
        didSet { if status != oldValue { changed?(status) } }
    }
    var changed: ((String) -> Void)?
    init(offline: Bool) { self.offline = offline }

    func receive(_ packet: Packet) {
        let now = ContinuousClock.now
        guard packet.bytes.count == 640, packet.arrival > cutoff, now >= retryAfter,
              packet.arrival.duration(to: now) <= .milliseconds(100),
              lastCounter.map({ packet.counter > $0 }) ?? true else { return }
        if let prior = lastArrival, prior.duration(to: packet.arrival) > .milliseconds(120) {
            drain(keepGraph: true)
        }
        if engine != nil && (engine?.isRunning != true || (borrowed && player !== captureOutput?()?.player)
            || (!borrowed && captureOutput?() != nil)) {
            drain()
        }
        if queued >= 5 {
            // Keep a bounded latency. Reuse the current render graph on packet bursts.
            drain(keepGraph: true)
        }
        if queued == 0 && pending == nil {
            pending = packet
            lastArrival = packet.arrival
            watchForIdle()
            status = "语音缓冲中"
            return
        }
        do {
            if let first = pending {
                guard first.counter != packet.counter else { return }
                pending = nil
                if engine == nil { try open() }
                for frame in [first, packet].sorted(by: { $0.counter < $1.counter }) {
                    try schedule(frame)
                }
                player?.play()
            } else {
                try schedule(packet)
            }
            lastArrival = packet.arrival
            status = "正在播放对方语音"
        } catch {
            drain()
            retryAfter = now.advanced(by: .seconds(1))
            status = "音频输出不可用，稍后自动重试"
        }
    }

    private func open() throws {
        if !offline, let shared = captureOutput?(), shared.engine.isRunning {
            borrowed = true
            engine = shared.engine
            player = shared.player
            return
        }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1) else {
            throw PlaybackError.format
        }
        let audio = AVAudioEngine()
        let node = AVAudioPlayerNode()
        audio.attach(node)
        audio.connect(node, to: audio.mainMixerNode, format: format)
        if offline {
            try audio.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 2048)
        }
        try audio.start()
        engine = audio
        player = node
    }

    private func watchForIdle() {
        guard watchdog == nil else { return }
        let token = generation
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, token == self.generation, let last = self.lastArrival else { return }
                if last.duration(to: .now) >= .milliseconds(250) {
                    self.drain()
                    return
                }
            }
        }
    }

    private func schedule(_ packet: Packet) throws {
        guard let player, let buffer = AVAudioPCMBuffer(pcmFormat: player.outputFormat(forBus: 0),
                                                       frameCapacity: 320),
              let samples = buffer.floatChannelData?[0] else { throw PlaybackError.format }
        buffer.frameLength = 320
        packet.bytes.withUnsafeBytes { bytes in
            for i in 0..<320 {
                let value = bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                samples[i] = Float(Int16(littleEndian: value)) / 32768
            }
        }
        queued += 1
        lastCounter = packet.counter
        let token = generation
        player.scheduleBuffer(buffer, completionCallbackType: .dataRendered) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.queued -= 1
            }
        }
    }

    func reset() {
        cutoff = .now
        retryAfter = cutoff
        lastCounter = nil
        drain()
    }

    private func drain(keepGraph: Bool = false) {
        generation = UUID()
        watchdog?.cancel()
        watchdog = nil
        if !borrowed || player?.engine != nil { player?.stop() }
        if !keepGraph {
            if !borrowed { engine?.stop() }
            player = nil
            engine = nil
            borrowed = false
        }
        queued = 0
        pending = nil
        lastArrival = nil
        status = "等待对方语音"
    }

    enum PlaybackError: Error { case format }
    func renderOffline(frames: AVAudioFrameCount) throws -> [Float] {
        guard offline, let engine, frames <= 2048,
              let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: frames),
              try engine.renderOffline(frames, to: buffer) == .success,
              let data = buffer.floatChannelData?[0] else { throw PlaybackError.format }
        return Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
    }
}
