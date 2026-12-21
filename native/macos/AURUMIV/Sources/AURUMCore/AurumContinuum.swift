import CryptoKit
import Foundation

/// CONTINUUM — authorized same-subject device handoff for an active 1:1 call.
///
/// Protocol (CONFLUENTIA FUNDAMENTUM → Apple host minimum):
/// - Logical `callId` survives the handoff.
/// - Only devices already on the relationship's authorized device list may accept.
/// - Media rekeys by bumping `epoch` (HKDF domain separation); no ratchet private-state copy.
/// - Source device revokes local media after accept.
///
/// Forbidden (enforced here):
/// - Cross VITA/OPERA handoff
/// - Third-subject join via device
/// - Claiming Continuity Camera switch == CONTINUUM
public enum AurumContinuum {
    public static let protocolName = "aurum-continuum/1"

    public struct Handoff: Equatable, Sendable {
        public let transferID: UUID?
        public let callId: String
        public let relationshipId: String
        public let fromDeviceId: String
        public let toDeviceId: String
        public let host: String
        public let mediaPort: UInt16
        public let epoch: UInt32
        public let productMode: String

        public init(
            transferID: UUID? = nil,
            callId: String,
            relationshipId: String,
            fromDeviceId: String,
            toDeviceId: String,
            host: String,
            mediaPort: UInt16,
            epoch: UInt32,
            productMode: String
        ) {
            self.transferID = transferID
            self.callId = callId
            self.relationshipId = relationshipId
            self.fromDeviceId = fromDeviceId
            self.toDeviceId = toDeviceId
            self.host = host
            self.mediaPort = mediaPort
            self.epoch = epoch
            self.productMode = productMode
        }

        public func asJSON() -> [String: Any] {
            [
                "v": 1,
                "transfer_id": transferID?.uuidString ?? "",
                "kind": "continuum-handoff",
                "proto": AurumContinuum.protocolName,
                "call_id": callId,
                "rel": relationshipId,
                "from_device": fromDeviceId,
                "to_device": toDeviceId,
                "host": host,
                "port": Int(mediaPort),
                "epoch": Int(epoch),
                "mode": productMode,
            ]
        }

        public static func parse(_ obj: [String: Any]) -> Handoff? {
            guard (obj["kind"] as? String) == "continuum-handoff",
                  let callId = obj["call_id"] as? String,
                  let rel = obj["rel"] as? String,
                  let from = obj["from_device"] as? String,
                  let to = obj["to_device"] as? String,
                  let host = obj["host"] as? String,
                  let port = obj["port"] as? Int, port > 0, port <= 65535,
                  let epoch = obj["epoch"] as? Int, UInt32(exactly: epoch) != nil,
                  let mode = obj["mode"] as? String
            else { return nil }
            return Handoff(
                transferID: (obj["transfer_id"] as? String).flatMap(UUID.init(uuidString:)),
                callId: callId,
                relationshipId: rel,
                fromDeviceId: from,
                toDeviceId: to,
                host: host,
                mediaPort: UInt16(port),
                epoch: UInt32(epoch),
                productMode: mode
            )
        }
    }

    public struct Accept: Equatable, Sendable {
        public let trialNonce: UUID?
        public let probeOnly: Bool
        public let transferID: UUID?
        public let callId: String
        public let relationshipId: String
        public let deviceId: String
        public let host: String
        public let mediaPort: UInt16
        public let epoch: UInt32

        public init(
            trialNonce: UUID? = nil,
            probeOnly: Bool = false,
            transferID: UUID? = nil,
            callId: String,
            relationshipId: String,
            deviceId: String,
            host: String,
            mediaPort: UInt16,
            epoch: UInt32
        ) {
            self.trialNonce = trialNonce
            self.probeOnly = probeOnly
            self.transferID = transferID
            self.callId = callId
            self.relationshipId = relationshipId
            self.deviceId = deviceId
            self.host = host
            self.mediaPort = mediaPort
            self.epoch = epoch
        }

        public func asJSON() -> [String: Any] {
            [
                "v": 1,
                "trial_nonce": trialNonce?.uuidString ?? "",
                "probe_only": probeOnly,
                "transfer_id": transferID?.uuidString ?? "",
                "kind": "continuum-accept",
                "proto": AurumContinuum.protocolName,
                "call_id": callId,
                "rel": relationshipId,
                "device": deviceId,
                "host": host,
                "port": Int(mediaPort),
                "epoch": Int(epoch),
            ]
        }

        public static func parse(_ obj: [String: Any]) -> Accept? {
            guard (obj["kind"] as? String) == "continuum-accept",
                  let callId = obj["call_id"] as? String,
                  let rel = obj["rel"] as? String,
                  let device = obj["device"] as? String,
                  let host = obj["host"] as? String,
                  let port = obj["port"] as? Int, port > 0, port <= 65535,
                  let epoch = obj["epoch"] as? Int, UInt32(exactly: epoch) != nil
            else { return nil }
            return Accept(
                trialNonce: (obj["trial_nonce"] as? String).flatMap(UUID.init(uuidString:)),
                probeOnly: obj["probe_only"] as? Bool ?? false,
                transferID: (obj["transfer_id"] as? String).flatMap(UUID.init(uuidString:)),
                callId: callId,
                relationshipId: rel,
                deviceId: device,
                host: host,
                mediaPort: UInt16(port),
                epoch: UInt32(epoch)
            )
        }
    }

    public struct Revoke: Equatable, Sendable {
        public let callId: String
        public let relationshipId: String
        public let deviceId: String
        public let epoch: UInt32

        public init(callId: String, relationshipId: String, deviceId: String, epoch: UInt32) {
            self.callId = callId
            self.relationshipId = relationshipId
            self.deviceId = deviceId
            self.epoch = epoch
        }

        public func asJSON() -> [String: Any] {
            [
                "v": 1,
                "kind": "continuum-revoke",
                "proto": AurumContinuum.protocolName,
                "call_id": callId,
                "rel": relationshipId,
                "device": deviceId,
                "epoch": Int(epoch),
            ]
        }

        public static func parse(_ obj: [String: Any]) -> Revoke? {
            guard (obj["kind"] as? String) == "continuum-revoke",
                  let callId = obj["call_id"] as? String,
                  let rel = obj["rel"] as? String,
                  let device = obj["device"] as? String,
                  let epoch = obj["epoch"] as? Int, UInt32(exactly: epoch) != nil
            else { return nil }
            return Revoke(callId: callId, relationshipId: rel, deviceId: device, epoch: UInt32(epoch))
        }
    }

    /// Authorized same-subject device roster broadcast (CONTINUUM discovery plane).
    public struct Roster: Equatable, Sendable {
        public let callId: String
        public let relationshipId: String
        public let productMode: String
        public let devices: [String]
        public let activeDeviceId: String
        public let epoch: UInt32
        public let announcedAtMs: UInt64

        public init(
            callId: String,
            relationshipId: String,
            productMode: String,
            devices: [String],
            activeDeviceId: String,
            epoch: UInt32,
            announcedAtMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)
        ) {
            self.callId = callId
            self.relationshipId = relationshipId
            self.productMode = productMode
            self.devices = devices
            self.activeDeviceId = activeDeviceId
            self.epoch = epoch
            self.announcedAtMs = announcedAtMs
        }

        public func asJSON() -> [String: Any] {
            [
                "v": 1,
                "kind": "continuum-roster",
                "proto": AurumContinuum.protocolName,
                "call_id": callId,
                "rel": relationshipId,
                "mode": productMode,
                "devices": devices.joined(separator: ","),
                "active": activeDeviceId,
                "epoch": Int(epoch),
                "ts": announcedAtMs,
            ]
        }

        public static func parse(_ obj: [String: Any]) -> Roster? {
            guard (obj["kind"] as? String) == "continuum-roster",
                  let callId = obj["call_id"] as? String,
                  let rel = obj["rel"] as? String,
                  let mode = obj["mode"] as? String,
                  let active = obj["active"] as? String,
                  let epoch = obj["epoch"] as? Int, UInt32(exactly: epoch) != nil
            else { return nil }
            let devices: [String]
            if let arr = obj["devices"] as? [String] {
                devices = arr
            } else if let csv = obj["devices"] as? String {
                devices = csv.split(separator: ",").map(String.init).filter { !$0.isEmpty }
            } else {
                devices = []
            }
            let ts = (obj["ts"] as? Int).map(UInt64.init) ?? 0
            return Roster(
                callId: callId,
                relationshipId: rel,
                productMode: mode,
                devices: devices,
                activeDeviceId: active,
                epoch: UInt32(epoch),
                announcedAtMs: ts
            )
        }
    }

    public enum Decision: Equatable, Sendable {
        case accept(epoch: UInt32)
        case reject(reason: String)
    }

    /// Validate inbound handoff against local policy (no cross-mode, no third subject).
    public static func evaluateHandoff(
        _ handoff: Handoff,
        localDeviceId: String,
        localProductMode: String,
        authorizedDeviceIds: Set<String>,
        expectedRelationshipId: String
    ) -> Decision {
        if handoff.relationshipId != expectedRelationshipId {
            return .reject(reason: "relationship_mismatch")
        }
        if handoff.productMode.lowercased() != localProductMode.lowercased() {
            return .reject(reason: "cross_mode_forbidden")
        }
        if handoff.toDeviceId != localDeviceId {
            return .reject(reason: "not_target_device")
        }
        if handoff.fromDeviceId == localDeviceId {
            return .reject(reason: "self_handoff")
        }
        // Source must be authorized; target is this device (already on vault).
        if !authorizedDeviceIds.contains(handoff.fromDeviceId) || !authorizedDeviceIds.contains(localDeviceId) {
            return .reject(reason: "source_not_authorized")
        }
        // Third-subject join via device: to_device must be us; from must not invent foreign vids.
        if handoff.toDeviceId.isEmpty || handoff.fromDeviceId.isEmpty {
            return .reject(reason: "empty_device")
        }
        guard handoff.epoch > 0, handoff.epoch < UInt32.max, !handoff.callId.isEmpty,
              !handoff.host.isEmpty, handoff.mediaPort > 0 else { return .reject(reason: "invalid_request") }
        return .accept(epoch: handoff.epoch + 1)
    }

    /// A retry always carries the same transaction. A later attempt at the same epoch must not
    /// consume an earlier ACK. All deadlines use monotonic time.
    struct Transfer {
        let request: Handoff
        let started = ContinuousClock.now

        var live: Bool { started.duration(to: .now) < .seconds(5) }

        func matches(_ ack: Accept) -> Bool {
            live && (ack.trialNonce == nil || ack.probeOnly) && request.transferID != nil && ack.transferID == request.transferID &&
            ack.callId == request.callId && ack.relationshipId == request.relationshipId &&
            ack.deviceId == request.toDeviceId && request.epoch < UInt32.max &&
            ack.epoch == request.epoch + 1 && !ack.host.isEmpty && ack.mediaPort > 0
        }
    }

    struct Receiver {
        private var current: Transfer?
        private var reply: Accept?

        mutating func begin(_ h: Handoff, call: String, epoch: UInt32) -> Bool {
            guard !call.isEmpty, h.callId == call, h.transferID != nil, epoch < UInt32.max - 1,
                  h.epoch == epoch + 1, current?.live != true || reply != nil else { return false }
            current = Transfer(request: h)
            reply = nil
            return true
        }

        mutating func finish(_ ack: Accept) -> Bool {
            guard current?.matches(ack) == true else { return false }
            reply = ack
            return true
        }

        func cached(_ h: Handoff) -> Accept? {
            guard current?.request == h, current?.live == true else { return nil }
            return reply
        }
    }

    /// Media master for CONTINUUM epoch (domain-separated from epoch-0 call key).
    public static func deriveEpochMaster(
        relationshipId: String,
        safetyNumber: String,
        epoch: UInt32
    ) -> Data {
        let ikm = Data("\(relationshipId)|\(safetyNumber)|epoch=\(epoch)".utf8)
        let salt = Data("AURUM-IV-CONTINUUM-SFRAME-v1".utf8)
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: salt,
            info: Data("continuum-sframe-master".utf8),
            outputByteCount: 32
        )
        return key.withUnsafeBytes { Data($0) }
    }

    // MARK: - QoS budgets (CONFLUENTIA host targets)

    /// Product QoS targets for CONTINUUM handoff.
    /// - `acceptMediaBudgetMs`: target device accept → media rebind + peer connect
    /// - `roundtripBudgetMs`: source announce → accept → local revoke complete
    /// - `rekeyBudgetMs`: HKDF epoch master derivation (crypto plane only)
    public enum QoS {
        public static let acceptMediaBudgetMs: UInt64 = 3_000
        public static let roundtripBudgetMs: UInt64 = 3_000
        public static let rekeyBudgetMs: UInt64 = 300

        public enum Scope: String, Sendable {
            case loopback
            case lan
            case physical
        }

        public struct Sample: Sendable {
            public let acceptMs: UInt64
            public let roundtripMs: UInt64
            public let rekeyMs: UInt64
            public let scope: Scope

            public init(acceptMs: UInt64, roundtripMs: UInt64, rekeyMs: UInt64, scope: Scope) {
                self.acceptMs = acceptMs
                self.roundtripMs = roundtripMs
                self.rekeyMs = rekeyMs
                self.scope = scope
            }
        }

        public struct Verdict: Equatable, Sendable {
            public let passed: Bool
            public let scope: Scope
            public let reasons: [String]
            public let summary: String
        }

        public static func evaluate(_ sample: Sample) -> Verdict {
            var reasons: [String] = []
            // Physical/LAN must show real measured samples — zeros are NOT a free PASS.
            if sample.scope == .physical || sample.scope == .lan {
                if sample.acceptMs == 0 { reasons.append("accept_ms=0(unmeasured)") }
                if sample.roundtripMs == 0 { reasons.append("roundtrip_ms=0(unmeasured)") }
            }
            if sample.acceptMs > acceptMediaBudgetMs {
                reasons.append("accept_ms=\(sample.acceptMs)>\(acceptMediaBudgetMs)")
            }
            if sample.roundtripMs > roundtripBudgetMs {
                reasons.append("roundtrip_ms=\(sample.roundtripMs)>\(roundtripBudgetMs)")
            }
            if sample.rekeyMs > rekeyBudgetMs {
                reasons.append("rekey_ms=\(sample.rekeyMs)>\(rekeyBudgetMs)")
            }
            let passed = reasons.isEmpty
            let summary = passed
                ? "CONTINUUM QoS PASS · \(sample.scope.rawValue) · accept=\(sample.acceptMs)ms · rtt=\(sample.roundtripMs)ms · rekey=\(sample.rekeyMs)ms"
                : "CONTINUUM QoS FAIL · \(sample.scope.rawValue) · \(reasons.joined(separator: "; "))"
            return Verdict(passed: passed, scope: sample.scope, reasons: reasons, summary: summary)
        }

        /// Time a single epoch-master HKDF (crypto plane; not network).
        public static func measureRekeyMs(
            relationshipId: String,
            safetyNumber: String,
            epoch: UInt32
        ) -> UInt64 {
            let t0 = CFAbsoluteTimeGetCurrent()
            _ = AurumContinuum.deriveEpochMaster(
                relationshipId: relationshipId,
                safetyNumber: safetyNumber,
                epoch: epoch
            )
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            return UInt64(max(0, ms.rounded()))
        }
    }
}
