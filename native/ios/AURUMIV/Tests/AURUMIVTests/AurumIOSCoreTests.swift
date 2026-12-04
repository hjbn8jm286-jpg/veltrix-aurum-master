import AURUMIV
import Foundation
import XCTest

final class AurumIOSCoreTests: XCTestCase {
    @MainActor
    func testIOSRealRustVodozemacOlmBindingLettersMemoryAndPersistence() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-ios-sim-\(UUID().uuidString)", isDirectory: true)
        let dirA = base.appendingPathComponent("iphone-a", isDirectory: true)
        let dirB = base.appendingPathComponent("iphone-b", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let alice = AppStore(dataDirectory: dirA, passphraseOverride: "iOS-Alice-Key-2026", displayName: "Alice iOS")
        let bob = AppStore(dataDirectory: dirB, passphraseOverride: "iOS-Bob-Key-2026", displayName: "Bob iOS")

        XCTAssertEqual(alice.coreVersion, "0.7.0-unificatio")
        XCTAssertFalse(alice.bound)
        XCTAssertFalse(bob.bound)

        // Real 1:1 unique binding via Rust vodozemac identity bundles
        let bundleA = try alice.exportPublicBundle()
        let bundleB = try bob.exportPublicBundle()
        let bindA = try alice.bindWithPeerBundle(bundleB, initiateOlmSession: true)
        let dom = try XCTUnwrap(bindA["domain_id"] as? String)
        _ = try bob.bindWithPeerBundle(bundleA, domainId: dom, initiateOlmSession: false)

        XCTAssertTrue(alice.bound)
        XCTAssertTrue(bob.bound)
        XCTAssertFalse(alice.safetyNumber.isEmpty)
        XCTAssertEqual(alice.safetyNumber, bob.safetyNumber, "Mutual safety numbers must match exactly")
        XCTAssertTrue(alice.aurumDomainUri.hasPrefix("aurum://"))
        XCTAssertTrue(alice.vmailPrivateAddress.hasSuffix(".aurum.private"))

        // Real vodozemac 0.12 Olm PreKey + Normal bidirectional E2EE message roundtrip
        let env1 = try XCTUnwrap(alice.sendText("iOS Simulator Real vodozemac Olm Message #1"))
        XCTAssertEqual(env1["protocol"] as? String, "aurum-iv/2")
        XCTAssertEqual(env1["olm_msg_type"] as? Int, 0)
        let pt1 = try bob.receiveEncryptedEnvelope(env1)
        XCTAssertEqual(pt1, "iOS Simulator Real vodozemac Olm Message #1")

        let env2 = try XCTUnwrap(bob.sendText("iOS Simulator Reply #2"))
        let pt2 = try alice.receiveEncryptedEnvelope(env2)
        XCTAssertEqual(pt2, "iOS Simulator Reply #2")

        // Real V-Mail Private letter + Memory + 1-year Liber Memoriae lock
        _ = try alice.sendPrivateLetter(subject: "iOS Private Letter", body: "Stored in AES-256-GCM vault")
        alice.publishTextMemory(title: "First Day", body: "Real Rust persisted Memory on iOS Simulator")
        XCTAssertEqual(alice.letters.count, 1)
        XCTAssertEqual(alice.memories.count, 1)
        XCTAssertFalse(alice.bookUnlocked, "1-year Liber Memoriae gate must stay locked before 365 days")

        // Personal export always allowed
        let exportObj = try alice.exportPersonalData()
        XCTAssertEqual((exportObj["unrestricted_personal_export"] as? Bool), true)

        // Close and reopen Alice on the same directory -> proves real AES-256-GCM disk persistence (NOT in-memory!)
        alice.engine?.close()
        let aliceReopened = AppStore(dataDirectory: dirA, passphraseOverride: "iOS-Alice-Key-2026", displayName: "Alice iOS")
        XCTAssertTrue(aliceReopened.bound)
        XCTAssertEqual(aliceReopened.safetyNumber, bob.safetyNumber)
        XCTAssertEqual(aliceReopened.messages.count, 2)
        XCTAssertEqual(aliceReopened.letters.count, 1)
        XCTAssertEqual(aliceReopened.memories.count, 1)
    }
}
