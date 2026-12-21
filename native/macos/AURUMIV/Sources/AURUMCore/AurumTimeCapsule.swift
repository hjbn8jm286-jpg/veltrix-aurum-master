import CryptoKit
import Foundation

/// Time Capsule — E2E-capable payload with honest client-scheduled unlock gating.
/// Unlock is **UI/client gate**, not VDF/tlock cryptographic time-lock.
public struct AurumTimeCapsule: Codable, Identifiable, Equatable, Sendable {
    public var id: String { capsuleId }
    public let capsuleId: String
    public let relationshipId: String
    public let title: String
    public let message: String
    public let unlockAt: String
    public let createdAt: String
    public let senderVid: String
    public let senderName: String
    public let lockMode: String
    public let honestSecurityNote: String

    public init(
        capsuleId: String = "cap_" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(14)),
        relationshipId: String,
        title: String,
        message: String,
        unlockAt: String,
        createdAt: String = ISO8601DateFormatter().string(from: Date()),
        senderVid: String,
        senderName: String,
        lockMode: String = "client_scheduled_hide",
        honestSecurityNote: String = AurumTimeCapsule.defaultHonestyNote
    ) {
        self.capsuleId = capsuleId
        self.relationshipId = relationshipId
        self.title = title
        self.message = message
        self.unlockAt = unlockAt
        self.createdAt = createdAt
        self.senderVid = senderVid
        self.senderName = senderName
        self.lockMode = lockMode
        self.honestSecurityNote = honestSecurityNote
    }

    public static let defaultHonestyNote =
        "End-to-end encrypted between both devices; unlock time is enforced by client UI gating "
        + "(client_scheduled_hide), NOT cryptographic time-lock encryption (VDF/tlock)."

    public func isUnlocked(at now: Date = Date()) -> Bool {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let u = f.date(from: unlockAt) { return now >= u }
        f.formatOptions = [.withInternetDateTime]
        if let u = f.date(from: unlockAt) { return now >= u }
        // Fallback: lexicographic ISO compare when parse fails.
        return ISO8601DateFormatter().string(from: now) >= unlockAt
    }

    /// Public list view — message redacted while locked.
    public func gated(at now: Date = Date()) -> (unlocked: Bool, visibleMessage: String?) {
        let open = isUnlocked(at: now)
        return (open, open ? message : nil)
    }

    enum CodingKeys: String, CodingKey {
        case capsuleId = "capsule_id"
        case relationshipId = "relationship_id"
        case title
        case message
        case unlockAt = "unlock_at"
        case createdAt = "created_at"
        case senderVid = "sender_vid"
        case senderName = "sender_name"
        case lockMode = "lock_mode"
        case honestSecurityNote = "honest_security_note"
    }
}

/// AES-256-GCM sealed capsule vault under the active product-mode data directory.
public final class AurumTimeCapsuleStore: @unchecked Sendable {
    private let root: URL
    private let sealKey: SymmetricKey
    private let fm = FileManager.default

    public init(root: URL, sealPassphrase: String) {
        self.root = root.appendingPathComponent("time_capsules", isDirectory: true)
        try? fm.createDirectory(at: self.root, withIntermediateDirectories: true)
        let material = Data("aurum-time-capsule-v1|\(sealPassphrase)".utf8)
        self.sealKey = SymmetricKey(data: Data(SHA256.hash(data: material)))
    }

    private var sealedURL: URL { root.appendingPathComponent("capsules.sealed") }

    public func list() -> [AurumTimeCapsule] {
        guard let blob = try? Data(contentsOf: sealedURL),
              let plain = try? open(blob),
              let items = try? JSONDecoder().decode([AurumTimeCapsule].self, from: plain) else {
            return []
        }
        return items.sorted { $0.unlockAt < $1.unlockAt }
    }

    public func save(_ items: [AurumTimeCapsule]) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let plain = try enc.encode(items)
        let sealed = try seal(plain)
        try sealed.write(to: sealedURL, options: .atomic)
    }

    @discardableResult
    public func upsert(_ capsule: AurumTimeCapsule) throws -> AurumTimeCapsule {
        var items = list()
        if let idx = items.firstIndex(where: { $0.capsuleId == capsule.capsuleId }) {
            items[idx] = capsule
        } else {
            items.append(capsule)
        }
        try save(items)
        return capsule
    }

    private func seal(_ plain: Data) throws -> Data {
        let box = try AES.GCM.seal(plain, using: sealKey)
        guard let combined = box.combined else {
            throw NSError(domain: "AURUM.TimeCapsule", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "AES-GCM seal failed",
            ])
        }
        return combined
    }

    private func open(_ blob: Data) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: sealKey)
    }
}
