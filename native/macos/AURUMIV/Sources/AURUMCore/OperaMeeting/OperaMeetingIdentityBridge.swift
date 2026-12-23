import CryptoKit
import Foundation
import Security

public enum LocalKeyStorageKind: String, Codable, Equatable, Sendable {
    case macosKeychain = "macos_keychain"
    case localFallback = "local_fallback"
}

public struct LocalIdentityStatus: Codable, Equatable, Sendable {
    public let nodeId: String
    public let publicKeyBase64: String
    public let fingerprint: String
    public let storageKind: LocalKeyStorageKind
    public let ready: Bool
}

public struct IdentityAttestationToken: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let participantId: String
    public let challenge: String
    public let signatureBase64: String
    public let publicKeyBase64: String
    public let issuedAt: Date
    public var revoked: Bool
}

public struct SignedBridgeEvent: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let senderNodeId: String
    public let timestamp: TimeInterval
    public let nonce: String
    public let kind: String
    public let payloadJSON: String
    public let signatureBase64: String
    public let senderPublicKeyBase64: String

    public func canonicalBytes() -> Data {
        let joined = [
            id,
            senderNodeId,
            String(format: "%.3f", timestamp),
            nonce,
            kind,
            payloadJSON,
        ].joined(separator: "|")
        return Data(joined.utf8)
    }
}

public struct BridgePeerInfo: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var endpointURL: String
    public var publicKeyBase64: String
    public var verified: Bool
    public var isRemotePhysicalPeer: Bool
}

/// Pure Swift Ed25519 identity stored in macOS Keychain (with honest fallback)
/// and signed dual-node event verification with replay protection.
public final class OperaMeetingIdentityBridge: @unchecked Sendable {
    private let keychainService: String
    private let keychainAccount: String
    private let fallbackKeyURL: URL
    private let lock = NSLock()

    private var privateKey: Curve25519.Signing.PrivateKey
    public private(set) var storageKind: LocalKeyStorageKind
    public let localNodeId: String

    private var activeChallenges: [String: String] = [:]
    private var attestations: [String: IdentityAttestationToken] = [:]
    private var seenNonces: Set<String> = []
    private var pairedPeers: [String: BridgePeerInfo] = [:]
    private var verifiedEvents: [SignedBridgeEvent] = []

    public init(
        storageDirectory: URL,
        keychainService: String = "com.veltrix.aurum-iv.opera-meeting.identity",
        keychainAccount: String = "local-mac-ed25519",
        useKeychain: Bool = true
    ) {
        self.keychainService = keychainService
        self.keychainAccount = keychainAccount
        self.fallbackKeyURL = storageDirectory.appendingPathComponent("local-ed25519.key")

        try? FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)

        let loaded = Self.loadOrCreateKey(
            service: keychainService,
            account: keychainAccount,
            fallbackURL: fallbackKeyURL,
            useKeychain: useKeychain
        )
        self.privateKey = loaded.key
        self.storageKind = loaded.storage
        let fp = OperaMeetingHash.sha256Hex(data: loaded.key.publicKey.rawRepresentation)
        self.localNodeId = "mac-" + String(fp.prefix(12))
    }

    public func status() -> LocalIdentityStatus {
        lock.lock()
        defer { lock.unlock() }
        let pub = privateKey.publicKey.rawRepresentation
        return LocalIdentityStatus(
            nodeId: localNodeId,
            publicKeyBase64: pub.base64EncodedString(),
            fingerprint: String(OperaMeetingHash.sha256Hex(data: pub).prefix(16)),
            storageKind: storageKind,
            ready: true
        )
    }

    // MARK: - Challenge / Attest / Verify / Revoke

    public func issueChallenge(for participantId: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        let challenge = OperaMeetingHash.randomID(prefix: "chl")
        activeChallenges[participantId] = challenge
        return challenge
    }

    public func signChallenge(participantId: String, challenge: String) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        let message = Data("\(participantId):\(challenge)".utf8)
        let sig = try privateKey.signature(for: message)
        return sig.base64EncodedString()
    }

    public func attest(
        participantId: String,
        challenge: String,
        signatureBase64: String,
        publicKeyBase64: String
    ) throws -> IdentityAttestationToken {
        lock.lock()
        defer { lock.unlock() }
        guard activeChallenges[participantId] == challenge else {
            throw OperaMeetingError.securityViolation("Challenge does not match an active request.")
        }
        guard let pubData = Data(base64Encoded: publicKeyBase64),
              let sigData = Data(base64Encoded: signatureBase64),
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData)
        else {
            throw OperaMeetingError.securityViolation("Invalid public key or signature encoding.")
        }
        let message = Data("\(participantId):\(challenge)".utf8)
        guard pubKey.isValidSignature(sigData, for: message) else {
            throw OperaMeetingError.securityViolation("Ed25519 signature verification failed.")
        }
        activeChallenges.removeValue(forKey: participantId)
        let token = IdentityAttestationToken(
            id: OperaMeetingHash.randomID(prefix: "att"),
            participantId: participantId,
            challenge: challenge,
            signatureBase64: signatureBase64,
            publicKeyBase64: publicKeyBase64,
            issuedAt: Date(),
            revoked: false
        )
        attestations[token.id] = token
        return token
    }

    public func verifyAttestation(tokenId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let token = attestations[tokenId], !token.revoked else { return false }
        guard let pubData = Data(base64Encoded: token.publicKeyBase64),
              let sigData = Data(base64Encoded: token.signatureBase64),
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData)
        else { return false }
        let message = Data("\(token.participantId):\(token.challenge)".utf8)
        return pubKey.isValidSignature(sigData, for: message)
    }

    public func revokeAttestation(tokenId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard var token = attestations[tokenId] else {
            throw OperaMeetingError.notFound("Attestation token not found.")
        }
        token.revoked = true
        attestations[tokenId] = token
    }

    // MARK: - Dual-Node Signed Event Bridge

    public func pairPeer(peerId: String, endpointURL: String, publicKeyBase64: String) throws -> BridgePeerInfo {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !peerId.isEmpty, !trimmed.isEmpty,
              let pubData = Data(base64Encoded: publicKeyBase64),
              (try? Curve25519.Signing.PublicKey(rawRepresentation: pubData)) != nil
        else {
            throw OperaMeetingError.invalidInput("Valid peer ID, endpoint URL, and Ed25519 public key are required.")
        }
        let lower = trimmed.lowercased()
        let isLoopback = lower.contains("127.0.0.1") || lower.contains("localhost")
        let peer = BridgePeerInfo(
            id: peerId,
            endpointURL: trimmed,
            publicKeyBase64: publicKeyBase64,
            verified: true,
            isRemotePhysicalPeer: !isLoopback
        )
        pairedPeers[peerId] = peer
        return peer
    }

    public func remotePeerConfigured() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pairedPeers.values.contains(where: { $0.verified && $0.isRemotePhysicalPeer })
    }

    public func listPeers() -> [BridgePeerInfo] {
        lock.lock()
        defer { lock.unlock() }
        return pairedPeers.values.sorted { $0.id < $1.id }
    }

    public func createSignedEvent(kind: String, payload: [String: String]) throws -> SignedBridgeEvent {
        lock.lock()
        defer { lock.unlock() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payloadData = try encoder.encode(payload)
        let payloadJSON = String(data: payloadData, encoding: .utf8) ?? "{}"
        let id = OperaMeetingHash.randomID(prefix: "evt")
        let ts = Date().timeIntervalSince1970
        let nonce = UUID().uuidString
        let pubB64 = privateKey.publicKey.rawRepresentation.base64EncodedString()

        let unsigned = SignedBridgeEvent(
            id: id,
            senderNodeId: localNodeId,
            timestamp: ts,
            nonce: nonce,
            kind: kind,
            payloadJSON: payloadJSON,
            signatureBase64: "",
            senderPublicKeyBase64: pubB64
        )
        let sig = try privateKey.signature(for: unsigned.canonicalBytes())
        return SignedBridgeEvent(
            id: id,
            senderNodeId: localNodeId,
            timestamp: ts,
            nonce: nonce,
            kind: kind,
            payloadJSON: payloadJSON,
            signatureBase64: sig.base64EncodedString(),
            senderPublicKeyBase64: pubB64
        )
    }

    public func verifyAndAcceptEvent(_ event: SignedBridgeEvent) throws -> SignedBridgeEvent {
        lock.lock()
        defer { lock.unlock() }
        guard !seenNonces.contains(event.nonce) else {
            throw OperaMeetingError.securityViolation("Replay detected: event nonce already used.")
        }
        guard let pubData = Data(base64Encoded: event.senderPublicKeyBase64),
              let sigData = Data(base64Encoded: event.signatureBase64),
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData)
        else {
            throw OperaMeetingError.securityViolation("Malformed sender public key or signature.")
        }
        guard pubKey.isValidSignature(sigData, for: event.canonicalBytes()) else {
            throw OperaMeetingError.securityViolation("Signed event verification failed: payload or signature tampered.")
        }
        seenNonces.insert(event.nonce)
        verifiedEvents.insert(event, at: 0)
        if verifiedEvents.count > 100 {
            verifiedEvents.removeLast(verifiedEvents.count - 100)
        }
        return event
    }

    public func recentVerifiedEvents() -> [SignedBridgeEvent] {
        lock.lock()
        defer { lock.unlock() }
        return verifiedEvents
    }

    // MARK: - Keychain Persistence with Honest Fallback

    private static func loadOrCreateKey(
        service: String,
        account: String,
        fallbackURL: URL,
        useKeychain: Bool
    ) -> (key: Curve25519.Signing.PrivateKey, storage: LocalKeyStorageKind) {
        if useKeychain, let existing = readKeychain(service: service, account: account),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: existing) {
            return (key, .macosKeychain)
        }
        if let raw = try? Data(contentsOf: fallbackURL),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) {
            if useKeychain, writeKeychain(raw, service: service, account: account),
               readKeychain(service: service, account: account) == raw {
                return (key, .macosKeychain)
            }
            return (key, .localFallback)
        }
        let fresh = Curve25519.Signing.PrivateKey()
        let raw = fresh.rawRepresentation
        if useKeychain, writeKeychain(raw, service: service, account: account),
           readKeychain(service: service, account: account) == raw {
            return (fresh, .macosKeychain)
        }
        try? raw.write(to: fallbackURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fallbackURL.path)
        return (fresh, .localFallback)
    }

    private static func readKeychain(service: String, account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return data
    }

    private static func writeKeychain(_ data: Data, service: String, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}

