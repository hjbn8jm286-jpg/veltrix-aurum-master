import XCTest
@testable import AURUMCore

final class ContinuityTests: XCTestCase {
    func testExtendedHandoverRequiresNegotiationAndRejectsStaleOffers() throws {
        XCTAssertFalse(RTCRecovery.canOffer(2,extended:false))
        XCTAssertTrue(RTCRecovery.canOffer(2,extended:true))
        XCTAssertFalse(RTCRecovery.canOffer(64,extended:true))
        XCTAssertFalse(RTCRecovery.acceptsOffer(4,after:2,extended:false))
        XCTAssertTrue(RTCRecovery.acceptsOffer(4,after:2,extended:true))
        for next in [-1,0,1,2,65,Int.max] {
            XCTAssertFalse(RTCRecovery.acceptsOffer(next,after:2,extended:true))
        }
        let old = try JSONDecoder().decode(IceMessage.self,from:Data(#"{"kind":"offer","value":"sample"}"#.utf8))
        XCTAssertNil(old.extendedRecovery)
        let new = IceMessage(kind:"offer",value:"sample",attempt:4,extendedRecovery:true)
        XCTAssertEqual(try JSONDecoder().decode(IceMessage.self,from:JSONEncoder().encode(new)).extendedRecovery,true)
    }

    func testThirtyHzWithAlternatingCaptureJitter() {
        let b = CallVideoBudget()
        b.configure(connected:true,screen:false)
        var count = 0
        for n in 0..<1800 {
            let delta = 1.0 / 30.0 + (n.isMultiple(of:2) ? -0.004 : 0.004)
            if let slot = b.reserve(screen:false,elapsed:delta) {
                b.finish(slot,success:true,elapsed:.milliseconds(9))
                count += 1
            }
        }
        XCTAssertEqual(count,1800)
    }

    func testSixtyHzDoesNotOverrunBudgetAfterStall() {
        let b = CallVideoBudget()
        b.configure(connected:true,screen:false)
        var sent = 0, last = -20
        for n in 0..<600 {
            if let slot = b.reserve(screen:false,elapsed:Double(n-last)/60) {
                last = n
                sent += 1
                b.finish(slot,success:true,elapsed:.milliseconds(10))
            }
        }
        XCTAssertEqual(sent,300)
    }

    @MainActor
    func testClosingDuringUDPRebindCancelsDelayedStart() async throws {
        let node = try XCTUnwrap(DatagramPath(host:"127.0.0.1",ticket:Data(repeating:0,count:40).base64EncodedString()))
        node.start()
        node.rebind()
        node.stop()
        try await Task.sleep(for:.milliseconds(250))
        XCTAssertFalse(node.usable)
        XCTAssertFalse(node.send(Data([1])))
    }
}

extension ContinuityTests {
    func testDistantProbeDeadlineIsBounded() {
        let nearby = RelayDeadlines(rtt:0.03)
        let distant = RelayDeadlines(rtt:0.85)
        XCTAssertEqual(nearby.silent,.milliseconds(930))
        XCTAssertGreaterThan(distant.silent,.milliseconds(1200))
        XCTAssertGreaterThan(distant.probe,distant.silent)
        XCTAssertEqual(RelayDeadlines(rtt:30).probe,.milliseconds(2400))
        XCTAssertEqual(RelayDeadlines(rtt:.nan).silent,nearby.silent)
    }

    func testDistantSpikeAndSustainedQueue() {
        let b = CallVideoBudget()
        b.configure(connected:true,screen:false)
        b.beginRelay(rtc:true)
        for _ in 0..<10 { b.observeLink(loss:0,rtt:.milliseconds(800)) }
        XCTAssertEqual(b.height,1080)
        b.observeLink(loss:0,rtt:.milliseconds(1080))
        XCTAssertEqual(b.height,1080)
        XCTAssertFalse(b.fullVideoBackup)
        b.observeLink(loss:0,rtt:.milliseconds(1090))
        XCTAssertEqual(b.height,720)
        b.observeLink(loss:0.12,rtt:.milliseconds(810))
        XCTAssertEqual(b.height,480)
    }

    func testRepeatedRouteChangesForgetOldDelay() {
        let b = CallVideoBudget()
        b.configure(connected:true,screen:false)
        b.beginRelay(rtc:true)
        for cycle in 0..<50 {
            b.resetBaseline()
            let delay = cycle.isMultiple(of:2) ? 30 : 850
            for _ in 0..<10 { b.observeLink(loss:0,rtt:.milliseconds(delay)) }
            XCTAssertEqual(b.height,1080)
            b.observeLink(loss:0.10,rtt:.milliseconds(delay))
            XCTAssertEqual(b.height,480)
        }
    }
}

extension ContinuityTests {
    func testStandbyBackoffEndsWhenRelayIsLost() {
        func delay(_ responsive:Bool, _ alternate:Bool, _ extended:Bool = true) -> Duration {
            RTCRecovery.retryDelay(attempt:4, extended:extended, negotiated:true,
                                   responsive:responsive, hasAlternate:alternate)
        }
        XCTAssertEqual(delay(true,true),.seconds(45))
        XCTAssertEqual(delay(false,true),.seconds(20))
        XCTAssertEqual(delay(true,false),.seconds(5))
        XCTAssertEqual(delay(false,false),.seconds(5))
        XCTAssertEqual(delay(true,true,false),.seconds(23))
    }
}

extension ContinuityTests {
    func testShortProbeRequiresBothMissingMediaAndFastSignalingHistory() {
        for (ping, silence, expected) in [(100,1499,4),(100,1500,2),(800,5000,4)] {
            XCTAssertEqual(CallResumeWindow.probeTimeout(previous:.milliseconds(ping),
                mediaIdle:.milliseconds(silence)), .seconds(expected))
        }
        XCTAssertEqual(CallResumeWindow.probeTimeout(previous:nil,mediaIdle:.seconds(10)),.seconds(4))
        XCTAssertEqual(CallResumeWindow.handshakeLimit(1),.seconds(6))
        XCTAssertEqual(CallResumeWindow.handshakeLimit(Int.max),.seconds(14))
        XCTAssertLessThan(CallResumeWindow.handshakeLimit(1) + CallResumeWindow.handshakeLimit(2),
                          CallResumeWindow.limit)
    }
}

extension ContinuityTests {
    func testRelayRepairsOneMissingFragmentInAnyPosition() throws {
        for length in [2161,3240,5213,13003,48*1080] {
            let body = Data((0..<length).map { UInt8(truncatingIfNeeded:$0*13) })
            let parts = RelayFragments.split(body,id:93)
            let parity = try XCTUnwrap(RelayFragments.parity(parts))
            XCTAssertLessThanOrEqual(parity.count+48,1200)
            for index in parts.indices {
                var reader = RelayFragments()
                var sent = parts
                let omitted = sent.remove(at:index)
                sent.insert(parity,at:index.isMultiple(of:2) ? 0 : sent.count)
                sent.append(omitted)
                sent.append(parity)
                XCTAssertEqual(sent.compactMap {reader.accept($0)}, [body])
                XCTAssertEqual(reader.recovered,1)
            }
        }
    }

    func testMalformedOrInsufficientParityCannotCompleteFrame() throws {
        let body = Data(repeating:1,count:3500)
        let parts = RelayFragments.split(body,id:8)
        var reader = RelayFragments()
        let repair = try XCTUnwrap(RelayFragments.parity(parts))
        var invalid = repair
        invalid[7] = 255
        XCTAssertNil(reader.accept(invalid))
        XCTAssertNil(reader.accept(repair.dropLast()))
        XCTAssertNil(reader.accept(parts[1]))
        XCTAssertNil(reader.accept(parts[2]))
        XCTAssertNil(reader.accept(repair))
        XCTAssertNil(reader.accept(repair))
        XCTAssertEqual(reader.recovered,0)
        XCTAssertNil(RelayFragments.parity(Array(parts.prefix(2))))
    }

    func testLongHaulSwitchRequiresConfirmation() {
        var hold = CallRouteHold()
        let start = ContinuousClock.now
        for time in [0,100,349,350] {
            XCTAssertEqual(hold.select(udp:false,currentUDP:true,bothAvailable:true,
                forced:false,largeAdvantage:true,now:start + .milliseconds(time)),time < 350)
        }
    }

    @MainActor func testRefreshRequestsAreBounded() async {
        let link = CallLink()
        link.image()
        let now = ContinuousClock.now
        XCTAssertFalse(link.needsRefresh(failed:false,at:now))
        XCTAssertTrue(link.needsRefresh(failed:false,at:now + .seconds(1)))
        XCTAssertFalse(link.needsRefresh(failed:true,at:now + .milliseconds(1200)))
        XCTAssertTrue(link.needsRefresh(failed:true,at:now + .seconds(3)))
        XCTAssertTrue(link.allowRefresh(at:now))
        XCTAssertFalse(link.allowRefresh(at:now + .milliseconds(100)))
    }
}
