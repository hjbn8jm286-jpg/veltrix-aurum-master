import Foundation

/// Interface language. Chinese copy stays Chinese. English copy stays English.
public enum AurumLanguage: String, CaseIterable, Identifiable, Sendable {
    case zh
    case en

    public static let defaultsKey = "aurum.language"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .zh: return "中文"
        case .en: return "English"
        }
    }
}

public func aurumText(_ language: AurumLanguage, _ chinese: String, _ english: String) -> String {
    language == .en ? english : chinese
}
