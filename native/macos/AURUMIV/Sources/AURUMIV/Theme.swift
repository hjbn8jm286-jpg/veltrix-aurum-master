import SwiftUI

/// AURUM IV Native macOS Visual System (Classical Gold · Obsidian Black · Ivory White).
/// Restrained gold usage reserved for brand, active tab, and primary actions.
enum AurumColors {
    static let gold = Color(red: 0.788, green: 0.659, blue: 0.416)      // #C9A86A
    static let goldMuted = Color(red: 0.620, green: 0.482, blue: 0.231) // #9E7B3B
    static let obsidian = Color(red: 0.043, green: 0.043, blue: 0.051)  // #0B0B0D
    static let surfaceDark = Color(red: 0.086, green: 0.086, blue: 0.102)
    static let ivory = Color(red: 0.961, green: 0.945, blue: 0.910)     // #F5F1E8
    static let surfaceLight = Color(red: 0.992, green: 0.984, blue: 0.965)
    static let bubbleOutDark = Color(red: 0.145, green: 0.125, blue: 0.094)
    static let bubbleInDark = Color(red: 0.114, green: 0.114, blue: 0.133)
    static let bubbleOutLight = Color(red: 0.937, green: 0.902, blue: 0.835)
    static let bubbleInLight = Color.white

    static func accent(for scheme: ColorScheme) -> Color {
        scheme == .dark ? gold : goldMuted
    }

    static func canvas(for scheme: ColorScheme) -> Color {
        scheme == .dark ? obsidian : ivory
    }

    static func card(for scheme: ColorScheme) -> Color {
        scheme == .dark ? surfaceDark : surfaceLight
    }

    static func bubbleOut(for scheme: ColorScheme) -> Color {
        scheme == .dark ? bubbleOutDark : bubbleOutLight
    }

    static func bubbleIn(for scheme: ColorScheme) -> Color {
        scheme == .dark ? bubbleInDark : bubbleInLight
    }
}
