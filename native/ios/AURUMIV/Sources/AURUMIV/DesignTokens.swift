import SwiftUI

/// Shared AURUM IV Master Productization palette — classical gold / obsidian / ivory.
enum AurumTheme {
    static let gold = Color(red: 0.788, green: 0.659, blue: 0.416) // #C9A86A
    static let obsidian = Color(red: 0.043, green: 0.043, blue: 0.051) // #0B0B0D
    static let ivory = Color(red: 0.961, green: 0.945, blue: 0.910) // #F5F1E8
    static let ink = Color(red: 0.11, green: 0.11, blue: 0.13)
}

/// Aligned with macOS 0.10.0-confluentia sync upgrade.
public enum AurumIOSProductInfo {
    public static let shortVersion = "0.10.0"
    public static let buildNumber = "100"
    public static let releaseName = "0.10.0-confluentia"
    public static let codeName = "CONFLUENTIA"
}

public enum AurumIOSProductMode: String, CaseIterable, Identifiable, Sendable {
    case vita
    case opera

    public var id: String { rawValue }
    public var enTitle: String { rawValue.uppercased() }
    public var zhTitle: String { self == .vita ? "私人生活空间" : "专业工作空间" }
    public var tagline: String {
        self == .vita
            ? "唯一一对一私人绑定 · Chat / Letters / Memory / Me"
            : "专业双边协作 · Work / Docs / Tasks / Meet / Me · 与 VITA 分 vault"
    }
}

/// Strict 4-tab primary navigation (Chapter 4.2: Chat · Letters · Memory · Me).
public enum AurumTab: String, CaseIterable, Identifiable {
    case chat = "Chat"
    case letters = "Letters"
    case memory = "Memory"
    case me = "Me"

    public var id: String { rawValue }

    public var zhTitle: String {
        switch self {
        case .chat: return "聊天"
        case .letters: return "书信"
        case .memory: return "回忆"
        case .me: return "我的"
        }
    }

    var systemImage: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right"
        case .letters: return "envelope"
        case .memory: return "book.closed"
        case .me: return "person"
        }
    }
}
