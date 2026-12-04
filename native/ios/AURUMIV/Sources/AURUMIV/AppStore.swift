import Foundation
import SwiftUI

/// Native iOS/iPadOS SwiftUI state (4-tab architecture; native Keychain; not a web wrapper).
@MainActor
final class AppStore: ObservableObject {
    @Published var tab: AurumTab = .chat
    @Published var bound: Bool = false
    @Published var peerName: String = "唯一连接"
    @Published var aurumDomainUri: String = ""
    @Published var vmailPrivateAddress: String = ""
    @Published var safetyNumber: String = ""
    @Published var messages: [ChatLine] = []
    @Published var letters: [LetterItem] = []
    @Published var memories: [MemoryItem] = []
    @Published var quietMode: Bool = true
    @Published var readReceiptsEnabled: Bool = false
    @Published var colorScheme: ColorScheme? = .dark

    let identity: DeviceIdentity

    init() {
        self.identity = DeviceIdentity.loadOrCreate()
    }

    func sendText(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        messages.append(ChatLine(id: UUID().uuidString, direction: .out, text: clean, at: Date()))
    }

    func publishTextMemory(title: String, body: String) {
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBody.isEmpty else { return }
        memories.insert(
            MemoryItem(id: UUID().uuidString, title: title.isEmpty ? "回忆" : title, story: cleanBody, starred: false),
            at: 0
        )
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
    let deliverAt: Date?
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
