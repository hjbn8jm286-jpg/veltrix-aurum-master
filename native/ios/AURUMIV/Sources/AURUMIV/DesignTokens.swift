import SwiftUI

/// Shared AURUM IV Master Productization palette — classical gold / obsidian / ivory.
enum AurumTheme {
    static let gold = Color(red: 0.788, green: 0.659, blue: 0.416) // #C9A86A
    static let obsidian = Color(red: 0.043, green: 0.043, blue: 0.051) // #0B0B0D
    static let ivory = Color(red: 0.961, green: 0.945, blue: 0.910) // #F5F1E8
    static let ink = Color(red: 0.11, green: 0.11, blue: 0.13)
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
