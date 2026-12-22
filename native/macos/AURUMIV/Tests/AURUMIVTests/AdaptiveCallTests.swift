import AVFoundation
import XCTest
@testable import AURUMCore

final class AdaptiveCallTests: XCTestCase {
    func testCongestionDoesNotStarveVoiceOrDiscardEveryBackup() {
        var budget = BackupBudget()
        let now = ContinuousClock.now
        XCTAssertFalse(budget.take(5121,video:true,congested:true,now:now))
        XCTAssertTrue(budget.take(5120,video:true,congested:true,now:now))
        XCTAssertTrue(budget.take(1024,video:false,congested:true,now:now))
        XCTAssertFalse(budget.take(777,video:true,congested:true,now:now + .milliseconds(100)))
        XCTAssertTrue(budget.take(776,video:true,congested:true,now:now + .milliseconds(100)))
    }

    func testRegionalFailoverAndHysteresis() {
        XCTAssertNil(RegionScore.choose([nil,nil],current:0))
        XCTAssertEqual(RegionScore.choose([0.09,0.13],current:1),1)
        XCTAssertEqual(RegionScore.choose([0.06,0.13],current:1),0)
        XCTAssertEqual(RegionScore.choose([nil,0.6],current:0),1)
        var first = RegionScore(), second = RegionScore()
        first.sample(0.09)
        second.sample(0.12)
        first.sample(nil)
        XCTAssertEqual(RegionScore.choose([first.cost,second.cost],current:0),1)
        for _ in 0..<40 { first.sample(0.09) }
        XCTAssertLessThan(first.cost,second.cost)
        first.sample(0.6)
        XCTAssertGreaterThan(first.cost,second.cost)
    }

    func testFinalICEAttemptReopensCandidatesUnlessRelayForced() {
        for n in 0...2 {
            XCTAssertTrue(RTCRecovery.relayOnly(attempt:n,forced:true))
            XCTAssertEqual(RTCRecovery.relayOnly(attempt:n,forced:false),n == 1)
        }
        let t = ContinuousClock.now
        var r = RTCRecovery()
        XCTAssertFalse(r.slowTCPRetry(attempt:1,forced:false,rtt:0.65,at:t))
        XCTAssertFalse(r.slowTCPRetry(attempt:1,forced:false,rtt:0.09,at:t + .seconds(5)))
        XCTAssertFalse(r.slowTCPRetry(attempt:1,forced:false,rtt:0.7,at:t + .seconds(7)))
        XCTAssertTrue(r.slowTCPRetry(attempt:1,forced:false,rtt:0.7,at:t + .seconds(13)))
        XCTAssertFalse(r.slowTCPRetry(attempt:2,forced:false,rtt:0.7,at:t + .seconds(14)))
        XCTAssertFalse(r.slowTCPRetry(attempt:1,forced:true,rtt:0.7,at:t + .seconds(30)))
    }

    func testResumePausesAreBoundedByWholeOutageWindow() {
        XCTAssertEqual(CallResumeWindow.pause(1),.milliseconds(250))
        XCTAssertEqual(CallResumeWindow.pause(100),.milliseconds(1500))
        XCTAssertGreaterThan(CallResumeWindow.limit,.seconds(14))
        XCTAssertLessThan(CallResumeWindow.limit,.seconds(30))
    }

    func testNewCameraClockDoesNotStallOnOldTimestamp() {
        XCTAssertTrue(CallCameraTiming.elapsed(0.04, after:987).isInfinite)
        XCTAssertTrue(CallCameraTiming.elapsed(0.01, after:0).isInfinite)
        XCTAssertEqual(CallCameraTiming.elapsed(9.04,after:9),0.04,accuracy:0.0001)
    }

    func testRouteRefreshSurvivesOutstandingFrameAndIsCoalesced() throws {
        let budget = CallVideoBudget()
        budget.configure(connected:true,screen:false)
        let first = try XCTUnwrap(budget.reserve(screen:false,elapsed:1))
        XCTAssertTrue(first.forceKeyFrame)
        budget.requestRefresh()
        XCTAssertNil(budget.reserve(screen:false,elapsed:1))
        budget.finish(first,success:true,elapsed:.milliseconds(8))
        let next = try XCTUnwrap(budget.reserve(screen:false,elapsed:1))
        XCTAssertFalse(next.forceKeyFrame)
        budget.finish(next,success:true,elapsed:.milliseconds(8))
        Thread.sleep(forTimeInterval:0.26)
        let refresh = try XCTUnwrap(budget.reserve(screen:false,elapsed:1))
        XCTAssertTrue(refresh.forceKeyFrame)
        budget.finish(refresh,success:true,elapsed:.milliseconds(8))
        XCTAssertFalse(try XCTUnwrap(budget.reserve(screen:false,elapsed:1)).forceKeyFrame)
    }

    func testFreshDecoderCanStartAtRequestedRefresh() throws {
        var source: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil,1280,720,kCVPixelFormatType_32BGRA,nil,&source),0)
        let input = try XCTUnwrap(source)
        let encoder = AurumH264Encoder()
        for i in 0...5 {
            let data = try XCTUnwrap(encoder.encode(input,time:CMTime(value:Int64(i),timescale:30),
                bitRateLimit:i < 2 ? 800_000 : 640_000,forceKeyFrame:i == 5))
            if i == 5 {
                let fresh = AurumH264Decoder()
                let decoded = try XCTUnwrap(fresh.decode(data))
                XCTAssertEqual(CVPixelBufferGetWidth(decoded),1280)
            }
        }
    }

    func testRapidClimbRequiresCleanDatagramFeedback() {
        let b = CallVideoBudget()
        b.configure(connected:true,screen:false)
        b.beginRelay(rtc:true)
        XCTAssertEqual(b.probeInterval,.milliseconds(550))
        for height in [480,480,720,720,720,1080] {
            b.observeLink(loss:0,rtt:.milliseconds(45))
            XCTAssertEqual(b.height,height)
        }
        XCTAssertEqual(b.probeInterval,.seconds(1))
        b.resetBaseline()
        XCTAssertEqual(b.height,1080)
        b.observeLink(loss:0.15,rtt:.milliseconds(60))
        XCTAssertEqual(b.height,480)
        XCTAssertEqual(b.probeInterval,.seconds(1))
        for _ in 0..<3 { b.observeLink(loss:0,rtt:.milliseconds(40)) }
        XCTAssertEqual(b.height,480)
        for _ in 0..<5 { b.observeLink(loss:0,rtt:.milliseconds(40)) }
        XCTAssertEqual(b.height,1080)
    }

    func testSlowOrLossyPathAndRouteChangeDoNotSkipRamp() {
        let b = CallVideoBudget()
        b.configure(connected:true,screen:false)
        for (rtc,delay,loss) in [(false,30,0.0),(true,220,0.0),(true,30,0.01)] {
            b.beginRelay(rtc:rtc)
            for _ in 0..<3 { b.observeLink(loss:loss,rtt:.milliseconds(delay)) }
            XCTAssertEqual(b.height,480)
        }
        b.beginRelay(rtc:true)
        for _ in 0..<2 { b.observeLink(loss:0,rtt:.milliseconds(30)) }
        b.resetBaseline()
        b.observeLink(loss:0,rtt:.milliseconds(30))
        XCTAssertEqual(b.height,480)
    }

    func testRelayCongestionAndRecovery() throws {
        let b = CallVideoBudget()
        b.configure(connected:true,screen:false)
        b.beginRelay(rtc:true)
        for _ in 0..<6 { b.observeLink(loss:0.12,rtt:.milliseconds(210)) }
        XCTAssertFalse(b.fullVideoBackup)
        let low = try XCTUnwrap(b.reserve(screen:false,elapsed:1))
        XCTAssertEqual(low.bitRateLimit,320_000)
        b.finish(low,success:true,elapsed:.milliseconds(8))
        for _ in 0..<16 { b.observeLink(loss:0,rtt:.milliseconds(95)) }
        XCTAssertTrue(b.fullVideoBackup)
        let high = try XCTUnwrap(b.reserve(screen:false,elapsed:1))
        XCTAssertEqual(high.height,1080)
        XCTAssertEqual(high.bitRateLimit,1_600_000)
    }

    func testLegacyAndRegionalGrant() throws {
        let base = #"{"id":"a","user":"u","password":"p","host":"home.test","offer":true"#
        let legacy = try JSONDecoder().decode(IceGrant.self,from:Data((base+"}").utf8))
        XCTAssertNil(legacy.edges)
        let extra = #","edges":[{"host":"region.test","ticket":"t"}]}"#
        let updated = try JSONDecoder().decode(IceGrant.self,from:Data((base+extra).utf8))
        XCTAssertEqual(updated.edges?.first?.host,"region.test")
    }

    func testIceGenerationCompatibility() throws {
        let old = Data(#"{"kind":"answer","value":"test"}"#.utf8)
        let message = try JSONDecoder().decode(IceMessage.self,from:old)
        XCTAssertNil(message.attempt)
        let next = IceMessage(kind:"candidate",value:"test",index:0,attempt:2)
        let copy = try JSONDecoder().decode(IceMessage.self,from:JSONEncoder().encode(next))
        XCTAssertEqual(copy.attempt,2)
        XCTAssertEqual(copy.index,0)
    }

    func testRelayBudgetSurvivesCameraRestart() throws {
        let budget = CallVideoBudget()
        budget.beginRelay()
        budget.configure(connected:false,screen:false)
        budget.configure(connected:true,screen:false)
        let slot = try XCTUnwrap(budget.reserve(screen:false,elapsed:1))
        XCTAssertEqual(slot.height,480)
        XCTAssertEqual(slot.bitRateLimit,420_000)
        budget.finish(slot,success:true,elapsed:.milliseconds(5))
        budget.resetLink()
        let direct = try XCTUnwrap(budget.reserve(screen:false,elapsed:1))
        XCTAssertNil(direct.bitRateLimit)
    }

    func testRelayDistinguishesQueueDelayFromDistance() {
        let budget = CallVideoBudget()
        budget.configure(connected:true,screen:false)
        budget.beginRelay(rtc:true)
        for _ in 0..<10 {budget.observeLink(loss:0,rtt:.milliseconds(640))}
        XCTAssertEqual(budget.height,1080)
        budget.observeLink(loss:0,rtt:.milliseconds(865))
        XCTAssertEqual(budget.height,720)
        budget.observeLink(loss:0.10,rtt:.milliseconds(650))
        XCTAssertEqual(budget.height,480)
        budget.beginRelay()
        for _ in 0..<10 {budget.observeLink(loss:0,rtt:.milliseconds(640))}
        XCTAssertEqual(budget.height,480)
    }

    @MainActor
    func testOutOfOrderDeliveryDoesNotInflateLoss() async throws {
        let link = CallLink(), other = CallLink(), budget = CallVideoBudget()
        for n:UInt64 in [0,3,1,1,2,5,4] { link.count(n,kid:8) }
        let response = try XCTUnwrap(link.process(other.ping(budget:budget),budget:budget).reply)
        XCTAssertEqual(response.last,0)
    }

    func testTwentyFourFPSOnThirtyHzCamera() {
        let budget = CallVideoBudget()
        budget.configure(connected:true,screen:false)
        budget.observeLink(loss:0.04,rtt:.milliseconds(50))
        var count = 0, last = 0
        for n in 1...300 {
            if let slot = budget.reserve(screen:false,elapsed:Double(n-last)/30) {
                last = n
                count += 1
                budget.finish(slot,success:true,elapsed:.milliseconds(10))
            }
        }
        XCTAssertEqual(count,240)
    }

    func testStallAndProbeRecovery() {
        var health = RTCRecovery()
        let start = ContinuousClock.now
        XCTAssertFalse(health.stall(at:start))
        XCTAssertTrue(health.stall(at:start + .seconds(4)))
        XCTAssertFalse(health.stall(at:start + .seconds(40)))
        for id:UInt8 in [2,3,4,5,6,7,8,10,11] {
            XCTAssertFalse(health.accept(id,rtt:.milliseconds(400),relayed:true))
        }
        XCTAssertFalse(health.accept(12,rtt:.milliseconds(1300),relayed:true))
        for id:UInt8 in [252,253,254,255,0,1,2] {
            XCTAssertFalse(health.accept(id,rtt:.milliseconds(400),relayed:true))
        }
        XCTAssertTrue(health.accept(3,rtt:.milliseconds(400),relayed:true))
    }

    func testBackupBudgetReservesVoiceAndLimitsBursts() {
        var budget = BackupBudget()
        let now = ContinuousClock.now
        XCTAssertFalse(budget.take(16384,video:true,now:now))
        XCTAssertTrue(budget.take(15360,video:true,now:now))
        XCTAssertFalse(budget.take(1,video:true,now:now))
        XCTAssertTrue(budget.take(1024,video:false,now:now))
        XCTAssertFalse(budget.take(1,video:false,now:now))
        XCTAssertTrue(budget.take(4800,video:false,now:now + .milliseconds(100)))
        XCTAssertFalse(budget.take(1,video:false,now:now + .milliseconds(100)))
        XCTAssertFalse(budget.take(16385,video:false,now:now + .seconds(10)))
    }

    func testAuthenticatedRecordWindowIsBounded() {
        var seen = RecentRecords()
        let first = Data([0])
        XCTAssertFalse(seen.contains(first))
        seen.remember(first)
        for _ in 0..<200 { seen.remember(first) }
        for n in 1..<192 { seen.remember(Data([UInt8(n)])) }
        XCTAssertTrue(seen.contains(first))
        seen.remember(Data([192]))
        XCTAssertFalse(seen.contains(first))
        XCTAssertTrue(seen.contains(Data([1])))
        let big = Data(count:16385)
        seen.remember(big)
        XCTAssertFalse(seen.contains(big))
    }

    func testDatagramReassemblyAndExpiry() throws {
        let payload = Data((0..<3101).map { UInt8(truncatingIfNeeded:$0) })
        let pieces = RelayFragments.split(payload,id:17)
        XCTAssertEqual(pieces.count,3)
        var reader = RelayFragments()
        let now = ContinuousClock.now
        XCTAssertNil(reader.accept(pieces[2],at:now))
        XCTAssertNil(reader.accept(pieces[2],at:now))
        XCTAssertNil(reader.accept(pieces[1],at:now))
        XCTAssertEqual(reader.accept(pieces[0],at:now),payload)
        XCTAssertNil(reader.accept(pieces[0],at:now))
        XCTAssertNil(reader.accept(pieces[2],at:now + .milliseconds(300)))
        XCTAssertNil(reader.accept(pieces[1],at:now + .milliseconds(301)))
        XCTAssertNil(reader.accept(Data([2,0,0,0,1,0,0,1])))
        XCTAssertTrue(RelayFragments.split(Data(count:192001),id:2).isEmpty)
        let single = try XCTUnwrap(RelayFragments.split(Data([7]),id:3).first)
        XCTAssertEqual(reader.accept(single),Data([7]))
    }

    func testDatagramWindowBounds() {
        var window = DatagramWindow()
        XCTAssertFalse(window.accept(0))
        XCTAssertTrue(window.accept(200))
        XCTAssertTrue(window.accept(73))
        XCTAssertFalse(window.accept(72))
        XCTAssertFalse(window.accept(73))
        for n:UInt64 in 201...510 { XCTAssertTrue(window.accept(n)) }
        XCTAssertFalse(window.accept(200))
        XCTAssertFalse(window.accept(509))
    }

    func testHealthyRelayRequiresSustainedPreferenceAndFailureIsImmediate() {
        var choice = CallRouteHold()
        let start = ContinuousClock.now
        func select(_ winner:Bool, _ ms:Int, current:Bool = false, both:Bool = true, forced:Bool = false) -> Bool {
            choice.select(udp:winner,currentUDP:current,bothAvailable:both,forced:forced,
                          now:start.advanced(by:.milliseconds(ms)))
        }
        XCTAssertFalse(select(true,0))
        XCTAssertFalse(select(false,600))
        XCTAssertFalse(select(true,1300))
        XCTAssertFalse(select(true,2500))
        XCTAssertTrue(select(true,2550))
        XCTAssertTrue(select(false,2800,current:true))
        XCTAssertFalse(select(false,2810,current:true,both:false))
        XCTAssertTrue(select(true,2820,forced:true))
        XCTAssertTrue(select(true,2830,both:false))
    }

    func testResumePreservesHealthyRoutesAndRetryLimit() {
        func restart(_ attempt:Int, supported:Bool = true, available:Bool = true, paused:Bool = false) -> Bool {
            RTCRecovery.shouldRestartAfterReconnect(attempt:attempt, supported:supported,
                available:available, paused:paused)
        }
        XCTAssertFalse(restart(0))
        XCTAssertTrue(restart(0, available:false))
        XCTAssertTrue(restart(1, paused:true))
        XCTAssertFalse(restart(2, paused:true))
        XCTAssertFalse(restart(0, supported:false, available:false))
    }

    func testRelayHysteresis() {
        func pick(_ current:Bool,_ udp:Double,_ rtc:Double) -> Bool {
            RelayChoice.useDatagrams(usable:true,preferred:false,current:current,rtcActive:true,udp:udp,rtc:rtc)
        }
        XCTAssertTrue(pick(false,0.4,0.8))
        XCTAssertFalse(pick(true,0.8,0.4))
        XCTAssertTrue(pick(true,0.45,0.4))
        XCTAssertFalse(pick(false,0.4,0.45))
        XCTAssertFalse(RelayChoice.useDatagrams(usable:false,preferred:true,current:true,
            rtcActive:false,udp:0.3,rtc:nil))
    }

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
        XCTAssertEqual(slot.bitRateLimit,420_000)
        budget.finish(slot,success:true,elapsed:.milliseconds(10))
        for _ in 0..<10 { budget.observeLink(loss:0,rtt:.milliseconds(40)) }
        XCTAssertEqual(budget.height,1080)
        let high = try XCTUnwrap(budget.reserve(screen:false,elapsed:1))
        XCTAssertEqual(high.bitRateLimit,1_600_000)
        budget.finish(high,success:true,elapsed:.milliseconds(10))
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
