import Foundation

/// Strictly 4 primary navigation tabs (Master Directive Ch. 4 & NATIVITAS Ch. 5).
public enum AurumMainTab: String, CaseIterable, Identifiable, Sendable {
    case chat
    case letters
    case memory
    case me

    public var id: String { rawValue }

    public var enTitle: String {
        switch self {
        case .chat: return "Chat"
        case .letters: return "Letters"
        case .memory: return "Memory"
        case .me: return "Me"
        }
    }

    public var zhTitle: String {
        switch self {
        case .chat: return "聊天"
        case .letters: return "书信"
        case .memory: return "回忆"
        case .me: return "我的"
        }
    }

    public var systemImage: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right"
        case .letters: return "envelope"
        case .memory: return "book.closed"
        case .me: return "person.crop.circle"
        }
    }
}

public enum AurumAppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case dark
    case light
    case system

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .dark: return "曜石深色"
        case .light: return "象牙浅色"
        case .system: return "跟随系统"
        }
    }
}

// MARK: - Dynamic JSON helper for flexible nested fields

public enum JSONValue: Codable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let i = try? c.decode(Int.self) { self = .int(i); return }
        if let d = try? c.decode(Double.self) { self = .double(d); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let a = try? c.decode([JSONValue].self) { self = .array(a); return }
        if let o = try? c.decode([String: JSONValue].self) { self = .object(o); return }
        self = .null
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .bool(let b): try c.encode(b)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        case .null: try c.encodeNil()
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }
    public var intValue: Int? {
        if case .int(let i) = self { return i }
        return nil
    }
    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }
    public var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }
    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public func prettyJSONString() -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(self), let s = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return s
    }
}

// MARK: - Domain Models (Mapped 1:1 to real aurum_iv engines)

public struct AurumIdentity: Codable, Equatable, Sendable {
    public let vid: String
    public let displayName: String
    public let deviceId: String
    public let deviceLabel: String

    enum CodingKeys: String, CodingKey {
        case vid
        case displayName = "display_name"
        case deviceId = "device_id"
        case deviceLabel = "device_label"
    }
}

public struct AurumBinding: Codable, Equatable, Sendable {
    public let relationshipId: String
    public let peerVid: String
    public let peerDisplayName: String?
    public let boundAt: String?

    enum CodingKeys: String, CodingKey {
        case relationshipId = "relationship_id"
        case peerVid = "peer_vid"
        case peerDisplayName = "peer_display_name"
        case boundAt = "bound_at"
    }
}

public struct AurumBindingStatus: Codable, Equatable, Sendable {
    public let bound: Bool
    public let binding: AurumBinding?
    public let pendingInvites: [AurumInvite]?

    enum CodingKeys: String, CodingKey {
        case bound
        case binding
        case pendingInvites = "pending_invites"
    }
}

public struct AurumInvite: Codable, Identifiable, Equatable, Sendable {
    public let inviteId: String
    public let inviteCode: String?
    public let inviteToken: String?
    public let status: String?
    public let inviteeVid: String?
    public let expiresAt: String?

    public var id: String { inviteId }

    enum CodingKeys: String, CodingKey {
        case inviteId = "invite_id"
        case inviteCode = "invite_code"
        case inviteToken = "invite_token"
        case status
        case inviteeVid = "invitee_vid"
        case expiresAt = "expires_at"
    }
}

public struct AurumDomainInfo: Codable, Equatable, Sendable {
    public let domainSlug: String?
    public let vosPrivateUri: String?
    public let vmailPrivateDomain: String?
    public let myVmailAddress: String?
    public let peerVmailAddress: String?
    public let customAlias: String?
    public let pendingCustomAlias: String?
    public let publicDnsDeployed: Bool?

    enum CodingKeys: String, CodingKey {
        case domainSlug = "domain_slug"
        case vosPrivateUri = "vos_private_uri"
        case vmailPrivateDomain = "vmail_private_domain"
        case myVmailAddress = "my_vmail_address"
        case peerVmailAddress = "peer_vmail_address"
        case customAlias = "custom_alias"
        case pendingCustomAlias = "pending_custom_alias"
        case publicDnsDeployed = "public_dns_deployed"
    }
}

public struct AurumAttachmentDescriptor: Codable, Equatable, Sendable {
    public let attachmentId: String?
    public let filename: String?
    public let mimeType: String?
    public let sizeBytes: Int?
    public let chunked: Bool?
    public let chunkCount: Int?

    enum CodingKeys: String, CodingKey {
        case attachmentId = "attachment_id"
        case filename
        case mimeType = "mime_type"
        case sizeBytes = "size_bytes"
        case chunked
        case chunkCount = "chunk_count"
    }
}

public struct AurumMessage: Codable, Identifiable, Equatable, Sendable {
    public let msgId: String
    public let direction: String
    public let kind: String?
    public let text: String?
    public let caption: String?
    public let quotePreview: String?
    public let replyTo: String?
    public let createdAt: String?
    public let deliveryState: String?
    public let edited: Bool?
    public let recalled: Bool?
    public let favorited: Bool?
    public let reactions: [String: String]?
    public let attachment: AurumAttachmentDescriptor?

    public var id: String { msgId }

    enum CodingKeys: String, CodingKey {
        case msgId = "msg_id"
        case direction
        case kind
        case text
        case caption
        case quotePreview = "quote_preview"
        case replyTo = "reply_to"
        case createdAt = "created_at"
        case deliveryState = "delivery_state"
        case edited
        case recalled
        case favorited
        case reactions
        case attachment
    }
}

public struct AurumLetter: Codable, Identifiable, Equatable, Sendable {
    public let letterId: String
    public let title: String?
    public let body: String?
    public let stationery: String?
    public let senderName: String?
    public let direction: String?
    public let createdAt: String?
    public let unlockAt: String?
    public let isCapsule: Bool?
    public let locked: Bool?

    public var id: String { letterId }

    enum CodingKeys: String, CodingKey {
        case letterId = "letter_id"
        case title
        case body
        case stationery
        case senderName = "sender_name"
        case direction
        case createdAt = "created_at"
        case unlockAt = "unlock_at"
        case isCapsule = "is_capsule"
        case locked
    }
}

public struct AurumMemoryItem: Codable, Identifiable, Equatable, Sendable {
    public let memoryId: String
    public let title: String
    public let story: String
    public let memoryType: String?
    public let memoryDate: String?
    public let createdAt: String?
    public let authorName: String?
    public let starred: Bool?
    public let version: Int?
    public let likesCount: Int?
    public let commentsCount: Int?
    public let isArchiveEntry: Bool?

    public var id: String { memoryId }

    enum CodingKeys: String, CodingKey {
        case memoryId = "memory_id"
        case title
        case story
        case memoryType = "memory_type"
        case memoryDate = "memory_date"
        case createdAt = "created_at"
        case authorName = "author_name"
        case starred
        case version
        case likesCount = "likes_count"
        case commentsCount = "comments_count"
        case isArchiveEntry = "is_archive_entry"
    }
}

public struct AurumDevice: Codable, Identifiable, Equatable, Sendable {
    public let deviceId: String
    public let deviceLabel: String?
    public let status: String?

    public var id: String { deviceId }

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case deviceLabel = "device_label"
        case status
    }
}

public struct AurumBookTemplate: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let tagline: String

    public init(id: String, name: String, tagline: String) {
        self.id = id
        self.name = name
        self.tagline = tagline
    }
}

public struct AurumBookEligibility: Codable, Equatable, Sendable {
    public let unlocked: Bool
    public let reason: String?
    public let daysRemaining: Int?
    public let nextMilestoneUtc: String?
    public let unlockedEditions: [String]?

    enum CodingKeys: String, CodingKey {
        case unlocked
        case reason
        case daysRemaining = "days_remaining"
        case nextMilestoneUtc = "next_milestone_utc"
        case unlockedEditions = "unlocked_editions"
    }
}

public struct AurumBookExportResult: Codable, Equatable, Sendable {
    public let interiorPrintPdf: String?
    public let readingEditionPdf: String?
    public let coverFrontPdf: String?
    public let coverBackPdf: String?
    public let spinePdf: String?
    public let epubPath: String?
    public let preflight: JSONValue?

    enum CodingKeys: String, CodingKey {
        case interiorPrintPdf = "interior_print_pdf"
        case readingEditionPdf = "reading_edition_pdf"
        case coverFrontPdf = "cover_front_pdf"
        case coverBackPdf = "cover_back_pdf"
        case spinePdf = "spine_pdf"
        case epubPath = "epub_path"
        case preflight
    }
}

public struct AurumCollabNote: Codable, Identifiable, Equatable, Sendable {
    public let noteId: String
    public let title: String
    public let content: String
    public let version: Int
    public let updatedAt: String?

    public var id: String { noteId }

    enum CodingKeys: String, CodingKey {
        case noteId = "note_id"
        case title
        case content
        case version
        case updatedAt = "updated_at"
    }
}

public struct AurumCollabEvent: Codable, Identifiable, Equatable, Sendable {
    public let eventId: String
    public let title: String
    public let eventDate: String
    public let notes: String?

    public var id: String { eventId }

    enum CodingKeys: String, CodingKey {
        case eventId = "event_id"
        case title
        case eventDate = "event_date"
        case notes
    }
}

public struct AurumCollabTodo: Codable, Identifiable, Equatable, Sendable {
    public let todoId: String
    public let title: String
    public let completed: Bool
    public let dueDate: String?

    public var id: String { todoId }

    enum CodingKeys: String, CodingKey {
        case todoId = "todo_id"
        case title
        case completed
        case dueDate = "due_date"
    }
}

public struct AurumRTCSession: Codable, Equatable, Sendable {
    public let active: Bool?
    public let callId: String?
    public let mediaKind: String?
    public let state: String?
    public let muted: Bool?
    public let videoEnabled: Bool?
    public let screenShareActive: Bool?
    public let recordingActive: Bool?
    public let encryptionPosture: JSONValue?

    enum CodingKeys: String, CodingKey {
        case active
        case callId = "call_id"
        case mediaKind = "media_kind"
        case state
        case muted
        case videoEnabled = "video_enabled"
        case screenShareActive = "screen_share_active"
        case recordingActive = "recording_active"
        case encryptionPosture = "encryption_posture"
    }
}

public struct AurumQuietPrefs: Codable, Equatable, Sendable {
    public var quietMode: Bool
    public var readReceiptsEnabled: Bool
    public var highContrast: Bool
    public var mode: String

    public init(quietMode: Bool = true, readReceiptsEnabled: Bool = false, highContrast: Bool = false, mode: String = "dark") {
        self.quietMode = quietMode
        self.readReceiptsEnabled = readReceiptsEnabled
        self.highContrast = highContrast
        self.mode = mode
    }

    enum CodingKeys: String, CodingKey {
        case quietMode = "quiet_mode"
        case readReceiptsEnabled = "read_receipts_enabled"
        case highContrast = "high_contrast"
        case mode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        quietMode = (try? c.decode(Bool.self, forKey: .quietMode)) ?? true
        readReceiptsEnabled = (try? c.decode(Bool.self, forKey: .readReceiptsEnabled)) ?? false
        highContrast = (try? c.decode(Bool.self, forKey: .highContrast)) ?? false
        mode = (try? c.decode(String.self, forKey: .mode)) ?? "dark"
    }
}
