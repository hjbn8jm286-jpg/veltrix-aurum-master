import AVFoundation
import XCTest
@testable import AURUMCore

final class CallAudioTests: XCTestCase {
    @MainActor
    private final class Source: CallMicSource {
        var starts = 0
        var live = false
        var fail = false
        var send: (@Sendable (Data) -> Void)?
        var change: (@MainActor () -> Void)?
        func begin(emit: @escaping @Sendable (Data) -> Void, changed: @escaping @MainActor () -> Void) throws -> String {
            change = changed
            starts += 1
            live = true
            send = emit
            if fail { throw CocoaError(.featureUnsupported) }
            return "Synthetic"
        }
        func end() { live = false; send = nil; change = nil }
    }

    @MainActor
    func testStopInvalidatesLatePermission() async throws {
        let source = Source()
        var decisions = [@MainActor (Bool) -> Void]()
        let mic = AurumMicCapture(source:source) { decisions.append($0) }
        mic.start { _ in XCTFail("stale data") }
        mic.stop()
        decisions[0](true)
        XCTAssertEqual(mic.state,.idle)
        XCTAssertFalse(source.live)
        XCTAssertEqual(source.starts,0)
        mic.start { _ in XCTFail("previous call") }
        mic.start { _ in }
        decisions[2](true)
        decisions[1](false)
        XCTAssertEqual(mic.state,.running)
        XCTAssertEqual(source.starts,1)
        mic.stop()
        XCTAssertFalse(source.live)
    }

    @MainActor
    func testDeviceFailureAndDenial() async throws {
        let source = Source()
        var allowed = false
        let mic = AurumMicCapture(source:source) { $0(allowed) }
        mic.start { _ in XCTFail() }
        XCTAssertEqual(mic.state,.denied)
        XCTAssertEqual(source.starts,0)
        allowed = true
        source.fail = true
        mic.start { _ in XCTFail() }
        XCTAssertEqual(mic.state,.unavailable)
        XCTAssertFalse(source.live)
        source.fail = false
        mic.start { _ in }
        XCTAssertEqual(mic.state,.running)
        mic.stop()
    }

    @MainActor
    func testOldTapAndSlowConsumer() async throws {
        let source = Source()
        let mic = AurumMicCapture(source:source) { $0(true) }
        var result:[Data] = []
        mic.start { _ in XCTFail("frame after stop") }
        let old = try XCTUnwrap(source.send)
        old(Data([99]))
        mic.stop()
        mic.start { result.append($0) }
        old(Data([88]))
        for n in 0..<12 { source.send?(Data([UInt8(n)])) }
        for _ in 0..<50 {
            if result.count == 3 { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTAssertEqual(result,[Data([9]),Data([10]),Data([11])])
        mic.stop()
    }

    @MainActor
    func testRouteRestartAndStopDuringChange() async throws {
        let source = Source()
        let mic = AurumMicCapture(source:source) { $0(true) }
        mic.debounce = .milliseconds(25)
        mic.start { _ in XCTFail("stale route frame") }
        let change = try XCTUnwrap(source.change)
        let old = try XCTUnwrap(source.send)
        change()
        XCTAssertFalse(source.live)
        for _ in 0..<50 {
            if source.starts == 2 { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTAssertEqual(source.starts,2)
        XCTAssertTrue(source.live)
        old(Data([1]))
        change()
        XCTAssertTrue(source.live)
        try XCTUnwrap(source.change)()
        mic.stop()
        try await Task.sleep(for:.milliseconds(80))
        XCTAssertFalse(source.live)
        XCTAssertEqual(source.starts,2)
    }

    @MainActor
    func testRouteFlappingIsBounded() async throws {
        let source = Source()
        let mic = AurumMicCapture(source:source) { $0(true) }
        mic.debounce = .milliseconds(1)
        mic.start { _ in }
        for n in 1...3 {
            try XCTUnwrap(source.change)()
            for _ in 0..<50 {
                if source.starts == n+1 { break }
                try await Task.sleep(for:.milliseconds(10))
            }
            XCTAssertEqual(source.starts,n+1)
        }
        try XCTUnwrap(source.change)()
        XCTAssertEqual(mic.state,.unavailable)
        XCTAssertFalse(source.live)
        mic.start { _ in }
        XCTAssertEqual(mic.state,.running)
        mic.stop()
    }

    func testVariableRateAndPitch() throws {
        for hz in [8000,16000,32000,44100,48000,96000] {
            let rate = Double(hz)
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate:rate,channels:1))
            let framer = try XCTUnwrap(CallPCMFramer(format:format))
            let samples = hz * 5
            var frames = 0
            var crossings = 0
            var last: Int16 = 0
            var packets = 0
            while frames < samples {
                let length = min([123,1024,557,999][frames % 4],samples-frames)
                let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:UInt32(length)))
                buf.frameLength = UInt32(length)
                for i in 0..<length {
                    buf.floatChannelData![0][i] = Float(0.4 * sin(2 * .pi * 440 * Double(i+frames) / rate))
                }
                framer.convert(buf) { packet in
                    XCTAssertEqual(packet.count,640)
                    packets += 1
                    packet.withUnsafeBytes { raw in
                        for value in raw.bindMemory(to:Int16.self) {
                            if last <= 0 && value > 0 { crossings += 1 }
                            last = value
                        }
                    }
                }
                frames += length
            }
            // Any partial final 20 ms packet is intentionally not sent at hangup.
            XCTAssertTrue((249...250).contains(packets), "\(hz) Hz: \(packets) packets")
            XCTAssertEqual(Double(crossings) * 50 / max(1, Double(packets)),440,accuracy:1)
            print("PCM_TEST hz=\(hz) packets=\(packets) rising=\(crossings)")
        }
    }

    @MainActor
    func testMutedReconnectDoesNotSendKeepalives() async throws {
        guard ProcessInfo.processInfo.environment["AURUM_CONTINUUM_LOOPBACK"] == "1" else {
            throw XCTSkip("Needs isolated loopback")
        }
        let call = AurumCallMediaBridge()
        call.setMuted(true)
        await call.start(relationshipId:"rel-audio-fixture",safetyNumber:"test-only")
        try await call.connectPeer(host:"127.0.0.1",port:call.listeningPort)
        try await Task.sleep(for:.milliseconds(250))
        XCTAssertTrue(call.isMuted)
        XCTAssertFalse(call.physicalMicActive)
        XCTAssertEqual(call.framesSent,0)
        call.setMuted(false)
        for _ in 0..<50 {
            if call.framesSent > 0 { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTAssertGreaterThan(call.framesSent,0)
        call.setMuted(true)
        let sent = call.framesSent
        try await Task.sleep(for:.milliseconds(250))
        XCTAssertEqual(call.framesSent,sent)
        await call.stop()
        XCTAssertFalse(call.active)
        XCTAssertEqual(call.framesSent,0)
    }
}
