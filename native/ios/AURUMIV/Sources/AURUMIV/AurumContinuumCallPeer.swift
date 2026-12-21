import Darwin
import Foundation
import Network
import UIKit

/// iOS CONTINUUM physical peer — ACS1 handoff/accept + lightweight UDP media bind.
/// Measures accept/rekey for physical QoS budgets (≤3s / ≤300ms). No SFU.
@MainActor
public final class AurumContinuumCallPeer: ObservableObject {
    public static let shared = AurumContinuumCallPeer()

    @Published public var active = false
    @Published public var statusLine = "CONTINUUM peer idle"
    @Published public var acceptMs: UInt64 = 0
    @Published public var rekeyMs: UInt64 = 0
    @Published public var roundtripMs: UInt64 = 0
    @Published public var qosLine = ""

    public private(set) var localDeviceId: String = ""
    public private(set) var listeningPort: UInt16 = 0

    private let signal = AurumCallSignalChannel()
    private var relationshipId = ""
    private var safetyNumber = ""
    private var productMode = "vita"
    private var continuumCallId = ""
    private var continuumEpoch: UInt32 = 0
    private var authorized: Set<String> = []
    private var trial: ContinuumTrial?
    @Published public private(set) var trialVerified = false
    private var receiver = AurumContinuum.Receiver()
    private var generation = UUID()
    private var beacon: Task<Void, Never>?

    public init() {}

    public func start(
        relationshipId: String,
        safetyNumber: String,
        localDeviceId: String,
        callId: String,
        authorizedDeviceIds: [String],
        productMode: String = "vita",
        discoveryPort: UInt16 = AurumCallSignalChannel.defaultDiscoveryPort
    ) async throws {
        await stop()
        self.relationshipId = relationshipId
        self.safetyNumber = safetyNumber
        self.localDeviceId = localDeviceId
        self.continuumCallId = callId
        self.productMode = productMode
        self.authorized = Set(authorizedDeviceIds)
        self.authorized.insert(localDeviceId)
        acceptMs = 0
        rekeyMs = 0
        roundtripMs = 0
        qosLine = ""

        try await signal.start(
            relationshipId: relationshipId,
            safetyNumber: safetyNumber,
            discoveryPort: discoveryPort
        )
        let current = generation
        signal.onControl = { [weak self] msg in
            Task { @MainActor in
                guard self?.generation == current else { return }
                await self?.handleControl(msg)
            }
        }
        active = true
        statusLine = "CONTINUUM peer listening · ACS1 ready"
        announceRoster()
        startReturnPathBeacon()
    }

    /// Unicast ACS1 to a known Mac so a constrained hotspot can learn this device's return address.
    private func startReturnPathBeacon() {
        let peer = ProcessInfo.processInfo.environment["AURUM_CONTINUUM_PEER_HOST"] ?? ""
        guard !peer.isEmpty else { return }
        print("[CONTINUUM_PHYSICAL] beacon → \(peer):\(AurumCallSignalChannel.defaultDiscoveryPort) lan=\(Self.lanHost())")
        beacon = Task { @MainActor [weak self] in
            guard let self else { return }
            for _ in 0..<40 {
                if Task.isCancelled || !self.active || self.acceptMs > 0 { return }
                self.announceRoster(unicastPeerHost: peer)
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
    }

    public func stop() async {
        generation = UUID()
        receiver = .init()
        continuumEpoch = 0
        beacon?.cancel()
        beacon = nil
        active = false
        signal.onControl = nil
        await signal.stop()
        trial?.stop()
        trial = nil
        trialVerified = false
        active = false
        listeningPort = 0
        statusLine = "CONTINUUM peer stopped"
    }

    private func announceRoster(unicastPeerHost: String? = nil) {
        let roster = AurumContinuum.Roster(
            callId: continuumCallId,
            relationshipId: relationshipId,
            productMode: productMode,
            devices: Array(authorized).sorted(),
            activeDeviceId: localDeviceId,
            epoch: continuumEpoch
        )
        signal.announceControl(.continuumRoster(roster), unicastPeerHost: unicastPeerHost)
    }

    private func handleControl(_ msg: AurumCallSignalChannel.ControlMessage) async {
        switch msg {
        case .continuumHandoff(let handoff):
            await acceptHandoff(handoff)
        case .continuumAccept, .continuumRoster, .mediaOffer, .continuumRevoke:
            // Discovery packets cannot authorize a new device or change the selected call.
            break
        }
    }

    private func acceptHandoff(_ handoff: AurumContinuum.Handoff) async {
        let decision = AurumContinuum.evaluateHandoff(
            handoff,
            localDeviceId: localDeviceId,
            localProductMode: productMode,
            authorizedDeviceIds: authorized,
            expectedRelationshipId: relationshipId
        )
        guard case .accept(let newEpoch) = decision else {
            if case .reject(let reason) = decision {
                statusLine = "CONTINUUM reject · \(reason)"
            }
            return
        }
        guard active, let transfer = handoff.transferID else { return }
        let current = generation
        let back = ProcessInfo.processInfo.environment["AURUM_CONTINUUM_PEER_HOST"]
        let replyHost = (back?.isEmpty == false) ? back : nil
        if let ack = receiver.cached(handoff) {
            guard trial != nil else { return }
            signal.announceControl(.continuumAccept(ack), unicastPeerHost: replyHost)
            return
        }
        guard receiver.begin(handoff, call: continuumCallId, epoch: continuumEpoch) else { return }
        let t0 = ContinuousClock.now
        rekeyMs = AurumContinuum.QoS.measureRekeyMs(
            relationshipId: relationshipId,
            safetyNumber: safetyNumber,
            epoch: newEpoch
        )
        let nonce = UUID()
        trial?.stop()
        trialVerified = false
        do {
            let link = try ContinuumTrial(transfer:transfer, nonce:nonce, safety:safetyNumber,
                                         initiator:false, host:handoff.host)
            trial = link
            defer {
                link.stop()
                if trial === link { trial = nil; listeningPort = 0 }
            }
            let port = try await link.listen()
            guard active, generation == current, trial === link else { return }
            listeningPort = port
            let accept = AurumContinuum.Accept(trialNonce:nonce, probeOnly:true, transferID:transfer,
                callId:handoff.callId, relationshipId:relationshipId, deviceId:localDeviceId,
                host:Self.lanHost(), mediaPort:port, epoch:newEpoch)
            guard receiver.finish(accept) else { return }
            signal.announceControl(.continuumAccept(accept), unicastPeerHost:replyHost)
            try await link.verify()
            guard active, generation == current, trial === link else { return }
            let elapsed = t0.duration(to:.now).components
            acceptMs = max(1, UInt64(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
            trialVerified = link.verified
            qosLine = "媒体测试通过，通话仍在原设备上"
            statusLine = qosLine
        } catch {
            guard generation == current, trial == nil else { return }
            statusLine = "未能验证加密媒体，未接管通话"
        }
    }

    public static func lanHost() -> String {
        // Prefer non-loopback IPv4 for physical announce.
        var address = "127.0.0.1"
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return address }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            let iface = p.pointee
            if iface.ifa_addr.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(
                    iface.ifa_addr,
                    socklen_t(iface.ifa_addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                let ip = String(cString: hostname)
                if ip != "127.0.0.1", !ip.hasPrefix("169.254.") {
                    address = ip
                    break
                }
            }
            ptr = iface.ifa_next
        }
        return address
    }
}
