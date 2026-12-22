import AVFoundation
import Foundation

/// One converter per input format. Fractional sample position survives tap boundaries.
/// Each complete network packet is 20 ms of signed PCM16, mono, at 16 kHz.
final class CallPCMFramer {
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private let converter: AVAudioConverter
    private let filter = AurumVoiceNoiseFilter()
    private var pending: [Int16] = []
    static let packetSamples = 320

    init?(format: AVAudioFormat) {
        guard (8000...192000).contains(format.sampleRate), format.channelCount > 0,
              let output = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let converter = AVAudioConverter(from: format, to: output) else { return nil }
        self.input = format
        self.output = output
        self.converter = converter
        converter.primeMethod = .none
        pending.reserveCapacity(Self.packetSamples)
    }

    func convert(_ buffer: AVAudioPCMBuffer, emit: (Data) -> Void) {
        guard buffer.format == input, buffer.frameLength > 0 else { return }
        let frames = ceil(Double(buffer.frameLength) * output.sampleRate / input.sampleRate)
        guard frames <= 65536, let target = AVAudioPCMBuffer(pcmFormat: output,
            frameCapacity: AVAudioFrameCount(frames) + 128) else { return }
        var supplied = false
        var error: NSError?
        let result = converter.convert(to: target, error: &error) { _, state in
            if supplied {
                state.pointee = .noDataNow
                return nil
            }
            supplied = true
            state.pointee = .haveData
            return buffer
        }
        guard result != .error, error == nil, let channel = target.floatChannelData?[0] else { return }
        for i in 0..<Int(target.frameLength) {
            let sample = channel[i]
            pending.append(sample.isFinite ? Int16(max(-1, min(1, sample)) * 32767) : 0)
            if pending.count == Self.packetSamples {
                filter.processPCM16(&pending, sampleRate: output.sampleRate)
                emit(pending.withUnsafeBytes { Data($0) })
                pending.removeAll(keepingCapacity: true)
            }
        }
    }
}

@MainActor
protocol CallMicSource: AnyObject {
    func begin(emit: @escaping @Sendable (Data) -> Void, changed: @escaping @MainActor () -> Void) throws -> String
    func end()
}

@MainActor
private final class DeviceMicSource: CallMicSource {
    private var engine = AVAudioEngine()
    private(set) var output: CallAudioOutput?
    private var tapped = false
    private var observer: NSObjectProtocol?

    nonisolated private static func tap(_ framer: CallPCMFramer,
        _ emit: @escaping @Sendable (Data) -> Void) -> AVAudioNodeTapBlock {
        { buffer, _ in framer.convert(buffer, emit: emit) }
    }

    func begin(emit: @escaping @Sendable (Data) -> Void, changed: @escaping @MainActor () -> Void) throws -> String {
        do {
            return try startEngine(processVoice:true, emit:emit, changed:changed)
        } catch {
            // Release the failed duplex route before trying a plain input. Never retry
            // after the caller has stopped or muted the microphone.
            end()
            engine = AVAudioEngine()
            return try startEngine(processVoice:false, emit:emit, changed:changed)
        }
    }

    private func startEngine(processVoice:Bool, emit: @escaping @Sendable (Data) -> Void,
                             changed: @escaping @MainActor () -> Void) throws -> String {
        let input = engine.inputNode
        if processVoice {
            try input.setVoiceProcessingEnabled(true)
            input.isVoiceProcessingBypassed = false
            input.isVoiceProcessingAGCEnabled = true
        }
        let format = input.outputFormat(forBus: 0)
        guard !tapped, let framer = CallPCMFramer(format: format) else {
            throw CocoaError(.featureUnsupported)
        }
        // The voice processor needs a render graph even when the speaker is off.
        // Feed remote speech through this mixer so it is the echo reference.
        if output == nil {
            #if os(macOS)
            if input.isVoiceProcessingEnabled {
                // AUVoiceProcessingIO on macOS requires identical client formats on
                // both buses, including the channel count and the sample rate.
                engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)
            }
            #endif
            guard let format = AVAudioFormat(standardFormatWithSampleRate:16000, channels:1)
            else { throw CocoaError(.featureUnsupported) }
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            output = CallAudioOutput(engine:engine, player:player)
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.tap(framer, emit))
        tapped = true
        engine.prepare()
        try engine.start()
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { _ in
            Task { @MainActor in changed() }
        }
        let name = AVCaptureDevice.default(for: .audio)?.localizedName ?? "系统默认麦克风"
        return name + (input.isVoiceProcessingEnabled && !input.isVoiceProcessingBypassed
            ? " · 系统降噪与回声消除" : " · 普通输入，建议使用耳机")
    }

    func end() {
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
        if let output {
            output.player.stop()
            if engine.isRunning { engine.stop() }
            engine.detach(output.player)
            self.output = nil
        } else if engine.isRunning { engine.stop() }
    }
}

/// Manage device ownership on one actor. Old permission responses and queued
/// samples cannot cross a stop, a mute or a replacement call.
@MainActor
public final class AurumMicCapture {
    public enum State: String { case idle, running, denied, unavailable }
    public private(set) var state: State = .idle
    public private(set) var deviceName = ""
    typealias Authorize = (@escaping @MainActor (Bool) -> Void) -> Void
    private let request: Authorize
    private let source: CallMicSource
    var playback: CallAudioOutput? {
        guard state == .running else { return nil }
        return (source as? DeviceMicSource)?.output
    }
    private var generation = UUID()
    private var consumer: Task<Void,Never>?
    private var recovery: Task<Void,Never>?
    private var routeChanges = [ContinuousClock.Instant]()
    var onRouteStatus: ((State) -> Void)?
    var debounce: Duration = .milliseconds(350)
    private var output: AsyncStream<Data>.Continuation?

    public convenience init() {
        self.init(source: DeviceMicSource()) { decision in
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: decision(true)
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    Task { @MainActor in decision(ok) }
                }
            default: decision(false)
            }
        }
    }

    init(source: CallMicSource, request: @escaping Authorize) {
        self.source = source
        self.request = request
    }

    public func start(onPCM: @escaping @MainActor (Data) async -> Void) {
        routeChanges.removeAll()
        open(onPCM: onPCM)
    }

    private func open(onPCM: @escaping @MainActor (Data) async -> Void) {
        stop()
        let id = generation
        request { [weak self] allowed in
            guard let self, self.generation == id, self.output == nil else { return }
            guard allowed else { self.state = .denied; self.onRouteStatus?(.denied); return }
            let (stream, pipe) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(3))
            self.output = pipe
            do {
                self.deviceName = try self.source.begin(emit: { packet in pipe.yield(packet) }, changed: { [weak self] in
                    guard let self, self.generation == id else { return }
                    self.routeChanged(onPCM: onPCM)
                })
                self.state = .running
                self.onRouteStatus?(.running)
                self.consumer = Task { [weak self] in
                    for await packet in stream {
                        guard !Task.isCancelled, self?.generation == id else { return }
                        await onPCM(packet)
                    }
                }
            } catch {
                self.stop()
                self.state = .unavailable
                self.onRouteStatus?(.unavailable)
            }
        }
    }

    // Discard partial frames from the old device. Re-read the route format only
    // after it settles, and never spin on a driver that keeps changing routes.
    private func routeChanged(onPCM: @escaping @MainActor (Data) async -> Void) {
        stop()
        let now = ContinuousClock.now
        routeChanges.removeAll { $0 + .seconds(10) <= now }
        guard routeChanges.count < 3 else {
            state = .unavailable
            onRouteStatus?(.unavailable)
            return
        }
        routeChanges.append(now)
        let id = generation
        onRouteStatus?(.idle)
        let delay = debounce
        recovery = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.generation == id, !Task.isCancelled else { return }
            self.recovery = nil
            self.open(onPCM:onPCM)
        }
    }

    public func stop() {
        generation = UUID()
        recovery?.cancel()
        recovery = nil
        output?.finish()
        output = nil
        consumer?.cancel()
        consumer = nil
        source.end()
        state = .idle
        deviceName = ""
    }
}
