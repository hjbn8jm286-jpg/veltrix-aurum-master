import CryptoKit
import Foundation
import Network

/// Dedicated UDP call-control plane — independent of chat text (`⟦AURUM_CALL⟧`).
///
/// Honesty:
/// - Payload is AES-256-GCM sealed with a key HKDF'd from the 1:1 relationship material
///   (same root as media; info domain-separated: `call-signal-v1`).
/// - Discovery uses LAN broadcast on a fixed control port (default 38471) so offers do not
///   pollute the Olm chat transcript.
/// - Carries media offers **and** CONTINUUM handoff/accept/revoke control messages.
/// - Chat-prefix signaling remains a compatibility fallback only.
public final class AurumCallSignalChannel: @unchecked Sendable {
    public static let defaultDiscoveryPort: UInt16 = 38471
    public static let magic = Data("ACS1".utf8) // Aurum Call Signal v1

    public struct Offer: Equatable, Sendable {
        public let host: String
        public let mediaPort: UInt16
        public let relationshipId: String
        public let sframe: String
        public let verified: Bool
        /// Per-call X25519 public key. Absent means the peer stays on the v1 safety-number key.
        public let ephemeralPublicB64: String?
        public let directionalKeys: Bool

        public init(
            host: String,
            mediaPort: UInt16,
            relationshipId: String,
            sframe: String = "RFC-9605-0x0005",
            verified: Bool = false,
            ephemeralPublicB64: String? = nil,
            directionalKeys: Bool = false
        ) {
            self.host = host
            self.mediaPort = mediaPort
            self.relationshipId = relationshipId
            self.sframe = sframe
            self.verified = verified
            self.ephemeralPublicB64 = ephemeralPublicB64
            self.directionalKeys = directionalKeys
        }
    }

    public enum ControlMessage: Equatable, Sendable {
        case mediaOffer(Offer)
        case continuumHandoff(AurumContinuum.Handoff)
        case continuumAccept(AurumContinuum.Accept)
        case continuumRevoke(AurumContinuum.Revoke)
        case continuumRoster(AurumContinuum.Roster)
    }

    private let queue = DispatchQueue(label: "com.veltrix.aurum.call.signal", qos: .userInitiated)
    private var listener: NWListener?
    private var relationshipId: String = ""
    private var sealKey: SymmetricKey?
    public private(set) var discoveryPort: UInt16 = 0
    public private(set) var active: Bool = false
    /// True when LAN UDP bind failed but in-process hub remains (same-host multi-device / XCT).
    public private(set) var localHubOnly: Bool = false
    /// Source address of the latest inbound ACS1 datagram (hotspot return path).
    public var lastInboundHost: String {
        inboundLock.lock()
        defer { inboundLock.unlock() }
        return inboundHost
    }
    private let inboundLock = NSLock()
    private var inboundHost: String = ""
    public var onOffer: ((Offer) -> Void)?
    public var onControl: ((ControlMessage) -> Void)?

    /// Same-process multi-device fanout so CONTINUUM works when two bridges share one Mac
    /// (UDP SO_REUSE is not reliable across NWListener instances).
    private static let hubLock = NSLock()
    private static var hub: [ObjectIdentifier: WeakChannel] = [:]

    private struct WeakChannel {
        weak var channel: AurumCallSignalChannel?
    }

    public init() {}

    public func start(
        relationshipId: String,
        safetyNumber: String,
        discoveryPort: UInt16 = AurumCallSignalChannel.defaultDiscoveryPort
    ) async throws {
        await stop()
        self.relationshipId = relationshipId
        self.sealKey = Self.deriveSignalKey(relationshipId: relationshipId, safetyNumber: safetyNumber)
        Self.registerHub(self)

        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        let nwPort = NWEndpoint.Port(rawValue: discoveryPort) ?? .any
        do {
            let listener = try NWListener(using: params, on: nwPort)
            self.listener = listener

            let port: UInt16 = try await withCheckedThrowingContinuation { cont in
                final class Once: @unchecked Sendable {
                    private let lock = NSLock()
                    private var done = false
                    func fire(_ body: () -> Void) {
                        lock.lock()
                        defer { lock.unlock() }
                        if !done { done = true; body() }
                    }
                }
                let once = Once()
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        let actual = listener.port?.rawValue ?? discoveryPort
                        once.fire { cont.resume(returning: actual) }
                    case .failed(let err):
                        once.fire { cont.resume(throwing: err) }
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] conn in
                    self?.accept(conn)
                }
                listener.start(queue: self.queue)
            }
            self.discoveryPort = port
            self.localHubOnly = false
            self.active = true
        } catch {
            // Highest-function fallback: keep ACS1 crypto + CONTINUUM control via in-process hub.
            self.discoveryPort = discoveryPort
            self.localHubOnly = true
            self.active = true
        }
    }

    public func stop() async {
        Self.unregisterHub(self)
        listener?.cancel()
        listener = nil
        active = false
        localHubOnly = false
        discoveryPort = 0
        sealKey = nil
        relationshipId = ""
        inboundLock.withLock { inboundHost = "" }
    }

    /// Broadcast a sealed offer on the LAN discovery port (and optional unicast peer).
    public func announce(_ offer: Offer, unicastPeerHost: String? = nil) {
        guard active, let key = sealKey, let packet = try? Self.seal(offer: offer, key: key) else { return }
        Self.fanoutLocal(from: self, packet: packet)
        if !localHubOnly {
            broadcast(packet, unicastPeerHost: unicastPeerHost)
        }
    }

    public func announceControl(_ message: ControlMessage, unicastPeerHost: String? = nil) {
        guard active, let key = sealKey, let packet = try? Self.seal(message: message, key: key) else { return }
        Self.fanoutLocal(from: self, packet: packet)
        if !localHubOnly {
            broadcast(packet, unicastPeerHost: unicastPeerHost)
        }
    }

    private static func registerHub(_ channel: AurumCallSignalChannel) {
        hubLock.lock()
        defer { hubLock.unlock() }
        hub[ObjectIdentifier(channel)] = WeakChannel(channel: channel)
    }

    private static func unregisterHub(_ channel: AurumCallSignalChannel) {
        hubLock.lock()
        defer { hubLock.unlock() }
        hub.removeValue(forKey: ObjectIdentifier(channel))
    }

    private static func fanoutLocal(from sender: AurumCallSignalChannel, packet: Data) {
        hubLock.lock()
        let peers = hub.values.compactMap(\.channel).filter { $0 !== sender && $0.active }
        hubLock.unlock()
        for peer in peers {
            peer.ingestSealedPacket(packet)
        }
    }

    fileprivate func ingestSealedPacket(_ packet: Data) {
        guard let key = sealKey else { return }
        queue.async { [weak self] in
            guard let self else { return }
            if let offer = try? Self.open(packet: packet, key: key, expectedRelationshipId: self.relationshipId) {
                self.onOffer?(offer)
                return
            }
            if let msg = try? Self.openControl(packet: packet, key: key, expectedRelationshipId: self.relationshipId) {
                self.onControl?(msg)
            }
        }
    }

    private func broadcast(_ packet: Data, unicastPeerHost: String?) {
        if ProcessInfo.processInfo.environment["AURUM_CONTINUUM_LOOPBACK"] == "1" { return }
        let targets: [(String, UInt16)] = {
            var list: [(String, UInt16)] = [("255.255.255.255", discoveryPort > 0 ? discoveryPort : Self.defaultDiscoveryPort)]
            if let host = unicastPeerHost, !host.isEmpty {
                list.append((host, discoveryPort > 0 ? discoveryPort : Self.defaultDiscoveryPort))
            }
            return list
        }()
        for (host, port) in targets {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { continue }
            let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
            conn.start(queue: queue)
            conn.send(content: packet, completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }

    // MARK: - Crypto helpers (public for unit tests)

    public static func deriveSignalKey(relationshipId: String, safetyNumber: String) -> SymmetricKey {
        let ikm = Data("\(relationshipId)|\(safetyNumber)".utf8)
        let salt = Data("AURUM-IV-CALL-SIGNAL-v1".utf8)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: salt,
            info: Data("call-signal-v1".utf8),
            outputByteCount: 32
        )
    }

    public static func seal(offer: Offer, key: SymmetricKey) throws -> Data {
        try seal(message: .mediaOffer(offer), key: key)
    }

    public static func seal(message: ControlMessage, key: SymmetricKey) throws -> Data {
        let obj: [String: Any]
        switch message {
        case .mediaOffer(let offer):
            var offerObj: [String: Any] = [
                "v": 2,
                "kind": "media-offer",
                "host": offer.host,
                "port": Int(offer.mediaPort),
                "rel": offer.relationshipId,
                "sframe": offer.sframe,
                "verified": offer.verified,
                "channel": "dedicated-udp",
            ]
            if let eph = offer.ephemeralPublicB64 { offerObj["eph"] = eph }
            if offer.directionalKeys { offerObj["directional"] = true }
            obj = offerObj
        case .continuumHandoff(let h):
            obj = h.asJSON()
        case .continuumAccept(let a):
            obj = a.asJSON()
        case .continuumRevoke(let r):
            obj = r.asJSON()
        case .continuumRoster(let roster):
            obj = roster.asJSON()
        }
        let plain = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        let box = try AES.GCM.seal(plain, using: key)
        guard let combined = box.combined else {
            throw NSError(domain: "AURUM.CallSignal", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "empty AES-GCM combined box",
            ])
        }
        var out = Data()
        out.append(magic)
        out.append(combined)
        return out
    }

    public static func openControl(packet: Data, key: SymmetricKey, expectedRelationshipId: String) throws -> ControlMessage? {
        guard packet.count > magic.count, packet.prefix(magic.count) == magic else { return nil }
        let sealed = packet.suffix(from: magic.count)
        let box = try AES.GCM.SealedBox(combined: Data(sealed))
        let plain = try AES.GCM.open(box, using: key)
        guard let obj = try JSONSerialization.jsonObject(with: plain) as? [String: Any] else { return nil }
        let kind = (obj["kind"] as? String) ?? "media-offer"
        switch kind {
        case "continuum-handoff":
            guard let h = AurumContinuum.Handoff.parse(obj) else { return nil }
            if !expectedRelationshipId.isEmpty, h.relationshipId != expectedRelationshipId { return nil }
            return .continuumHandoff(h)
        case "continuum-accept":
            guard let a = AurumContinuum.Accept.parse(obj) else { return nil }
            if !expectedRelationshipId.isEmpty, a.relationshipId != expectedRelationshipId { return nil }
            return .continuumAccept(a)
        case "continuum-revoke":
            guard let r = AurumContinuum.Revoke.parse(obj) else { return nil }
            if !expectedRelationshipId.isEmpty, r.relationshipId != expectedRelationshipId { return nil }
            return .continuumRevoke(r)
        case "continuum-roster":
            guard let roster = AurumContinuum.Roster.parse(obj) else { return nil }
            if !expectedRelationshipId.isEmpty, roster.relationshipId != expectedRelationshipId { return nil }
            return .continuumRoster(roster)
        default:
            guard let host = obj["host"] as? String,
                  let portNum = obj["port"] as? Int,
                  portNum > 0, portNum <= 65535,
                  let rel = obj["rel"] as? String else { return nil }
            if !expectedRelationshipId.isEmpty, rel != expectedRelationshipId { return nil }
            return .mediaOffer(Offer(
                host: host,
                mediaPort: UInt16(portNum),
                relationshipId: rel,
                sframe: (obj["sframe"] as? String) ?? "RFC-9605-0x0005",
                verified: (obj["verified"] as? Bool) ?? false,
                ephemeralPublicB64: obj["eph"] as? String,
                directionalKeys: obj["directional"] as? Bool ?? false
            ))
        }
    }

    public static func open(packet: Data, key: SymmetricKey, expectedRelationshipId: String) throws -> Offer? {
        guard let msg = try openControl(packet: packet, key: key, expectedRelationshipId: expectedRelationshipId),
              case .mediaOffer(let offer) = msg else { return nil }
        return offer
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveLoop(on: conn)
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                if let key = self.sealKey {
                    if let msg = try? Self.openControl(
                        packet: data,
                        key: key,
                        expectedRelationshipId: self.relationshipId
                    ) {
                        self.noteInbound(conn.endpoint)
                        self.onControl?(msg)
                        if case .mediaOffer(let offer) = msg {
                            self.onOffer?(offer)
                        }
                    }
                }
            }
            if error == nil {
                self.receiveLoop(on: conn)
            }
        }
    }

    private func noteInbound(_ endpoint: NWEndpoint) {
        let host = Self.hostString(endpoint)
        guard !host.isEmpty, host != "127.0.0.1", !host.hasPrefix("fe80") else { return }
        inboundLock.lock()
        inboundHost = host
        inboundLock.unlock()
    }

    private static func hostString(_ endpoint: NWEndpoint) -> String {
        guard case .hostPort(let host, _) = endpoint else { return "" }
        switch host {
        case .ipv4(let address):
            return "\(address)"
        case .ipv6(let address):
            return "\(address)"
        case .name(let name, _):
            return name
        @unknown default:
            return ""
        }
    }
}
