import Foundation
import LiveKitWebRTC

/// WebRTC carries existing encrypted SFrame records, not raw camera or microphone tracks.
struct IceGrant: Decodable {
    let id: String
    let host: String
    let user: String
    let password: String
    let offer: Bool
    let datagram: String?
    struct Edge: Decodable { let host, ticket: String }
    let edges: [Edge]?
}

struct IceMessage: Codable {
    let kind: String
    let value: String
    var mid: String? = nil
    var index: Int32? = nil
    var attempt: Int? = nil
    var extendedRecovery: Bool? = nil
}

/// Count adjacent probe replies, including UInt8 rollover. Gaps restart the streak.
struct RTCRecovery {
    // Retain the legacy retry ceiling unless both peers support new generations.
    static func canOffer(_ generation:Int, extended:Bool) -> Bool {
        generation >= 0 && generation < (extended ? 64 : 2)
    }
    static func acceptsOffer(_ next:Int, after current:Int, extended:Bool) -> Bool {
        guard next > current, next <= (extended ? 64 : 2) else {return false}
        return extended || next == current + 1
    }
    static func shouldRestartAfterReconnect(attempt: Int, supported: Bool, available: Bool, paused: Bool) -> Bool {
        supported && attempt < 2 && (paused || !available)
    }

    static func relayOnly(attempt: Int, forced: Bool) -> Bool {
        // The TCP retry can escape blocked UDP. Re-open all candidates on
        // the last retry so a transient outage cannot pin a call to TURN.
        forced || attempt == 1
    }

    private var slowSince: ContinuousClock.Instant?
    mutating func slowTCPRetry(attempt: Int, forced: Bool, rtt: Double?,
                               at now: ContinuousClock.Instant = .now) -> Bool {
        guard attempt == 1, !forced, let rtt, rtt >= 0.45 else {
            slowSince = nil
            return false
        }
        if slowSince == nil { slowSince = now }
        return (slowSince ?? now).duration(to:now) >= .seconds(6)
    }

    // A responsive but slow candidate can stay on standby while UDP carries
    // media. An actual outage still uses the short recovery deadline.
    static func retryDelay(attempt: Int, extended: Bool, negotiated: Bool,
                           responsive: Bool, hasAlternate: Bool) -> Duration {
        guard extended else { return .seconds(13 + min(2,max(0,attempt)) * 5) }
        if responsive && hasAlternate { return .seconds(45) }
        if hasAlternate && attempt >= 3 { return .seconds(20) }
        return .seconds(negotiated ? 5 : 12)
    }

    private var last: UInt8?
    private var count = 0
    private var previousStall: ContinuousClock.Instant?

    mutating func stall(at now: ContinuousClock.Instant = .now) -> Bool {
        defer { previousStall = now }
        last = nil
        count = 0
        guard let previousStall else { return false }
        return previousStall.duration(to: now) < .seconds(30)
    }

    mutating func accept(_ id: UInt8, rtt: Duration, relayed: Bool) -> Bool {
        guard rtt < .milliseconds(relayed ? 950 : 650) else {
            last = nil
            count = 0
            return false
        }
        count = last.map { $0 &+ 1 == id } == true ? count + 1 : 1
        last = id
        return count >= (relayed ? 8 : 4)
    }
}

@MainActor final class RTCPath: NSObject, LKRTCPeerConnectionDelegate, LKRTCDataChannelDelegate {
    private static let factory: LKRTCPeerConnectionFactory = {
        LKRTCInitializeSSL()
        return LKRTCPeerConnectionFactory()
    }()
    private let limits = LKRTCMediaConstraints(mandatoryConstraints:nil,optionalConstraints:nil)
    private var peer: LKRTCPeerConnection?
    private var pipe: LKRTCDataChannel?
    private var waiting = [LKRTCIceCandidate]()
    private var descriptionSet = false
    private var started = false
    private(set) var attempt = 0
    private var grant: IceGrant?
    private var forcedRelay = false
    private var recovery: Task<Void,Never>?
    private var peerSupportsRetry = false
    private var openedAt = ContinuousClock.now
    private var lastProgress = ContinuousClock.now
    private var pendingCandidates = [IceMessage]()
    private var published = false

    private var offerer = false
    private var selected = "WebRTC"
    private(set) var relayed = false
    private var connected = false
    private var lastReceive = ContinuousClock.now
    private var paused = false
    private(set) var smoothedRTT: Double?
    private var protectUntil = ContinuousClock.now
    var protectMedia: Bool {
        available && !paused && (ContinuousClock.now < protectUntil || lastReply.duration(to:.now) > timeout / 2)
    }
    private var timeout: Duration {
        let rtt = smoothedRTT ?? (relayed ? 0.53 : 0.24)
        return .seconds(min(1.8,max(0.62,1.65*rtt + 0.19)))
    }
    private var health = RTCRecovery()
    private var lastReply = ContinuousClock.now
    private var pending = [UInt8:ContinuousClock.Instant]()
    private var sequence:UInt8 = 0
    private var extended = false
    var signalingReady: (() -> Bool)?
    var alternateReady: (() -> Bool)?
    private var retryDeadline: ContinuousClock.Instant?
    private var watchdog: Task<Void,Never>?
    private(set) var sent = 0, received = 0, dropped = 0
    var signal: ((IceMessage)->Void)?
    var receive: ((Data)->Void)?
    var route: ((String)->Void)?
    var available: Bool { connected && pipe?.readyState == .open }

    func begin(_ grant: IceGrant, relayOnly:Bool) {
        guard !started else { return }
        started = true
        self.grant = grant
        forcedRelay = relayOnly
        open(grant)
        if grant.offer {
            recovery = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for:.seconds(1)) } catch {return}
                    guard let self, let grant = self.grant else {return}
                    guard self.signalingReady?() != false,
                          RTCRecovery.canOffer(self.attempt,extended:self.extended) else {continue}
                    if self.available && !self.paused {
                        self.lastProgress = .now
                        if self.peerSupportsRetry && self.health.slowTCPRetry(
                            attempt:self.attempt, forced:self.forcedRelay, rtt:self.smoothedRTT) {
                            self.retry(grant)
                        }
                        continue
                    }
                    _ = self.health.slowTCPRetry(attempt:self.attempt,forced:self.forcedRelay,rtt:nil)
                    let delay = RTCRecovery.retryDelay(attempt:self.attempt, extended:self.extended,
                        negotiated:self.descriptionSet,
                        responsive:self.available && self.smoothedRTT != nil && self.lastReply.duration(to:.now) < .seconds(2),
                        hasAlternate:self.alternateReady?() == true)
                    guard self.lastProgress.duration(to:.now) > delay,
                          self.peerSupportsRetry || !self.descriptionSet else {continue}
                    self.retry(grant)
                }
            }
        }
    }

    func recoverAfterReconnect() {
        guard let grant, peerSupportsRetry, paused || !available,
              RTCRecovery.canOffer(attempt,extended:extended) else { return }
        if offerer { retry(grant) }
        else { signal?(.init(kind:"degraded",value:"",attempt:attempt)) }
    }

    private func retry(_ grant:IceGrant) {
        shutdownTransport()
        attempt += 1
        open(grant)
    }

    private func open(_ grant:IceGrant) {
        openedAt = .now
        lastProgress = openedAt
        let relayOnly = RTCRecovery.relayOnly(attempt:attempt,forced:forcedRelay)
        selected = relayOnly ? "WebRTC · TURN" : "WebRTC"
        offerer = grant.offer
        relayed = relayOnly
        let config = LKRTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.tcpCandidatePolicy = .disabled
        config.disableLinkLocalNetworks = true
        config.iceTransportPolicy = relayOnly ? .relay : .all
        let transports = attempt == 1 ? ["tcp"] : ["udp","tcp"]
        let urls = transports.map { "turn:"+grant.host+":3478?transport="+$0 }
        config.iceServers = [
            LKRTCIceServer(urlStrings:["stun:"+grant.host+":3478"]),
            LKRTCIceServer(urlStrings:urls,username:grant.user,credential:grant.password)
        ]
        guard let pc = Self.factory.peerConnection(with:config,constraints:limits,delegate:self) else { return }
        peer = pc
        if offerer {
            let dc = LKRTCDataChannelConfiguration()
            dc.isOrdered = false
            dc.maxPacketLifeTime = 240
            guard let channel = pc.dataChannel(forLabel:"aurum-media-v1",configuration:dc) else { shutdownTransport();return }
            attach(channel)
            Task { [weak self] in
                do {
                    guard let self else { return }
                    let description = try await pc.offer(for:self.limits)
                    try await self.publish(description,pc)
                } catch { if self?.peer === pc { self?.shutdownTransport() } }
            }
        }
    }

    private func publish(_ description:LKRTCSessionDescription,_ pc:LKRTCPeerConnection) async throws {
        try await pc.setLocalDescription(description)
        guard pc === peer else {return}
        signal?(.init(kind:offerer ? "offer":"answer",value:description.sdp,attempt:attempt,extendedRecovery:true))
        published = true
        for msg in pendingCandidates { signal?(msg) }
        pendingCandidates.removeAll()
    }
    func handle(_ message:IceMessage) async {
        guard let grant, message.value.utf8.count < 32768 else {return}
        let generation = message.attempt ?? 0
        if !offerer, message.kind == "offer",
           RTCRecovery.acceptsOffer(generation,after:attempt,extended:extended) {
            shutdownTransport()
            attempt = generation
            open(grant)
        }
        guard generation == attempt else {return}
        if message.attempt != nil {peerSupportsRetry = true}
        if message.kind == "degraded" {
            if offerer && RTCRecovery.canOffer(attempt,extended:extended) && peerSupportsRetry
                && openedAt.duration(to:.now) > .seconds(1) { retry(grant) }
            return
        }
        guard let pc = peer else {return}
        if message.kind == "candidate",let index=message.index {
            let ice=LKRTCIceCandidate(sdp:message.value,sdpMLineIndex:index,sdpMid:message.mid)
            if descriptionSet {try? await pc.add(ice)}
            else if waiting.count < 64 { waiting.append(ice) }
            return
        }
        guard !descriptionSet, message.kind == (offerer ? "answer":"offer") else {return}
        do {
            try await pc.setRemoteDescription(LKRTCSessionDescription(type:offerer ? .answer:.offer,sdp:message.value))
            guard pc === peer else {return}
            extended = message.extendedRecovery == true
            descriptionSet = true
            for ice in waiting {try? await pc.add(ice)}
            waiting.removeAll()
            if !offerer {try await publish(pc.answer(for:limits),pc)}
        } catch { if pc === peer {shutdownTransport()} }
    }

    private func attach(_ channel:LKRTCDataChannel) {
        guard pipe == nil,channel.label == "aurum-media-v1" else {channel.close();return}
        pipe = channel
        channel.delegate = self
        update()
    }

    private func update() {
        guard available else { route?("WSS");return }
        if watchdog != nil { route?(paused ? "WSS" : selected);return }
        // Prove the data path with echoes before moving media off WSS.
        paused = true
        route?("WSS")
        lastReceive = .now
        lastReply = .now
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do {try await Task.sleep(for:.milliseconds(125))} catch {return}
                guard let self else {return}
                if self.available {
                    if self.lastReceive.duration(to:.now) > .seconds(4) { self.shutdownTransport();return }
                    // Keep probing while WSS carries media through transient stalls.
                    let timeout = self.timeout
                    if self.lastReply.duration(to:.now) > timeout / 2 {
                        self.protectUntil = .now + .seconds(2)
                    }
                    if !self.paused && self.lastReply.duration(to:.now) > timeout {
                        self.paused = true
                        self.route?("WSS")
                        if self.health.stall() && self.attempt == 0 && self.peerSupportsRetry && self.signalingReady?() != false {
                            // Keep the existing ICE pair probing during a short outage.
                            self.retryDeadline = .now + .seconds(2)
                        }
                    }
                    if self.paused, let deadline = self.retryDeadline, ContinuousClock.now >= deadline {
                        self.retryDeadline = nil
                        if self.offerer, let grant = self.grant {
                            self.retry(grant)
                            return
                        }
                        self.signal?(.init(kind:"degraded",value:"",attempt:self.attempt))
                    }
                    self.sequence &+= 1
                    self.pending = self.pending.filter { $0.value.duration(to:.now) < .seconds(3) }
                    self.pending[self.sequence] = .now
                    _ = self.pipe?.sendData(LKRTCDataBuffer(data:Data([0,self.sequence]),isBinary:true))
                }
            }
        }
    }

    enum Delivery { case transmitted, fallback, dropped }
    func send(_ bytes:Data,video:Bool) -> Delivery {
        guard available,!paused,let pipe,bytes.count <= 65535 else {return .fallback}
        if video && pipe.bufferedAmount > 24_576 {
            protectUntil = .now + .seconds(2)
            return .fallback
        }
        guard pipe.bufferedAmount <= 131072,pipe.sendData(LKRTCDataBuffer(data:bytes,isBinary:true)) else { shutdownTransport();return .fallback }
        sent += 1
        return .transmitted
    }

    func close() {
        grant = nil
        recovery?.cancel(); recovery = nil
        shutdownTransport()
    }

    private func shutdownTransport() {
        descriptionSet = false
        paused = false
        smoothedRTT = nil
        retryDeadline = nil
        health = RTCRecovery()
        pending.removeAll()
        published = false
        pendingCandidates.removeAll()
        watchdog?.cancel();watchdog=nil
        connected=false
        pipe?.delegate=nil;pipe?.close();pipe=nil
        peer?.delegate=nil;peer?.close();peer=nil
        waiting.removeAll()
        route?("WSS")
    }

    nonisolated func dataChannelDidChangeState(_ channel:LKRTCDataChannel) {
        Task { @MainActor [weak self] in
            guard let self,channel === self.pipe else {return}
            self.update()
        }
    }
    nonisolated func dataChannel(_ channel:LKRTCDataChannel,didReceiveMessageWith buffer:LKRTCDataBuffer) {
        guard buffer.isBinary,buffer.data.count <= 65535 else {return}
        let bytes = buffer.data
        Task { @MainActor [weak self] in
            guard let self,channel === self.pipe else {return}
            self.lastReceive = .now
            if bytes.count == 2 {
                let id = bytes[1]
                if bytes[0] == 0 {
                    _ = channel.sendData(LKRTCDataBuffer(data:Data([1,id]),isBinary:true))
                } else if bytes[0] == 1, let start = self.pending.removeValue(forKey:id) {
                    let rtt = start.duration(to:.now)
                    if rtt < .milliseconds(1800) {
                        let sample = Double(rtt.components.seconds) + Double(rtt.components.attoseconds) / 1e18
                        self.smoothedRTT = (self.smoothedRTT ?? sample) * 0.8 + sample * 0.2
                        self.lastReply = .now
                    }
                    if self.paused && self.health.accept(id,rtt:rtt,relayed:self.relayed) {
                        self.retryDeadline = nil
                        self.paused = false
                        self.protectUntil = .now + .seconds(2)
                        self.update()
                    }
                }
                return
            }
            if bytes.count > 2 {self.received += 1;self.receive?(bytes)}
        }
    }
    nonisolated func peerConnection(_ pc:LKRTCPeerConnection,didOpen channel:LKRTCDataChannel) {
        Task { @MainActor [weak self] in if pc === self?.peer {self?.attach(channel)} }
    }
    nonisolated func peerConnection(_ pc:LKRTCPeerConnection,didGenerate ice:LKRTCIceCandidate) {
        let msg = IceMessage(kind:"candidate",value:ice.sdp,mid:ice.sdpMid,index:ice.sdpMLineIndex)
        Task { @MainActor [weak self] in
            guard let self, pc === self.peer else {return}
            var tagged = msg
            tagged.attempt = self.attempt
            if self.published { self.signal?(tagged) }
            else if self.pendingCandidates.count < 64 { self.pendingCandidates.append(tagged) }
        }
    }
    nonisolated func peerConnection(_ pc:LKRTCPeerConnection,didChange state:LKRTCIceConnectionState) {
        Task { @MainActor [weak self] in
            guard let self,pc === self.peer else {return}
            self.connected = state == .connected || state == .completed
            self.update()
        }
    }
    nonisolated func peerConnection(_ pc:LKRTCPeerConnection,didChangeLocalCandidate local:LKRTCIceCandidate,remoteCandidate remote:LKRTCIceCandidate,lastReceivedMs:Int32,changeReason:String) {
        let relay = [local,remote].contains { $0.sdp.contains(" typ relay") }
        Task { @MainActor [weak self] in
            guard let self,pc === self.peer else {return}
            self.relayed = relay
            self.selected = relay ? "WebRTC · TURN":"WebRTC · UDP"
            self.update()
        }
    }
    nonisolated func peerConnection(_ pc:LKRTCPeerConnection,didChange state:LKRTCSignalingState) {}
    nonisolated func peerConnection(_ pc:LKRTCPeerConnection,didChange state:LKRTCIceGatheringState) {}
    nonisolated func peerConnection(_ pc:LKRTCPeerConnection,didAdd stream:LKRTCMediaStream) {}
    nonisolated func peerConnection(_ pc:LKRTCPeerConnection,didRemove stream:LKRTCMediaStream) {}
    nonisolated func peerConnection(_ pc:LKRTCPeerConnection,didRemove candidates:[LKRTCIceCandidate]) {}
    nonisolated func peerConnectionShouldNegotiate(_ pc:LKRTCPeerConnection) {}
}
