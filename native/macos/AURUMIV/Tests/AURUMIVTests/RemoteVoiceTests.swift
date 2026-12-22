import Foundation
import AVFoundation
import XCTest
@testable import AURUMCore

final class RemoteVoiceTests: XCTestCase {
    @MainActor
    func testDuplexPlaybackDoesNotStopMicrophoneGraph() async throws {
        let graph = AVAudioEngine()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate:16000,channels:1))
        let output = AVAudioPlayerNode()
        graph.attach(output)
        graph.connect(output, to:graph.mainMixerNode, format:format)
        try graph.enableManualRenderingMode(.offline,format:format,maximumFrameCount:2048)
        try graph.start()
        defer { graph.stop() }
        let voice = RemoteVoice(offline:false)
        voice.captureOutput = { CallAudioOutput(engine:graph,player:output) }
        for n in 1...8 { voice.receive(.init(bytes:pcm(4000),counter:UInt64(n))) }
        XCTAssertTrue(output.isPlaying)
        XCTAssertTrue(graph.isRunning)
        voice.reset()
        XCTAssertFalse(output.isPlaying)
        XCTAssertTrue(graph.isRunning)
        for n in 10...12 { voice.receive(.init(bytes:pcm(-4000),counter:UInt64(n))) }
        XCTAssertTrue(output.isPlaying)
        voice.reset()
    }

    private func pcm(_ n: Int16) -> Data {
        var sample = n.littleEndian
        return Array(repeating: withUnsafeBytes(of: &sample) { Data($0) }, count: 320).reduce(Data(), +)
    }

    @MainActor
    func testPCMOutputAndOrdering() async throws {
        let voice = RemoteVoice(offline: true)
        defer { voice.reset() }
        let values: [Int16] = [-32768, -16384, 0, 16384, 32767]
        for index in [1, 0, 2, 3, 4] {
            voice.receive(.init(bytes: pcm(values[index]), counter: UInt64(index * 3)))
        }
        XCTAssertEqual(voice.queued, 5)
        let samples = try voice.renderOffline(frames: 1600)
        XCTAssertEqual(samples.count, 1600)
        for (i, v) in values.enumerated() {
            XCTAssertEqual(samples[320 * i + 160], Float(v) / 32768, accuracy: 0.0001)
        }
    }

    @MainActor
    func testBoundedQueueAndStalePackets() async throws {
        let voice = RemoteVoice(offline: true)
        defer { voice.reset() }
        let data = pcm(8192)
        for length in [0, 319, 320, 639, 641, 6400] {
            voice.receive(.init(bytes: Data(count: length), counter: 0))
        }
        voice.receive(.init(bytes: data, counter: 10, arrival: .now.advanced(by: .seconds(-1))))
        XCTAssertEqual(voice.status, "等待对方语音")
        for i in [0, 0, 2, 1, 2, 3, 4, 5] { voice.receive(.init(bytes: data, counter: UInt64(i))) }
        XCTAssertEqual(voice.queued, 5)
        voice.receive(.init(bytes: data, counter: 6))
        XCTAssertEqual(voice.queued, 0)
        voice.receive(.init(bytes: data, counter: 7))
        XCTAssertEqual(voice.queued, 2)
        let old = RemoteVoice.Packet(bytes: data, counter: 8)
        voice.reset()
        voice.receive(old)
        XCTAssertEqual(voice.status, "等待对方语音")
        XCTAssertThrowsError(try voice.renderOffline(frames: 320))
    }

    @MainActor
    func testIdleRecovery() async throws {
        let voice = RemoteVoice(offline: true)
        defer { voice.reset() }
        for i in 0...1 { voice.receive(.init(bytes: pcm(1000), counter: UInt64(i))) }
        XCTAssertEqual(voice.queued, 2)
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(voice.queued, 0)
        for i in 2...3 { voice.receive(.init(bytes: pcm(-16384), counter: UInt64(i))) }
        let samples = try voice.renderOffline(frames: 640)
        XCTAssertEqual(samples[420], -0.5, accuracy: 0.0001)
    }

    @MainActor
    func testEncryptedAudioToMixerAndMuteIsolation() async throws {
        let oldMode = ProcessInfo.processInfo.environment["AURUM_CONTINUUM_LOOPBACK"]
        guard setenv("AURUM_CONTINUUM_LOOPBACK", "1", 1) == 0 else { return XCTFail("Loopback unavailable") }
        defer {
            if let oldMode { setenv("AURUM_CONTINUUM_LOOPBACK", oldMode, 1) }
            else { unsetenv("AURUM_CONTINUUM_LOOPBACK") }
        }
        let call = AurumCallMediaBridge()
        let rel = UUID().uuidString
        let master = AurumCallMediaBridge.deriveSharedMaster(relationshipId: rel, safetyNumber: "777777")
        let remote = AurumLiveMediaTransport(cipher: AurumSFrameCipher(masterSecret: master, initialKid: 1))
        defer { remote.stop() }
        let port = try await remote.startListening()
        await call.start(relationshipId: rel, safetyNumber: "777777")
        defer { Task { await call.stop() } }
        call.setMuted(true)
        try await call.connectPeer(host: "127.0.0.1", port: port)
        try await remote.connect(host: "127.0.0.1", port: call.listeningPort)
        for _ in 0..<2 { _ = try await remote.sendEncryptedFrame(payload: Data(count: 320), kind: .audioPCM16) }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(call.playbackLine, "等待对方语音")
        for _ in 0..<3 { _ = try await remote.sendEncryptedFrame(payload: pcm(16384), kind: .audioPCM16) }
        for _ in 0..<100 where call.voice.queued < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(call.isMuted)
        let samples = try call.voice.renderOffline(frames: 640)
        XCTAssertEqual(samples[480], 0.5, accuracy: 0.0001)
        call.setRemoteSoundEnabled(false)
        XCTAssertEqual(call.voice.queued, 0)
        for _ in 0..<2 { _ = try await remote.sendEncryptedFrame(payload: pcm(16384), kind: .audioPCM16) }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(call.voice.queued, 0)
        call.setRemoteSoundEnabled(true)
        for _ in 0..<2 { _ = try await remote.sendEncryptedFrame(payload: pcm(-16384), kind: .audioPCM16) }
        for _ in 0..<100 where call.voice.queued < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(call.voice.queued, 2)
        await call.stop()
        XCTAssertEqual(call.voice.queued, 0)
        XCTAssertFalse(call.active)
    }

    @MainActor
    func testOfferCannotReopenOrRedirect() async throws {
        let oldMode = ProcessInfo.processInfo.environment["AURUM_CONTINUUM_LOOPBACK"]
        guard setenv("AURUM_CONTINUUM_LOOPBACK", "1", 1) == 0 else { return XCTFail("Loopback unavailable") }
        defer {
            if let oldMode { setenv("AURUM_CONTINUUM_LOOPBACK", oldMode, 1) }
            else { unsetenv("AURUM_CONTINUUM_LOOPBACK") }
        }
        let bridge = AurumCallMediaBridge()
        let rel = UUID().uuidString
        await bridge.start(relationshipId: rel, safetyNumber: "777777")
        let old = try XCTUnwrap(bridge.makeCallSignalJSON(lanHost: "127.0.0.1"))
        await bridge.stop()
        let reopened = await bridge.handleInboundSignalText(old, expectedRelationshipId: rel)
        XCTAssertFalse(reopened)
        XCTAssertFalse(bridge.active)
        await bridge.start(relationshipId: rel, safetyNumber: "777777")
        let fresh = try XCTUnwrap(bridge.makeCallSignalJSON(lanHost: "127.0.0.1"))
        for invalid in [old, fresh.replacingOccurrences(of: rel, with: "wrong"),
                        fresh.replacingOccurrences(of: "rel\"", with: "other\""),
                        fresh.replacingOccurrences(of: "sentAt", with: "withoutTime")] {
            let accepted = await bridge.handleInboundSignalText(invalid, expectedRelationshipId: rel)
            XCTAssertFalse(accepted)
            XCTAssertTrue(bridge.peerEndpoint.isEmpty)
        }
        let connected = await bridge.handleInboundSignalText(fresh, expectedRelationshipId: rel)
        XCTAssertTrue(connected)
        let redirected = await bridge.handleInboundSignalText(fresh, expectedRelationshipId: rel)
        XCTAssertFalse(redirected)
        await bridge.stop()
    }

    func testVideoPressureAndStaleReservation() throws {
        let budget = CallVideoBudget()
        XCTAssertFalse(budget.cameraReady)
        budget.configure(connected: true, screen: false)
        let first = try XCTUnwrap(budget.reserve(screen: false, elapsed: 1))
        XCTAssertEqual(first.fps, 30)
        XCTAssertNil(budget.reserve(screen: false, elapsed: 1))
        budget.finish(first, success: true, elapsed: .milliseconds(130))
        XCTAssertNil(budget.reserve(screen: false, elapsed: 0.04))
        let second = try XCTUnwrap(budget.reserve(screen: false, elapsed: 1))
        XCTAssertEqual(second.fps, 15)
        budget.observeAudio(.milliseconds(40))
        budget.configure(connected: true, screen: true)
        XCTAssertFalse(budget.owns(second))
        XCTAssertFalse(budget.cameraReady)
        for n in 0...16 {
            let slot = try XCTUnwrap(budget.reserve(screen: true, elapsed: 1))
            budget.finish(second, success: false)
            XCTAssertTrue(budget.owns(slot))
            XCTAssertEqual(slot.fps, n < 8 ? 8 : (n < 16 ? 15 : 30))
            budget.finish(slot, success: true, elapsed: .milliseconds(10))
        }
        budget.configure(connected: false, screen: false)
        XCTAssertNil(budget.reserve(screen: true, elapsed: 1))
    }

    func testH264RateChangesRemainDecodable() throws {
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 320, 240,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixelBuffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(pixelBuffer)
        let encoder = AurumH264Encoder()
        let decoder = AurumH264Decoder()
        for (n, rate) in [30, 24, 15, 8, 15, 24, 30].enumerated() {
            let frame = try XCTUnwrap(encoder.encode(pixels,
                time: CMTime(value: Int64(n), timescale: 1), framesPerSecond: rate))
            let decoded = try XCTUnwrap(decoder.decode(frame))
            XCTAssertEqual(CVPixelBufferGetWidth(decoded), 320)
            XCTAssertEqual(CVPixelBufferGetHeight(decoded), 240)
        }
    }
}
