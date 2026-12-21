import Foundation

/// OPERA professional workspace tabs — aligned with Mac `AurumOperaTab`.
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

    public init(
        id: String = UUID().uuidString,
        kind: String = "work",
        body: String,
        createdAt: String = ISO8601DateFormatter().string(from: Date())
    ) {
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

    public init(
        id: String = UUID().uuidString,
        title: String,
        body: String,
        createdAt: String = ISO8601DateFormatter().string(from: Date()),
        revoked: Bool = false
    ) {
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

    public init(
        id: String = UUID().uuidString,
        title: String,
        status: String = "open",
        createdAt: String = ISO8601DateFormatter().string(from: Date())
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.createdAt = createdAt
    }
}
