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

    func testDirectSwiftToRustFFIVodozemacOlmZeroPython() async throws {
        XCTAssertEqual(AurumRustBridge.abiVersion, "0.7.0-unificatio")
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
        XCTAssertEqual(diag["version"] as? String, "0.7.0-unificatio")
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

        XCTAssertTrue(store.ipc.isRunning, "The invite test needs the Python worker. Activate the project virtual environment first.")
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
