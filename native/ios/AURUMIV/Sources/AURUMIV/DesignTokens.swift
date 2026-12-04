import SwiftUI

/// Shared Aeternum palette — classical gold / obsidian / ivory.
enum AurumTheme {
    static let gold = Color(red: 0.788, green: 0.659, blue: 0.416) // #C9A86A
    static let obsidian = Color(red: 0.043, green: 0.043, blue: 0.051) // #0B0B0D
    static let ivory = Color(red: 0.961, green: 0.945, blue: 0.910) // #F5F1E8
    static let ink = Color(red: 0.12, green: 0.11, blue: 0.10)
}

enum AurumSpace: String, CaseIterable, Identifiable {
    case messages = "Messages"
    case letters = "Letters"
    case memories = "Memories"
    case constellation = "Constellation"
    case timeCapsule = "Time Capsule"
    case quiet = "Quiet Space"
    case sovereign = "Sovereign Connection"
    var id: String { rawValue }
    var subtitle: String {
        switch self {
        case .messages: return "私语"
        case .letters: return "书信"
        case .memories: return "纪念馆"
        case .constellation: return "双星"
        case .timeCapsule: return "时间胶囊"
        case .quiet: return "静谧空间"
        case .sovereign: return "唯一连接与安全"
        }
    }
}
