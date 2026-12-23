import CoreGraphics
import CryptoKit
import Foundation
import XCTest
@testable import AURUMCore

final class OperaMeetingTests: XCTestCase {
    private func makeTempEngine() -> (OperaMeetingEngine, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opera-meeting-test-\(UUID().uuidString)", isDirectory: true)
        let engine = OperaMeetingEngine(storageDirectory: dir, useKeychain: false)
        return (engine, dir)
    }

    func testEd25519IdentityAndDualNodeBridgeReplayProtection() throws {
        let (engine, dir) = makeTempEngine()
        defer { try? FileManager.default.removeItem(at: dir) }

        let status = engine.identityBridge.status()
        XCTAssertTrue(status.ready)
        XCTAssertFalse(status.publicKeyBase64.isEmpty)
        XCTAssertEqual(status.storageKind, .localFallback)
        XCTAssertFalse(engine.identityBridge.remotePeerConfigured(), "Must honestly report no remote peer by default")

        // Challenge -> sign -> attest -> verify -> revoke
        let challenge = engine.identityBridge.issueChallenge(for: "member-1")
        let sig = try engine.identityBridge.signChallenge(participantId: "member-1", challenge: challenge)
        let token = try engine.identityBridge.attest(
            participantId: "member-1",
            challenge: challenge,
            signatureBase64: sig,
            publicKeyBase64: status.publicKeyBase64
        )
        XCTAssertTrue(engine.identityBridge.verifyAttestation(tokenId: token.id))
        try engine.identityBridge.revokeAttestation(tokenId: token.id)
        XCTAssertFalse(engine.identityBridge.verifyAttestation(tokenId: token.id))

        // Signed dual-node event + replay protection + tamper rejection
        let evt = try engine.identityBridge.createSignedEvent(kind: "meeting.sync", payload: ["room": "r1"])
        _ = try engine.identityBridge.verifyAndAcceptEvent(evt)

        // Replay must fail
        XCTAssertThrowsError(try engine.identityBridge.verifyAndAcceptEvent(evt))

        // Tampered payload must fail
        let tampered = SignedBridgeEvent(
            id: evt.id,
            senderNodeId: evt.senderNodeId,
            timestamp: evt.timestamp,
            nonce: UUID().uuidString,
            kind: evt.kind,
            payloadJSON: "{\"room\":\"tampered\"}",
            signatureBase64: evt.signatureBase64,
            senderPublicKeyBase64: evt.senderPublicKeyBase64
        )
        XCTAssertThrowsError(try engine.identityBridge.verifyAndAcceptEvent(tampered))

        // Loopback peer must NOT claim remote physical Mac
        let otherKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        _ = try engine.identityBridge.pairPeer(peerId: "loopback", endpointURL: "http://127.0.0.1:7792", publicKeyBase64: otherKey)
        XCTAssertFalse(engine.identityBridge.remotePeerConfigured())

        // Real remote endpoint marks configured
        _ = try engine.identityBridge.pairPeer(peerId: "mac-2", endpointURL: "https://mac2.example.net:7792", publicKeyBase64: otherKey)
        XCTAssertTrue(engine.identityBridge.remotePeerConfigured())
    }

    func testAurumVitaHardIsolationAndOperaHandoffGates() throws {
        let (engine, dir) = makeTempEngine()
        defer { try? FileManager.default.removeItem(at: dir) }

        let alice = try engine.registerParticipant(displayName: "Alice", role: "host", isolation: .ordinary)
        let personal = try engine.registerParticipant(displayName: "Personal", role: "participant", isolation: .aurumVita)
        let session = try engine.createSession(title: "Design Sync", hostParticipantId: alice.id)

        // Hard isolation: aurum_vita subject refused everywhere
        XCTAssertThrowsError(try engine.createSession(title: "Bad", hostParticipantId: personal.id))
        XCTAssertThrowsError(try engine.joinMeeting(meetingId: session.id, participantId: personal.id))
        XCTAssertThrowsError(try engine.grantCapability(meetingId: session.id, participantId: personal.id, capability: "camera"))
        XCTAssertThrowsError(try engine.performOperaHandoff(
            inviteId: "inv-vita",
            topic: "Blocked",
            participantId: personal.id,
            relationState: "Active",
            vitaAuto: 0,
            requestedGrants: ["files"]
        ))

        // Opera handoff requires Active + vita_auto == 0
        XCTAssertThrowsError(try engine.performOperaHandoff(
            inviteId: "inv-idle",
            topic: "Idle",
            participantId: alice.id,
            relationState: "Idle",
            vitaAuto: 0,
            requestedGrants: ["files"]
        ))
        XCTAssertThrowsError(try engine.performOperaHandoff(
            inviteId: "inv-auto",
            topic: "Auto",
            participantId: alice.id,
            relationState: "Active",
            vitaAuto: 1,
            requestedGrants: ["files"]
        ))

        // Valid handoff succeeds, use works, leave revokes immediately
        let handoff = try engine.performOperaHandoff(
            inviteId: "inv-ok",
            topic: "Architecture",
            participantId: alice.id,
            relationState: "Active",
            vitaAuto: 0,
            requestedGrants: ["files", "screen"]
        )
        XCTAssertEqual(handoff.vitaAuto, 0)
        try engine.useHandoffGrant(inviteId: "inv-ok", grant: "files", tempAuthToken: handoff.tempAuthToken)
        XCTAssertThrowsError(try engine.useHandoffGrant(inviteId: "inv-ok", grant: "recording", tempAuthToken: handoff.tempAuthToken))

        try engine.leaveOperaHandoff(inviteId: "inv-ok")
        XCTAssertThrowsError(try engine.useHandoffGrant(inviteId: "inv-ok", grant: "files", tempAuthToken: handoff.tempAuthToken))
    }

    func testMultiTrackLeastPrivilegeRevokeOnLeaveAndHonestRemoteConfig() throws {
        let (engine, dir) = makeTempEngine()
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertFalse(engine.state.remoteMediaConfig.isRemoteConfigured)
        engine.updateRemoteMediaConfig(RemoteMediaServerConfig(
            serverURL: "ws://127.0.0.1:7880",
            apiKeyLabel: "local",
            hasCredentialsConfigured: true
        ))
        XCTAssertFalse(engine.state.remoteMediaConfig.isRemoteConfigured, "Loopback URL must not claim remote configured")

        engine.updateRemoteMediaConfig(RemoteMediaServerConfig(
            serverURL: "wss://media.example.net",
            apiKeyLabel: "prod-key",
            hasCredentialsConfigured: true
        ))
        XCTAssertTrue(engine.state.remoteMediaConfig.isRemoteConfigured)

        let alice = try engine.registerParticipant(displayName: "Alice", role: "host")
        let session = try engine.createSession(title: "Media Room", hostParticipantId: alice.id)
        try engine.joinMeeting(meetingId: session.id, participantId: alice.id)

        // Least-privilege: publishing without explicit grant fails
        XCTAssertThrowsError(try engine.publishTrack(meetingId: session.id, participantId: alice.id, kind: .camera))

        let camGrant = try engine.grantCapability(meetingId: session.id, participantId: alice.id, capability: "camera")
        _ = try engine.grantCapability(meetingId: session.id, participantId: alice.id, capability: "microphone")
        let camTrack = try engine.publishTrack(meetingId: session.id, participantId: alice.id, kind: .camera)
        let micTrack = try engine.publishTrack(meetingId: session.id, participantId: alice.id, kind: .microphone)
        XCTAssertEqual(camTrack.state, .published)
        XCTAssertEqual(micTrack.state, .published)

        // Automatic revoke-on-leave
        let leaveResult = try engine.leaveMeeting(meetingId: session.id, participantId: alice.id)
        XCTAssertEqual(leaveResult.revokedGrants, 2)
        XCTAssertEqual(leaveResult.stoppedTracks, 2)
        XCTAssertFalse(engine.hasActiveCapability(meetingId: session.id, participantId: alice.id, capability: "camera"))
        XCTAssertThrowsError(try engine.reviveRevokedGrant(grantId: camGrant.id))
    }

    func testHostHandoverZeroInheritanceAndRollback() throws {
        let (engine, dir) = makeTempEngine()
        defer { try? FileManager.default.removeItem(at: dir) }

        let alice = try engine.registerParticipant(displayName: "Alice", role: "host")
        let bob = try engine.registerParticipant(displayName: "Bob", role: "participant")
        let session = try engine.createSession(title: "Ops Sync", hostParticipantId: alice.id)
        _ = try engine.grantCapability(meetingId: session.id, participantId: alice.id, capability: "screen")

        let handover = try engine.proposeHandover(meetingId: session.id, fromParticipantId: alice.id, toParticipantId: bob.id)
        XCTAssertThrowsError(try engine.verifyHandoverProvenance(caseId: handover.id, rightsOK: false, hasConflict: false))
        _ = try engine.verifyHandoverProvenance(caseId: handover.id, rightsOK: true, hasConflict: false)

        // Zero-inheritance boundary blocks private keys and personal-space secrets
        XCTAssertThrowsError(try engine.isolateHandoverPayload(caseId: handover.id, payload: ["private_key": "secret"]))
        XCTAssertThrowsError(try engine.isolateHandoverPayload(caseId: handover.id, payload: ["aurum_vita_key": "secret"]))
        _ = try engine.isolateHandoverPayload(caseId: handover.id, payload: ["tasks": "open", "mission": "continue"])

        _ = try engine.switchHandover(caseId: handover.id, approverId: alice.id)
        XCTAssertEqual(engine.state.sessions.first(where: { $0.id == session.id })?.hostParticipantId, bob.id)
        XCTAssertFalse(engine.hasActiveCapability(meetingId: session.id, participantId: alice.id, capability: "screen"))

        // Rollback restores original host
        _ = try engine.rollbackHandover(caseId: handover.id)
        XCTAssertEqual(engine.state.sessions.first(where: { $0.id == session.id })?.hostParticipantId, alice.id)
    }

    func testProposalsDecisionReviewHashChainAndRevocableSharedNotes() throws {
        let (engine, dir) = makeTempEngine()
        defer { try? FileManager.default.removeItem(at: dir) }

        let alice = try engine.registerParticipant(displayName: "Alice", role: "host")
        let bob = try engine.registerParticipant(displayName: "Bob", role: "participant")
        let session = try engine.createSession(title: "Governance", hostParticipantId: alice.id)

        // Proposal gates fail closed
        let prop = try engine.createProposal(
            meetingId: session.id,
            authorId: alice.id,
            title: "Adopt Native Transport",
            summary: "Switch to pure Swift transport",
            evidenceNotes: ["Benchmarks verified"]
        )
        XCTAssertThrowsError(try engine.evaluateProposalGates(proposalId: prop.id, safetyOK: false, regressionOK: true))
        XCTAssertThrowsError(try engine.acceptProposal(proposalId: prop.id, approverId: alice.id))
        _ = try engine.evaluateProposalGates(proposalId: prop.id, safetyOK: true, regressionOK: true, score: 9.5)
        let accepted = try engine.acceptProposal(proposalId: prop.id, approverId: alice.id)
        XCTAssertEqual(accepted.status, .accepted)

        // Decision review + objections + SHA-256 tamper detection
        let dec = try engine.recordDecision(meetingId: session.id, body: "Approve v0.10.4 meeting release")
        let rev = try engine.openDecisionReview(decisionId: dec.id, openerId: bob.id, rightsOK: true)
        _ = try engine.attachCounterEvidence(reviewId: rev.id, participantId: bob.id, body: "Need latency benchmark", isObjection: true, rightsOK: true)
        XCTAssertThrowsError(try engine.closeDecisionReview(
            reviewId: rev.id,
            closerId: alice.id,
            outcome: .amended,
            rightsOK: true,
            quorumOK: true,
            auditOK: true,
            amendment: ""
        ))
        _ = try engine.closeDecisionReview(
            reviewId: rev.id,
            closerId: alice.id,
            outcome: .amended,
            rightsOK: true,
            quorumOK: true,
            auditOK: true,
            amendment: "Add latency benchmark note"
        )
        try engine.verifyDecisionReviewChain(reviewId: rev.id)

        // Simulate tampering -> hash chain MUST catch it
        engine._mutateDecisionBodyForTamperTest(decisionId: dec.id, tamperedBody: "Tampered decision")
        XCTAssertThrowsError(try engine.verifyDecisionReviewChain(reviewId: rev.id))

        // Revocable shared meeting notes
        XCTAssertThrowsError(try engine.createSharedNote(
            meetingId: session.id,
            ownerId: alice.id,
            title: "Bad",
            body: "Contains private_key material",
            rightsOK: true
        ))
        let note = try engine.createSharedNote(
            meetingId: session.id,
            ownerId: alice.id,
            title: "Action Items",
            body: "Ship pure Swift Opera Meeting module",
            rightsOK: true
        )
        let grant = try engine.grantSharedNoteAccess(noteId: note.id, ownerId: alice.id, recipientId: bob.id, ownerConfirmed: true)
        let readOK = try engine.readSharedNote(grantId: grant.id, readerId: bob.id)
        XCTAssertEqual(readOK.body, note.body)

        try engine.revokeSharedNoteAccess(grantId: grant.id, ownerId: alice.id, ownerConfirmed: true)
        XCTAssertThrowsError(try engine.readSharedNote(grantId: grant.id, readerId: bob.id))
    }

    func testCaptureGeometryAndCoreImageStraightenCropAnnotate() throws {
        let rotated = MeetingCaptureGeometry.orientedSource(CGSize(width: 1920, height: 1080), turns: 1)
        XCTAssertEqual(rotated.width, 1080)
        XCTAssertEqual(rotated.height, 1920)
        XCTAssertEqual(MeetingCaptureGeometry.canvasRatio(source: CGSize(width: 100, height: 100), choice: "16:9"), 16.0 / 9.0, accuracy: 0.001)

        // Create a synthetic 200x120 CGImage and run full straighten + crop + annotate pipeline
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: 200,
            height: 120,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            XCTFail("Failed to allocate synthetic CGContext")
            return
        }
        ctx.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
        guard let sourceImage = ctx.makeImage() else {
            XCTFail("Failed to make synthetic CGImage")
            return
        }

        var state = CaptureWorkspaceState()
        state.quarterTurns = 1
        state.straightenCorners = [
            CapturePoint(x: 0.05, y: 0.05),
            CapturePoint(x: 0.95, y: 0.05),
            CapturePoint(x: 0.95, y: 0.95),
            CapturePoint(x: 0.05, y: 0.95),
        ]
        state.cropRect = CaptureCropRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        state.textClarity = true
        state.annotations = [
            CaptureAnnotationStroke(points: [CapturePoint(x: 0.2, y: 0.2), CapturePoint(x: 0.8, y: 0.8)])
        ]

        let processor = OperaMeetingCaptureProcessor()
        let rendered = processor.render(source: sourceImage, state: state)
        XCTAssertNotNil(rendered)
        XCTAssertGreaterThan(rendered?.width ?? 0, 10)
        XCTAssertGreaterThan(rendered?.height ?? 0, 10)
    }

    func testNineLanguageLocalizationForOperaMeetingStrings() {
        let samples = [
            ("会议工作台", "Meeting Workspace"),
            ("画面采集与标注", "Capture & Annotation"),
            ("多轨音视频", "Multi-Track Audio & Video"),
            ("参会权限与离会即撤", "Participants & Permissions"),
            ("会话交接与回滚", "Meeting Handoff & Rollback"),
            ("提案与安全门禁", "Proposals & Decisions"),
            ("决策评审与异议", "Decision Review & Objections"),
            ("可撤销共享纪要", "Shared Meeting Notes"),
            ("本机身份与连接", "Local Identity & Connections"),
        ]
        for (zh, en) in samples {
            for lang in AurumLanguage.allCases {
                let translated = aurumText(lang, zh, en)
                XCTAssertFalse(translated.isEmpty)
                if lang != .en && lang != .zhHans {
                    XCTAssertNotEqual(translated, en, "Missing translation for '\(en)' in \(lang.rawValue)")
                }
            }
        }
    }
}

