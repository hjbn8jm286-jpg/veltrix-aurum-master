import Combine
import Foundation

/// Persisted snapshot of the pure-Swift Opera Meeting engine.
public struct OperaMeetingStateSnapshot: Codable, Equatable, Sendable {
    public var sessions: [MeetingSessionRecord] = []
    public var activeSessionId: String? = nil
    public var participants: [MeetingParticipant] = []
    public var capabilityGrants: [MeetingCapabilityGrant] = []
    public var tracks: [MeetingTrackRecord] = []
    public var remoteMediaConfig: RemoteMediaServerConfig = RemoteMediaServerConfig()
    public var handoffs: [OperaMeetingHandoffRecord] = []
    public var handovers: [HostHandoverCase] = []
    public var proposals: [MeetingProposal] = []
    public var decisions: [MeetingDecisionRecord] = []
    public var perspectives: [MeetingPerspective] = []
    public var reviews: [DecisionReviewCase] = []
    public var sharedNotes: [SharedMeetingNote] = []
    public var sharedNoteGrants: [SharedNoteGrant] = []
    public var captureState: CaptureWorkspaceState = CaptureWorkspaceState()
    public var auditLog: [MeetingAuditEntry] = []

    public init() {}
}

/// Pure Swift Opera Meeting Engine — strictly zero-Python, zero internal codenames,
/// with hard `aurum_vita` isolation, `Active` + `vita_auto == 0` handoff enforcement,
/// least-privilege grants with revoke-on-leave, SHA-256 decision review hash chains,
/// revocable shared notes, and native Keychain Ed25519 identity + signed dual-node bridge.
public final class OperaMeetingEngine: ObservableObject {
    public static let allowedHandoffGrants: Set<String> = [
        "files",
        "recording",
        "transcription",
        "screen",
        "media",
    ]

    public static let allowedMeetingCapabilities: Set<String> = [
        "camera",
        "screen",
        "microphone",
        "annotate",
        "minutes",
        "files",
        "review",
        "share",
    ]

    @Published public private(set) var state: OperaMeetingStateSnapshot
    public let storageDirectory: URL
    public let identityBridge: OperaMeetingIdentityBridge
    public let captureProcessor: OperaMeetingCaptureProcessor

    private let stateFileURL: URL

    public init(storageDirectory: URL? = nil, useKeychain: Bool = true) {
        let dir: URL
        if let custom = storageDirectory {
            dir = custom
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            dir = appSupport.appendingPathComponent("AURUM-IV/OperaMeeting", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.storageDirectory = dir
        self.stateFileURL = dir.appendingPathComponent("meeting-state.json")
        self.identityBridge = OperaMeetingIdentityBridge(storageDirectory: dir, useKeychain: useKeychain)
        self.captureProcessor = OperaMeetingCaptureProcessor()

        if let data = try? Data(contentsOf: stateFileURL),
           let decoded = try? JSONDecoder().decode(OperaMeetingStateSnapshot.self, from: data) {
            self.state = decoded
        } else {
            self.state = OperaMeetingStateSnapshot()
        }
    }

    // MARK: - Persistence & Helpers

    private func persist() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(state) {
            try? data.write(to: stateFileURL, options: [.atomic])
        }
    }

    private func log(_ event: String, _ summary: String) {
        state.auditLog.insert(MeetingAuditEntry(event: event, summary: summary), at: 0)
        if state.auditLog.count > 200 {
            state.auditLog.removeLast(state.auditLog.count - 200)
        }
    }

    /// Hard isolation checks the persisted classification ONLY — never display names.
    private func refuseIfAurumVita(_ participantId: String, context: String) throws {
        if let p = state.participants.first(where: { $0.id == participantId }),
           p.isolation == .aurumVita {
            throw OperaMeetingError.isolationRefused(
                "Personal space isolation policy refused \(context) for this protected subject."
            )
        }
    }

    private func requireParticipant(_ participantId: String) throws -> MeetingParticipant {
        guard let p = state.participants.first(where: { $0.id == participantId }) else {
            throw OperaMeetingError.notFound("Participant not found.")
        }
        return p
    }

    private func requireUnfrozenSession(_ meetingId: String) throws -> MeetingSessionRecord {
        guard let s = state.sessions.first(where: { $0.id == meetingId }) else {
            throw OperaMeetingError.notFound("Meeting session not found.")
        }
        if s.isFrozen {
            throw OperaMeetingError.invalidState("Meeting session is currently frozen.")
        }
        return s
    }

    // MARK: - 1. Meeting Sessions

    @discardableResult
    public func createSession(title: String, hostParticipantId: String) throws -> MeetingSessionRecord {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OperaMeetingError.invalidInput("Meeting title cannot be empty.")
        }
        _ = try requireParticipant(hostParticipantId)
        try refuseIfAurumVita(hostParticipantId, context: "creating a meeting")
        let session = MeetingSessionRecord(title: trimmed, hostParticipantId: hostParticipantId)
        state.sessions.insert(session, at: 0)
        state.activeSessionId = session.id
        log("session.create", "Created meeting \(trimmed)")
        persist()
        return session
    }

    public func setSessionFrozen(_ meetingId: String, frozen: Bool) throws {
        guard let idx = state.sessions.firstIndex(where: { $0.id == meetingId }) else {
            throw OperaMeetingError.notFound("Meeting session not found.")
        }
        state.sessions[idx].isFrozen = frozen
        log(frozen ? "session.freeze" : "session.thaw", "Meeting \(meetingId) frozen=\(frozen)")
        persist()
    }

    public func selectSession(_ meetingId: String) {
        if state.sessions.contains(where: { $0.id == meetingId }) {
            state.activeSessionId = meetingId
            persist()
        }
    }

    // MARK: - 2. Participants, Least-Privilege Permissions & Revoke-on-Leave

    @discardableResult
    public func registerParticipant(
        displayName: String,
        role: String = "participant",
        isolation: MeetingIsolationClass = .ordinary
    ) throws -> MeetingParticipant {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OperaMeetingError.invalidInput("Participant display name cannot be empty.")
        }
        let participant = MeetingParticipant(displayName: trimmed, role: role, isolation: isolation)
        state.participants.append(participant)
        log("participant.register", "Registered \(trimmed) (isolation=\(isolation.rawValue.isEmpty ? "ordinary" : isolation.rawValue))")
        persist()
        return participant
    }

    public func joinMeeting(meetingId: String, participantId: String) throws {
        _ = try requireUnfrozenSession(meetingId)
        guard let idx = state.participants.firstIndex(where: { $0.id == participantId }) else {
            throw OperaMeetingError.notFound("Participant not found.")
        }
        try refuseIfAurumVita(participantId, context: "joining a meeting")
        state.participants[idx].inMeeting = true
        state.participants[idx].joinedAt = Date()
        state.participants[idx].leftAt = nil
        log("participant.join", "\(state.participants[idx].displayName) joined \(meetingId)")
        persist()
    }

    /// Automatic revoke-on-leave: revokes all active capability grants and stops all published tracks for this participant.
    @discardableResult
    public func leaveMeeting(meetingId: String, participantId: String) throws -> (revokedGrants: Int, stoppedTracks: Int) {
        guard let idx = state.participants.firstIndex(where: { $0.id == participantId }) else {
            throw OperaMeetingError.notFound("Participant not found.")
        }
        let now = Date()
        state.participants[idx].inMeeting = false
        state.participants[idx].leftAt = now

        var revokedGrants = 0
        for i in state.capabilityGrants.indices {
            if state.capabilityGrants[i].participantId == participantId,
               state.capabilityGrants[i].meetingId == meetingId,
               !state.capabilityGrants[i].revoked {
                state.capabilityGrants[i].revoked = true
                state.capabilityGrants[i].revokedAt = now
                revokedGrants += 1
            }
        }

        var stoppedTracks = 0
        for i in state.tracks.indices {
            if state.tracks[i].participantId == participantId,
               state.tracks[i].meetingId == meetingId,
               state.tracks[i].state != .stopped {
                state.tracks[i].state = .stopped
                state.tracks[i].updatedAt = now
                stoppedTracks += 1
            }
        }

        for i in state.handoffs.indices {
            if state.handoffs[i].participantId == participantId, !state.handoffs[i].revoked {
                state.handoffs[i].revoked = true
                state.handoffs[i].grants = []
            }
        }

        log("participant.leave", "\(state.participants[idx].displayName) left \(meetingId) (revoked \(revokedGrants) grants, stopped \(stoppedTracks) tracks)")
        persist()
        return (revokedGrants, stoppedTracks)
    }

    @discardableResult
    public func grantCapability(meetingId: String, participantId: String, capability: String) throws -> MeetingCapabilityGrant {
        _ = try requireUnfrozenSession(meetingId)
        _ = try requireParticipant(participantId)
        try refuseIfAurumVita(participantId, context: "granting meeting capability")
        guard Self.allowedMeetingCapabilities.contains(capability) else {
            throw OperaMeetingError.permissionDenied("Unsupported capability: \(capability)")
        }
        if let existing = state.capabilityGrants.first(where: {
            $0.meetingId == meetingId && $0.participantId == participantId && $0.capability == capability && !$0.revoked
        }) {
            return existing
        }
        let grant = MeetingCapabilityGrant(participantId: participantId, meetingId: meetingId, capability: capability)
        state.capabilityGrants.append(grant)
        log("permission.grant", "Granted \(capability) to \(participantId)")
        persist()
        return grant
    }

    public func revokeCapability(grantId: String) throws {
        guard let idx = state.capabilityGrants.firstIndex(where: { $0.id == grantId }) else {
            throw OperaMeetingError.notFound("Capability grant not found.")
        }
        state.capabilityGrants[idx].revoked = true
        state.capabilityGrants[idx].revokedAt = Date()
        log("permission.revoke", "Revoked grant \(grantId)")
        persist()
    }

    public func reviveRevokedGrant(grantId: String) throws {
        guard let grant = state.capabilityGrants.first(where: { $0.id == grantId }) else {
            throw OperaMeetingError.notFound("Capability grant not found.")
        }
        if grant.revoked {
            throw OperaMeetingError.permissionDenied("Revoked grants cannot be revived; issue a new explicit grant instead.")
        }
    }

    public func hasActiveCapability(meetingId: String, participantId: String, capability: String) -> Bool {
        state.capabilityGrants.contains(where: {
            $0.meetingId == meetingId && $0.participantId == participantId && $0.capability == capability && !$0.revoked
        })
    }

    // MARK: - 3. Multi-Track Media & Remote Server Config

    @discardableResult
    public func publishTrack(meetingId: String, participantId: String, kind: MeetingTrackKind) throws -> MeetingTrackRecord {
        _ = try requireUnfrozenSession(meetingId)
        let p = try requireParticipant(participantId)
        try refuseIfAurumVita(participantId, context: "publishing a media track")
        guard p.inMeeting else {
            throw OperaMeetingError.permissionDenied("Participant must join the meeting before publishing tracks.")
        }
        guard hasActiveCapability(meetingId: meetingId, participantId: participantId, capability: kind.rawValue) else {
            throw OperaMeetingError.permissionDenied("Least-privilege policy: explicit '\(kind.rawValue)' capability grant is required.")
        }
        if let idx = state.tracks.firstIndex(where: { $0.meetingId == meetingId && $0.participantId == participantId && $0.kind == kind }) {
            state.tracks[idx].state = .published
            state.tracks[idx].updatedAt = Date()
            persist()
            return state.tracks[idx]
        }
        let track = MeetingTrackRecord(meetingId: meetingId, participantId: participantId, kind: kind, state: .published)
        state.tracks.append(track)
        log("media.publish", "Published \(kind.rawValue) track for \(p.displayName)")
        persist()
        return track
    }

    @discardableResult
    public func setTrackState(trackId: String, newState: MeetingTrackState) throws -> MeetingTrackRecord {
        guard let idx = state.tracks.firstIndex(where: { $0.id == trackId }) else {
            throw OperaMeetingError.notFound("Media track not found.")
        }
        state.tracks[idx].state = newState
        state.tracks[idx].updatedAt = Date()
        log("media.state", "Track \(trackId) -> \(newState.rawValue)")
        persist()
        return state.tracks[idx]
    }

    public func updateRemoteMediaConfig(_ config: RemoteMediaServerConfig) {
        state.remoteMediaConfig = config
        log("media.config", "Updated remote media server config (remoteConfigured=\(config.isRemoteConfigured))")
        persist()
    }

    // MARK: - 4. Opera Handoff (Active + vita_auto == 0 + aurum_vita refusal)

    @discardableResult
    public func performOperaHandoff(
        inviteId: String,
        topic: String,
        participantId: String,
        relationState: String,
        vitaAuto: Int,
        requestedGrants: [String]
    ) throws -> OperaMeetingHandoffRecord {
        guard relationState == "Active" else {
            throw OperaMeetingError.permissionDenied("Meeting handoff requires an Active workspace relation.")
        }
        guard vitaAuto == 0 else {
            throw OperaMeetingError.permissionDenied("Workspace meetings cannot auto-join personal space (vita_auto must be 0).")
        }
        _ = try requireParticipant(participantId)
        try refuseIfAurumVita(participantId, context: "meeting handoff")

        let invalid = requestedGrants.filter { !Self.allowedHandoffGrants.contains($0) }
        guard invalid.isEmpty else {
            throw OperaMeetingError.permissionDenied("Disallowed handoff grants: \(invalid.joined(separator: ", "))")
        }

        let token = OperaMeetingHash.randomID(prefix: "auth")
        let record = OperaMeetingHandoffRecord(
            inviteId: inviteId,
            topic: topic,
            participantId: participantId,
            relationState: relationState,
            vitaAuto: 0,
            grants: requestedGrants,
            tempAuthToken: token
        )
        state.handoffs.insert(record, at: 0)
        log("handoff.open", "Opened handoff \(inviteId) with grants \(requestedGrants.joined(separator: ","))")
        persist()
        return record
    }

    public func useHandoffGrant(inviteId: String, grant: String, tempAuthToken: String, now: Date = Date()) throws {
        guard let record = state.handoffs.first(where: { $0.inviteId == inviteId }) else {
            throw OperaMeetingError.notFound("Handoff invite not found.")
        }
        guard !record.revoked else {
            throw OperaMeetingError.permissionDenied("Handoff has been revoked.")
        }
        guard record.tempAuthToken == tempAuthToken else {
            throw OperaMeetingError.permissionDenied("Invalid temporary authorization token.")
        }
        guard now <= record.expiresAt else {
            throw OperaMeetingError.permissionDenied("Temporary authorization token expired.")
        }
        guard record.grants.contains(grant) else {
            throw OperaMeetingError.permissionDenied("Requested grant '\(grant)' was not authorized in this handoff.")
        }
    }

    public func leaveOperaHandoff(inviteId: String) throws {
        guard let idx = state.handoffs.firstIndex(where: { $0.inviteId == inviteId }) else {
            throw OperaMeetingError.notFound("Handoff invite not found.")
        }
        state.handoffs[idx].revoked = true
        state.handoffs[idx].grants = []
        log("handoff.leave", "Revoked handoff \(inviteId) on leave")
        persist()
    }

    // MARK: - 5. Host / Session Handover, Zero-Inheritance Boundary & Rollback

    @discardableResult
    public func proposeHandover(
        meetingId: String,
        fromParticipantId: String,
        toParticipantId: String,
        mode: HostHandoverMode = .whole
    ) throws -> HostHandoverCase {
        let session = try requireUnfrozenSession(meetingId)
        _ = try requireParticipant(fromParticipantId)
        _ = try requireParticipant(toParticipantId)
        try refuseIfAurumVita(fromParticipantId, context: "host handover")
        try refuseIfAurumVita(toParticipantId, context: "host handover")
        guard fromParticipantId != toParticipantId else {
            throw OperaMeetingError.invalidInput("Incoming host must be a different participant.")
        }
        let handover = HostHandoverCase(
            meetingId: meetingId,
            fromParticipantId: fromParticipantId,
            toParticipantId: toParticipantId,
            mode: mode,
            previousHostId: session.hostParticipantId
        )
        state.handovers.insert(handover, at: 0)
        log("handover.propose", "Proposed handover \(handover.id) from \(fromParticipantId) to \(toParticipantId)")
        persist()
        return handover
    }

    @discardableResult
    public func verifyHandoverProvenance(caseId: String, rightsOK: Bool, hasConflict: Bool) throws -> HostHandoverCase {
        guard let idx = state.handovers.firstIndex(where: { $0.id == caseId }) else {
            throw OperaMeetingError.notFound("Handover case not found.")
        }
        guard rightsOK, !hasConflict else {
            throw OperaMeetingError.gateFailed("Handover provenance check failed: rights must be explicitly verified with zero conflicts.")
        }
        state.handovers[idx].provenanceVerified = true
        state.handovers[idx].status = .verified
        persist()
        return state.handovers[idx]
    }

    @discardableResult
    public func isolateHandoverPayload(caseId: String, payload: [String: String]) throws -> HostHandoverCase {
        guard let idx = state.handovers.firstIndex(where: { $0.id == caseId }) else {
            throw OperaMeetingError.notFound("Handover case not found.")
        }
        let forbidden = payload.keys.filter { HostHandoverCase.forbiddenTransferKeys.contains($0) }
        guard forbidden.isEmpty else {
            throw OperaMeetingError.securityViolation(
                "Zero-inheritance boundary blocked forbidden keys: \(forbidden.sorted().joined(separator: ", "))"
            )
        }
        let unknown = payload.keys.filter { !HostHandoverCase.allowedTransferKeys.contains($0) }
        guard unknown.isEmpty else {
            throw OperaMeetingError.invalidInput(
                "Unsupported handover payload keys: \(unknown.sorted().joined(separator: ", "))"
            )
        }
        state.handovers[idx].isolatedPayloadKeys = payload.keys.sorted()
        state.handovers[idx].status = .isolated
        persist()
        return state.handovers[idx]
    }

    @discardableResult
    public func switchHandover(caseId: String, approverId: String) throws -> HostHandoverCase {
        guard let idx = state.handovers.firstIndex(where: { $0.id == caseId }) else {
            throw OperaMeetingError.notFound("Handover case not found.")
        }
        try refuseIfAurumVita(approverId, context: "switching host handover")
        let h = state.handovers[idx]
        guard h.provenanceVerified else {
            throw OperaMeetingError.gateFailed("Provenance must be verified before switching host.")
        }
        guard let sIdx = state.sessions.firstIndex(where: { $0.id == h.meetingId }) else {
            throw OperaMeetingError.notFound("Meeting session not found.")
        }
        let now = Date()
        for gIdx in state.capabilityGrants.indices {
            if state.capabilityGrants[gIdx].meetingId == h.meetingId,
               state.capabilityGrants[gIdx].participantId == h.fromParticipantId,
               !state.capabilityGrants[gIdx].revoked {
                state.capabilityGrants[gIdx].revoked = true
                state.capabilityGrants[gIdx].revokedAt = now
            }
        }
        state.sessions[sIdx].hostParticipantId = h.toParticipantId
        state.handovers[idx].approvedBy = approverId
        state.handovers[idx].acceptedBy = h.toParticipantId
        state.handovers[idx].status = .switched
        log("handover.switch", "Switched host of \(h.meetingId) to \(h.toParticipantId)")
        persist()
        return state.handovers[idx]
    }

    @discardableResult
    public func rollbackHandover(caseId: String) throws -> HostHandoverCase {
        guard let idx = state.handovers.firstIndex(where: { $0.id == caseId }) else {
            throw OperaMeetingError.notFound("Handover case not found.")
        }
        let h = state.handovers[idx]
        if let sIdx = state.sessions.firstIndex(where: { $0.id == h.meetingId }) {
            state.sessions[sIdx].hostParticipantId = h.previousHostId
        }
        state.handovers[idx].status = .rolledBack
        log("handover.rollback", "Rolled back handover \(caseId) to host \(h.previousHostId)")
        persist()
        return state.handovers[idx]
    }

    // MARK: - 6. Proposals & Safety Gates

    @discardableResult
    public func createProposal(
        meetingId: String,
        authorId: String,
        title: String,
        summary: String,
        evidenceNotes: [String]
    ) throws -> MeetingProposal {
        _ = try requireUnfrozenSession(meetingId)
        _ = try requireParticipant(authorId)
        try refuseIfAurumVita(authorId, context: "submitting a proposal")
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OperaMeetingError.invalidInput("Proposal title cannot be empty.")
        }
        let proposal = MeetingProposal(
            meetingId: meetingId,
            authorId: authorId,
            title: title,
            summary: summary,
            evidenceNotes: evidenceNotes
        )
        state.proposals.insert(proposal, at: 0)
        log("proposal.create", "Submitted proposal '\(title)'")
        persist()
        return proposal
    }

    @discardableResult
    public func evaluateProposalGates(
        proposalId: String,
        safetyOK: Bool,
        regressionOK: Bool,
        score: Double? = nil
    ) throws -> MeetingProposal {
        guard let idx = state.proposals.firstIndex(where: { $0.id == proposalId }) else {
            throw OperaMeetingError.notFound("Proposal not found.")
        }
        state.proposals[idx].safetyGatePassed = safetyOK
        state.proposals[idx].regressionGatePassed = regressionOK
        state.proposals[idx].score = score
        if safetyOK && regressionOK && !state.proposals[idx].evidenceNotes.isEmpty {
            state.proposals[idx].status = .gated
        } else {
            state.proposals[idx].status = .rejected
            persist()
            throw OperaMeetingError.gateFailed("Proposal failed evidence, safety, or regression gate.")
        }
        log("proposal.gate", "Proposal \(proposalId) passed safety and regression gates")
        persist()
        return state.proposals[idx]
    }

    @discardableResult
    public func acceptProposal(proposalId: String, approverId: String) throws -> MeetingProposal {
        guard let idx = state.proposals.firstIndex(where: { $0.id == proposalId }) else {
            throw OperaMeetingError.notFound("Proposal not found.")
        }
        try refuseIfAurumVita(approverId, context: "accepting a proposal")
        let prop = state.proposals[idx]
        guard prop.safetyGatePassed && prop.regressionGatePassed && !prop.evidenceNotes.isEmpty else {
            throw OperaMeetingError.gateFailed("Cannot accept proposal until evidence, safety, and regression gates pass.")
        }
        state.proposals[idx].status = .accepted
        log("proposal.accept", "Accepted proposal '\(prop.title)'")
        persist()
        return state.proposals[idx]
    }

    // MARK: - 7. Decision Review, Objections & Verifiable SHA-256 Hash Chain

    @discardableResult
    public func recordDecision(meetingId: String, body: String) throws -> MeetingDecisionRecord {
        _ = try requireUnfrozenSession(meetingId)
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OperaMeetingError.invalidInput("Decision text cannot be empty.")
        }
        let record = MeetingDecisionRecord(meetingId: meetingId, body: trimmed)
        state.decisions.insert(record, at: 0)
        log("decision.record", "Recorded decision \(record.id)")
        persist()
        return record
    }

    @discardableResult
    public func submitPerspective(
        decisionId: String,
        participantId: String,
        stance: String,
        rationale: String
    ) throws -> MeetingPerspective {
        guard state.decisions.contains(where: { $0.id == decisionId }) else {
            throw OperaMeetingError.notFound("Decision not found.")
        }
        _ = try requireParticipant(participantId)
        try refuseIfAurumVita(participantId, context: "submitting a perspective")
        let p = MeetingPerspective(decisionId: decisionId, participantId: participantId, stance: stance, rationale: rationale)
        state.perspectives.insert(p, at: 0)
        persist()
        return p
    }

    @discardableResult
    public func openDecisionReview(decisionId: String, openerId: String, rightsOK: Bool) throws -> DecisionReviewCase {
        guard let dec = state.decisions.first(where: { $0.id == decisionId }) else {
            throw OperaMeetingError.notFound("Decision not found.")
        }
        _ = try requireUnfrozenSession(dec.meetingId)
        _ = try requireParticipant(openerId)
        try refuseIfAurumVita(openerId, context: "opening a decision review")
        guard rightsOK else {
            throw OperaMeetingError.gateFailed("Explicit reviewer rights confirmation is required.")
        }
        let review = DecisionReviewCase(
            decisionId: dec.id,
            meetingId: dec.meetingId,
            openerId: openerId,
            originalSHA256: dec.sha256
        )
        state.reviews.insert(review, at: 0)
        log("review.open", "Opened review \(review.id) for decision \(dec.id)")
        persist()
        return review
    }

    @discardableResult
    public func attachCounterEvidence(
        reviewId: String,
        participantId: String,
        body: String,
        isObjection: Bool,
        rightsOK: Bool
    ) throws -> DecisionCounterEvidence {
        guard let idx = state.reviews.firstIndex(where: { $0.id == reviewId }) else {
            throw OperaMeetingError.notFound("Decision review not found.")
        }
        guard state.reviews[idx].status == "open" else {
            throw OperaMeetingError.invalidState("Cannot attach evidence to a closed review.")
        }
        _ = try requireParticipant(participantId)
        try refuseIfAurumVita(participantId, context: "attaching counter-evidence")
        guard rightsOK else {
            throw OperaMeetingError.gateFailed("Explicit contributor rights confirmation is required.")
        }
        let item = DecisionCounterEvidence(participantId: participantId, body: body, isObjection: isObjection)
        state.reviews[idx].counterEvidence.append(item)
        log("review.evidence", "Attached \(isObjection ? "objection" : "evidence") to review \(reviewId)")
        persist()
        return item
    }

    @discardableResult
    public func closeDecisionReview(
        reviewId: String,
        closerId: String,
        outcome: DecisionReviewOutcome,
        rightsOK: Bool,
        quorumOK: Bool,
        auditOK: Bool,
        amendment: String = ""
    ) throws -> DecisionReviewCase {
        guard let idx = state.reviews.firstIndex(where: { $0.id == reviewId }) else {
            throw OperaMeetingError.notFound("Decision review not found.")
        }
        let review = state.reviews[idx]
        guard let dec = state.decisions.first(where: { $0.id == review.decisionId }) else {
            throw OperaMeetingError.notFound("Original decision not found.")
        }
        _ = try requireUnfrozenSession(review.meetingId)
        _ = try requireParticipant(closerId)
        try refuseIfAurumVita(closerId, context: "closing a decision review")
        guard review.status == "open" else {
            throw OperaMeetingError.invalidState("Decision review is already closed.")
        }
        guard rightsOK && quorumOK && auditOK else {
            throw OperaMeetingError.gateFailed("Rights, quorum, and audit checks must all be explicitly true.")
        }
        guard dec.sha256 == review.originalSHA256 else {
            throw OperaMeetingError.integrityCheckFailed("Original decision hash changed before close.")
        }
        if outcome == .amended && amendment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw OperaMeetingError.gateFailed("Amended outcome requires explicit amendment text.")
        }

        let outcomeHash = OperaMeetingHash.sha256Hex([
            "review_id": reviewId,
            "outcome": outcome.rawValue,
            "amendment": amendment,
            "original": dec.sha256,
        ])
        let linkHash = OperaMeetingHash.sha256Hex([
            "original_sha256": dec.sha256,
            "outcome_sha256": outcomeHash,
        ])

        state.reviews[idx].status = "closed"
        state.reviews[idx].outcome = outcome
        state.reviews[idx].amendment = amendment
        state.reviews[idx].outcomeSHA256 = outcomeHash
        state.reviews[idx].linkSHA256 = linkHash
        try verifyDecisionReviewChain(reviewId: reviewId)
        log("review.close", "Closed review \(reviewId) with outcome \(outcome.rawValue)")
        persist()
        return state.reviews[idx]
    }

    public func verifyDecisionReviewChain(reviewId: String) throws {
        guard let review = state.reviews.first(where: { $0.id == reviewId }) else {
            throw OperaMeetingError.notFound("Decision review not found.")
        }
        guard let dec = state.decisions.first(where: { $0.id == review.decisionId }) else {
            throw OperaMeetingError.notFound("Original decision not found.")
        }
        let expectedDecision = OperaMeetingHash.sha256Hex(["decision_id": dec.id, "body": dec.body])
        guard dec.sha256 == expectedDecision, review.originalSHA256 == dec.sha256 else {
            throw OperaMeetingError.integrityCheckFailed("Decision hash chain broken: original record tampered.")
        }
        for item in review.counterEvidence {
            let expectedItem = OperaMeetingHash.sha256Hex(["body": item.body, "subject": item.participantId])
            guard item.sha256 == expectedItem else {
                throw OperaMeetingError.integrityCheckFailed("Counter-evidence hash chain broken.")
            }
        }
        if review.status == "closed" {
            guard let outcome = review.outcome,
                  let outcomeHash = review.outcomeSHA256,
                  let linkHash = review.linkSHA256
            else {
                throw OperaMeetingError.integrityCheckFailed("Closed review is missing required hash links.")
            }
            let expectedOutcome = OperaMeetingHash.sha256Hex([
                "review_id": reviewId,
                "outcome": outcome.rawValue,
                "amendment": review.amendment,
                "original": dec.sha256,
            ])
            guard outcomeHash == expectedOutcome else {
                throw OperaMeetingError.integrityCheckFailed("Review outcome hash mismatch.")
            }
            let expectedLink = OperaMeetingHash.sha256Hex([
                "original_sha256": dec.sha256,
                "outcome_sha256": outcomeHash,
            ])
            guard linkHash == expectedLink else {
                throw OperaMeetingError.integrityCheckFailed("Review link hash mismatch.")
            }
        }
    }

    public func _mutateDecisionBodyForTamperTest(decisionId: String, tamperedBody: String) {
        if let idx = state.decisions.firstIndex(where: { $0.id == decisionId }) {
            state.decisions[idx].body = tamperedBody
        }
    }

    // MARK: - 8. Revocable Shared Meeting Notes

    @discardableResult
    public func createSharedNote(
        meetingId: String,
        ownerId: String,
        title: String,
        body: String,
        scope: [String] = ["summary"],
        rightsOK: Bool
    ) throws -> SharedMeetingNote {
        _ = try requireUnfrozenSession(meetingId)
        _ = try requireParticipant(ownerId)
        try refuseIfAurumVita(ownerId, context: "creating a shared meeting note")
        guard rightsOK else {
            throw OperaMeetingError.gateFailed("Explicit owner rights confirmation is required.")
        }
        let lower = body.lowercased()
        for forbidden in SharedMeetingNote.forbiddenSecretPatterns where lower.contains(forbidden) {
            throw OperaMeetingError.securityViolation("Shared meeting notes cannot contain private keys or credentials.")
        }
        let note = SharedMeetingNote(meetingId: meetingId, ownerId: ownerId, title: title, body: body, scope: scope)
        state.sharedNotes.insert(note, at: 0)
        log("notes.create", "Created shared meeting note '\(title)'")
        persist()
        return note
    }

    @discardableResult
    public func grantSharedNoteAccess(noteId: String, ownerId: String, recipientId: String, ownerConfirmed: Bool) throws -> SharedNoteGrant {
        guard let note = state.sharedNotes.first(where: { $0.id == noteId }) else {
            throw OperaMeetingError.notFound("Shared note not found.")
        }
        guard note.ownerId == ownerId, ownerConfirmed else {
            throw OperaMeetingError.permissionDenied("Only the note owner with explicit confirmation can grant access.")
        }
        _ = try requireParticipant(recipientId)
        try refuseIfAurumVita(recipientId, context: "sharing meeting notes")
        let grant = SharedNoteGrant(noteId: noteId, ownerId: ownerId, recipientId: recipientId)
        state.sharedNoteGrants.insert(grant, at: 0)
        log("notes.grant", "Granted note \(noteId) access to \(recipientId)")
        persist()
        return grant
    }

    public func readSharedNote(grantId: String, readerId: String) throws -> SharedMeetingNote {
        try refuseIfAurumVita(readerId, context: "reading shared meeting notes")
        guard let grant = state.sharedNoteGrants.first(where: { $0.id == grantId }) else {
            throw OperaMeetingError.notFound("Share grant not found.")
        }
        guard !grant.revoked else {
            throw OperaMeetingError.permissionDenied("Access to this shared note has been revoked.")
        }
        guard grant.recipientId == readerId else {
            throw OperaMeetingError.permissionDenied("Share grant is scoped to a different recipient.")
        }
        guard let note = state.sharedNotes.first(where: { $0.id == grant.noteId }) else {
            throw OperaMeetingError.notFound("Shared note not found.")
        }
        return note
    }

    public func revokeSharedNoteAccess(grantId: String, ownerId: String, ownerConfirmed: Bool) throws {
        guard let idx = state.sharedNoteGrants.firstIndex(where: { $0.id == grantId }) else {
            throw OperaMeetingError.notFound("Share grant not found.")
        }
        guard state.sharedNoteGrants[idx].ownerId == ownerId, ownerConfirmed else {
            throw OperaMeetingError.permissionDenied("Only the note owner with explicit confirmation can revoke access.")
        }
        state.sharedNoteGrants[idx].revoked = true
        state.sharedNoteGrants[idx].revokedAt = Date()
        log("notes.revoke", "Revoked shared note grant \(grantId)")
        persist()
    }

    // MARK: - 9. Capture State Updates

    public func updateCaptureState(_ update: (inout CaptureWorkspaceState) -> Void) {
        update(&state.captureState)
        persist()
    }
}

