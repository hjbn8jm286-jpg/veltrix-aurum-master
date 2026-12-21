import CryptoKit
import Foundation
import XCTest
@testable import AURUMCore

final class DirectionalCallTests: XCTestCase {
    @MainActor
    func testDirectionalKeysAndReflection() async throws {
        let alice = Curve25519.KeyAgreement.PrivateKey()
        let bob = Curve25519.KeyAgreement.PrivateKey()
        let a = alice.publicKey.rawRepresentation
        let b = bob.publicKey.rawRepresentation
        let left = try AurumCallMediaBridge.deriveEphemeralMaster(relationshipId: "test", safetyNumber: "111",
                                                                 localPrivate: alice, peerPublicRaw: b)
        let right = try AurumCallMediaBridge.deriveEphemeralMaster(relationshipId: "test", safetyNumber: "111",
                                                                  localPrivate: bob, peerPublicRaw: a)
        XCTAssertEqual(left, right)
        let data = Data(repeating: 42, count: 640)
        let oldTx = AurumSFrameCipher(masterSecret: left)
        let oldRx = AurumSFrameCipher(masterSecret: right)
        XCTAssertEqual(try oldTx.seal(payload: data, kind: .audioPCM16),
                       try oldRx.seal(payload: data, kind: .audioPCM16))
        let tx = try AurumCallMediaBridge.directionalCipher(master: left, local: a, peer: b)
        let rx = try AurumCallMediaBridge.directionalCipher(master: right, local: b, peer: a)
        XCTAssertThrowsError(try AurumCallMediaBridge.directionalCipher(master: left, local: a, peer: a))
        for _ in 0..<80 {
            let x = try tx.seal(payload: data, kind: .audioPCM16)
            let y = try rx.seal(payload: data, kind: .audioPCM16)
            let hx = try AurumSFrameCipher.decodeRFC9605Header(x)
            let hy = try AurumSFrameCipher.decodeRFC9605Header(y)
            XCTAssertEqual(hx.counter, hy.counter)
            XCTAssertNotEqual(hx.kid, hy.kid)
            XCTAssertNotEqual(x.dropFirst(hx.headerLength).dropLast(16), y.dropFirst(hy.headerLength).dropLast(16))
            XCTAssertThrowsError(try tx.open(packet: x))
            XCTAssertThrowsError(try rx.open(packet: y))
            XCTAssertEqual(try rx.open(packet: x).payload, data)
            XCTAssertEqual(try tx.open(packet: y).payload, data)
            XCTAssertThrowsError(try rx.open(packet: x))
        }
    }

    func testSealedOfferCapability() throws {
        let key = AurumCallSignalChannel.deriveSignalKey(relationshipId: "test", safetyNumber: "111")
        for enabled in [false, true] {
            let offer = AurumCallSignalChannel.Offer(host: "127.0.0.1", mediaPort: 4000,
                relationshipId: "test", ephemeralPublicB64: Data(count: 32).base64EncodedString(),
                directionalKeys: enabled)
            let packet = try AurumCallSignalChannel.seal(offer: offer, key: key)
            let decoded = try AurumCallSignalChannel.open(packet: packet, key: key, expectedRelationshipId: "test")
            XCTAssertEqual(decoded, offer)
        }
    }

    @MainActor
    func testLocalBridgeNegotiation() async throws {
        let oldMode = ProcessInfo.processInfo.environment["AURUM_CONTINUUM_LOOPBACK"]
        guard setenv("AURUM_CONTINUUM_LOOPBACK", "1", 1) == 0 else { return XCTFail("Loopback unavailable") }
        defer {
            if let oldMode { setenv("AURUM_CONTINUUM_LOOPBACK", oldMode, 1) }
            else { unsetenv("AURUM_CONTINUUM_LOOPBACK") }
        }
        let a = AurumCallMediaBridge()
        let b = AurumCallMediaBridge()
        let rel = UUID().uuidString
        await a.start(relationshipId: rel, safetyNumber: "111")
        await b.start(relationshipId: rel, safetyNumber: "111")
        a.announceDedicatedSignal(lanHost: "127.0.0.1")
        b.announceDedicatedSignal(lanHost: "127.0.0.1")
        for _ in 0..<150 {
            if a.mediaKeyVersion == "v3" && b.mediaKeyVersion == "v3" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(a.mediaKeyVersion, "v3")
        XCTAssertEqual(b.mediaKeyVersion, "v3")
        XCTAssertFalse(a.policy.sframeE2EEVerified)
        XCTAssertFalse(b.policy.sframeE2EEVerified)
        let first = try AurumScreenCapture.encodeSyntheticFrame(width: 320, height: 240)
        let second = try AurumScreenCapture.encodeSyntheticFrame(width: 640, height: 360)
        a.sendEncodedVideoFrame(first)
        b.sendEncodedVideoFrame(second)
        for _ in 0..<150 {
            if a.remotePreviewImage != nil && b.remotePreviewImage != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(a.remotePreviewImage?.width, 640)
        XCTAssertEqual(b.remotePreviewImage?.width, 320)
        await a.stop()
        await b.stop()
    }
}
