#if os(iOS)
import UIKit
import Combine
#endif
import CoreGraphics
import CryptoKit
import Darwin
import Foundation

/// Product call media bridge: real LAN UDP + RFC 9605 SFrame AES-256-GCM.
///
/// Honesty:
/// - Transport & cipher are real (`sframeCipherImplemented = true`).
/// - `sframeE2EEVerified` remains **false** until independent audit + physical dual-device.
/// - Before the peer ephemeral arrives, media uses the v1 safety-number key so older peers still connect.
/// - After both X25519 ephemerals are exchanged, media switches to a per-call v2 key.
///   `sframeE2EEVerified` stays false until an independent audit.
@MainActor
public final class AurumCallMediaBridge: ObservableObject {
    public static let shared = AurumCallMediaBridge()

    @Published public var statusLine: String = "媒体桥未启动"
    @Published public var listeningPort: UInt16 = 0
    @Published public private(set) var recoveryLine = ""
    @Published public var peerEndpoint: String = ""
    @Published public var framesSent: Int = 0
    @Published public var framesRecv: Int = 0
    @Published public var plaintextSeenOnWire: Bool = false
    @Published public var active: Bool = false
    /// `v1` is the safety-number key. `v2` is the per-call X25519 key.
    @Published public var mediaKeyVersion: String = "v1"
    private var callEphemeral: Curve25519.KeyAgreement.PrivateKey?
    /// Latest decrypted remote H.264 frame as CGImage (PiP / remote stage). Nil until peer video arrives.
    @Published public var remotePreviewImage: CGImage?
    @Published public var micStateLine: String = "麦克风未启动"
    @Published public private(set) var isMuted: Bool = false
    /// True when uplink uses real AVAudioEngine capture (not synthetic keepalive).
    @Published public var physicalMicActive: Bool = false
    /// `dedicated-udp` when LAN control plane is up; `chat-fallback` only if env forces chat.
    @Published public var signalingChannel: String = "idle"
    @Published public var continuumEpoch: UInt32 = 0
    @Published public var continuumCallId: String = ""
    @Published public var continuumStatusLine: String = "CONTINUUM idle"
    @Published public var continuumRosterDevices: [String] = []
    @Published public var continuumHandoffStartedAtMs: UInt64 = 0
    @Published public var continuumLastLatencyMs: UInt64 = 0
    @Published public var continuumAcceptLatencyMs: UInt64 = 0
    @Published public var continuumRoundtripLatencyMs: UInt64 = 0
    @Published public var continuumRekeyLatencyMs: UInt64 = 0
    @Published public var continuumQosLine: String = "CONTINUUM QoS uncertified"

    public let policy = AurumMediaCallPolicy()
    private var transport: AurumLiveMediaTransport?
    @Published public private(set) var qualityLine = ""
    private var cameraOn = true
    private var monitor: Task<Void,Never>?
    #if os(iOS)
    private var lifecycle = Set<AnyCancellable>()
    private var handoverTask = UIBackgroundTaskIdentifier.invalid
    private var handoverTimeout: Task<Void,Never>?

    private func finishHandover() {
        handoverTimeout?.cancel()
        handoverTimeout = nil
        let id = handoverTask
        handoverTask = .invalid
        if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
    }

    private func observeHandover() {
        lifecycle.removeAll()
        let center = NotificationCenter.default
        center.publisher(for:UIApplication.didEnterBackgroundNotification).sink { [weak self] _ in
            guard let self, self.active, self.internet != nil, self.handoverTask == .invalid else {return}
            // Only finish call transport work during a brief visit to Settings.
            // No new camera or microphone session is started in the background.
            self.handoverTask = UIApplication.shared.beginBackgroundTask(withName:"Call route recovery") { [weak self] in
                self?.finishHandover()
            }
            guard self.handoverTask != .invalid else {return}
            self.handoverTimeout = Task { [weak self] in
                do { try await Task.sleep(for:.seconds(20)) } catch {return}
                self?.finishHandover()
            }
        }.store(in:&lifecycle)
        center.publisher(for:UIApplication.didBecomeActiveNotification).sink { [weak self] _ in
            guard let self else {return}
            self.finishHandover()
            guard let relay = self.internet, self.active, let tx = self.transport else {return}
            relay.resumeMediaIfNeeded()
            guard self.link.needsRefresh(failed:true) else {return}
            Task { [weak self] in
                _ = try? await self?.transmit(tx,payload:CallLink.refresh,kind:.audioPCM16)
            }
        }.store(in:&lifecycle)
    }
    #endif
    private var link = CallLink()

    public func setCameraEnabled(_ value: Bool) {
        cameraOn = value
        refreshPushFlag()
    }

    private func monitorLink(_ tx: AurumLiveMediaTransport) {
        monitor?.cancel()
        link = CallLink()
        monitor = Task { [weak self, weak tx] in
            while !Task.isCancelled {
                let interval = self?.videoBudget.probeInterval ?? .seconds(1)
                try? await Task.sleep(for:interval)
                guard !Task.isCancelled, let self, let tx, self.transport === tx, self.active else { return }
                if self.link.imageExpired { self.remotePreviewImage = nil }
                guard self.mediaKeyVersion == "v3" else { continue }
                if self.internet != nil && self.link.needsRefresh(failed:false) {
                    _ = try? await self.transmit(tx,payload:CallLink.refresh,kind:.audioPCM16)
                }
                let packet = self.link.ping(budget:self.videoBudget)
                _ = try? await self.transmit(tx,payload:packet,kind:.audioPCM16)
            }
        }
    }

    private var heartbeatTask: Task<Void, Never>?
    private var relationshipId: String = ""
    private var safetyNumber: String = ""
    private var localDeviceId: String = ""
    private var productMode: String = "vita"
    private var authorizedDeviceIds: Set<String> = []
    private var pending: AurumContinuum.Transfer?
    private var observed: AurumContinuum.Transfer?
    private var receiver = AurumContinuum.Receiver()
    private var retryTask: Task<Void, Never>?
    private var mediaTrial: ContinuumTrial?
    @Published public private(set) var trialVerified = false
    private var sessionID = UUID()
    private var connecting = false
    @Published public private(set) var awaitingHandoff = false

    public func cancelHandoff() {
        mediaTrial?.stop()
        mediaTrial = nil
        retryTask?.cancel()
        retryTask = nil
        pending = nil
        awaitingHandoff = false
    }
    private let h264Decoder = AurumH264Decoder()
    private let micCapture = AurumMicCapture()
    private let signalChannel = AurumCallSignalChannel()
    private var audioFramesSent: Int = 0
    private var captureID = UUID()
    /// Legacy chat-embedded offer prefix (compat fallback only; media stays on UDP/SFrame).
    public static let callSignalPrefix = "⟦AURUM_CALL⟧"
    /// Set `AURUM_CALL_SIGNAL_CHAT_FALLBACK=1` to also emit chat offers (default: dedicated UDP only).
    public static var chatFallbackEnabled: Bool {
        ProcessInfo.processInfo.environment["AURUM_CALL_SIGNAL_CHAT_FALLBACK"] == "1"
    }

    func removeHandoffDevice(_ id: String) {
        guard authorizedDeviceIds.remove(id) != nil else { return }
        continuumRosterDevices.removeAll { $0 == id }
        if pending?.request.toDeviceId == id || localDeviceId == id {
            cancelHandoff()
            continuumStatusLine = "设备授权已撤销，接力已取消"
        }
        mediaTrial?.stop()
        mediaTrial = nil
        observed = nil
        receiver = .init()
    }

    let voice: RemoteVoice
    private var voiceTask: Task<Void, Never>?
    private var startedAt = Date.distantFuture
    @Published public private(set) var remoteSoundEnabled = true
    @Published public private(set) var playbackLine = "等待对方语音"

    public init() {
        voice = RemoteVoice(offline: ProcessInfo.processInfo.environment["AURUM_CONTINUUM_LOOPBACK"] == "1")
        voice.captureOutput = { [weak micCapture] in micCapture?.playback }
        voice.changed = { [weak self] line in self?.playbackLine = line }
    }

    public func setRemoteSoundEnabled(_ enabled: Bool) {
        remoteSoundEnabled = enabled
        voice.reset()
    }

    /// Bind CONTINUUM identity (same-subject devices only; never cross VITA/OPERA).
    public func configureContinuum(
        callId: String,
        localDeviceId: String,
        productMode: String,
        authorizedDeviceIds: [String]
    ) {
        cancelHandoff()
        receiver = .init()
        observed = nil
        self.continuumCallId = callId
        self.localDeviceId = localDeviceId
        self.productMode = productMode
        self.authorizedDeviceIds = Set(authorizedDeviceIds.filter { !$0.isEmpty })
        if !localDeviceId.isEmpty {
            self.authorizedDeviceIds.insert(localDeviceId)
        }
        continuumRosterDevices = Array(self.authorizedDeviceIds).sorted()
        continuumStatusLine = "CONTINUUM ready · call=\(callId.prefix(8))… · device=\(localDeviceId.prefix(8))… · mode=\(productMode) · roster=\(continuumRosterDevices.count)"
    }

    public func start(
        relationshipId: String,
        safetyNumber: String,
        peerHost: String? = nil,
        peerPort: UInt16? = nil,
        listenPort: UInt16 = 0,
        epoch: UInt32 = 0,
        relay: InternetCall? = nil
    ) async {
        await stopPreservingContinuumIdentity()
        let generation = sessionID
        if epoch == 0 {
            receiver = .init()
            continuumAcceptLatencyMs = 0
            continuumRoundtripLatencyMs = 0
            continuumLastLatencyMs = 0
            continuumRekeyLatencyMs = 0
            continuumQosLine = "CONTINUUM QoS uncertified"
        }
        self.relationshipId = relationshipId
        self.safetyNumber = safetyNumber
        self.continuumEpoch = epoch
        self.callEphemeral = Curve25519.KeyAgreement.PrivateKey()
        self.mediaKeyVersion = "v1"
        do {
            let master: Data = epoch == 0
                ? Self.deriveSharedMaster(relationshipId: relationshipId, safetyNumber: safetyNumber)
                : AurumContinuum.deriveEpochMaster(
                    relationshipId: relationshipId,
                    safetyNumber: safetyNumber,
                    epoch: epoch
                )
            let cipher = AurumSFrameCipher(masterSecret: master, initialKid: 1)
            let tx = AurumLiveMediaTransport(cipher: cipher)
            tx.path.onState = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.sessionID == generation, self.active else { return }
                    switch state {
                    case .ready: self.recoveryLine = ""
                    case .retrying(let n): self.voice.reset(); self.recoveryLine = "网络中断，正在重连（\(n)/4）"
                    case .exhausted: self.voice.reset(); self.recoveryLine = "自动重连已停止，请检查网络后重新拨打"
                    }
                }
            }
            tx.onRawDatagramObserved = { [weak self] datagram in
                // Honest wire check: reject obvious PCM/H264 start codes in clear.
                let clearish = datagram.starts(with: [0x00, 0x00, 0x00, 0x01]) || datagram.starts(with: "SLV1".utf8)
                Task { @MainActor in
                    if clearish { self?.plaintextSeenOnWire = true }
                }
            }
            let (audio, sink) = AsyncStream<RemoteVoice.Packet>.makeStream(bufferingPolicy: .bufferingNewest(5))
            voiceTask = Task { [weak self] in
                for await packet in audio {
                    guard let self, self.sessionID == generation, !Task.isCancelled else { break }
                    guard self.active, !self.peerEndpoint.isEmpty else { continue }
                    self.framesRecv += 1
                    if self.remoteSoundEnabled { self.voice.receive(packet) }
                }
            }
            tx.onDecryptedFrame = { [weak self] kind, payload, kid, counter in
                Task { @MainActor in
                    guard let self, self.sessionID == generation, self.active, !self.peerEndpoint.isEmpty else { return }
                    self.link.count(counter,kid:kid)
                    if kind == .audioPCM16, payload.count < 32, self.mediaKeyVersion == "v3" {
                        if self.internet != nil, payload == CallLink.refresh, self.link.allowRefresh() {
                            self.videoBudget.requestRefresh()
                            return
                        }
                        let result = self.link.process(payload,budget:self.videoBudget)
                        if let line = result.line { self.qualityLine = line }
                        if let echo = result.reply, let tx = self.transport { _ = try? await self.transmit(tx,payload:echo,kind:.audioPCM16) }
                    }
                }
                if kind == .audioPCM16 {
                    // The separate 320-byte silence heartbeat must never open an output device.
                    if payload.count == 640 { sink.yield(.init(bytes: payload, counter: counter)) }
                    return
                }
                Task { @MainActor in
                    guard let self else { return }
                    guard self.sessionID == generation else { return }
                    self.framesRecv += 1
                    if kind == .videoH264, let pixels = self.h264Decoder.decode(payload),
                       let image = self.h264Decoder.makeCGImage(from: pixels) {
                        self.link.image()
                        self.remotePreviewImage = image
                        self.statusLine = "SFrame 远端视频 rx=\(self.framesRecv) · \(image.width)x\(image.height) · verified=\(self.policy.sframeE2EEVerified)"
                    } else {
                        if kind == .videoH264, self.internet != nil, self.mediaKeyVersion == "v3",
                           let tx = self.transport, self.link.needsRefresh(failed:true) {
                            _ = try? await self.transmit(tx,payload:CallLink.refresh,kind:.audioPCM16)
                        }
                        self.statusLine = "SFrame 收帧 \(self.framesRecv) · kind=\(kind)"
                    }
                }
            }

            if let relay {
                internet = relay
                self.transport = tx
                startedAt = Date()
                self.active = true
                self.peerEndpoint = "relay"
                self.signalingChannel = "websocket"
                self.mediaKeyVersion = "v3"
                refreshPushFlag()
                monitorLink(tx)
                #if os(iOS)
                observeHandover()
                #endif
                restartUplink()
                statusLine = "加密中继已接通"
                return
            }
            let port = try await tx.startListening(port: listenPort)
            guard sessionID == generation else { tx.stop(); return }
            self.listeningPort = port
            self.transport = tx
            startedAt = Date()
            self.active = true
            self.refreshPushFlag()

            // Dedicated UDP control plane (independent of chat transcript).
            let discPort: UInt16 = {
                if let env = ProcessInfo.processInfo.environment["AURUM_CALL_SIGNAL_PORT"],
                   let p = UInt16(env) { return p }
                return AurumCallSignalChannel.defaultDiscoveryPort
            }()
            do {
                try await signalChannel.start(
                    relationshipId: relationshipId,
                    safetyNumber: safetyNumber,
                    discoveryPort: discPort
                )
                guard generation == sessionID else { return }
                signalChannel.onOffer = { [weak self] offer in
                    Task { @MainActor in
                        guard self?.sessionID == generation else { return }
                        await self?.handleDedicatedOffer(offer)
                    }
                }
                signalChannel.onControl = { [weak self] msg in
                    Task { @MainActor in
                        guard self?.sessionID == generation else { return }
                        await self?.handleControl(msg)
                    }
                }
                self.signalingChannel = signalChannel.localHubOnly ? "dedicated-local" : "dedicated-udp"
                self.announceDedicatedSignal()
                self.announceContinuumRoster()
                let epochNote = epoch == 0 ? "" : " · continuum_epoch=\(epoch)"
                let sigNote = signalChannel.localHubOnly ? "ACS1-local-hub" : "ACS1:\(signalChannel.discoveryPort)"
                self.statusLine = "监听 UDP :\(port) · 信令 \(sigNote) · SFrame\(epochNote) · verified=\(policy.sframeE2EEVerified)"
            } catch {
                self.signalingChannel = Self.chatFallbackEnabled ? "chat-fallback" : "dedicated-unavailable"
                self.statusLine = "监听 UDP :\(port) · 专用信令失败（\(error.localizedDescription)）· verified=\(policy.sframeE2EEVerified)"
            }

            let envPeer = ProcessInfo.processInfo.environment["AURUM_MEDIA_PEER"]
            if let peerHost, let peerPort {
                try await connectPeer(host: peerHost, port: peerPort)
            } else if let envPeer, let parsed = Self.parseHostPort(envPeer) {
                try await connectPeer(host: parsed.0, port: parsed.1)
            } else if signalingChannel != "dedicated-udp" {
                self.statusLine = "本端 :\(port) · 等待信令（专用通道未起；可设 AURUM_MEDIA_PEER）"
            }
        } catch {
            guard sessionID == generation else { return }
            await stopPreservingContinuumIdentity()
            self.statusLine = "媒体桥启动失败：\(error.localizedDescription)"
            self.active = false
        }
    }

    /// Broadcast sealed media endpoint on the dedicated control plane.
    public func announceDedicatedSignal(lanHost: String? = nil, destination: String = "") {
        guard active, listeningPort > 0, !relationshipId.isEmpty else { return }
        let host = lanHost ?? Self.continuumAnnounceHost()
        let offer = AurumCallSignalChannel.Offer(
            host: host,
            mediaPort: listeningPort,
            relationshipId: relationshipId,
            verified: policy.sframeE2EEVerified,
            ephemeralPublicB64: callEphemeral?.publicKey.rawRepresentation.base64EncodedString(),
            directionalKeys: true
        )
        let unicast: String? = {
            if !destination.isEmpty { return destination }
            if let env = ProcessInfo.processInfo.environment["AURUM_MEDIA_PEER"],
               let parsed = Self.parseHostPort(env) {
                return parsed.0
            }
            if let env = ProcessInfo.processInfo.environment["AURUM_SIGNAL_PEER"], !env.isEmpty {
                return env.split(separator: ":").first.map(String.init)
            }
            return nil
        }()
        signalChannel.announce(offer, unicastPeerHost: unicast)
    }

    private func handleDedicatedOffer(_ offer: AurumCallSignalChannel.Offer) async {
        guard active, !connecting, pending == nil, offer.relationshipId == relationshipId else { return }
        // Ignore self-echo (same LAN host + our listen port).
        if offer.mediaPort == listeningPort,
           let mine = Self.primaryLANAddress(),
           offer.host == mine || offer.host == "127.0.0.1" {
            return
        }
        if !peerEndpoint.isEmpty {
            // Discovery must not silently replace an established (or recovering) path.
            if peerEndpoint == "\(offer.host):\(offer.mediaPort)", mediaKeyVersion == "v1" {
                if adoptPeerEphemeral(offer), mediaKeyVersion != "v1" { announceDedicatedSignal() }
            }
            return
        }
        do {
            try await connectPeer(host: offer.host, port: offer.mediaPort, offer: offer)
            signalingChannel = "dedicated-udp"
            let keyNote = mediaKeyVersion == "v3" ? "双向独立密钥" : "旧版兼容模式"
            statusLine = "专用信令已对接 \(offer.host):\(offer.mediaPort) · \(keyNote)"
            // Offer a direct reply on networks that block broadcast.
            announceDedicatedSignal(destination:offer.host)
        } catch {
            statusLine = "专用信令对端连接失败：\(error.localizedDescription)"
        }
    }

    /// Offer CONTINUUM handoff to another authorized device of the same subject.
    @discardableResult
    public func announceContinuumHandoff(toDeviceId: String) -> Bool {
        guard active, listeningPort > 0, !relationshipId.isEmpty,
              !localDeviceId.isEmpty, !continuumCallId.isEmpty else {
            continuumStatusLine = "CONTINUUM refuse · call/media not ready"
            return false
        }
        guard signalChannel.active, pending == nil, mediaTrial == nil, authorizedDeviceIds.contains(toDeviceId),
              continuumEpoch < UInt32.max - 1, productMode.lowercased() == "vita" else { return false }
        guard toDeviceId != localDeviceId else {
            continuumStatusLine = "CONTINUUM refuse · self_handoff"
            return false
        }
        let host = Self.continuumAnnounceHost()
        let nextEpoch = continuumEpoch + 1
        let handoff = AurumContinuum.Handoff(
            transferID: UUID(),
            callId: continuumCallId,
            relationshipId: relationshipId,
            fromDeviceId: localDeviceId,
            toDeviceId: toDeviceId,
            host: host,
            mediaPort: listeningPort,
            epoch: nextEpoch,
            productMode: productMode
        )
        mediaTrial?.stop()
        mediaTrial = nil
        trialVerified = false
        let transfer = AurumContinuum.Transfer(request: handoff)
        pending = transfer
        awaitingHandoff = true
        continuumHandoffStartedAtMs = UInt64(Date().timeIntervalSince1970 * 1000)
        continuumRoundtripLatencyMs = 0
        sendHandoff(handoff)
        continuumStatusLine = "正在等待接力确认，本机保持通话"
        retryTask = Task { [weak self] in
            for delay in [350, 900, 1900, 3300, 5000] {
                do { try await Task.sleep(until: transfer.started + .milliseconds(delay), clock: .continuous) }
                catch { return }
                guard let self, self.pending?.request == handoff, self.active else { return }
                guard transfer.live else {
                    self.cancelHandoff()
                    self.continuumStatusLine = "接力超时，已保留本机通话，可重试"
                    return
                }
                self.sendHandoff(handoff)
            }
        }
        return true
    }

    private func sendHandoff(_ handoff: AurumContinuum.Handoff) {
        let unicast = ProcessInfo.processInfo.environment["AURUM_CONTINUUM_PEER_HOST"]
        signalChannel.announceControl(.continuumHandoff(handoff), unicastPeerHost: unicast)
        if let extra = ProcessInfo.processInfo.environment["AURUM_CONTINUUM_PEER_HOSTS"] {
            for host in extra.split(separator: ",") {
                let h = host.trimmingCharacters(in: .whitespaces)
                if !h.isEmpty { signalChannel.announceControl(.continuumHandoff(handoff), unicastPeerHost: h) }
            }
        }
        let learned = signalChannel.lastInboundHost
        if !learned.isEmpty {
            signalChannel.announceControl(.continuumHandoff(handoff), unicastPeerHost: learned)
        }
    }

    /// UDP source of the latest ACS1 datagram, learned after the peer beacons to us.
    public var learnedSignalingPeer: String { signalChannel.lastInboundHost }

    public func announceContinuumRoster() {
        guard active || signalChannel.active, !relationshipId.isEmpty, !continuumCallId.isEmpty else { return }
        let roster = AurumContinuum.Roster(
            callId: continuumCallId,
            relationshipId: relationshipId,
            productMode: productMode,
            devices: Array(authorizedDeviceIds).sorted(),
            activeDeviceId: localDeviceId,
            epoch: continuumEpoch
        )
        continuumRosterDevices = roster.devices
        signalChannel.announceControl(.continuumRoster(roster))
    }

    private func handleControl(_ msg: AurumCallSignalChannel.ControlMessage) async {
        switch msg {
        case .mediaOffer:
            break // handled via onOffer
        case .continuumHandoff(let handoff):
            await handleContinuumHandoff(handoff)
        case .continuumAccept(let accept):
            await handleContinuumAccept(accept)
        case .continuumRevoke(let revoke):
            if revoke.deviceId == localDeviceId { return }
            continuumStatusLine = "CONTINUUM peer revoked · device=\(revoke.deviceId.prefix(8))… epoch=\(revoke.epoch)"
        case .continuumRoster(let roster):
            guard roster.productMode.lowercased() == productMode.lowercased() else { return }
            // Peer announcements are discovery hints. Only the local vault can authorize a device.
            guard roster.callId == continuumCallId, authorizedDeviceIds.contains(roster.activeDeviceId),
                  !awaitingHandoff else { return }
            continuumRosterDevices = Array(self.authorizedDeviceIds).sorted()
            continuumStatusLine = "CONTINUUM roster · \(continuumRosterDevices.count) devices · active=\(roster.activeDeviceId.prefix(8))…"
        }
    }

    private func handleContinuumHandoff(_ handoff: AurumContinuum.Handoff) async {
        guard active, handoff.callId == continuumCallId, handoff.relationshipId == relationshipId,
              handoff.productMode.lowercased() == productMode.lowercased(), pending == nil else { return }
        if handoff.toDeviceId != localDeviceId {
            if handoff.transferID != nil, handoff.fromDeviceId != localDeviceId,
               authorizedDeviceIds.contains(handoff.fromDeviceId), authorizedDeviceIds.contains(handoff.toDeviceId),
               continuumEpoch < UInt32.max - 1, handoff.epoch == continuumEpoch + 1 {
                observed = .init(request: handoff)
            }
            return
        }
        let decision = AurumContinuum.evaluateHandoff(
            handoff,
            localDeviceId: localDeviceId,
            localProductMode: productMode,
            authorizedDeviceIds: authorizedDeviceIds,
            expectedRelationshipId: relationshipId
        )
        guard case .accept(let newEpoch) = decision else {
            if case .reject(let reason) = decision {
                continuumStatusLine = "CONTINUUM reject · \(reason)"
            }
            return
        }
        if let ack = receiver.cached(handoff) {
            signalChannel.announceControl(.continuumAccept(ack))
            return
        }
        guard receiver.begin(handoff, call: continuumCallId, epoch: continuumEpoch) else { return }
        let acceptStarted = ContinuousClock.now
        continuumStatusLine = "CONTINUUM accepting · epoch=\(newEpoch)"
        let rekeyMs = AurumContinuum.QoS.measureRekeyMs(
            relationshipId: relationshipId,
            safetyNumber: safetyNumber,
            epoch: newEpoch
        )
        continuumRekeyLatencyMs = rekeyMs
        await start(
            relationshipId: relationshipId,
            safetyNumber: safetyNumber,
            listenPort: 0,
            epoch: newEpoch
        )
        let host = Self.continuumAnnounceHost()
        guard active, continuumEpoch == newEpoch, listeningPort > 0, signalChannel.active else { return }
        let generation = sessionID
        let accept = AurumContinuum.Accept(
            transferID: handoff.transferID,
            callId: handoff.callId,
            relationshipId: relationshipId,
            deviceId: localDeviceId,
            host: host,
            mediaPort: listeningPort,
            epoch: newEpoch
        )
        do {
            try await connectPeer(host: handoff.host, port: handoff.mediaPort)
            guard sessionID == generation, receiver.finish(accept) else { return }
            signalChannel.announceControl(.continuumAccept(accept))
            announceContinuumRoster()
            let elapsed = acceptStarted.duration(to: .now).components
            let acceptMs = max(1, UInt64(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
            continuumAcceptLatencyMs = acceptMs
            continuumLastLatencyMs = acceptMs
            continuumStatusLine = "CONTINUUM active · epoch=\(newEpoch) · peer=\(handoff.host):\(handoff.mediaPort) · accept_ms=\(acceptMs) · rekey_ms=\(rekeyMs)"
            refreshContinuumQos(scope: Self.continuumQosScope(forHost: handoff.host))
        } catch {
            continuumStatusLine = "CONTINUUM accept media fail · \(error.localizedDescription)"
        }
    }

    private func handleContinuumAccept(_ accept: AurumContinuum.Accept) async {
        // Source device: revoke local media after target accepted.
        guard active, accept.callId == continuumCallId, accept.relationshipId == relationshipId,
              authorizedDeviceIds.contains(accept.deviceId), continuumEpoch < UInt32.max - 1,
              accept.epoch == continuumEpoch + 2 else { return }
        if let pending, pending.matches(accept) {
            let elapsed = pending.started.duration(to: .now).components
            let rtt = max(1, UInt64(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
            if accept.probeOnly {
                cancelHandoff()
                continuumRoundtripLatencyMs = rtt
                continuumStatusLine = "已确认信令可达，目标仅支持测试，本机继续通话"
                guard let nonce = accept.trialNonce, let transfer = accept.transferID else { return }
                do {
                    let path = try ContinuumTrial(transfer:transfer,nonce:nonce,safety:safetyNumber,
                                                  initiator:true,host:accept.host)
                    mediaTrial = path
                    continuumStatusLine = "正在验证双向加密音视频，本机保持通话"
                    _ = try await path.listen()
                    try await path.verify(peerPort:accept.mediaPort)
                    guard mediaTrial === path, active else { return }
                    trialVerified = path.verified
                    continuumStatusLine = "双向加密音视频测试通过，未迁移通话"
                    mediaTrial = nil
                } catch {
                    guard mediaTrial != nil, self.pending == nil, active else { return }
                    mediaTrial?.stop()
                    mediaTrial = nil
                    continuumStatusLine = "未能确认双向媒体通路，已保留原通话"
                }
                return
            }
            continuumStatusLine = "CONTINUUM accepted by \(accept.deviceId.prefix(8))… · revoking local media"
            let revoke = AurumContinuum.Revoke(
                callId: accept.callId,
                relationshipId: relationshipId,
                deviceId: localDeviceId,
                epoch: accept.epoch
            )
            signalChannel.announceControl(.continuumRevoke(revoke))
            cancelHandoff()
            if continuumHandoffStartedAtMs > 0 {
                continuumRoundtripLatencyMs = rtt
                continuumLastLatencyMs = rtt
            }
            await stopPreservingContinuumIdentity()
            continuumEpoch = accept.epoch
            continuumStatusLine = "CONTINUUM complete · handed to \(accept.deviceId.prefix(8))… · local media revoked · roundtrip_ms=\(continuumRoundtripLatencyMs)"
            statusLine = "CONTINUUM 接力完成 · 本机媒体已撤销 · epoch=\(accept.epoch) · ms=\(continuumRoundtripLatencyMs)"
            refreshContinuumQos(scope: Self.continuumQosScope(forHost: accept.host))
            return
        }
        // Remote peer on the same 1:1 call: rekey to the new epoch and follow the target endpoint.
        if !accept.probeOnly, pending == nil, accept.deviceId != localDeviceId, observed?.matches(accept) == true {
            continuumCallId = accept.callId.isEmpty ? continuumCallId : accept.callId
            continuumStatusLine = "CONTINUUM peer rekey · epoch=\(accept.epoch)"
            await start(
                relationshipId: relationshipId,
                safetyNumber: safetyNumber,
                peerHost: accept.host,
                peerPort: accept.mediaPort,
                listenPort: 0,
                epoch: accept.epoch
            )
            continuumStatusLine = "CONTINUUM peer joined epoch=\(accept.epoch) · \(accept.host):\(accept.mediaPort)"
        }
    }

    public func connectPeer(host: String, port: UInt16) async throws {
        try await connectPeer(host: host, port: port, offer: nil)
    }

    private func connectPeer(host: String, port: UInt16, offer: AurumCallSignalChannel.Offer?) async throws {
        guard let tx = transport else { throw URLError(.cannotConnectToHost) }
        connecting = true
        let generation = sessionID
        defer { if sessionID == generation { connecting = false } }
        try await tx.connect(host: host, port: port)
        guard active, transport === tx else { throw CancellationError() }
        if let offer, !adoptPeerEphemeral(offer) { throw AurumSFrameError.authenticationFailed }
        voice.reset()
        peerEndpoint = "\(host):\(port)"
        refreshPushFlag()
        monitorLink(tx)
        statusLine = "已连接 \(host):\(port) · 本端 :\(listeningPort) · SFrame AES-256-GCM"
        restartUplink()
    }

    /// Build E2EE chat signaling payload announcing this device's UDP listen endpoint.
    public func makeCallSignalJSON(lanHost: String? = nil) -> String? {
        guard active, listeningPort > 0 else { return nil }
        let host = lanHost ?? Self.continuumAnnounceHost()
        let obj: [String: Any] = [
            "v": 1,
            "sentAt": Date().timeIntervalSince1970,
            "host": host,
            "port": Int(listeningPort),
            "rel": relationshipId,
            "sframe": "RFC-9605-0x0005",
            "verified": policy.sframeE2EEVerified,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return Self.callSignalPrefix + json
    }

    /// A transcript refresh is never consent to start a call or capture audio.
    func considerChatOffer(_ text: String, relationship: String,
                           reply: @escaping @MainActor (String) async -> Void) {
        guard Self.chatFallbackEnabled, active, peerEndpoint.isEmpty else { return }
        let generation = sessionID
        Task { [weak self] in
            guard let self, self.sessionID == generation else { return }
            // The later caller cannot use our pre-call offer. Return the current endpoint once.
            guard await self.handleInboundSignalText(text, expectedRelationshipId: relationship),
                  self.sessionID == generation, let response = self.makeCallSignalJSON() else { return }
            await reply(response)
        }
    }

    @discardableResult
    public func handleInboundSignalText(_ text: String, expectedRelationshipId: String) async -> Bool {
        guard active, !connecting, peerEndpoint.isEmpty,
              !expectedRelationshipId.isEmpty, relationshipId == expectedRelationshipId,
              text.hasPrefix(Self.callSignalPrefix) else { return false }
        let raw = String(text.dropFirst(Self.callSignalPrefix.count))
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["rel"] as? String == expectedRelationshipId,
              let sentAt = obj["sentAt"] as? Double,
              sentAt >= startedAt.timeIntervalSince1970,
              (0...30).contains(Date().timeIntervalSince1970 - sentAt),
              let host = obj["host"] as? String, !host.isEmpty,
              let portNum = obj["port"] as? Int,
              portNum > 0, portNum <= 65535 else { return false }
        do {
            try await connectPeer(host: host, port: UInt16(portNum))
            return true
        } catch {
            statusLine = "信令对端连接失败：\(error.localizedDescription)"
            return false
        }
    }

    private func refreshContinuumQos(scope: AurumContinuum.QoS.Scope) {
        // Source sees roundtrip; target sees accept+rekey. Merge what this device measured.
        // The source measures roundtrip; the target measures accept. Either sample is real.
        let accept = continuumAcceptLatencyMs > 0 ? continuumAcceptLatencyMs : continuumRoundtripLatencyMs
        let sample = AurumContinuum.QoS.Sample(
            acceptMs: accept,
            roundtripMs: max(continuumRoundtripLatencyMs, continuumAcceptLatencyMs),
            rekeyMs: continuumRekeyLatencyMs,
            scope: scope
        )
        // Incomplete samples (source before accept latency, or target before rtt) stay provisional.
        guard continuumAcceptLatencyMs > 0 || continuumRoundtripLatencyMs > 0 else {
            continuumQosLine = "CONTINUUM QoS pending · \(scope.rawValue)"
            return
        }
        let verdict = AurumContinuum.QoS.evaluate(sample)
        continuumQosLine = verdict.summary
    }

    /// Prefer loopback when `AURUM_CONTINUUM_LOOPBACK=1` (XCT / lab QoS).
    public static func continuumAnnounceHost() -> String {
        if ProcessInfo.processInfo.environment["AURUM_CONTINUUM_LOOPBACK"] == "1" {
            return "127.0.0.1"
        }
        return primaryLANAddress() ?? "127.0.0.1"
    }

    public static func continuumQosScope(forHost host: String) -> AurumContinuum.QoS.Scope {
        if ProcessInfo.processInfo.environment["AURUM_CONTINUUM_PHYSICAL"] == "1" { return .physical }
        if host == "127.0.0.1" || host.hasPrefix("127.") { return .loopback }
        return .lan
    }

    public static func primaryLANAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var candidate: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            defer { ptr = p.pointee.ifa_next }
            guard let addr = p.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: p.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
            guard ok == 0 else { continue }
            let ip = String(cString: hostname)
            if ip.hasPrefix("127.") { continue }
            candidate = ip
            if name == "en0" { return ip }
        }
        return candidate
    }

    public func stop() async {
        await stopPreservingContinuumIdentity()
        continuumCallId = ""
        continuumEpoch = 0
        continuumStatusLine = "CONTINUUM idle"
        localDeviceId = ""
        relationshipId = ""
        safetyNumber = ""
        productMode = "vita"
        authorizedDeviceIds = []
        receiver = .init()
        continuumRosterDevices = []
    }

    /// Stop media/signal without wiping CONTINUUM identity (used during epoch rekey).
    public private(set) weak var internet: InternetCall?

    // ICE messages use the same record sequence as media. Account for
    // authenticated control records so renegotiation does not look like loss.
    func countSignalingRecord(_ counter:UInt64,kid:UInt32) {
        if active && internet != nil { link.count(counter,kid:kid) }
    }

    func receiveInternet(_ kind:AurumSFrameCipher.MediaKind,_ payload:Data,_ kid:UInt32,_ counter:UInt64) {
        guard active, internet != nil else { return }
        transport?.onDecryptedFrame?(kind,payload,kid,counter)
    }

    func mediaPathReady(wasRelay: Bool, isRelay: Bool) {
        guard active, internet != nil else {return}
        link = CallLink()
        qualityLine = ""
        videoBudget.requestRefresh()
        if wasRelay && isRelay {
            videoBudget.resetBaseline()
        } else {
            videoBudget.beginRelay(rtc:isRelay)
        }
    }

    func relayReplaced() {
        guard let transport, internet != nil else { return }
        voice.reset()
        h264Decoder.reset()
        videoBudget.requestRefresh()
        monitorLink(transport)
        statusLine = "对方已切换设备"
    }

    private func transmit(_ tx:AurumLiveMediaTransport,payload:Data,kind:AurumSFrameCipher.MediaKind) async throws -> Data {
        guard tx === transport,active else { throw CancellationError() }
        if let internet { return try await internet.send(payload,kind:kind) }
        return try await tx.sendEncryptedFrame(payload:payload,kind:kind)
    }

    private func stopPreservingContinuumIdentity() async {
        #if os(iOS)
        lifecycle.removeAll()
        finishHandover()
        #endif
        internet?.detached()
        internet = nil
        videoBudget.resetLink()
        sessionID = UUID()
        monitor?.cancel(); monitor = nil; qualityLine = ""
        voiceTask?.cancel()
        voiceTask = nil
        voice.reset()
        startedAt = .distantFuture
        remoteSoundEnabled = true
        connecting = false
        recoveryLine = ""
        trialVerified = false
        cancelHandoff()
        observed = nil
        active = false
        refreshPushFlag()
        signalChannel.onControl = nil
        signalChannel.onOffer = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        captureID = UUID()
        micCapture.stop()
        physicalMicActive = false
        micStateLine = "麦克风已停止"
        audioFramesSent = 0
        signalingChannel = "idle"
        transport?.stop()
        transport = nil
        active = false
        listeningPort = 0
        peerEndpoint = ""
        framesSent = 0
        framesRecv = 0
        plaintextSeenOnWire = false
        remotePreviewImage = nil
        h264Decoder.reset()
        callEphemeral = nil
        mediaKeyVersion = "v1"
        refreshPushFlag()
        statusLine = "媒体桥已停止"
        await signalChannel.stop()
    }

    public func setMuted(_ muted: Bool) {
        guard isMuted != muted else { return }
        isMuted = muted
        restartUplink()
    }

    private func restartUplink() {
        // Release the render node before the input route is replaced.
        if micCapture.playback != nil { voice.reset() }
        captureID = UUID()
        heartbeatTask?.cancel()
        heartbeatTask = nil
        micCapture.stop()
        physicalMicActive = false
        audioFramesSent = 0
        guard !isMuted else { micStateLine = "已静音 · 麦克风采集已停止"; return }
        guard active, transport != nil, !peerEndpoint.isEmpty else {
            micStateLine = "麦克风未启动"
            return
        }
        micStateLine = "等待麦克风"
        if ProcessInfo.processInfo.environment["AURUM_CONTINUUM_LOOPBACK"] != "1" {
            startRealMicrophoneUplink()
        }
        startKeepaliveIfNeeded()
    }

    /// Whether outbound video (camera or screen) may be pushed (peer connected).
    public var shouldPushCameraFrames: Bool {
        active && transport != nil && !peerEndpoint.isEmpty
    }

    @Published public var screenShareActive: Bool = false

    public nonisolated let videoBudget = CallVideoBudget()

    private func refreshPushFlag() {
        videoBudget.configure(connected: shouldPushCameraFrames && (cameraOn || screenShareActive), screen: screenShareActive)
    }

    public func setScreenShareActive(_ active: Bool) {
        screenShareActive = active
        refreshPushFlag()
        if active {
            statusLine = "屏幕共享上行优先 · 摄像头帧已暂停编码"
        }
    }

    /// Camera encode gate — false while screen share owns the video uplink.
    public nonisolated var shouldEncodeCameraFrames: Bool {
        videoBudget.cameraReady
    }

    /// Send a pre-encoded SLV1/H.264 packet as SFrame video (camera or screen share).
    public func sendEncodedVideoFrame(_ packet: Data) {
        guard let slot = videoBudget.reserve(screen: screenShareActive, elapsed: .infinity) else { return }
        sendEncodedVideoFrame(packet, slot: slot)
    }

    public func sendEncodedVideoFrame(_ packet: Data, slot: CallVideoBudget.Slot) {
        guard videoBudget.owns(slot), active, let transport, !peerEndpoint.isEmpty else {
            videoBudget.finish(slot, success: false)
            return
        }
        let call = sessionID
        Task { [weak self, videoBudget] in
            var sent = false
            defer { videoBudget.finish(slot, success: sent) }
            guard let self, self.sessionID == call, self.transport === transport, videoBudget.owns(slot) else { return }
            do {
                _ = try await self.transmit(transport,payload: packet, kind: .videoH264)
                guard self.sessionID == call, videoBudget.owns(slot) else { return }
                sent = true
                self.framesSent += 1
                if self.framesSent % 8 == 0 {
                    let src = self.screenShareActive ? "屏幕" : "摄像头"
                    self.statusLine = "SFrame \(src)视频+心跳 tx=\(self.framesSent) rx=\(self.framesRecv) → \(self.peerEndpoint)"
                }
            } catch {
                if self.sessionID == call { self.statusLine = "视频帧发送失败：\(error.localizedDescription)" }
            }
        }
    }

    private func startRealMicrophoneUplink() {
        let id = captureID
        micCapture.onRouteStatus = { [weak self] state in
            guard let self, self.active, self.captureID == id, !self.isMuted else { return }
            switch state {
            case .idle:
                self.physicalMicActive = false
                self.audioFramesSent = 0
                self.micStateLine = "正在切换麦克风…"
                self.startKeepaliveIfNeeded()
            case .running:
                self.micStateLine = "正在连接麦克风 · \(self.micCapture.deviceName)"
            case .denied:
                self.physicalMicActive = false
                self.micStateLine = "未获得麦克风权限，未发送语音"
            case .unavailable:
                self.physicalMicActive = false
                self.micStateLine = "麦克风不可用，请检查输入设备后重试"
            }
        }
        micCapture.start { [weak self] pcm in
            guard let self, self.captureID == id, self.active, !self.isMuted,
                  !self.peerEndpoint.isEmpty, let transport = self.transport else { return }
            do {
                let start = ContinuousClock.now
                _ = try await self.transmit(transport,payload: pcm, kind: .audioPCM16)
                guard self.captureID == id, !Task.isCancelled else { return }
                self.framesSent += 1
                self.videoBudget.observeAudio(start.duration(to: .now))
                self.audioFramesSent += 1
                if self.audioFramesSent == 1 {
                    self.physicalMicActive = true
                    self.micStateLine = "麦克风上行 · \(self.micCapture.deviceName)"
                    self.heartbeatTask?.cancel()
                    self.heartbeatTask = nil
                }
            } catch {
                if self.captureID == id { self.statusLine = "麦克风发送失败：\(error.localizedDescription)" }
            }
        }
    }

    public func retryMicrophone() {
        guard active, !isMuted, !physicalMicActive, !peerEndpoint.isEmpty else { return }
        restartUplink()
    }

    private func startKeepaliveIfNeeded() {
        heartbeatTask?.cancel()
        let id = captureID
        heartbeatTask = Task { [weak self] in
            let silence = Data(repeating:0,count:320)
            while !Task.isCancelled {
                guard let self, self.active, self.captureID == id, !self.isMuted,
                      self.audioFramesSent == 0, let tx = self.transport else { return }
                do {
                    _ = try await self.transmit(tx,payload: silence, kind: .audioPCM16)
                    guard self.captureID == id, !Task.isCancelled else { return }
                    self.framesSent += 1
                } catch {
                    guard self.captureID == id, !Task.isCancelled else { return }
                    self.statusLine = "通话保活发送失败"
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    /// Per-call media key. Both sides derive the same secret. It is not the v1 safety-number key.
    public static func deriveEphemeralMaster(
        relationshipId: String,
        safetyNumber: String,
        localPrivate: Curve25519.KeyAgreement.PrivateKey,
        peerPublicRaw: Data
    ) throws -> Data {
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicRaw)
        let shared = try localPrivate.sharedSecretFromKeyAgreement(with: peer)
        let localRaw = localPrivate.publicKey.rawRepresentation
        var info = Data("AURUM-IV-CALL-SFRAME-v2".utf8)
        if localRaw.lexicographicallyPrecedes(peerPublicRaw) {
            info.append(localRaw)
            info.append(peerPublicRaw)
        } else {
            info.append(peerPublicRaw)
            info.append(localRaw)
        }
        let key = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data("\(relationshipId)|\(safetyNumber)".utf8),
            sharedInfo: info,
            outputByteCount: 32
        )
        return key.withUnsafeBytes { Data($0) }
    }

    static func directionalCipher(master: Data, local: Data, peer: Data) throws -> AurumSFrameCipher {
        guard local.count == 32, peer.count == 32, local != peer, master.count == 32 else {
            throw AurumSFrameError.authenticationFailed
        }
        // Both devices identify a direction by the sender's ephemeral public key.
        func key(for sender: Data) -> Data {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: master),
                salt: Data("AURUM-IV-CALL-SFRAME-v3".utf8),
                info: sender, outputByteCount: 32).withUnsafeBytes { Data($0) }
        }
        let first = local.lexicographicallyPrecedes(peer)
        return AurumSFrameCipher(outbound: key(for: local), sendKid: first ? 2 : 3,
                                 inbound: key(for: peer), receiveKid: first ? 3 : 2)
    }

    private func adoptPeerEphemeral(_ offer: AurumCallSignalChannel.Offer) -> Bool {
        guard mediaKeyVersion == "v1", let mine = callEphemeral, let transport else { return false }
        guard let peerB64 = offer.ephemeralPublicB64 else { return !offer.directionalKeys }
        let local = mine.publicKey.rawRepresentation
        guard let peerRaw = Data(base64Encoded: peerB64), peerRaw.count == 32, local != peerRaw,
              let master = try? Self.deriveEphemeralMaster(
                relationshipId: relationshipId, safetyNumber: safetyNumber,
                localPrivate: mine, peerPublicRaw: peerRaw
              ) else { return false }
        if offer.directionalKeys {
            guard let cipher = try? Self.directionalCipher(master: master, local: local, peer: peerRaw) else {
                return false
            }
            transport.installCipher(cipher)
            mediaKeyVersion = "v3"
        } else {
            transport.installCipher(AurumSFrameCipher(masterSecret: master, initialKid: 1))
            mediaKeyVersion = "v2"
        }
        voice.reset()
        return true
    }

    public static func deriveSharedMaster(relationshipId: String, safetyNumber: String) -> Data {
        let ikm = Data("\(relationshipId)|\(safetyNumber)".utf8)
        let salt = Data("AURUM-IV-CALL-SFRAME-v1".utf8)
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: salt,
            info: Data("sframe-master".utf8),
            outputByteCount: 32
        )
        return key.withUnsafeBytes { Data($0) }
    }

    public static func parseHostPort(_ value: String) -> (String, UInt16)? {
        let parts = value.split(separator: ":")
        guard parts.count == 2, let port = UInt16(parts[1]) else { return nil }
        return (String(parts[0]), port)
    }
}
