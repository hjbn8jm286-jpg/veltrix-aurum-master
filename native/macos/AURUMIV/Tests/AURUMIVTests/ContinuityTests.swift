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
