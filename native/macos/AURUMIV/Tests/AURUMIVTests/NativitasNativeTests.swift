import AURUMCore
import CoreMedia
import CoreVideo
import CryptoKit
import Foundation
import XCTest

final class NativitasNativeTests: XCTestCase {
    private var repoRoot: URL {
        var u = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { u.deleteLastPathComponent() }
        return u
    }

    func testZeroWebKitOrWKWebViewInAllNativeSwiftSources() throws {
        let macSrc = repoRoot.appendingPathComponent("native/macos/AURUMIV/Sources")
        let iosSrc = repoRoot.appendingPathComponent("native/ios/AURUMIV/Sources")
        let fm = FileManager.default
        var scannedCount = 0
        for root in [macSrc, iosSrc] {
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) else {
                XCTFail("Missing sources dir \(root.path)")
                continue
            }
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                scannedCount += 1
                let content = try String(contentsOf: fileURL, encoding: .utf8)
                XCTAssertFalse(content.contains("import WebKit"), "WebKit forbidden in \(fileURL.path)")
                XCTAssertFalse(content.contains("WKWebView"), "WKWebView forbidden in \(fileURL.path)")
                XCTAssertFalse(content.contains("LocalWebView"), "LocalWebView forbidden in \(fileURL.path)")
                XCTAssertFalse(content.contains("127.0.0.1:8791"), "localhost HTTP UI forbidden in \(fileURL.path)")
            }
        }
        XCTAssertGreaterThanOrEqual(scannedCount, 14, "Expected native Swift files across macOS and iOS")
    }

    func testFourMainTabsStrictlyEnforced() {
        XCTAssertEqual(AurumMainTab.allCases, [.chat, .letters, .memory, .me])
        XCTAssertEqual(AurumMainTab.allCases.count, 4)
    }

    @MainActor
    func testDualModeVitaOperaVaultIsolationAndChooser() async throws {
        XCTAssertEqual(AurumProductMode.allCases, [.vita, .opera])
        XCTAssertEqual(AurumOperaTab.allCases.count, 5)

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-dual-mode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        // Never ask the user's login keychain for credentials during this test.
        let savedPassphrase = ProcessInfo.processInfo.environment["AURUM_PASSPHRASE"]
        setenv("AURUM_PASSPHRASE", UUID().uuidString, 1)
        defer {
            if let savedPassphrase { setenv("AURUM_PASSPHRASE", savedPassphrase, 1) }
            else { unsetenv("AURUM_PASSPHRASE") }
        }
        setenv("AURUM_DATA_DIR", base.path, 1)
        setenv("AURUM_ZERO_PYTHON", "1", 1)
        defer {
            unsetenv("AURUM_DATA_DIR")
            unsetenv("AURUM_ZERO_PYTHON")
        }

        let store = AurumAppStore(dataDirectory: base)
        store.rememberProductMode = false
        store.needsModeChooser = true
        store.productMode = nil

        await store.enterProductMode(.vita)
        let vitaDir = store.dataDirectory
        XCTAssertTrue(vitaDir.path.contains("/modes/vita"), vitaDir.path)
        XCTAssertEqual(store.productMode, .vita)
        XCTAssertFalse(store.needsModeChooser)

        store.addOperaWork(body: "should-not-persist-in-vita")
        XCTAssertTrue(store.operaWorks.isEmpty, "VITA must not accept OPERA workspace writes")

        await store.enterProductMode(.opera)
        let operaDir = store.dataDirectory
        XCTAssertTrue(operaDir.path.contains("/modes/opera"), operaDir.path)
        XCTAssertNotEqual(vitaDir.path, operaDir.path)
        XCTAssertEqual(store.productMode, .opera)
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(store.identity)
        XCTAssertFalse(store.ipc.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: operaDir.appendingPathComponent("aurum_rust_state.enc").path))
        XCTAssertTrue(store.messages.isEmpty, "VITA messages must be wiped on OPERA enter")

        store.addOperaWork(body: "opera-only")
        XCTAssertEqual(store.operaWorks.count, 1)

        let probe = store.probeCrossModeIsolation()
        XCTAssertTrue(probe.ok, probe.detail)

        store.returnToModeChooser()
        XCTAssertTrue(store.needsModeChooser)
        XCTAssertNil(store.productMode)
        XCTAssertTrue(store.operaWorks.isEmpty)
    }

    func testDedicatedCallSignalSealOpenRoundtrip() throws {
        let rel = "rel-test-\(UUID().uuidString)"
        let safety = "AABBCCDDEEFF00112233445566778899AABBCCDDEEFF001122334455"
        let key = AurumCallSignalChannel.deriveSignalKey(relationshipId: rel, safetyNumber: safety)
        let offer = AurumCallSignalChannel.Offer(
            host: "192.168.1.42",
            mediaPort: 50123,
            relationshipId: rel,
            verified: false
        )
        let packet = try AurumCallSignalChannel.seal(offer: offer, key: key)
        XCTAssertTrue(packet.starts(with: AurumCallSignalChannel.magic))
        let opened = try XCTUnwrap(
            AurumCallSignalChannel.open(packet: packet, key: key, expectedRelationshipId: rel)
        )
        XCTAssertEqual(opened.host, "192.168.1.42")
        XCTAssertEqual(opened.mediaPort, 50123)
        XCTAssertEqual(opened.relationshipId, rel)
        XCTAssertEqual(opened.sframe, "RFC-9605-0x0005")
        XCTAssertFalse(opened.verified)

        let wrongKey = AurumCallSignalChannel.deriveSignalKey(relationshipId: rel, safetyNumber: "wrong")
        XCTAssertThrowsError(
            try AurumCallSignalChannel.open(packet: packet, key: wrongKey, expectedRelationshipId: rel)
        )
        let foreign = try AurumCallSignalChannel.open(
            packet: packet,
            key: key,
            expectedRelationshipId: "other-rel"
        )
        XCTAssertNil(foreign)
        XCTAssertNil(opened.ephemeralPublicB64)
    }

    @MainActor
    func testPerCallMediaKeyAgreesAndIsNotTheSafetyNumberKey() throws {
        let rel = "rel-v2"
        let safety = "SAFETY-NUMBER"
        let alice = Curve25519.KeyAgreement.PrivateKey()
        let bob = Curve25519.KeyAgreement.PrivateKey()
        let aliceView = try AurumCallMediaBridge.deriveEphemeralMaster(
            relationshipId: rel,
            safetyNumber: safety,
            localPrivate: alice,
            peerPublicRaw: bob.publicKey.rawRepresentation
        )
        let bobView = try AurumCallMediaBridge.deriveEphemeralMaster(
            relationshipId: rel,
            safetyNumber: safety,
            localPrivate: bob,
            peerPublicRaw: alice.publicKey.rawRepresentation
        )
        XCTAssertEqual(aliceView, bobView)
        XCTAssertNotEqual(aliceView, AurumCallMediaBridge.deriveSharedMaster(relationshipId: rel, safetyNumber: safety))

        let key = AurumCallSignalChannel.deriveSignalKey(relationshipId: rel, safetyNumber: safety)
        let eph = alice.publicKey.rawRepresentation.base64EncodedString()
        let offer = AurumCallSignalChannel.Offer(
            host: "10.0.0.2",
            mediaPort: 19001,
            relationshipId: rel,
            ephemeralPublicB64: eph
        )
        let packet = try AurumCallSignalChannel.seal(offer: offer, key: key)
        let opened = try XCTUnwrap(AurumCallSignalChannel.open(packet: packet, key: key, expectedRelationshipId: rel))
        XCTAssertEqual(opened.ephemeralPublicB64, eph)
    }

    func testLiberPressComposerCJKPressReady() throws {
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("liber-cjk-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: out) }
        let result = try AurumLiberPressComposer.compose(
            title: "纪念书 · 第一周年",
            coupleLine: "旅人 & 唯一连接",
            domainId: "op-test",
            chapters: [
                .init(title: "初遇", body: "在亿万人中，只接通你。Among billions, one connection.", kind: "MEMORIA"),
                .init(title: "书信", body: "愿岁月静好。", kind: "LETTER"),
            ],
            outputURL: out
        )
        XCTAssertGreaterThanOrEqual(result.pageCount, 4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.path))
        // Highest-function bar: CJK commercial press must embed fonts and clear press_ready.
        XCTAssertTrue(
            result.cjkFontEmbedded,
            "CoreText Liber press must embed CJK (FontFile2/CIDFont); warnings=\(result.warnings)"
        )
        XCTAssertTrue(result.pressReady, "CJK Liber press_ready must be true when fonts are embedded")
    }

    @MainActor
    func testOperaEngineFullSurfacePrismaHostAndLifecycles() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-opera-engine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let engine = try OperaEngine(root: base, sealPassphrase: "opera-full-surface-test")
        let surface = engine.invoke("surface")
        XCTAssertTrue(surface.contains("runtime=apple-host-opera"), surface)
        XCTAssertTrue(surface.contains("clearance=false"), surface)

        let est = engine.invoke("rel establish peer-b")
        XCTAssertTrue(est.contains("REL_ESTABLISH"), est)
        XCTAssertTrue(est.contains("phase=Active"), est)

        let work = engine.invoke("work hello-opera")
        XCTAssertTrue(work.contains("WORK_SEND"), work)

        let doc = engine.invoke("doc import Spec|full body")
        XCTAssertTrue(doc.contains("DOC_IMPORT"), doc)

        let task = engine.invoke("task create Ship")
        XCTAssertTrue(task.contains("TASK_CREATE"), task)
        if let id = engine.state.tasks.first?.id {
            XCTAssertTrue(engine.invoke("task accept \(id)").contains("ACCEPTED"))
            XCTAssertTrue(engine.invoke("task deliver \(id)").contains("DELIVERED"))
        }

        let meet = engine.invoke("meet invite CongressA")
        XCTAssertTrue(meet.contains("MEET_INVITE"), meet)
        XCTAssertTrue(engine.invoke("meet join").contains("MEET_JOIN"))
        XCTAssertTrue(engine.invoke("meet congress-check").contains("MEET_CONGRESS_CHECK"))

        let vhub = engine.invoke("vhub native-create hub-task")
        XCTAssertTrue(vhub.contains("VHUB_CREATE"), vhub)
        if let hid = engine.state.vhubTasks.first?.id {
            XCTAssertTrue(engine.invoke("vhub assign \(hid) peer-b").contains("VHUB_ASSIGN"))
            XCTAssertTrue(engine.invoke("vhub result \(hid) ok").contains("VHUB_RESULT"))
        }

        XCTAssertTrue(engine.invoke("vtx reserve 3").contains("VTX_RESERVE"))
        XCTAssertTrue(engine.invoke("vtx execute").contains("VTX_EXECUTE"))
        XCTAssertTrue(engine.invoke("vtx settle").contains("VTX_SETTLE"))
        XCTAssertTrue(engine.invoke("vtx probe-chat").contains("denied=1"))

        XCTAssertTrue(engine.invoke("contract draft NDA").contains("CONTRACT_DRAFT"))
        XCTAssertTrue(engine.invoke("contract sign").contains("CONTRACT_SIGN"))
        XCTAssertTrue(engine.invoke("contract bind-settle").contains("CONTRACT_BIND_SETTLE"))

        let attest = engine.invoke("prisma attest")
        XCTAssertTrue(attest.contains("PRISMA_ATTEST"), attest)
        XCTAssertTrue(attest.contains("native_vos=0") || attest.contains("native_vos=1"), attest)

        // Federation RSFA host surface
        let fedEst = engine.invoke("fed establish")
        XCTAssertTrue(fedEst.contains("FED_ESTABLISH"), fedEst)
        XCTAssertTrue(fedEst.contains("phase=established"), fedEst)
        XCTAssertTrue(fedEst.contains("rsfa=1"), fedEst)
        XCTAssertTrue(engine.invoke("fed treaty propose").contains("treaty=proposed"))
        XCTAssertTrue(engine.invoke("fed treaty confirm").contains("phase=active"))
        let enq = engine.invoke("fed enqueue offline-cipher-blob")
        XCTAssertTrue(enq.contains("FED_ENQUEUE"), enq)
        XCTAssertTrue(engine.invoke("fed queue").contains("pending=1"))
        XCTAssertTrue(engine.invoke("fed drain").contains("drained=1"))
        let probe = engine.invoke("fed bridge-probe")
        XCTAssertTrue(probe.contains("FED_BRIDGE_PROBE"), probe)
        XCTAssertTrue(probe.contains("always_on=0"), probe)
        XCTAssertTrue(probe.contains("live_reachable=0"), probe)
        XCTAssertTrue(probe.contains("ssh_gate=not_always_reachable"), probe)
        XCTAssertTrue(probe.contains("local_listener_ready="), probe)

        XCTAssertTrue(probe.contains("native_vos=0"), probe)

        let ch31 = engine.invoke("chapter31 status")
        XCTAssertTrue(ch31.contains("CHAPTER31"), ch31)
        XCTAssertTrue(ch31.contains("hybrid_full_loop=PASS"), ch31)
        XCTAssertTrue(ch31.contains("native_full_loop=NOT_PASS"), ch31)
        XCTAssertTrue(ch31.contains("charter=NOT_PASS"), ch31)
        XCTAssertTrue(ch31.contains("clearance=false"), ch31)
        let bridgeExec = engine.invoke("bridge exec-status")
        XCTAssertTrue(bridgeExec.contains("BRIDGE_EXEC"), bridgeExec)
        XCTAssertTrue(bridgeExec.contains("always_on=0"), bridgeExec)
        XCTAssertTrue(bridgeExec.contains("live_reachable=0"), bridgeExec)
        XCTAssertTrue(bridgeExec.contains("ssh_gate=not_always_reachable"), bridgeExec)
        XCTAssertTrue(bridgeExec.contains("local_listener_ready="), bridgeExec)


        // Cold reload persistence
        XCTAssertThrowsError(try OperaEngine(root: base, sealPassphrase: UUID().uuidString))
        let engine2 = try OperaEngine(root: base, sealPassphrase: "opera-full-surface-test")
        XCTAssertEqual(engine2.state.relPhase, "Active")
        XCTAssertFalse(engine2.state.works.isEmpty)
        XCTAssertFalse(engine2.state.docs.isEmpty)
        XCTAssertEqual(engine2.state.federation.phase, "active")
        XCTAssertFalse(engine2.state.federation.domainId.isEmpty)
    }

    func testScreenCaptureSyntheticH264Encode() throws {
        let packet = try AurumScreenCapture.encodeSyntheticFrame(width: 640, height: 360)
        XCTAssertGreaterThan(packet.count, 32)
        // SLV1 envelope used by AurumH264Encoder for in-band SPS/PPS.
        XCTAssertTrue(
            packet.starts(with: Data("SLV1".utf8)) || packet.contains(Data([0x00, 0x00, 0x00, 0x01])),
            "screen share encode must produce H.264/SLV1 payload"
        )
    }

    func testTimeCapsuleHonestGateAndSealedStore() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-capsule-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let store = AurumTimeCapsuleStore(root: base, sealPassphrase: "capsule-seal-test-key")
        let locked = AurumTimeCapsule(
            relationshipId: "rel-1",
            title: "未来的信",
            message: "SECRET_BODY",
            unlockAt: "2099-06-01T00:00:00Z",
            senderVid: "vid-a",
            senderName: "Alice"
        )
        _ = try store.upsert(locked)
        let listed = store.list()
        XCTAssertEqual(listed.count, 1)
        let gate = listed[0].gated(at: ISO8601DateFormatter().date(from: "2098-01-01T00:00:00Z") ?? Date(timeIntervalSince1970: 0))
        XCTAssertFalse(gate.unlocked)
        XCTAssertNil(gate.visibleMessage)
        let open = listed[0].gated(at: ISO8601DateFormatter().date(from: "2099-06-02T00:00:00Z") ?? Date())
        XCTAssertTrue(open.unlocked)
        XCTAssertEqual(open.visibleMessage, "SECRET_BODY")
        XCTAssertTrue(listed[0].honestSecurityNote.contains("NOT cryptographic time-lock"))
        XCTAssertEqual(listed[0].lockMode, "client_scheduled_hide")
    }

    func testConstellationDeterministicCatalogAndStars() {
        let map1 = AurumConstellation.build(
            relationshipId: "rel-demo",
            localVid: "vid-b",
            peerVid: "vid-a",
            localDisplayName: "Alice",
            peerDisplayName: "Bob",
            starred: [
                .init(memoryId: "m1", title: "rain walk", memoryDate: "2026-01-02", memoryType: "story"),
            ]
        )
        let map2 = AurumConstellation.build(
            relationshipId: "rel-demo",
            localVid: "vid-a",
            peerVid: "vid-b",
            localDisplayName: "Bob",
            peerDisplayName: "Alice",
            starred: [
                .init(memoryId: "m1", title: "rain walk", memoryDate: "2026-01-02", memoryType: "story"),
            ]
        )
        XCTAssertTrue(map1.bound)
        XCTAssertEqual(map1.catalogCode, map2.catalogCode)
        XCTAssertEqual(map1.orbitAngleDeg, map2.orbitAngleDeg)
        XCTAssertEqual(map1.binarySeparation, map2.binarySeparation)
        XCTAssertEqual(map1.memoryStars.count, 1)
        XCTAssertEqual(map1.memoryStars[0].x, map2.memoryStars[0].x)
        XCTAssertEqual(map1.memoryStars[0].y, map2.memoryStars[0].y)
        XCTAssertTrue(map1.catalogCode.hasPrefix("AIV-"))
        XCTAssertNotEqual(
            AurumConstellation.build(
                relationshipId: "rel-other",
                localVid: "vid-a",
                peerVid: "vid-b",
                localDisplayName: "A",
                peerDisplayName: "B",
                starred: []
            ).catalogCode,
            map1.catalogCode
        )
    }

    @MainActor
    func testContinuumHandoffPolicyAndSealedControl() throws {
        let rel = "rel-continuum-\(UUID().uuidString)"
        let safety = "CCDDEEFF00112233445566778899AABBCCDDEEFF0011223344556677"
        let key = AurumCallSignalChannel.deriveSignalKey(relationshipId: rel, safetyNumber: safety)

        let handoff = AurumContinuum.Handoff(
            callId: "call-1",
            relationshipId: rel,
            fromDeviceId: "mac-a",
            toDeviceId: "ipad-a",
            host: "192.168.1.10",
            mediaPort: 40001,
            epoch: 1,
            productMode: "vita"
        )
        let packet = try AurumCallSignalChannel.seal(message: .continuumHandoff(handoff), key: key)
        let msg = try XCTUnwrap(
            AurumCallSignalChannel.openControl(packet: packet, key: key, expectedRelationshipId: rel)
        )
        guard case .continuumHandoff(let opened) = msg else {
            return XCTFail("expected continuum-handoff")
        }
        XCTAssertEqual(opened.toDeviceId, "ipad-a")
        XCTAssertEqual(opened.epoch, 1)

        let ok = AurumContinuum.evaluateHandoff(
            opened,
            localDeviceId: "ipad-a",
            localProductMode: "vita",
            authorizedDeviceIds: ["mac-a", "ipad-a"],
            expectedRelationshipId: rel
        )
        XCTAssertEqual(ok, .accept(epoch: 2))

        let crossMode = AurumContinuum.evaluateHandoff(
            opened,
            localDeviceId: "ipad-a",
            localProductMode: "opera",
            authorizedDeviceIds: ["mac-a", "ipad-a"],
            expectedRelationshipId: rel
        )
        XCTAssertEqual(crossMode, .reject(reason: "cross_mode_forbidden"))

        let third = AurumContinuum.evaluateHandoff(
            opened,
            localDeviceId: "stranger",
            localProductMode: "vita",
            authorizedDeviceIds: ["mac-a", "ipad-a"],
            expectedRelationshipId: rel
        )
        XCTAssertEqual(third, .reject(reason: "not_target_device"))

        let epoch0 = AurumCallMediaBridge.deriveSharedMaster(relationshipId: rel, safetyNumber: safety)
        let epoch1 = AurumContinuum.deriveEpochMaster(relationshipId: rel, safetyNumber: safety, epoch: 1)
        XCTAssertNotEqual(epoch0, epoch1)

        let rekeyMs = AurumContinuum.QoS.measureRekeyMs(relationshipId: rel, safetyNumber: safety, epoch: 2)
        XCTAssertLessThanOrEqual(rekeyMs, AurumContinuum.QoS.rekeyBudgetMs)
        let fail = AurumContinuum.QoS.evaluate(
            .init(acceptMs: 9_999, roundtripMs: 50, rekeyMs: 1, scope: .loopback)
        )
        XCTAssertFalse(fail.passed)
    }

    @MainActor
    func testContinuumLoopbackQoSCertified() async throws {
        setenv("AURUM_CONTINUUM_LOOPBACK", "1", 1)
        defer { unsetenv("AURUM_CONTINUUM_LOOPBACK") }

        let rel = "rel-continuum-qos-\(UUID().uuidString)"
        let safety = "AABBCCDDEEFF00112233445566778899AABBCCDDEEFF001122334455"
        let callId = "call-qos-\(UUID().uuidString)"
        let macId = "mac-qos-\(UUID().uuidString)"
        let padId = "pad-qos-\(UUID().uuidString)"

        let source = AurumCallMediaBridge()
        let target = AurumCallMediaBridge()
        defer {
            Task { @MainActor in
                await source.stop()
                await target.stop()
            }
        }

        source.configureContinuum(
            callId: callId,
            localDeviceId: macId,
            productMode: "vita",
            authorizedDeviceIds: [macId, padId]
        )
        target.configureContinuum(
            callId: callId,
            localDeviceId: padId,
            productMode: "vita",
            authorizedDeviceIds: [macId, padId]
        )

        await source.start(relationshipId: rel, safetyNumber: safety, listenPort: 0)
        await target.start(relationshipId: rel, safetyNumber: safety, listenPort: 0)
        XCTAssertTrue(source.active)
        XCTAssertTrue(target.active)
        XCTAssertTrue(
            ["dedicated-udp", "dedicated-local"].contains(source.signalingChannel),
            source.signalingChannel
        )
        XCTAssertTrue(
            ["dedicated-udp", "dedicated-local"].contains(target.signalingChannel),
            target.signalingChannel
        )

        try await source.connectPeer(host: "127.0.0.1", port: target.listeningPort)
        try await target.connectPeer(host: "127.0.0.1", port: source.listeningPort)

        XCTAssertTrue(source.announceContinuumHandoff(toDeviceId: padId))

        let deadline = Date().addingTimeInterval(8)
        while target.continuumAcceptLatencyMs == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        while source.continuumRoundtripLatencyMs == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 40_000_000)
        }

        XCTAssertGreaterThan(target.continuumAcceptLatencyMs, 0, "target accept_ms must be measured")
        XCTAssertGreaterThan(source.continuumRoundtripLatencyMs, 0, "source roundtrip_ms must be measured")
        XCTAssertLessThanOrEqual(
            target.continuumRekeyLatencyMs,
            AurumContinuum.QoS.rekeyBudgetMs,
            "rekey_ms must stay within ≤300ms budget"
        )
        XCTAssertFalse(source.active, "source media must revoke after accept")
        XCTAssertTrue(target.active)

        let sample = AurumContinuum.QoS.Sample(
            acceptMs: target.continuumAcceptLatencyMs,
            roundtripMs: source.continuumRoundtripLatencyMs,
            rekeyMs: target.continuumRekeyLatencyMs,
            scope: .loopback
        )
        let verdict = AurumContinuum.QoS.evaluate(sample)
        XCTAssertTrue(
            verdict.passed,
            "loopback CONTINUUM QoS must pass budgets · \(verdict.summary)"
        )
        XCTAssertTrue(
            target.continuumQosLine.contains("PASS") || source.continuumQosLine.contains("PASS"),
            "qos lines: target=\(target.continuumQosLine) source=\(source.continuumQosLine)"
        )
    }


    func testDirectSwiftToRustFFIVodozemacOlmZeroPython() async throws {
        XCTAssertEqual(AurumRustBridge.abiVersion, "0.8.0-confluentia")
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-rust-ffi-xctest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let fileA = base.appendingPathComponent("alice.enc")
        let fileB = base.appendingPathComponent("bob.enc")
        let fileC = base.appendingPathComponent("carol.enc")

        let a = try AurumRustBridge(stateFile: fileA, passphrase: "Swift-Rust-ZeroPython-A", displayName: "Alice Mac", deviceLabel: "MacBook")
        let b = try AurumRustBridge(stateFile: fileB, passphrase: "Swift-Rust-ZeroPython-B", displayName: "Bob Mac", deviceLabel: "MacMini")
        let c = try AurumRustBridge(stateFile: fileC, passphrase: "Swift-Rust-ZeroPython-C", displayName: "Carol", deviceLabel: "Third")

        let bA = try await a.invoke(op: "identity.bundle")
        let bB = try await b.invoke(op: "identity.bundle")
        let bC = try await c.invoke(op: "identity.bundle")

        let bindA = try await a.invoke(op: "binding.bind", args: [
            "peer_vid": bB["v_id"] as? String ?? "",
            "peer_name": bB["display_name"] as? String ?? "",
            "peer_ed25519_b64": bB["ed25519_b64"] as? String ?? "",
            "peer_curve25519_b64": bB["curve25519_b64"] as? String ?? "",
            "peer_otk_b64": ((bB["one_time_key"] as? [String: Any])?["curve25519_b64"] as? String) ?? "",
        ])
        let dom = try XCTUnwrap(bindA["domain_id"] as? String)
        let bindB = try await b.invoke(op: "binding.bind", args: [
            "peer_vid": bA["v_id"] as? String ?? "",
            "peer_name": bA["display_name"] as? String ?? "",
            "peer_ed25519_b64": bA["ed25519_b64"] as? String ?? "",
            "peer_curve25519_b64": bA["curve25519_b64"] as? String ?? "",
            "domain_id": dom,
        ])
        XCTAssertEqual(bindA["safety_number"] as? String, bindB["safety_number"] as? String)
        XCTAssertTrue((bindA["aurum_domain_uri"] as? String)?.hasPrefix("aurum://") == true)

        // Second bind must fail (strict 1:1 unique binding)
        do {
            _ = try await a.invoke(op: "binding.bind", args: [
                "peer_vid": bC["v_id"] as? String ?? "",
                "peer_name": bC["display_name"] as? String ?? "",
                "peer_ed25519_b64": bC["ed25519_b64"] as? String ?? "",
                "peer_curve25519_b64": bC["curve25519_b64"] as? String ?? "",
            ])
            XCTFail("Expected unique 1:1 binding rejection for second peer")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }

        // Bidirectional vodozemac 0.12 Olm E2EE
        let env1 = try await a.invoke(op: "message.seal", args: ["kind": "chat", "body": "Direct Swift->Rust FFI Olm #1"])
        XCTAssertEqual(env1["protocol"] as? String, "aurum-iv/2")
        XCTAssertEqual(env1["olm_msg_type"] as? Int, 0)
        let dec1 = try await b.invoke(op: "message.open", args: env1)
        XCTAssertEqual(dec1["body"] as? String, "Direct Swift->Rust FFI Olm #1")

        // Anti-downgrade check
        var downgraded = env1
        downgraded["protocol"] = "aurum-iv/1"
        do {
            _ = try await b.invoke(op: "message.open", args: downgraded)
            XCTFail("Downgraded protocol must be rejected")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }

        // Close and reopen -> verifies AES-256-GCM disk persistence
        a.close()
        XCTAssertFalse(a.isOpen)
        let a2 = try AurumRustBridge(stateFile: fileA, passphrase: "Swift-Rust-ZeroPython-A")
        let snap = try await a2.invoke(op: "core.snapshot")
        XCTAssertEqual((snap["messages"] as? [[String: Any]])?.count, 1)
        a2.close()
        b.close()
        c.close()
    }

    func testVLensHardwareH264EncodeDecodeLoopback() throws {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            320,
            240,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(pixelBuffer)

        CVPixelBufferLockBaseAddress(pb, [])
        if let yPlane = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            memset(yPlane, 140, CVPixelBufferGetBytesPerRowOfPlane(pb, 0) * 240)
        }
        if let uvPlane = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            memset(uvPlane, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * 120)
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        let encoder = AurumH264Encoder()
        let decoder = AurumH264Decoder()
        let encoded = try XCTUnwrap(encoder.encode(pb, time: CMTime(value: 0, timescale: 30), framesPerSecond: 30))
        XCTAssertTrue(encoded.starts(with: "SLV1".utf8))
        XCTAssertGreaterThan(encoded.count, 32)

        let decodedPB = try XCTUnwrap(decoder.decode(encoded))
        XCTAssertEqual(CVPixelBufferGetWidth(decodedPB), 320)
        XCTAssertEqual(CVPixelBufferGetHeight(decodedPB), 240)
        let cg = try XCTUnwrap(decoder.makeCGImage(from: decodedPB))
        XCTAssertEqual(cg.width, 320)
        XCTAssertEqual(cg.height, 240)
    }

    func testVLensVoiceNoiseFilterAndNoAIPolicy() {
        let policy = AurumMediaCallPolicy()
        XCTAssertEqual(policy.maxParticipants, 2)
        XCTAssertFalse(policy.aiListeningAllowed)
        XCTAssertFalse(policy.aiRecordingAllowed)
        XCTAssertFalse(policy.aiTranscriptionAllowed)
        XCTAssertFalse(policy.defaultRecordingEnabled)
        XCTAssertFalse(policy.sframeE2EEVerified, "Must remain false until real dual-device SFrame E2EE is audited")

        let filter = AurumVoiceNoiseFilter()
        var samples = [Int16](repeating: 40, count: 480)
        filter.processPCM16(&samples, sampleRate: 48_000)
        let maxAfter = samples.map { abs(Int($0)) }.max() ?? 0
        XCTAssertLessThan(maxAfter, 40)
    }

    func testRealBidirectionalUDPMediaTransportWithSFrameE2EE() async throws {
        // Shared session media secret negotiated over E2EE signaling channel
        let keyV1 = Data((0..<32).map { UInt8(($0 * 11 + 7) & 0xFF) })
        let keyV2 = Data((0..<32).map { UInt8(($0 * 19 + 3) & 0xFF) })

        let aliceCipher = AurumSFrameCipher(masterSecret: keyV1, initialKid: 1)
        let bobCipher = AurumSFrameCipher(masterSecret: keyV1, initialKid: 1)

        // 1) Unit-level SFrame security checks: tamper rejection, replay rejection, key rotation
        let sampleFrame = Data("SLV1-SECRET-H264-FRAME-PAYLOAD".utf8)
        let sealed1 = try aliceCipher.seal(payload: sampleFrame, kind: .videoH264)
        let hdr1 = try AurumSFrameCipher.decodeRFC9605Header(sealed1)
        XCTAssertEqual(hdr1.kid, 1)
        XCTAssertEqual(hdr1.counter, 1)
        XCTAssertEqual(hdr1.headerLength, 1, "RFC 9605 compact 1-byte header for KID<8, CTR<8")
        XCTAssertNil(sealed1.range(of: Data("SLV1".utf8)), "Wire SFrame must never expose plaintext SLV1 header")

        var tampered = sealed1
        tampered[tampered.count - 5] ^= 0x01
        XCTAssertThrowsError(try bobCipher.open(packet: tampered)) { err in
            XCTAssertEqual(err as? AurumSFrameError, .authenticationFailed)
        }

        let opened1 = try bobCipher.open(packet: sealed1)
        XCTAssertEqual(opened1.payload, sampleFrame)
        XCTAssertEqual(opened1.kid, 1)
        XCTAssertEqual(opened1.counter, 1)

        // Replay of the exact valid packet must be rejected
        XCTAssertThrowsError(try bobCipher.open(packet: sealed1)) { err in
            XCTAssertEqual(err as? AurumSFrameError, .replayDetected(1))
        }

        // Key rotation (kid 1 -> kid 2)
        aliceCipher.rotateKey(newMasterSecret: keyV2, newKid: 2)
        bobCipher.installPeerKey(masterSecret: keyV2, kid: 2)
        let sealedV2 = try aliceCipher.seal(payload: Data("ROTATED-KEY-FRAME".utf8), kind: .audioPCM16)
        let openedV2 = try bobCipher.open(packet: sealedV2)
        XCTAssertEqual(openedV2.kid, 2)
        XCTAssertEqual(openedV2.payload, Data("ROTATED-KEY-FRAME".utf8))

        // 2) Real bidirectional Network.framework UDP transport carrying SFrame-encrypted H.264 + PCM16
        let txAlice = AurumLiveMediaTransport(cipher: AurumSFrameCipher(masterSecret: keyV1, initialKid: 1))
        let txBob = AurumLiveMediaTransport(cipher: AurumSFrameCipher(masterSecret: keyV1, initialKid: 1))
        defer {
            txAlice.stop()
            txBob.stop()
        }

        let portA = try await txAlice.startListening(port: 0)
        let portB = try await txBob.startListening(port: 0)
        XCTAssertGreaterThan(portA, 0)
        XCTAssertGreaterThan(portB, 0)

        try await txAlice.connect(host: "127.0.0.1", port: portB)
        try await txBob.connect(host: "127.0.0.1", port: portA)

        let bobGotVideo = expectation(description: "Bob received and decrypted real H.264 video over UDP")
        let aliceGotAudio = expectation(description: "Alice received and decrypted real PCM16 audio over UDP")

        var wireSawPlainSLV1 = false
        var decodedCG: CGImage?
        let decoder = AurumH264Decoder()

        txBob.onRawDatagramObserved = { raw in
            if raw.range(of: Data("SLV1".utf8)) != nil { wireSawPlainSLV1 = true }
        }
        txBob.onDecryptedFrame = { kind, payload, _, _ in
            if kind == .videoH264, let pb = decoder.decode(payload), let img = decoder.makeCGImage(from: pb) {
                decodedCG = img
                bobGotVideo.fulfill()
            }
        }
        txAlice.onDecryptedFrame = { kind, payload, _, _ in
            if kind == .audioPCM16, payload.count == 960 {
                aliceGotAudio.fulfill()
            }
        }

        // Encode a real 320x240 H.264 frame via VideoToolbox and send over SFrame+UDP Alice -> Bob
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 320, 240, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb)
        let encoder = AurumH264Encoder()
        let h264Packet = try XCTUnwrap(encoder.encode(try XCTUnwrap(pb), time: CMTime(value: 1, timescale: 30)))
        _ = try await txAlice.sendEncryptedFrame(payload: h264Packet, kind: .videoH264)

        // Filter real PCM16 voice frame via V-Lens VoiceNoiseFilter and send over SFrame+UDP Bob -> Alice
        let filter = AurumVoiceNoiseFilter()
        var pcm = [Int16](repeating: 1200, count: 480)
        filter.processPCM16(&pcm, sampleRate: 48_000)
        let audioData = pcm.withUnsafeBytes { Data($0) }
        _ = try await txBob.sendEncryptedFrame(payload: audioData, kind: .audioPCM16)

        await fulfillment(of: [bobGotVideo, aliceGotAudio], timeout: 5.0)
        XCTAssertFalse(wireSawPlainSLV1, "Encrypted UDP wire must never contain plaintext SLV1 header")
        XCTAssertEqual(decodedCG?.width, 320)
        XCTAssertEqual(decodedCG?.height, 240)
    }

    @MainActor
    func testAurumCallMediaBridgeLoopbackDecodesRemoteVideo() async throws {
        let rel = "rel-call-bridge-\(UUID().uuidString)"
        let safety = "1111 2222 3333 4444 5555 6666"
        let alice = AurumCallMediaBridge()
        let bob = AurumCallMediaBridge()
        defer {
            Task { @MainActor in
                await alice.stop()
                await bob.stop()
            }
        }

        await alice.start(relationshipId: rel, safetyNumber: safety, listenPort: 0)
        await bob.start(relationshipId: rel, safetyNumber: safety, listenPort: 0)
        XCTAssertTrue(alice.active)
        XCTAssertTrue(bob.active)
        XCTAssertGreaterThan(alice.listeningPort, 0)
        XCTAssertGreaterThan(bob.listeningPort, 0)
        XCTAssertFalse(alice.policy.sframeE2EEVerified)

        try await alice.connectPeer(host: "127.0.0.1", port: bob.listeningPort)
        try await bob.connectPeer(host: "127.0.0.1", port: alice.listeningPort)

        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 320, 240, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb)
        let encoder = AurumH264Encoder()
        let packet = try XCTUnwrap(encoder.encode(try XCTUnwrap(pb), time: CMTime(value: 2, timescale: 30), framesPerSecond: 8))

        let deadline = Date().addingTimeInterval(6)
        alice.sendEncodedVideoFrame(packet)
        while bob.remotePreviewImage == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let remote = try XCTUnwrap(bob.remotePreviewImage, "Bridge must decode inbound SFrame H.264 into remotePreviewImage")
        XCTAssertEqual(remote.width, 320)
        XCTAssertEqual(remote.height, 240)
        XCTAssertGreaterThan(bob.framesRecv, 0)
        XCTAssertGreaterThan(alice.framesSent, 0)
    }

    @MainActor
    func testMacOSAppStoreZeroPythonEnvironmentNativeBootAndExport() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-zero-python-xctest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Boot strictly in zero-Python mode (simulating clean macOS host with NO python3 installed)
        let store = AurumAppStore(ipc: CoreIPCClient(coreRoot: tmpDir), dataDirectory: tmpDir)
        await store.boot(
            passphraseOverride: "ZeroPython-MacOS-Secret-2026",
            displayName: "ZeroPython User",
            preferZeroPython: true
        )
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.isBooting)
        XCTAssertTrue(store.zeroPythonMode)
        XCTAssertEqual(store.activeCoreBackend, "rust-xcframework-zero-python")
        XCTAssertFalse(store.ipc.isRunning, "Must spawn ZERO python3 subprocesses")
        XCTAssertNotNil(store.identity)
        XCTAssertFalse(store.bookEligibility.unlocked)

        let exportFile = tmpDir.appendingPathComponent("zero_python_personal_export.json")
        await store.exportPersonalData(to: exportFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportFile.path))

        store.shutdown()
    }

    func testCoreIPCClientRealBootInviteAndCleanShutdown() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-xctest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let client = CoreIPCClient(coreRoot: repoRoot)
        let snap = try await client.start(
            passphrase: "XCTest-Native-Passphrase-2026",
            dataDir: tmpDir,
            displayName: "Swift XCTest User",
            deviceLabel: "macOS XCTest",
            fastKDF: true
        )
        XCTAssertTrue(client.isRunning)
        XCTAssertEqual(snap["ipc_transport"] as? String, "stdio-jsonrpc-2.0")
        XCTAssertEqual(snap["localhost_http_ui_server"] as? Bool, false)

        let diag = try await client.call(method: "diagnostics.get")
        XCTAssertEqual(diag["version"] as? String, AurumProductInfo.releaseName)
        XCTAssertEqual(diag["webview_used"] as? Bool, false)
        XCTAssertEqual(diag["localhost_http_ui_server"] as? Bool, false)

        let inv = try await client.call(method: "binding.invite", params: ["ttl_hours": 12])
        XCTAssertNotNil(inv["invite_code"])
        XCTAssertNotNil(inv["invite_token"])

        client.stop()
        XCTAssertFalse(client.isRunning)
    }

    @MainActor
    func testAppStoreEndToEndNativeStateHydration() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-store-xctest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = AurumAppStore(ipc: CoreIPCClient(coreRoot: repoRoot), dataDirectory: tmpDir)
        await store.boot(
            passphraseOverride: "XCTest-Store-Secret-2026",
            displayName: "Lin Native",
            fastKDF: true
        )
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.isBooting)
        XCTAssertNotNil(store.identity)
        XCTAssertEqual(store.selectedTab, .chat)
        XCTAssertFalse(store.isBound)
        XCTAssertFalse(store.bookEligibility.unlocked)

        await store.createInvite(ttlHours: 24)
        XCTAssertNotNil(store.latestInvite?.inviteCode)

        let exportFile = tmpDir.appendingPathComponent("personal.json")
        await store.exportPersonalData(to: exportFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportFile.path))

        store.shutdown()
        XCTAssertFalse(store.ipc.isRunning)
    }

    func testRFC9605SFrameComplianceBidirectionalKeysMonotonicCounterAndCallStateMachine() throws {
        // 1. RFC 9605 Section 4.2 compact bit-packed header roundtrip (small & large KID/CTR)
        let hdrSmall = AurumSFrameCipher.encodeRFC9605Header(kid: 3, counter: 5)
        XCTAssertEqual(hdrSmall.count, 1) // X=0, S=0 -> 1 single byte!
        let decSmall = try AurumSFrameCipher.decodeRFC9605Header(hdrSmall)
        XCTAssertEqual(decSmall.kid, 3)
        XCTAssertEqual(decSmall.counter, 5)
        XCTAssertEqual(decSmall.headerLength, 1)

        let hdrLarge = AurumSFrameCipher.encodeRFC9605Header(kid: 0x010203, counter: 0x10203040)
        let decLarge = try AurumSFrameCipher.decodeRFC9605Header(hdrLarge)
        XCTAssertEqual(decLarge.kid, 0x010203)
        XCTAssertEqual(decLarge.counter, 0x10203040)

        // 2. Ed25519 peer-authenticated bidirectional key agreement (separate TX / RX secrets!)
        let aliceEd = Curve25519.Signing.PrivateKey()
        let bobEd = Curve25519.Signing.PrivateKey()
        let malloryEd = Curve25519.Signing.PrivateKey()
        let domainId = "aurum-domain-rfc9605-001"

        let (aliceEph, aliceOffer) = try AurumAuthenticatedMediaKeyAgreement.createOffer(
            domainId: domainId, senderVid: "vid:alice", identityKey: aliceEd, txKid: 11
        )
        let (bobEph, bobOffer) = try AurumAuthenticatedMediaKeyAgreement.createOffer(
            domainId: domainId, senderVid: "vid:bob", identityKey: bobEd, txKid: 22
        )

        // Forged peer identity key MUST be rejected
        XCTAssertThrowsError(try AurumAuthenticatedMediaKeyAgreement.verifyAndDeriveBidirectionalKeys(
            domainId: domainId, localVid: "vid:alice", localEphemeral: aliceEph,
            peerOffer: bobOffer, peerIdentityPublicKey: malloryEd.publicKey
        ))

        let aliceKeys = try AurumAuthenticatedMediaKeyAgreement.verifyAndDeriveBidirectionalKeys(
            domainId: domainId, localVid: "vid:alice", localEphemeral: aliceEph,
            peerOffer: bobOffer, peerIdentityPublicKey: bobEd.publicKey
        )
        let bobKeys = try AurumAuthenticatedMediaKeyAgreement.verifyAndDeriveBidirectionalKeys(
            domainId: domainId, localVid: "vid:bob", localEphemeral: bobEph,
            peerOffer: aliceOffer, peerIdentityPublicKey: aliceEd.publicKey
        )
        // Bidirectional separation: Alice TX == Bob RX, Bob TX == Alice RX, Alice TX != Alice RX
        XCTAssertEqual(aliceKeys.txSecret, bobKeys.rxSecret)
        XCTAssertEqual(bobKeys.txSecret, aliceKeys.rxSecret)
        XCTAssertNotEqual(aliceKeys.txSecret, aliceKeys.rxSecret)

        // 3. Monotonic counter persistence across restart + ZERO plaintext nonce + replay & tamper reject
        let ctrFile = FileManager.default.temporaryDirectory.appendingPathComponent("sframe-ctr-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: ctrFile) }

        let aliceCipher = AurumSFrameCipher(masterSecret: aliceKeys.txSecret, initialKid: 11, counterPersistURL: ctrFile)
        aliceCipher.installPeerKey(masterSecret: aliceKeys.rxSecret, kid: 22)
        let bobCipher = AurumSFrameCipher(masterSecret: bobKeys.txSecret, initialKid: 22)
        bobCipher.installPeerKey(masterSecret: bobKeys.rxSecret, kid: 11)

        let payload = Data("H264_NAL_SECRET_FRAME".utf8)
        let pkt1 = try aliceCipher.seal(payload: payload, kind: .videoH264)
        // Verify compact RFC 9605 overhead: no "SFM1" custom magic, no 12-byte plaintext nonce!
        XCTAssertFalse(pkt1.starts(with: "SFM1".utf8))
        XCTAssertEqual(pkt1.count, 2 + 1 + payload.count + 16) // 2B RFC9605 header + 1B kind + payload + 16B tag

        let opened1 = try bobCipher.open(packet: pkt1)
        XCTAssertEqual(opened1.payload, payload)
        XCTAssertEqual(opened1.kid, 11)
        XCTAssertEqual(opened1.counter, 1)

        // Replay must fail
        XCTAssertThrowsError(try bobCipher.open(packet: pkt1))

        // Tampered ciphertext/header must fail
        var bad = pkt1
        bad[bad.count - 1] ^= 0xFF
        XCTAssertThrowsError(try bobCipher.open(packet: bad))

        // Malicious truncated / garbage fuzz packets must never crash and always throw
        for garbage in [Data(), Data([0xFF]), Data([0x80, 0x01]), Data(repeating: 0xAA, count: 18)] {
            XCTAssertThrowsError(try bobCipher.open(packet: garbage))
        }

        // Restart Alice cipher from persisted counter -> counter MUST advance (> 1), never reuse nonce!
        let aliceRestarted = AurumSFrameCipher(masterSecret: aliceKeys.txSecret, initialKid: 11, counterPersistURL: ctrFile)
        XCTAssertGreaterThan(aliceRestarted.currentSendCounter(), 1)
        let pkt2 = try aliceRestarted.seal(payload: payload, kind: .audioPCM16)
        let opened2 = try bobCipher.open(packet: pkt2)
        XCTAssertEqual(opened2.kind, .audioPCM16)
        XCTAssertGreaterThan(opened2.counter, 1)

        // Revocation blocks all subsequent media frames
        aliceRestarted.revoke()
        XCTAssertThrowsError(try aliceRestarted.seal(payload: payload, kind: .videoH264))

        // 4. Full 1:1 Private Call State Machine & AI Listening permanently OFF
        let sm = AurumPrivateCallStateMachine()
        XCTAssertEqual(sm.policy.maxParticipants, 2)
        XCTAssertFalse(sm.policy.aiListeningAllowed)
        XCTAssertFalse(sm.policy.aiRecordingAllowed)
        XCTAssertFalse(sm.policy.aiTranscriptionAllowed)
        XCTAssertTrue(sm.startOutgoingCall(to: "vid:bob"))
        XCTAssertEqual(sm.state, .ringingOut)
        XCTAssertTrue(sm.acceptCall())
        XCTAssertEqual(sm.state, .active)
        XCTAssertEqual(sm.switchCamera(), "back")
        XCTAssertTrue(sm.beginNetworkRecovery())
        XCTAssertEqual(sm.state, .reconnecting)
        XCTAssertTrue(sm.completeNetworkRecovery())
        XCTAssertEqual(sm.state, .active)
        sm.revokeSession()
        XCTAssertEqual(sm.state, .revoked)
    }

    func testZeroPythonRustEngineFullParityOverSwiftFFI() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-zero-py-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let eng = try AurumRustBridge(
            stateFile: base.appendingPathComponent("zero_py.vault"),
            passphrase: "ZeroPython-FullParity-2026",
            displayName: "ZeroPy Mac",
            deviceLabel: "MacBook-M4"
        )
        defer { eng.close() }

        // 1. Pure-Rust EXIF stripping over FFI
        var jpeg = Data([0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x0C])
        jpeg.append(contentsOf: "Exif\0\0GPS!".utf8)
        jpeg.append(contentsOf: [0xFF, 0xDA, 0x00, 0x04, 0x01, 0x02, 0x11, 0x22, 0xFF, 0xD9])
        let stripRes = try await eng.invoke(op: "media.strip_exif", args: ["data_b64": jpeg.base64EncodedString()])
        XCTAssertEqual(stripRes["format"] as? String, "jpeg")
        XCTAssertEqual((stripRes["removed_segments"] as? [String])?.count, 1)

        // 2. Shared Collab (Notes, Calendar Events, Todos)
        _ = try await eng.invoke(op: "collab.note_upsert", args: ["title": "Shared Note", "content": "Zero Python"])
        _ = try await eng.invoke(op: "collab.event_upsert", args: ["title": "Day One", "date_iso": "2026-12-04", "notes": "Private"])
        let td = try await eng.invoke(op: "collab.todo_upsert", args: ["title": "Verify iPad"])
        let tdId = try XCTUnwrap(td["todo_id"] as? String)
        let toggled = try await eng.invoke(op: "collab.todo_toggle", args: ["todo_id": tdId])
        XCTAssertEqual(toggled["done"] as? Bool, true)

        // 3. Memory + LIBER MEMORIAE pure-Rust PDF 1.4 & EPUB 3.0 export
        _ = try await eng.invoke(op: "memory.publish", args: ["title": "Winter Harbor", "body": "Pure Rust archive entry."])
        let pdfOut = base.appendingPathComponent("liber.pdf")
        let epubOut = base.appendingPathComponent("liber.epub")
        let pdfRes = try await eng.invoke(op: "book.export_pdf", args: [
            "title": "LIBER MEMORIAE", "personal_preview": true, "output_path": pdfOut.path
        ])
        XCTAssertEqual((pdfRes["preflight"] as? [String: Any])?["preflight_passed"] as? Bool, true)
        XCTAssertTrue(try Data(contentsOf: pdfOut).starts(with: "%PDF-1.4\n".utf8))

        let epubRes = try await eng.invoke(op: "book.export_epub", args: [
            "title": "LIBER MEMORIAE", "output_path": epubOut.path
        ])
        XCTAssertEqual((epubRes["meta"] as? [String: Any])?["format"] as? String, "EPUB-3.0")
        XCTAssertTrue(try Data(contentsOf: epubOut).starts(with: Data([0x50, 0x4B, 0x03, 0x04])))

        // 4. Encrypted Backup & Restore + wrong password hard reject
        let bk = try await eng.invoke(op: "backup.export", args: ["backup_passphrase": "StrongBackupKey2026!"])
        let bkB64 = try XCTUnwrap(bk["backup_b64"] as? String)
        do {
            _ = try await eng.invoke(op: "backup.restore", args: ["backup_b64": bkB64, "backup_passphrase": "WrongKey!"])
            XCTFail("Expected wrong backup passphrase rejection")
        } catch {}
        let restored = try await eng.invoke(op: "backup.restore", args: ["backup_b64": bkB64, "backup_passphrase": "StrongBackupKey2026!"])
        XCTAssertEqual(restored["restored"] as? Bool, true)
    }

    func testCivitasRFC9605ComplianceAndCrossImplementationVector() throws {
        // 1. Verify official RFC 9605 Section 4.5.1 cipher suite ID for AES_256_GCM_SHA512_128 is 0x0005
        XCTAssertEqual(AurumSFrameCipher.rfc9605CipherSuiteId, 0x0005)

        // 2. Verify header minimal encoding & strict rejection of non-minimal extended encodings
        // Short KID=3, short CTR=5 -> config = 0b0_011_0_101 = 0x35 (1 byte)
        let hShort = AurumSFrameCipher.encodeRFC9605Header(kid: 3, counter: 5)
        XCTAssertEqual(hShort, Data([0x35]))
        let dShort = try AurumSFrameCipher.decodeRFC9605Header(hShort)
        XCTAssertEqual(dShort.kid, 3)
        XCTAssertEqual(dShort.counter, 5)
        XCTAssertEqual(dShort.headerLength, 1)

        // Extended KID=0x1234 (2 bytes -> KLEN=1), Extended CTR=0x010203 (3 bytes -> CLEN=2)
        // config = 0b1_001_1_010 = 0x9A
        let hExt = AurumSFrameCipher.encodeRFC9605Header(kid: 0x1234, counter: 0x010203)
        XCTAssertEqual(hExt, Data([0x9A, 0x12, 0x34, 0x01, 0x02, 0x03]))
        let dExt = try AurumSFrameCipher.decodeRFC9605Header(hExt)
        XCTAssertEqual(dExt.kid, 0x1234)
        XCTAssertEqual(dExt.counter, 0x010203)
        XCTAssertEqual(dExt.headerLength, 6)

        // Non-minimal extended KID (leading zero or value < 8) MUST be rejected per RFC 9605 Sec 4.2
        XCTAssertThrowsError(try AurumSFrameCipher.decodeRFC9605Header(Data([0x80, 0x03])))
        XCTAssertThrowsError(try AurumSFrameCipher.decodeRFC9605Header(Data([0x90, 0x00, 0x10])))
        XCTAssertThrowsError(try AurumSFrameCipher.decodeRFC9605Header(Data([0x08, 0x02])))

        // 3. Deterministic RFC 9605 raw frame seal & open (including counter=0 and non-empty AAD metadata)
        let baseKey = Data((0..<32).map { UInt8($0) })
        let pt = Data("RFC9605-CIVITAS-VECTOR-AES256GCM-SHA512".utf8)
        let meta = Data("aurum-aad-meta".utf8)
        let pkt0 = try AurumSFrameCipher.sealRawRFC9605(baseKey: baseKey, kid: 0x1234, counter: 0, plaintext: pt, metadata: meta)
        let open0 = try AurumSFrameCipher.openRawRFC9605(baseKey: baseKey, packet: pkt0, metadata: meta)
        XCTAssertEqual(open0.kid, 0x1234)
        XCTAssertEqual(open0.counter, 0)
        XCTAssertEqual(open0.plaintext, pt)

        // Tampered metadata AAD MUST fail authentication tag check
        XCTAssertThrowsError(try AurumSFrameCipher.openRawRFC9605(baseKey: baseKey, packet: pkt0, metadata: Data("wrong-meta".utf8)))

        // Print deterministic hex vector for independent Python cryptography cross-verification if requested
        if ProcessInfo.processInfo.environment["CIVITAS_PRINT_RFC9605_VECTOR"] == "1" {
            let hex = pkt0.map { String(format: "%02x", $0) }.joined()
            print("CIVITAS_RFC9605_SWIFT_HEX=\(hex)")
        }
    }
}
