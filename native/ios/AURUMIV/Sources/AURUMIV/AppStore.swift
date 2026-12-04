import CAurumCoreFFI
import Foundation
import SwiftUI

public enum AurumIOSCoreError: Error, LocalizedError {
    case engineClosed
    case rustFailure(String)

    public var errorDescription: String? {
        switch self {
        case .engineClosed: return "AURUM Rust core is not open"
        case .rustFailure(let msg): return msg
        }
    }
}

/// Direct Swift ↔ Rust FFI engine bridge for iOS/iPadOS (uses `AurumCoreFFI.xcframework`:
/// real `vodozemac 0.12` Olm Double Ratchet + AES-256-GCM persistent encrypted state, ZERO Python, ZERO mocks).
public final class IOSRustEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?

    public static var abiVersion: String {
        guard let ptr = aurum_core_version() else { return "unknown" }
        defer { aurum_string_free(ptr) }
        return String(cString: ptr)
    }

    public init(stateFile: URL, passphrase: String, displayName: String, deviceLabel: String) throws {
        var errPtr: UnsafeMutablePointer<CChar>? = nil
        let h: OpaquePointer? = stateFile.path.withCString { sp in
            passphrase.withCString { pw in
                displayName.withCString { dn in
                    deviceLabel.withCString { dl in
                        aurum_engine_open(sp, pw, dn, dl, &errPtr)
                    }
                }
            }
        }
        guard let valid = h else {
            let msg: String
            if let e = errPtr {
                defer { aurum_string_free(e) }
                msg = String(cString: e)
            } else {
                msg = "Failed to open Rust core at \(stateFile.path)"
            }
            throw AurumIOSCoreError.rustFailure(msg)
        }
        self.handle = valid
    }

    deinit { close() }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if let h = handle {
            aurum_engine_close(h)
            handle = nil
        }
    }

    public func invoke(op: String, args: [String: Any] = [:]) throws -> [String: Any] {
        let reqData = try JSONSerialization.data(withJSONObject: ["op": op, "args": args])
        guard let reqStr = String(data: reqData, encoding: .utf8) else {
            throw AurumIOSCoreError.rustFailure("Invalid UTF-8 request")
        }
        let rawResp: String = try lock.withLock {
            guard let h = handle else { throw AurumIOSCoreError.engineClosed }
            guard let ptr = reqStr.withCString({ aurum_engine_invoke_json(h, $0) }) else {
                throw AurumIOSCoreError.rustFailure("NULL FFI response")
            }
            defer { aurum_string_free(ptr) }
            return String(cString: ptr)
        }
        guard let data = rawResp.data(using: .utf8),
              let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AurumIOSCoreError.rustFailure("Invalid JSON from Rust core")
        }
        if (dict["ok"] as? Bool) == true {
            return (dict["data"] as? [String: Any]) ?? [:]
        }
        throw AurumIOSCoreError.rustFailure((dict["error"] as? String) ?? "unknown error")
    }
}

/// Real iOS/iPadOS native AppStore backed by `AurumCoreFFI.xcframework` (Rust `vodozemac 0.12` Olm +
/// AES-256-GCM encrypted persistence + iOS Keychain master passphrase + Face ID / CallKit).
/// Replaces all previous in-memory fake arrays.
@MainActor
public final class AppStore: ObservableObject {
    @Published public var tab: AurumTab = .chat
    @Published public var bound: Bool = false
    @Published public var peerName: String = "未绑定"
    @Published public var aurumDomainUri: String = ""
    @Published public var vmailPrivateAddress: String = ""
    @Published public var safetyNumber: String = ""
    @Published public var messages: [ChatLine] = []
    @Published public var letters: [LetterItem] = []
    @Published public var memories: [MemoryItem] = []
    @Published public var quietMode: Bool = true
    @Published public var readReceiptsEnabled: Bool = false
    @Published public var colorScheme: ColorScheme? = .dark
    @Published public var lastError: String? = nil
    @Published public var bookUnlocked: Bool = false
    @Published public var coreVersion: String = IOSRustEngine.abiVersion

    public let identity: DeviceIdentity
    public let stateFile: URL
    public private(set) var engine: IOSRustEngine?

    public init(dataDirectory: URL? = nil, passphraseOverride: String? = nil, displayName: String = "iPhone Owner") {
        let dir = dataDirectory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AURUMIV-Core", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.stateFile = dir.appendingPathComponent("aurum_state.enc")
        self.identity = DeviceIdentity.loadOrCreate()

        let pass = passphraseOverride ?? Self.loadOrCreateVaultPassphrase()
        do {
            let eng = try IOSRustEngine(
                stateFile: self.stateFile,
                passphrase: pass,
                displayName: displayName,
                deviceLabel: identity.label
            )
            self.engine = eng
            try reloadFromRustCore()
        } catch {
            self.lastError = error.localizedDescription
        }
    }

    private static func loadOrCreateVaultPassphrase() -> String {
        if let data = KeychainStore.get(account: "aurum-vault-passphrase"),
           let s = String(data: data, encoding: .utf8), !s.isEmpty {
            return s
        }
        let generated = "AURUM-IOS-" + UUID().uuidString + "-" + UUID().uuidString
        try? KeychainStore.set(Data(generated.utf8), account: "aurum-vault-passphrase")
        return generated
    }

    public func reloadFromRustCore() throws {
        guard let eng = engine else { throw AurumIOSCoreError.engineClosed }
        let snap = try eng.invoke(op: "core.snapshot")
        if let binding = snap["binding"] as? [String: Any], (binding["bound"] as? Bool) == true {
            bound = true
            peerName = (binding["peer_name"] as? String) ?? "唯一连接"
            aurumDomainUri = (binding["aurum_domain_uri"] as? String) ?? ""
            vmailPrivateAddress = (binding["self_private_email"] as? String) ?? ""
            safetyNumber = (binding["safety_number"] as? String) ?? ""
        } else {
            bound = false
            peerName = "未绑定"
            aurumDomainUri = ""
            vmailPrivateAddress = ""
            safetyNumber = ""
        }

        let rawMsgs = (snap["messages"] as? [[String: Any]]) ?? []
        messages = rawMsgs.compactMap { m in
            guard let id = m["msg_id"] as? String, let text = m["body"] as? String else { return nil }
            let dir: ChatLine.Direction = (m["direction"] as? String) == "out" ? .out : .in
            let ts = (m["timestamp"] as? Double) ?? Date().timeIntervalSince1970
            return ChatLine(id: id, direction: dir, text: text, at: Date(timeIntervalSince1970: ts))
        }

        let rawLetters = (snap["letters"] as? [[String: Any]]) ?? []
        letters = rawLetters.compactMap { l in
            guard let id = l["letter_id"] as? String,
                  let title = l["subject"] as? String,
                  let body = l["body"] as? String else { return nil }
            let deliver = (l["deliver_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
            return LetterItem(id: id, title: title, body: body, deliverAt: deliver)
        }

        let rawMemories = (snap["memories"] as? [[String: Any]]) ?? []
        memories = rawMemories.compactMap { mem in
            guard let id = mem["entry_id"] as? String,
                  let title = mem["title"] as? String,
                  let body = mem["body"] as? String else { return nil }
            return MemoryItem(id: id, title: title, story: body, starred: (mem["starred"] as? Bool) ?? false)
        }

        if let book = snap["book"] as? [String: Any] {
            bookUnlocked = (book["unlocked"] as? Bool) ?? false
        }
    }

    public func exportPublicBundle() throws -> [String: Any] {
        guard let eng = engine else { throw AurumIOSCoreError.engineClosed }
        return try eng.invoke(op: "identity.bundle")
    }

    public func bindWithPeerBundle(
        _ peerBundle: [String: Any],
        domainId: String? = nil,
        initiateOlmSession: Bool = true
    ) throws -> [String: Any] {
        guard let eng = engine else { throw AurumIOSCoreError.engineClosed }
        var args: [String: Any] = [
            "peer_vid": peerBundle["v_id"] as? String ?? "",
            "peer_name": peerBundle["display_name"] as? String ?? "Partner",
            "peer_ed25519_b64": peerBundle["ed25519_b64"] as? String ?? "",
            "peer_curve25519_b64": peerBundle["curve25519_b64"] as? String ?? "",
        ]
        if initiateOlmSession {
            if let otkObj = peerBundle["one_time_key"] as? [String: Any],
               let otk = otkObj["curve25519_b64"] as? String {
                args["peer_otk_b64"] = otk
            } else if let otk = peerBundle["otk_b64"] as? String {
                args["peer_otk_b64"] = otk
            }
        }
        if let dom = domainId {
            args["domain_id"] = dom
        }
        let res = try eng.invoke(op: "binding.bind", args: args)
        try reloadFromRustCore()
        return res
    }

    /// Encrypts message via real `vodozemac 0.12` Olm Double Ratchet in Rust and persists locally.
    @discardableResult
    public func sendText(_ text: String) -> [String: Any]? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let eng = engine else { return nil }
        do {
            let env: [String: Any]
            if bound {
                env = try eng.invoke(op: "message.seal", args: ["kind": "chat", "body": clean])
            } else {
                env = try eng.invoke(op: "message.local_send", args: ["body": clean])
            }
            try reloadFromRustCore()
            lastError = nil
            return env
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    /// Receives and decrypts a real `vodozemac 0.12` Olm ciphertext envelope from the unique bound peer.
    @discardableResult
    public func receiveEncryptedEnvelope(_ envelope: [String: Any]) throws -> String {
        guard let eng = engine else { throw AurumIOSCoreError.engineClosed }
        let res = try eng.invoke(op: "message.open", args: envelope)
        try reloadFromRustCore()
        return (res["body"] as? String) ?? ""
    }

    @discardableResult
    public func sendPrivateLetter(subject: String, body: String, deliverAt: Date? = nil) throws -> [String: Any] {
        guard let eng = engine else { throw AurumIOSCoreError.engineClosed }
        var args: [String: Any] = ["subject": subject, "body": body]
        if let d = deliverAt { args["deliver_at"] = UInt64(d.timeIntervalSince1970) }
        let res = try eng.invoke(op: "letter.send_local", args: args)
        try reloadFromRustCore()
        return res
    }

    public func publishTextMemory(title: String, body: String) {
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBody.isEmpty, let eng = engine else { return }
        do {
            _ = try eng.invoke(op: "memory.publish", args: [
                "title": title.isEmpty ? "回忆" : title,
                "body": cleanBody,
                "category": "text",
            ])
            try reloadFromRustCore()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func exportPersonalData() throws -> [String: Any] {
        guard let eng = engine else { throw AurumIOSCoreError.engineClosed }
        return try eng.invoke(op: "memory.export")
    }
}

public struct ChatLine: Identifiable {
    public enum Direction { case `in`, out }
    public let id: String
    public let direction: Direction
    public let text: String
    public let at: Date
}

public struct LetterItem: Identifiable {
    public let id: String
    public let title: String
    public let body: String
    public let deliverAt: Date?
}

public struct MemoryItem: Identifiable {
    public let id: String
    public let title: String
    public let story: String
    public let starred: Bool
}

public struct DeviceIdentity {
    public let deviceId: String
    public let label: String

    public static func loadOrCreate() -> DeviceIdentity {
        if let data = KeychainStore.get(account: "device-id"),
           let id = String(data: data, encoding: .utf8) {
            return DeviceIdentity(deviceId: id, label: "iPhone")
        }
        let id = "ios_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(14)
        try? KeychainStore.set(Data(id.utf8), account: "device-id")
        return DeviceIdentity(deviceId: String(id), label: "iPhone")
    }
}
