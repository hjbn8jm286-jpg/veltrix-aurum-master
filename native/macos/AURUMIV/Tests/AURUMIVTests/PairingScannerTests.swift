import XCTest
@testable import AURUMCore

final class PairingScannerTests: XCTestCase {
    func testFirstResultOrCancellationEndsScan() {
        let gate = PairingScanGate()
        XCTAssertTrue(gate.isActive)
        XCTAssertTrue(gate.end())
        XCTAssertFalse(gate.isActive)
        XCTAssertFalse(gate.end())
    }

    func testCameraFilter() throws {
        XCTAssertTrue(PairingCard.isCameraCode(try PairingCard.encode("synthetic")))
        XCTAssertFalse(PairingCard.isCameraCode("https://example.invalid/AURUMIV1:"))
        XCTAssertFalse(PairingCard.isCameraCode(""))
    }

    func testCameraLimitCountsUTF8Bytes() {
        let code = "AURUMIV1:" + String(repeating: "a", count: 16375)
        XCTAssertTrue(PairingCard.isCameraCode(code))
        XCTAssertFalse(PairingCard.isCameraCode(String(code.dropLast()) + "é"))
    }
}
