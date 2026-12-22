import Foundation
import LiveKitWebRTC

/// WebRTC carries existing encrypted SFrame records, not raw camera or microphone tracks.
struct IceGrant: Decodable {
    let id: String
    let host: String
    let user: String
    let password: String
    let offer: Bool
}

struct IceMessage: Codable {
    let kind: String
    let value: String
    var mid: String? = nil
    var index: Int32? = nil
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
    private var offerer = false
    private var selected = "WebRTC"
    private(set) var relayed = false
    private var connected = false
    private var lastReceive = ContinuousClock.now
    private var paused = false
    private var healthyReplies = 0
    private var lastReply = ContinuousClock.now
    private var pending = [UInt8:ContinuousClock.Instant]()
    private var sequence:UInt8 = 0
    private var watchdog: Task<Void,Never>?
    private(set) var sent = 0, received = 0, dropped = 0
    var signal: ((IceMessage)->Void)?
    var receive: ((Data)->Void)?
    var route: ((String)->Void)?
    var available: Bool { connected && pipe?.readyState == .open }

    func begin(_ grant: IceGrant, relayOnly:Bool) {
        guard !started else { return }
        started = true
        offerer = grant.offer
        relayed = relayOnly
        let config = LKRTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.tcpCandidatePolicy = .disabled
        config.iceTransportPolicy = relayOnly ? .relay : .all
        config.iceServers = [
            LKRTCIceServer(urlStrings:["stun:"+grant.host+":3478"]),
            LKRTCIceServer(urlStrings:["turn:"+grant.host+":3478?transport=udp","turn:"+grant.host+":3478?transport=tcp"],username:grant.user,credential:grant.password)
        ]
        guard let pc = Self.factory.peerConnection(with:config,constraints:limits,delegate:self) else { return }
        peer = pc
        if offerer {
            let dc = LKRTCDataChannelConfiguration()
            dc.isOrdered = false
            dc.maxPacketLifeTime = 110
            guard let channel = pc.dataChannel(forLabel:"aurum-media-v1",configuration:dc) else { close();return }
            attach(channel)
            Task { [weak self] in
                do {
                    guard let self else { return }
                    let description = try await pc.offer(for:self.limits)
                    try await self.publish(description,pc)
                } catch { self?.close() }
            }
        }
    }

    private func publish(_ description:LKRTCSessionDescription,_ pc:LKRTCPeerConnection) async throws {
        try await pc.setLocalDescription(description)
        guard pc === peer else {return}
        signal?(.init(kind:offerer ? "offer":"answer",value:description.sdp))
    }
    func handle(_ message:IceMessage) async {
        guard let pc=peer, message.value.utf8.count < 32768 else { return }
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
            descriptionSet = true
            for ice in waiting {try? await pc.add(ice)}
            waiting.removeAll()
            if !offerer {try await publish(pc.answer(for:limits),pc)}
        } catch {close()}
    }

    private func attach(_ channel:LKRTCDataChannel) {
        guard pipe == nil,channel.label == "aurum-media-v1" else {channel.close();return}
        pipe = channel
        channel.delegate = self
        update()
    }

    private func update() {
        guard available else { route?("WSS");return }
        route?(paused ? "WSS" : selected)
        if watchdog != nil {return}
        lastReceive = .now
        lastReply = .now
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do {try await Task.sleep(for:.milliseconds(250))} catch {return}
                guard let self else {return}
                if self.available {
                    if self.lastReceive.duration(to:.now) > .seconds(4) { self.close();return }
                    // Keep probing while WSS carries media through transient stalls.
                    let timeout:Duration = self.relayed ? .milliseconds(2450) : .milliseconds(1250)
                    if !self.paused && self.lastReply.duration(to:.now) > timeout {
                        self.paused = true
                        self.healthyReplies = 0
                        self.route?("WSS")
                    }
                    self.sequence &+= 1
                    self.pending[self.sequence] = .now
                    _ = self.pipe?.sendData(LKRTCDataBuffer(data:Data([0,self.sequence]),isBinary:true))
                }
            }
        }
    }

    enum Delivery { case transmitted, fallback, dropped }
    func send(_ bytes:Data,video:Bool) -> Delivery {
        guard available,!paused,let pipe,bytes.count <= 65535 else {return .fallback}
        if video && pipe.bufferedAmount > 65536 { dropped += 1;return .dropped }
        guard pipe.bufferedAmount <= 131072,pipe.sendData(LKRTCDataBuffer(data:bytes,isBinary:true)) else { close();return .fallback }
        sent += 1
        return .transmitted
    }

    func close() {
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
                } else if bytes[0] == 1, let start = self.pending.removeValue(forKey:id),
                          start.duration(to:.now) < .milliseconds(self.relayed ? 1800 : 1100) {
                    self.lastReply = .now
                    if self.paused {
                        self.healthyReplies += 1
                        if self.healthyReplies >= (self.relayed ? 8 : 3) {
                            self.paused = false
                            self.update()
                        }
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
        Task { @MainActor [weak self] in if pc === self?.peer { self?.signal?(msg) } }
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
