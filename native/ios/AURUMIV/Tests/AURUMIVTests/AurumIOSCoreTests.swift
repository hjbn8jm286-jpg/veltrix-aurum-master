@testable import AURUMIV
import Foundation
import XCTest

final class AurumIOSCoreTests: XCTestCase {
    @MainActor
    func testCameraPayloadStillRequiresPairingValidation() throws {
        let raw = #"{"protocol":"aurum-iv/2","v_id":"alice","one_time_key":{}}"#
        let code = try PairingCard.encode(raw)
        XCTAssertTrue(PairingCard.isCameraCode(code))
        XCTAssertNotNil(PairingCard.qr(code))
        XCTAssertEqual(try PairingCard(code, own:"bob").identity, "alice")
        XCTAssertThrowsError(try PairingCard(code, own:"alice"))
        XCTAssertFalse(PairingCard.isCameraCode(raw))
        XCTAssertFalse(PairingCard.isCameraCode("https://example.org"))
        XCTAssertFalse(PairingCard.isCameraCode(code + String(repeating:"a",count:16384)))
    }

    @MainActor
    func testProtectedKeyNeverReplacedOnBackgroundFailure() throws {
        var writes = [String]()
        func save(_ data:Data,_ name:String) { writes.append(name) }
        XCTAssertThrowsError(try AppStore.resolveVaultKey(for:.vita,existing:false,
            read:{ _ in throw URLError(.userAuthenticationRequired) },insert:save))
        XCTAssertThrowsError(try AppStore.resolveVaultKey(for:.vita,existing:true,read:{_ in nil},insert:save))
        XCTAssertThrowsError(try AppStore.resolveVaultKey(for:.vita,existing:true,read:{_ in Data()},insert:save))
        XCTAssertTrue(writes.isEmpty)
        let original = UUID().uuidString
        let restored = try AppStore.resolveVaultKey(for:.vita,existing:true,
            read:{ $0 == "aurum-vault-passphrase" ? Data(original.utf8) : nil },insert:save)
        XCTAssertEqual(restored,original)
        XCTAssertEqual(writes,["aurum-vault-passphrase.vita"])
        XCTAssertThrowsError(try AppStore.resolveVaultKey(for:.opera,existing:false,read:{_ in nil},
            insert:{ _,_ in throw URLError(.cannotWriteToFile) }))
    }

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
        alice.enterProductMode(.vita)
        bob.enterProductMode(.vita)

        XCTAssertEqual(alice.coreVersion, IOSRustEngine.abiVersion)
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
        aliceReopened.enterProductMode(.vita)
        XCTAssertTrue(aliceReopened.bound)
        XCTAssertEqual(aliceReopened.safetyNumber, bob.safetyNumber)
        XCTAssertEqual(aliceReopened.messages.count, 2)
        XCTAssertEqual(aliceReopened.letters.count, 1)
        XCTAssertEqual(aliceReopened.memories.count, 1)
    }

    @MainActor
    func testIOSOperaFiveTabSealedWorkspaceParity() throws {
        XCTAssertEqual(AurumOperaTab.allCases.count, 5)
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-ios-opera-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let store = AppStore(dataDirectory: base, passphraseOverride: "iOS-Opera-Seal-2026", displayName: "Opera iPad")
        store.enterProductMode(.vita)
        store.addOperaWork(body: "must-not-land-in-vita")
        XCTAssertTrue(store.operaWorks.isEmpty)

        store.enterProductMode(.opera)
        XCTAssertEqual(store.productMode, .opera)
        XCTAssertEqual(store.selectedOperaTab, .work)
        XCTAssertNotNil(store.operaStore)
        store.addOperaWork(body: "opera-work-1", kind: "work")
        store.addOperaDoc(title: "Spec", body: "sealed doc")
        store.addOperaTask(title: "Ship five tabs")
        XCTAssertEqual(store.operaWorks.count, 1)
        XCTAssertEqual(store.operaDocs.count, 1)
        XCTAssertEqual(store.operaTasks.count, 1)
        XCTAssertEqual(store.operaMeta["sealed"], "aes-256-gcm")
        XCTAssertEqual(store.operaMeta["prisma"], "0")

        let sealedWorks = base
            .appendingPathComponent("modes/opera/opera_workspace/works.sealed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sealedWorks.path))

        store.returnToModeChooser()
        XCTAssertTrue(store.operaWorks.isEmpty)
        store.enterProductMode(.opera)
        XCTAssertEqual(store.operaWorks.count, 1)
        XCTAssertEqual(store.operaWorks.first?.body, "opera-work-1")
        XCTAssertEqual(store.operaDocs.first?.title, "Spec")
        XCTAssertEqual(store.operaTasks.first?.title, "Ship five tabs")
    }

    @MainActor
    func testIOSConstellationAndTimeCapsuleParity() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-ios-constellation-\(UUID().uuidString)", isDirectory: true)
        let dirA = base.appendingPathComponent("a", isDirectory: true)
        let dirB = base.appendingPathComponent("b", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let alice = AppStore(dataDirectory: dirA, passphraseOverride: "iOS-Const-A-2026", displayName: "Alice")
        let bob = AppStore(dataDirectory: dirB, passphraseOverride: "iOS-Const-B-2026", displayName: "Bob")
        alice.enterProductMode(.vita)
        bob.enterProductMode(.vita)
        let bundleA = try alice.exportPublicBundle()
        let bundleB = try bob.exportPublicBundle()
        let bindA = try alice.bindWithPeerBundle(bundleB, initiateOlmSession: true)
        let dom = try XCTUnwrap(bindA["domain_id"] as? String)
        _ = try bob.bindWithPeerBundle(bundleA, domainId: dom, initiateOlmSession: false)

        alice.publishTextMemory(title: "Star Walk", body: "night harbor")
        if let mem = alice.memories.first {
            alice.toggleMemoryStar(mem)
        }
        try alice.reloadFromRustCore()
        XCTAssertFalse(alice.localVid.isEmpty)
        XCTAssertFalse(alice.peerVid.isEmpty)
        XCTAssertFalse(alice.relationshipId.isEmpty)
        let map = alice.currentConstellation()
        XCTAssertTrue(map.bound)
        XCTAssertTrue(map.catalogCode.hasPrefix("AIV-"))
        // Determinism: same seed inputs → same catalog (Mac/iOS seed-compatible).
        let again = AurumConstellation.build(
            relationshipId: alice.relationshipId,
            localVid: alice.peerVid,
            peerVid: alice.localVid,
            localDisplayName: "X",
            peerDisplayName: "Y",
            starred: []
        )
        XCTAssertEqual(map.catalogCode, again.catalogCode)

        XCTAssertTrue(
            alice.createTimeCapsule(
                title: "Future Note",
                message: "SECRET_CAPSULE",
                unlockAt: Date().addingTimeInterval(86400 * 400)
            )
        )
        XCTAssertEqual(alice.timeCapsules.count, 1)
        let gate = alice.timeCapsules[0].gated()
        XCTAssertFalse(gate.unlocked)
        XCTAssertNil(gate.visibleMessage)
        XCTAssertTrue(alice.letters.contains { $0.stationery == "time_capsule" && $0.locked })
    }

    @MainActor
    func testIOSScreenCaptureSyntheticH264AndSFrameSeal() throws {
        let packet = try AurumScreenCapture.encodeSyntheticFrame(width: 640, height: 360)
        XCTAssertGreaterThan(packet.count, 32)
        XCTAssertTrue(
            packet.starts(with: Data("SLV1".utf8)),
            "iOS screen share encode must produce SLV1 H.264 payload"
        )

        let key = Data(repeating: 0x42, count: 32)
        let sealed = try AurumSFrameLite.seal(baseKey: key, kid: 1, ctr: 3, payload: packet)
        XCTAssertGreaterThan(sealed.count, packet.count)
        let opened = try AurumSFrameLite.open(baseKey: key, packet: sealed)
        XCTAssertEqual(opened, packet)

        let uplink = AurumScreenShareUplink.shared
        uplink.configure(host: "127.0.0.1", port: 49111, baseKey: key)
        XCTAssertTrue(uplink.configured)
        uplink.clear()
        XCTAssertFalse(uplink.configured)
    }

    @MainActor
    func testIOSQuietPrefsPersistInRustVault() throws {
        XCTAssertEqual(AurumIOSQuietHours.normalizedClock("22:00"), "22:00")
        XCTAssertEqual(AurumIOSQuietHours.normalizedClock("7:5"), "07:05")
        XCTAssertNil(AurumIOSQuietHours.normalizedClock("25:00"))

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-ios-quiet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AppStore(dataDirectory: dir, passphraseOverride: "iOS-Quiet-Key-2026", displayName: "Quiet")
        store.enterProductMode(.vita)
        store.persistQuiet(quietMode: false, readReceipts: true, quietHoursEnabled: true, quietHoursStart: "22:00", quietHoursEnd: "07:30")
        XCTAssertNil(store.lastError)
        XCTAssertFalse(store.quietMode)
        XCTAssertTrue(store.readReceiptsEnabled)
        XCTAssertTrue(store.quietHours.enabled)
        XCTAssertEqual(store.quietHours.start, "22:00")
        XCTAssertEqual(store.quietHours.end, "07:30")
        store.persistQuiet(quietHoursEnabled: true, quietHoursStart: "99:99", quietHoursEnd: "07:30")
        XCTAssertNotNil(store.lastError)
    }
}
