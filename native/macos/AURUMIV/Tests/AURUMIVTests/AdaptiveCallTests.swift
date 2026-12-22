import AVFoundation
import XCTest
@testable import AURUMCore

final class AdaptiveCallTests: XCTestCase {
    func testOpusVoiceBlocks() throws {
        let codec = try XCTUnwrap(CallOpus())
        XCTAssertNil(codec.encode(Data(count:2)))
        XCTAssertNil(codec.decode(Data(count:640)))
        var decoded = 0
        for i in 0..<12 {
            let samples = (0..<320).map { Int16(14000 * sin(Double($0 + i * 320) * 0.1)) }
            let bytes = samples.withUnsafeBytes { Data($0) }
            let packet = try XCTUnwrap(codec.encode(bytes))
            XCTAssertLessThan(packet.count,640)
            if let output = codec.decode(packet) {
                XCTAssertEqual(output.count,640)
                XCTAssertTrue(output.contains { $0 != 0 })
                decoded += 1
            }
        }
        XCTAssertGreaterThanOrEqual(decoded,10)
    }

    @MainActor
    func testExplicitDeviceAddress() async {
        XCTAssertNotNil(DeviceSync.directEndpoint(" 192.168.1.10:45678 "))
        for invalid in ["","name:8080","192.168.1.1:0","10.0.0.1:65536","10.0.0.1:22:8","1.2.3.999:88"] {
            XCTAssertNil(DeviceSync.directEndpoint(invalid))
        }
    }

    func testRelayStartsConservativelyAndRecovers() throws {
        let budget = CallVideoBudget()
        budget.configure(connected:true,screen:false)
        budget.beginRelay()
        let slot = try XCTUnwrap(budget.reserve(screen:false,elapsed:1))
        XCTAssertEqual(slot.height,480)
        XCTAssertEqual(slot.fps,15)
        budget.finish(slot,success:true,elapsed:.milliseconds(10))
        for _ in 0..<10 { budget.observeLink(loss:0,rtt:.milliseconds(40)) }
        XCTAssertEqual(budget.height,1080)
        budget.beginRelay()
        XCTAssertEqual(budget.height,480)
        budget.resetLink()
        XCTAssertEqual(budget.height,1080)
    }

    func testResolutionLadderAndRecovery() throws {
        let budget = CallVideoBudget()
        budget.configure(connected:true,screen:false)
        var image: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil,1920,1080,kCVPixelFormatType_32BGRA,nil,&image),0)
        let encoder = AurumH264Encoder(), decoder = AurumH264Decoder()
        for (index, height) in [1080,720,480,720,1080].enumerated() {
            if index == 1 { budget.observeLink(loss:0,rtt:.milliseconds(300)) }
            if index == 2 { budget.observeLink(loss:0.1,rtt:.milliseconds(300)) }
            if index > 2 {
                for _ in 0..<4 { budget.observeLink(loss:0,rtt:.milliseconds(25)) }
                XCTAssertLessThan(budget.height,height)
                budget.observeLink(loss:0,rtt:.milliseconds(25))
            }
            let slot = try XCTUnwrap(budget.reserve(screen:false,elapsed:1))
            let scaled = try XCTUnwrap(slot.scale(try XCTUnwrap(image)))
            let bytes = try XCTUnwrap(encoder.encode(scaled,time:CMTime(value:Int64(index),timescale:8),framesPerSecond:slot.fps))
            let pixels = try XCTUnwrap(decoder.decode(bytes))
            XCTAssertEqual(CVPixelBufferGetHeight(pixels),height)
            XCTAssertEqual(CVPixelBufferGetWidth(pixels),[1080:1920,720:1280,480:854][height])
            budget.finish(slot,success:true,elapsed:.milliseconds(22))
        }
    }

    @MainActor
    func testProbeLossAndDelayedResponse() async throws {
        let budget = CallVideoBudget()
        budget.configure(connected:true,screen:false)
        let a = CallLink(), b = CallLink()
        for n in 0...100 where n == 0 || n % 10 != 0 { b.count(UInt64(n),kid:5) }
        let query = a.ping(budget:budget)
        let answer = try XCTUnwrap(b.process(query,budget:budget).reply)
        XCTAssertEqual(answer.last,9)
        XCTAssertNil(b.process(query,budget:budget).reply)
        try await Task.sleep(for:.milliseconds(300))
        XCTAssertNotNil(a.process(answer,budget:budget).line)
        XCTAssertEqual(budget.height,480)
        XCTAssertNil(a.process(answer,budget:budget).line)
        XCTAssertNil(a.process(Data(count:640),budget:budget).reply)
    }

    @MainActor
    func testVideoOffShareAndReturnOnLiveCall() async throws {
        let a = AurumCallMediaBridge(), b = AurumCallMediaBridge()
        let id = UUID().uuidString
        a.setMuted(true); b.setMuted(true)
        await a.start(relationshipId:id,safetyNumber:"test")
        await b.start(relationshipId:id,safetyNumber:"test")
        defer { Task { await a.stop(); await b.stop() } }
        for _ in 0..<50 where a.peerEndpoint.isEmpty || b.peerEndpoint.isEmpty {
            try await Task.sleep(for:.milliseconds(50))
        }
        XCTAssertEqual(a.mediaKeyVersion,"v3")
        XCTAssertEqual(b.mediaKeyVersion,"v3")
        let port = a.listeningPort
        let pending = try XCTUnwrap(a.videoBudget.reserve(screen:false,elapsed:1))
        a.setCameraEnabled(false)
        XCTAssertFalse(a.videoBudget.owns(pending))
        XCTAssertFalse(a.shouldEncodeCameraFrames)
        a.setScreenShareActive(true)
        XCTAssertFalse(a.shouldEncodeCameraFrames)
        let bytes = try AurumScreenCapture.encodeSyntheticFrame(width:640,height:360)
        a.sendEncodedVideoFrame(bytes)
        for _ in 0..<80 where b.remotePreviewImage == nil || a.qualityLine.isEmpty {
            try await Task.sleep(for:.milliseconds(50))
        }
        XCTAssertEqual(b.remotePreviewImage?.width,640)
        XCTAssertFalse(a.qualityLine.isEmpty)
        a.setScreenShareActive(false)
        XCTAssertFalse(a.shouldEncodeCameraFrames)
        a.setCameraEnabled(true)
        XCTAssertTrue(a.shouldEncodeCameraFrames)
        XCTAssertTrue(a.isMuted)
        XCTAssertEqual(a.listeningPort,port)
        XCTAssertFalse(a.peerEndpoint.isEmpty)
        await a.stop()
        XCTAssertTrue(a.qualityLine.isEmpty)
        XCTAssertFalse(a.shouldEncodeCameraFrames)
    }
}
