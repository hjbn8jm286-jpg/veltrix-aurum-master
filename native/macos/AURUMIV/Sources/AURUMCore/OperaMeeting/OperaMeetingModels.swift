import CryptoKit
import Foundation

// MARK: - Errors

public enum OperaMeetingError: Error, LocalizedError, Equatable, Sendable {
    case isolationRefused(String)
    case permissionDenied(String)
    case invalidState(String)
    case gateFailed(String)
    case integrityCheckFailed(String)
    case notFound(String)
    case invalidInput(String)
    case securityViolation(String)

    public var errorDescription: String? {
        switch self {
        case .isolationRefused(let msg): return msg
        case .permissionDenied(let msg): return msg
        case .invalidState(let msg): return msg
        case .gateFailed(let msg): return msg
        case .integrityCheckFailed(let msg): return msg
        case .notFound(let msg): return msg
        case .invalidInput(let msg): return msg
        case .securityViolation(let msg): return msg
        }
    }
}

// MARK: - Canonical SHA-256 Hashing

public enum OperaMeetingHash {
    public static func sha256Hex(_ fields: [String: String]) -> String {
        let sorted = fields.keys.sorted().map { "\($0)=\(fields[$0] ?? "")" }.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(sorted.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func randomID(prefix: String) -> String {
        let raw = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        return "\(prefix)_\(raw)"
    }
}

// MARK: - Isolation & Participants

public enum MeetingIsolationClass: String, Codable, CaseIterable, Sendable {
    case ordinary = ""
    case aurumVita = "aurum_vita"
}

public struct MeetingParticipant: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var displayName: String
    public var role: String
    public var isolation: MeetingIsolationClass
    public var inMeeting: Bool
    public var joinedAt: Date?
    public var leftAt: Date?

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "member"),
        displayName: String,
        role: String = "participant",
        isolation: MeetingIsolationClass = .ordinary,
        inMeeting: Bool = false,
        joinedAt: Date? = nil,
        leftAt: Date? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.role = role
        self.isolation = isolation
        self.inMeeting = inMeeting
        self.joinedAt = joinedAt
        self.leftAt = leftAt
    }
}

public struct MeetingCapabilityGrant: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let participantId: String
    public let meetingId: String
    public let capability: String
    public let grantedAt: Date
    public var revoked: Bool
    public var revokedAt: Date?

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "grant"),
        participantId: String,
        meetingId: String,
        capability: String,
        grantedAt: Date = Date(),
        revoked: Bool = false,
        revokedAt: Date? = nil
    ) {
        self.id = id
        self.participantId = participantId
        self.meetingId = meetingId
        self.capability = capability
        self.grantedAt = grantedAt
        self.revoked = revoked
        self.revokedAt = revokedAt
    }
}

// MARK: - Multi-Track Media & Remote Server Config

public enum MeetingTrackKind: String, Codable, CaseIterable, Sendable {
    case camera
    case screen
    case microphone
}

public enum MeetingTrackState: String, Codable, CaseIterable, Sendable {
    case published
    case muted
    case stopped
}

public struct MeetingTrackRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let meetingId: String
    public let participantId: String
    public let kind: MeetingTrackKind
    public var state: MeetingTrackState
    public var updatedAt: Date

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "track"),
        meetingId: String,
        participantId: String,
        kind: MeetingTrackKind,
        state: MeetingTrackState = .published,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.meetingId = meetingId
        self.participantId = participantId
        self.kind = kind
        self.state = state
        self.updatedAt = updatedAt
    }
}

public struct RemoteMediaServerConfig: Codable, Equatable, Sendable {
    public var serverURL: String
    public var apiKeyLabel: String
    public var roomPrefix: String
    public var hasCredentialsConfigured: Bool

    public init(
        serverURL: String = "",
        apiKeyLabel: String = "",
        roomPrefix: String = "opera-meet",
        hasCredentialsConfigured: Bool = false
    ) {
        self.serverURL = serverURL
        self.apiKeyLabel = apiKeyLabel
        self.roomPrefix = roomPrefix
        self.hasCredentialsConfigured = hasCredentialsConfigured
    }

    public var isRemoteConfigured: Bool {
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let validScheme = trimmed.hasPrefix("wss://") || trimmed.hasPrefix("https://")
        let isLoopback = trimmed.contains("127.0.0.1") || trimmed.contains("localhost")
        return validScheme && !isLoopback && hasCredentialsConfigured && !apiKeyLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

// MARK: - Opera Handoff & Host/Session Handover

public struct OperaMeetingHandoffRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let inviteId: String
    public let topic: String
    public let participantId: String
    public let relationState: String
    public let vitaAuto: Int
    public var grants: [String]
    public var tempAuthToken: String
    public let issuedAt: Date
    public let expiresAt: Date
    public var revoked: Bool

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "handoff"),
        inviteId: String,
        topic: String,
        participantId: String,
        relationState: String,
        vitaAuto: Int,
        grants: [String],
        tempAuthToken: String,
        issuedAt: Date = Date(),
        expiresAt: Date = Date().addingTimeInterval(300),
        revoked: Bool = false
    ) {
        self.id = id
        self.inviteId = inviteId
        self.topic = topic
        self.participantId = participantId
        self.relationState = relationState
        self.vitaAuto = vitaAuto
        self.grants = grants
        self.tempAuthToken = tempAuthToken
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.revoked = revoked
    }
}

public enum HostHandoverMode: String, Codable, CaseIterable, Sendable {
    case whole
    case partial
    case oneToMany = "one_to_many"
    case manyToOne = "many_to_one"
}

public enum HostHandoverStatus: String, Codable, Equatable, Sendable {
    case proposed
    case verified
    case approved
    case accepted
    case isolated
    case switched
    case rolledBack = "rolled_back"
}

public struct HostHandoverCase: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let meetingId: String
    public let fromParticipantId: String
    public let toParticipantId: String
    public let mode: HostHandoverMode
    public var status: HostHandoverStatus
    public var provenanceVerified: Bool
    public var approvedBy: String?
    public var acceptedBy: String?
    public var isolatedPayloadKeys: [String]
    public var previousHostId: String
    public var zeroInheritanceEnforced: Bool
    public let createdAt: Date

    public static let forbiddenTransferKeys: Set<String> = [
        "private_key",
        "credential",
        "credentials",
        "third_party_confidential",
        "credit",
        "balance",
        "aurum_vita",
        "aurum_vita_key",
    ]

    public static let allowedTransferKeys: Set<String> = [
        "content",
        "mission",
        "tasks",
        "governance",
        "data_access",
        "tech_license",
        "contract_obligations",
        "resource_rights",
    ]

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "handover"),
        meetingId: String,
        fromParticipantId: String,
        toParticipantId: String,
        mode: HostHandoverMode = .whole,
        status: HostHandoverStatus = .proposed,
        provenanceVerified: Bool = false,
        approvedBy: String? = nil,
        acceptedBy: String? = nil,
        isolatedPayloadKeys: [String] = [],
        previousHostId: String,
        zeroInheritanceEnforced: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.meetingId = meetingId
        self.fromParticipantId = fromParticipantId
        self.toParticipantId = toParticipantId
        self.mode = mode
        self.status = status
        self.provenanceVerified = provenanceVerified
        self.approvedBy = approvedBy
        self.acceptedBy = acceptedBy
        self.isolatedPayloadKeys = isolatedPayloadKeys
        self.previousHostId = previousHostId
        self.zeroInheritanceEnforced = zeroInheritanceEnforced
        self.createdAt = createdAt
    }
}

// MARK: - Proposals & Safety Gates

public enum MeetingProposalStatus: String, Codable, Equatable, Sendable {
    case draft
    case gated
    case selected
    case accepted
    case rejected
}

public struct MeetingProposal: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let meetingId: String
    public let authorId: String
    public var title: String
    public var summary: String
    public var evidenceNotes: [String]
    public var safetyGatePassed: Bool
    public var regressionGatePassed: Bool
    public var score: Double?
    public var status: MeetingProposalStatus
    public let createdAt: Date

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "prop"),
        meetingId: String,
        authorId: String,
        title: String,
        summary: String,
        evidenceNotes: [String] = [],
        safetyGatePassed: Bool = false,
        regressionGatePassed: Bool = false,
        score: Double? = nil,
        status: MeetingProposalStatus = .draft,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.meetingId = meetingId
        self.authorId = authorId
        self.title = title
        self.summary = summary
        self.evidenceNotes = evidenceNotes
        self.safetyGatePassed = safetyGatePassed
        self.regressionGatePassed = regressionGatePassed
        self.score = score
        self.status = status
        self.createdAt = createdAt
    }
}

// MARK: - Decision Review, Objections & SHA-256 Hash Chain

public enum DecisionReviewOutcome: String, Codable, CaseIterable, Sendable {
    case upheld
    case amended
    case remanded
    case revoked
}

public struct MeetingDecisionRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let meetingId: String
    public var body: String
    public var sha256: String
    public let createdAt: Date

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "dec"),
        meetingId: String,
        body: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.meetingId = meetingId
        self.body = body
        self.sha256 = OperaMeetingHash.sha256Hex(["decision_id": id, "body": body])
        self.createdAt = createdAt
    }
}

public struct MeetingPerspective: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let decisionId: String
    public let participantId: String
    public let stance: String
    public let rationale: String
    public let createdAt: Date

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "persp"),
        decisionId: String,
        participantId: String,
        stance: String,
        rationale: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.decisionId = decisionId
        self.participantId = participantId
        self.stance = stance
        self.rationale = rationale
        self.createdAt = createdAt
    }
}

public struct DecisionCounterEvidence: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let participantId: String
    public var body: String
    public let isObjection: Bool
    public var sha256: String
    public let createdAt: Date

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "evid"),
        participantId: String,
        body: String,
        isObjection: Bool,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.participantId = participantId
        self.body = body
        self.isObjection = isObjection
        self.sha256 = OperaMeetingHash.sha256Hex(["body": body, "subject": participantId])
        self.createdAt = createdAt
    }
}

public struct DecisionReviewCase: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let decisionId: String
    public let meetingId: String
    public let openerId: String
    public var status: String
    public let originalSHA256: String
    public var counterEvidence: [DecisionCounterEvidence]
    public var outcome: DecisionReviewOutcome?
    public var amendment: String
    public var outcomeSHA256: String?
    public var linkSHA256: String?
    public let createdAt: Date

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "rev"),
        decisionId: String,
        meetingId: String,
        openerId: String,
        originalSHA256: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.decisionId = decisionId
        self.meetingId = meetingId
        self.openerId = openerId
        self.status = "open"
        self.originalSHA256 = originalSHA256
        self.counterEvidence = []
        self.outcome = nil
        self.amendment = ""
        self.outcomeSHA256 = nil
        self.linkSHA256 = nil
        self.createdAt = createdAt
    }
}

// MARK: - Revocable Shared Meeting Notes

public struct SharedMeetingNote: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let meetingId: String
    public let ownerId: String
    public var title: String
    public var body: String
    public var scope: [String]
    public let createdAt: Date

    public static let forbiddenSecretPatterns: [String] = [
        "private_key",
        "begin private key",
        "aurum_vita_key",
        "credential",
        "credentials",
    ]

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "note"),
        meetingId: String,
        ownerId: String,
        title: String,
        body: String,
        scope: [String] = ["summary"],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.meetingId = meetingId
        self.ownerId = ownerId
        self.title = title
        self.body = body
        self.scope = scope
        self.createdAt = createdAt
    }
}

public struct SharedNoteGrant: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let noteId: String
    public let ownerId: String
    public let recipientId: String
    public var revoked: Bool
    public let grantedAt: Date
    public var revokedAt: Date?

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "sgrant"),
        noteId: String,
        ownerId: String,
        recipientId: String,
        revoked: Bool = false,
        grantedAt: Date = Date(),
        revokedAt: Date? = nil
    ) {
        self.id = id
        self.noteId = noteId
        self.ownerId = ownerId
        self.recipientId = recipientId
        self.revoked = revoked
        self.grantedAt = grantedAt
        self.revokedAt = revokedAt
    }
}

// MARK: - Meeting Session & Audit Log

public struct MeetingAuditEntry: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let timestamp: Date
    public let event: String
    public let summary: String

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "log"),
        timestamp: Date = Date(),
        event: String,
        summary: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.event = event
        self.summary = summary
    }
}

public struct MeetingSessionRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var title: String
    public var hostParticipantId: String
    public var isFrozen: Bool
    public let createdAt: Date

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "meet"),
        title: String,
        hostParticipantId: String,
        isFrozen: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.hostParticipantId = hostParticipantId
        self.isFrozen = isFrozen
        self.createdAt = createdAt
    }
}

