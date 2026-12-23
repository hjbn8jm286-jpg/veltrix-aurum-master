import Foundation

/// Interface language across AURUM IV (9 languages; default: English).
public enum AurumLanguage: String, CaseIterable, Identifiable, Sendable {
    case en = "en"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case ja = "ja"
    case ko = "ko"
    case it = "it"
    case fr = "fr"
    case de = "de"
    case es = "es"

    public static let defaultsKey = "aurum.language"
    public static let defaultLanguage: AurumLanguage = .en

    public var id: String { rawValue }

    /// Native display name shown in the Language selector.
    public var label: String {
        switch self {
        case .en: return "English"
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .it: return "Italiano"
        case .fr: return "Français"
        case .de: return "Deutsch"
        case .es: return "Español"
        }
    }

    public var isChinese: Bool {
        self == .zhHans || self == .zhHant
    }

    /// Resolve a persisted preference value, mapping legacy "zh" -> .zhHans and defaulting to .en.
    public static func resolve(_ rawValue: String?) -> AurumLanguage {
        guard let raw = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .en
        }
        if raw == "zh" || raw == "zh-CN" {
            return .zhHans
        }
        if raw == "zh-TW" || raw == "zh-HK" {
            return .zhHant
        }
        return AurumLanguage(rawValue: raw) ?? .en
    }
}

public func aurumText(_ language: AurumLanguage, _ chinese: String, _ english: String) -> String {
    switch language {
    case .en:
        return english
    case .zhHans:
        return chinese
    default:
        return AurumLocalization.translate(english: english, chinese: chinese, to: language)
    }
}
