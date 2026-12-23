import Foundation

/// Product version for the CONFLUENTIA macOS sync upgrade (aligned with iPad 0.10.3).
public enum AurumProductInfo {
    public static let shortVersion = "0.10.3"
    public static let buildNumber = "103"
    public static let releaseName = "0.10.3-confluentia"
    public static let codeName = "CONFLUENTIA"
}

/// Product dual-mode (CONFLUENTIA): VITA private life vs OPERA professional work.
/// Distinct from Hybrid / Zero-Python backend paths.
public enum AurumProductMode: String, CaseIterable, Identifiable, Sendable {
    case vita
    case opera

    public var id: String { rawValue }

    public var enTitle: String {
        switch self {
        case .vita: return "VITA"
        case .opera: return "OPERA"
        }
    }

    public var zhTitle: String {
        switch self {
        case .vita: return "私人生活空间"
        case .opera: return "专业工作空间"
        }
    }

    public var tagline: String {
        switch self {
        case .vita: return "唯一一对一私人绑定 · Chat / Letters / Memory / Me"
        case .opera: return "独立专业双边协作 · 工作消息 / 文档 / 任务 / 会议"
        }
    }
}

/// Strictly 4 primary navigation tabs for VITA (Master Directive Ch. 4 & NATIVITAS Ch. 5).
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

/// OPERA professional workspace tabs (isolated from VITA four pillars).
public enum AurumOperaTab: String, CaseIterable, Identifiable, Sendable {
    case work
    case docs
    case tasks
    case meet
    case me

    public var id: String { rawValue }

    public var enTitle: String {
        switch self {
        case .work: return "Work"
        case .docs: return "Docs"
        case .tasks: return "Tasks"
        case .meet: return "Meet"
        case .me: return "Me"
        }
    }

    public var zhTitle: String {
        switch self {
        case .work: return "工作"
        case .docs: return "文档"
        case .tasks: return "任务"
        case .meet: return "会议"
        case .me: return "我的"
        }
    }

    public var systemImage: String {
        switch self {
        case .work: return "briefcase"
        case .docs: return "doc.text"
        case .tasks: return "checklist"
        case .meet: return "video"
        case .me: return "person.crop.circle"
        }
    }
}

public struct AurumOperaWorkItem: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var body: String
    public var createdAt: String

    public init(id: String = UUID().uuidString, kind: String = "work", body: String, createdAt: String = ISO8601DateFormatter().string(from: Date())) {
        self.id = id
        self.kind = kind
        self.body = body
        self.createdAt = createdAt
    }
}

public struct AurumOperaDocItem: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var body: String
    public var createdAt: String
    public var revoked: Bool

    public init(id: String = UUID().uuidString, title: String, body: String, createdAt: String = ISO8601DateFormatter().string(from: Date()), revoked: Bool = false) {
        self.id = id
        self.title = title
        self.body = body
        self.createdAt = createdAt
        self.revoked = revoked
    }
}

public struct AurumOperaTaskItem: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var status: String
    public var createdAt: String

    public init(id: String = UUID().uuidString, title: String, status: String = "open", createdAt: String = ISO8601DateFormatter().string(from: Date())) {
        self.id = id
        self.title = title
        self.status = status
        self.createdAt = createdAt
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

    public init(vid: String, displayName: String, deviceId: String, deviceLabel: String) {
        self.vid = vid
        self.displayName = displayName
        self.deviceId = deviceId
        self.deviceLabel = deviceLabel
    }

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

    public init(relationshipId: String, peerVid: String, peerDisplayName: String?, boundAt: String?) {
        self.relationshipId = relationshipId
        self.peerVid = peerVid
        self.peerDisplayName = peerDisplayName
        self.boundAt = boundAt
    }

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

    public init(bound: Bool, binding: AurumBinding?, pendingInvites: [AurumInvite]?) {
        self.bound = bound
        self.binding = binding
        self.pendingInvites = pendingInvites
    }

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

    public init(
        domainSlug: String? = nil,
        vosPrivateUri: String? = nil,
        vmailPrivateDomain: String? = nil,
        myVmailAddress: String? = nil,
        peerVmailAddress: String? = nil,
        customAlias: String? = nil,
        pendingCustomAlias: String? = nil,
        publicDnsDeployed: Bool? = nil
    ) {
        self.domainSlug = domainSlug
        self.vosPrivateUri = vosPrivateUri
        self.vmailPrivateDomain = vmailPrivateDomain
        self.myVmailAddress = myVmailAddress
        self.peerVmailAddress = peerVmailAddress
        self.customAlias = customAlias
        self.pendingCustomAlias = pendingCustomAlias
        self.publicDnsDeployed = publicDnsDeployed
    }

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

    public init(
        attachmentId: String? = nil,
        filename: String? = nil,
        mimeType: String? = nil,
        sizeBytes: Int? = nil,
        chunked: Bool? = nil,
        chunkCount: Int? = nil
    ) {
        self.attachmentId = attachmentId
        self.filename = filename
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.chunked = chunked
        self.chunkCount = chunkCount
    }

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

    public init(
        msgId: String,
        direction: String,
        kind: String? = nil,
        text: String? = nil,
        caption: String? = nil,
        quotePreview: String? = nil,
        replyTo: String? = nil,
        createdAt: String? = nil,
        deliveryState: String? = nil,
        edited: Bool? = nil,
        recalled: Bool? = nil,
        favorited: Bool? = nil,
        reactions: [String: String]? = nil,
        attachment: AurumAttachmentDescriptor? = nil
    ) {
        self.msgId = msgId
        self.direction = direction
        self.kind = kind
        self.text = text
        self.caption = caption
        self.quotePreview = quotePreview
        self.replyTo = replyTo
        self.createdAt = createdAt
        self.deliveryState = deliveryState
        self.edited = edited
        self.recalled = recalled
        self.favorited = favorited
        self.reactions = reactions
        self.attachment = attachment
    }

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

    public init(
        letterId: String,
        title: String? = nil,
        body: String? = nil,
        stationery: String? = nil,
        senderName: String? = nil,
        direction: String? = nil,
        createdAt: String? = nil,
        unlockAt: String? = nil,
        isCapsule: Bool? = nil,
        locked: Bool? = nil
    ) {
        self.letterId = letterId
        self.title = title
        self.body = body
        self.stationery = stationery
        self.senderName = senderName
        self.direction = direction
        self.createdAt = createdAt
        self.unlockAt = unlockAt
        self.isCapsule = isCapsule
        self.locked = locked
    }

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

    public init(
        memoryId: String,
        title: String,
        story: String,
        memoryType: String? = nil,
        memoryDate: String? = nil,
        createdAt: String? = nil,
        authorName: String? = nil,
        starred: Bool? = nil,
        version: Int? = nil,
        likesCount: Int? = nil,
        commentsCount: Int? = nil,
        isArchiveEntry: Bool? = nil
    ) {
        self.memoryId = memoryId
        self.title = title
        self.story = story
        self.memoryType = memoryType
        self.memoryDate = memoryDate
        self.createdAt = createdAt
        self.authorName = authorName
        self.starred = starred
        self.version = version
        self.likesCount = likesCount
        self.commentsCount = commentsCount
        self.isArchiveEntry = isArchiveEntry
    }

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

    public init(deviceId: String, deviceLabel: String?, status: String?) {
        self.deviceId = deviceId
        self.deviceLabel = deviceLabel
        self.status = status
    }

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

    public init(
        unlocked: Bool,
        reason: String?,
        daysRemaining: Int?,
        nextMilestoneUtc: String?,
        unlockedEditions: [String]?
    ) {
        self.unlocked = unlocked
        self.reason = reason
        self.daysRemaining = daysRemaining
        self.nextMilestoneUtc = nextMilestoneUtc
        self.unlockedEditions = unlockedEditions
    }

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

    public init(noteId: String, title: String, content: String, version: Int, updatedAt: String?) {
        self.noteId = noteId
        self.title = title
        self.content = content
        self.version = version
        self.updatedAt = updatedAt
    }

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

public struct AurumQuietHours: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var start: String
    public var end: String

    public init(enabled: Bool = false, start: String = "22:00", end: String = "08:00") {
        self.enabled = enabled
        self.start = start
        self.end = end
    }

    /// Minutes from midnight, or nil when the clock string is not HH:mm.
    public static func minutes(_ raw: String) -> Int? {
        let parts = raw.split(separator: ":")
        guard parts.count == 2,
              let h = Int(parts[0]),
              let m = Int(parts[1]),
              (0...23).contains(h),
              (0...59).contains(m) else { return nil }
        return h * 60 + m
    }

    public static func normalizedClock(_ raw: String) -> String? {
        guard let mins = minutes(raw) else { return nil }
        return String(format: "%02d:%02d", mins / 60, mins % 60)
    }

    /// Quiet window. Equal start and end means the whole day. A later end than start wraps past midnight.
    public func contains(date: Date, calendar: Calendar = .current) -> Bool {
        guard enabled, let startM = Self.minutes(start), let endM = Self.minutes(end) else { return false }
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let now = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        if startM == endM { return true }
        if startM < endM { return now >= startM && now < endM }
        return now >= startM || now < endM
    }
}

public struct AurumQuietPrefs: Codable, Equatable, Sendable {
    public var quietMode: Bool
    public var readReceiptsEnabled: Bool
    public var highContrast: Bool
    public var mode: String
    public var quietHours: AurumQuietHours

    public init(
        quietMode: Bool = true,
        readReceiptsEnabled: Bool = false,
        highContrast: Bool = false,
        mode: String = "dark",
        quietHours: AurumQuietHours = AurumQuietHours()
    ) {
        self.quietMode = quietMode
        self.readReceiptsEnabled = readReceiptsEnabled
        self.highContrast = highContrast
        self.mode = mode
        self.quietHours = quietHours
    }

    /// Status banners stay quiet inside the scheduled window. Messages are still received.
    public func suppressesStatusBanner(at date: Date, calendar: Calendar = .current) -> Bool {
        quietHours.contains(date: date, calendar: calendar)
    }

    enum CodingKeys: String, CodingKey {
        case quietMode = "quiet_mode"
        case readReceiptsEnabled = "read_receipts_enabled"
        case highContrast = "high_contrast"
        case mode
        case quietHours = "quiet_hours"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        quietMode = (try? c.decode(Bool.self, forKey: .quietMode)) ?? true
        readReceiptsEnabled = (try? c.decode(Bool.self, forKey: .readReceiptsEnabled)) ?? false
        highContrast = (try? c.decode(Bool.self, forKey: .highContrast)) ?? false
        mode = (try? c.decode(String.self, forKey: .mode)) ?? "dark"
        quietHours = (try? c.decode(AurumQuietHours.self, forKey: .quietHours)) ?? AurumQuietHours()
    }
}
