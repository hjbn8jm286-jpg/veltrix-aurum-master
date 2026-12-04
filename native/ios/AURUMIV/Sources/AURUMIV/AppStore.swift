import Foundation
import SwiftUI

/// Native iOS application state. UI is SwiftUI — not a web wrapper.
@MainActor
final class AppStore: ObservableObject {
    @Published var space: AurumSpace = .messages
    @Published var bound: Bool = false
    @Published var safetyNumber: String = ""
    @Published var messages: [ChatLine] = []
    @Published var letters: [LetterItem] = []
    @Published var memories: [MemoryItem] = []
    @Published var quietHidePreviews: Bool = true
    @Published var colorScheme: ColorScheme? = .dark
    @Published var statusLine: String = "Simulator — connect to LAN TLS relay to bind"

    let identity: DeviceIdentity

    init() {
        self.identity = DeviceIdentity.loadOrCreate()
    }

    func sendText(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        messages.append(ChatLine(id: UUID().uuidString, direction: .out, text: clean, at: Date()))
        // Network path: ProtocolClient (URLSession + crypto-core) — wired when relay URL is set.
        statusLine = "Queued locally — relay sync pending"
    }
}

struct ChatLine: Identifiable {
    enum Direction { case `in`, out }
    let id: String
    let direction: Direction
    let text: String
    let at: Date
}

struct LetterItem: Identifiable {
    let id: String
    let title: String
    let body: String
    let stationery: String
}

struct MemoryItem: Identifiable {
    let id: String
    let title: String
    let story: String
    let starred: Bool
}

struct DeviceIdentity {
    let deviceId: String
    let label: String

    static func loadOrCreate() -> DeviceIdentity {
        if let data = KeychainStore.get(account: "device-id"),
           let id = String(data: data, encoding: .utf8) {
            return DeviceIdentity(deviceId: id, label: "iPhone")
        }
        let id = "ios_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(14)
        try? KeychainStore.set(Data(id.utf8), account: "device-id")
        return DeviceIdentity(deviceId: String(id), label: "iPhone")
    }
}
