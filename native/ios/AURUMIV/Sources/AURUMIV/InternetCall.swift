import Foundation
import CryptoKit
import SwiftUI

/// Reserve a bounded amount of backup bandwidth for the same encrypted records.
/// A busy backup write must never delay a primary send.
struct BackupBudget {
    private var credit = 16_384.0
    private var last = ContinuousClock.now
    mutating func take(_ bytes:Int, video:Bool, congested:Bool = false, now:ContinuousClock.Instant = .now) -> Bool {
        let d = last.duration(to:now).components
        last = now
        let elapsed = max(0,Double(d.seconds) + Double(d.attoseconds) / 1e18)
        // Keep a small parallel path alive through a stall without duplicating full-rate video.
        let rate = congested ? 18_000.0 : 48_000.0
        credit = min(congested ? 6144 : 16_384,credit + elapsed * rate)
        guard bytes > 0, Double(bytes) + (video ? 1024 : 0) <= credit else {return false}
        credit -= Double(bytes)
        return true
    }
}

/// Keep only authenticated ciphertexts, with a fixed entry and byte bound.
struct RecentRecords {
    private var ring = [Data?](repeating:nil,count:192)
    private var seen = Set<Data>()
    private var next = 0
    func contains(_ bytes:Data) -> Bool { bytes.count <= 16384 && seen.contains(bytes) }
    mutating func remember(_ bytes:Data) {
        guard bytes.count <= 16384,seen.insert(bytes).inserted else {return}
        if let old = ring[next] { seen.remove(old) }
        ring[next] = bytes
        next = (next + 1) % ring.count
    }
}

/// A healthy route should not change on a single transient probe.
/// Failed routes and explicit transport preferences bypass the stability interval.
struct CallRouteHold {
    private var candidate: Bool?
    private var since = ContinuousClock.now

    mutating func select(udp: Bool, currentUDP: Bool, bothAvailable: Bool,
                         forced: Bool, largeAdvantage: Bool = false, now: ContinuousClock.Instant = .now) -> Bool {
        guard bothAvailable, !forced, udp != currentUDP else {
            candidate = nil
            return udp
        }
        if candidate != udp { candidate = udp; since = now }
        guard since.duration(to:now) >= .milliseconds(largeAdvantage ? 350 : 1250) else { return currentUDP }
        candidate = nil
        return udp
    }
}

enum CallResumeWindow {
    // Keep the local deadline shorter than the relay's 30-second retention.
    static let limit = Duration.seconds(25)
    static func probeTimeout(previous:Duration?, mediaIdle:Duration) -> Duration {
        // A missing pong alone is not evidence of a failed media path.
        guard mediaIdle >= .milliseconds(1500), let previous, previous < .milliseconds(600)
        else { return .seconds(4) }
        return .seconds(2)
    }
    static func handshakeLimit(_ failure:Int) -> Duration {
        .seconds(6 + (min(5, max(1,failure)) - 1) * 2)
    }
    static func pause(_ failure: Int) -> Duration {
        .milliseconds(min(1500, 250 * min(6,max(1,failure))))
    }
}

@MainActor public final class InternetCall: ObservableObject {
    public static let shared = InternetCall()
    @Published public private(set) var online = false
    @Published public private(set) var current: String?
    @Published public private(set) var incoming: String?
    @Published public private(set) var line = "未连接通话服务"
    @Published public private(set) var waiting = false
    @Published public private(set) var transferred = false
    public var onIncoming: ((String)->Void)?
    public var onEnded: (()->Void)?
    public var onConnected: (()->Void)?
    private var channel: URLSessionWebSocketTask?
    private var resumable: String?
    private var signalProbe: Task<Void,Never>?
    private var probeSent: ContinuousClock.Instant?

    private var recentPing: Duration?
    private var lastMedia = ContinuousClock.now

    // On foreground return a stale connected socket must not block recovery.
    func resumeMediaIfNeeded() {
        guard current != nil, current == resumable else {return}
        media?.videoBudget.requestRefresh()
        guard lastMedia.duration(to:.now) > .milliseconds(1500) else {return}
        for node in regions where !node.usable { node.rebind() }
        if online {
            if let sent = probeSent, sent.duration(to:.now) >= .seconds(2) {
                channel?.cancel(with:.goingAway,reason:nil)
            } else { rtc?.recoverAfterReconnect() }
        }
    }

    private func watchSignaling() {
        recentPing = nil
        lastMedia = .now
        signalProbe?.cancel()
        probeSent = nil
        signalProbe = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(1)) } catch { return }
                guard let self, self.online, let id = self.current, self.resumable == id,
                      let socket = self.channel else { return }
                if let sent = self.probeSent {
                    let timeout = CallResumeWindow.probeTimeout(previous:self.recentPing,
                        mediaIdle:self.lastMedia.duration(to:.now))
                    if sent.duration(to:.now) >= timeout {
                        socket.cancel(with:.goingAway,reason:nil)
                        return
                    }
                    continue
                }
                let sent = ContinuousClock.now
                self.probeSent = sent
                socket.sendPing { [weak self,weak socket] error in
                    Task { @MainActor in
                        guard let self,let socket,self.channel === socket,self.probeSent == sent else {return}
                        self.probeSent = nil
                        if error != nil { socket.cancel(with:.goingAway,reason:nil) }
                        else { self.recentPing = sent.duration(to:.now) }
                    }
                }
            }
        }
    }
    #if DEBUG
    var simulatedSignalOutage: Duration = .zero
    #endif
    private var reader: Task<Void,Never>?
    private var relation = "", safety = ""
    private var cipher: AurumSFrameCipher?
    @Published public private(set) var mediaPath = "WSS"
    private(set) var rtc: RTCPath?
    private(set) var rtcVideo = 0, wssVideo = 0
    private var recent = RecentRecords()
    private var backup = BackupBudget()
    private var backupWrite:Task<Void,Never>?
    private(set) var backupCount = 0
    var relayOnly = false
    var preferDatagrams = false
    var relayRepairs: Int { regions.reduce(0) { $0 + $1.repaired } }
    var relayParity: Int { regions.reduce(0) { $0 + $1.paritySent } }
    private var regions = [DatagramPath]()
    private var udp: DatagramPath?
    private var rtcLabel = "WSS"
    private(set) var udpVideo = 0
    private var hold = CallRouteHold()
    private func refreshPath() {
        let previous = regions.firstIndex { $0 === udp }
        let best = RegionScore.choose(regions.map { $0.usable ? $0.score.cost : nil },current:previous)
        udp = best.map { regions[$0] }
        let winner = RelayChoice.useDatagrams(usable:udp?.usable == true,preferred:preferDatagrams,
            current:mediaPath == "UDP-Relay",rtcActive:rtcLabel != "WSS",
            udp:udp?.score.cost,rtc:rtc?.smoothedRTT)
        // Compare proven routes. A new direct path can be much faster than a
        // distant relay. Still require a second observation before switching.
        let advantage: Bool
        if let direct = rtc?.smoothedRTT, let relay = udp?.smoothedRTT {
            advantage = (winner ? direct - relay : relay - direct) >= 0.35
        } else { advantage = false }
        let useUDP = hold.select(udp:winner, currentUDP:mediaPath == "UDP-Relay",
                                 bothAvailable:udp?.usable == true && rtcLabel != "WSS" && mediaPath != "WSS",
                                 forced:preferDatagrams,largeAdvantage:advantage)
        let next = useUDP ? "UDP-Relay" : rtcLabel
        guard next != mediaPath || (next == "UDP-Relay" && best != previous) else { return }
        // Retire outstanding probes from the previous route, but keep congestion limits.
        media?.mediaPathReady(wasRelay:mediaPath != "WSS", isRelay:next != "WSS")
        mediaPath = next
    }
    var allowRTC = true
    private static let icePrefix = Data("AURUM-RTC-095:".utf8)
    private func stopRTC() {
        let old = rtc
        rtc = nil
        for node in regions {
            node.changed = nil
            node.received = nil
            node.stop()
        }
        regions.removeAll()
        hold = CallRouteHold()
        udp = nil
        udpVideo = 0
        rtcLabel = "WSS"
        backupWrite?.cancel()
        backupWrite = nil
        backup = BackupBudget()
        backupCount = 0
        recent = RecentRecords()
        rtcVideo = 0; wssVideo = 0
        codec = nil
        old?.close()
        mediaPath = "WSS"
    }
    private func startRTC(_ grant: IceGrant) {
        guard allowRTC, rtc == nil, current == grant.id,
              grant.host == channel?.originalRequest?.url?.host,grant.host.utf8.count <= 253 else { return }
        let path = RTCPath()
        rtc = path
        path.alternateReady = { [weak self] in self?.udp?.usable == true }
        path.signalingReady = { [weak self] in self?.online == true }
        path.route = { [weak self,weak path] value in
            guard let self,let path,self.rtc === path else {return}
            self.rtcLabel = value
            self.refreshPath()
        }
        var candidates = [(String,String)]()
        if let ticket = grant.datagram { candidates.append((grant.host,ticket)) }
        for edge in (grant.edges ?? []).prefix(3) {
            candidates.append((edge.host,edge.ticket))
        }
        for (host,ticket) in candidates where !relayOnly || preferDatagrams {
            guard let network = DatagramPath(host:host,ticket:ticket) else {continue}
            regions.append(network)
            network.changed = { [weak self] in self?.refreshPath() }
            network.received = { [weak self,weak network] body in
                guard let self,let network,self.regions.contains(where:{ $0 === network }),!self.recent.contains(body),
                      let frame = try? self.cipher?.open(packet:body) else {return}
                self.recent.remember(body)
                if frame.kind == .videoH264 {self.udpVideo += 1}
                self.deliver(frame.kind,frame.payload,frame.kid,frame.counter)
            }
            network.start()
        }
        path.signal = { [weak self,weak path] msg in
            Task { @MainActor in
                guard let self,let path,self.rtc === path,let cipher=self.cipher,let id=self.current,
                    let encoded = try? JSONEncoder().encode(msg),
                    let packet = try? cipher.seal(payload:Self.icePrefix+encoded,kind:.audioPCM16) else {return}
                try? await self.write(2,id,packet)
            }
        }
        path.receive = { [weak self, weak path] body in
            guard let self,let path,self.rtc === path,!self.recent.contains(body),
                  let frame=try? self.cipher?.open(packet:body) else {return}
            self.recent.remember(body)
            if frame.kind == .videoH264 { self.rtcVideo += 1 }
            self.deliver(frame.kind,frame.payload,frame.kid,frame.counter)
        }
        path.begin(grant,relayOnly:relayOnly)
    }
    private var codec:CallOpus?
    private var authorized = false
    private var voipToken = ""
    private weak var media: AurumCallMediaBridge?
    private final class Candidate {
        let id: String
        let mine = Curve25519.KeyAgreement.PrivateKey()
        var cipher: AurumSFrameCipher?
        var confirmed = false
        init(_ id:String) { self.id = id }
    }
    private var candidate: Candidate?
    public init() {}
    public func registerPush(_ value:String) {
        voipToken = value
        if online { command("token "+(value.isEmpty ? "clear" : value)) }
    }
    func connect(url:URL,token:String,relationship:String,safety:String,
                        media:AurumCallMediaBridge,session:URLSession? = nil) throws {
        guard channel == nil, !media.active, !relationship.isEmpty, !safety.isEmpty,
              url.host != nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              token.count >= 32, token.count <= 128,
              url.scheme?.lowercased() == "wss" else {
            throw URLError(.badURL)
        }
        self.media = media
        relation = relationship
        self.safety = safety
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 30
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let client = session ?? URLSession(configuration:config,delegate:NoRedirect(),delegateQueue:nil)
        let socket = client.webSocketTask(with:url)
        socket.maximumMessageSize = 200000
        channel = socket
        line = "连接中…"
        socket.resume()
        reader = Task { [weak self] in
            defer { client.finishTasksAndInvalidate() }
            var active = socket
            var restoring: String?
            var failures = 0
            var deadline: Task<Void,Never>?
            defer { deadline?.cancel() }
            while !Task.isCancelled {
                do {
                    // Bound a black-holed socket separately from the whole
                    // recovery window so another interface can still try.
                    var handshake: Task<Void,Never>?
                    if restoring != nil {
                        let limit = CallResumeWindow.handshakeLimit(failures)
                        handshake = Task { [weak self, weak socket = active] in
                            do { try await Task.sleep(for:limit) } catch { return }
                            guard let self, let socket, self.channel === socket, !self.online else {return}
                            socket.cancel(with:.goingAway,reason:nil)
                        }
                    }
                    defer { handshake?.cancel() }
                    let login = restoring.map { "resume "+$0+" "+token } ?? token
                    try await active.send(.string(login))
                    while !Task.isCancelled {
                        let message = try await active.receive()
                        guard let self, self.channel === active else { return }
                        if let id = restoring {
                            guard self.current == id, case .string(let reply) = message, reply == "resumed "+id else {
                                await self.disconnect()
                                return
                            }
                            handshake?.cancel()
                            deadline?.cancel()
                            deadline = nil
                            restoring = nil
                            failures = 0
                            self.online = true
                            self.line = "已恢复 · 加密通话"
                            self.media?.videoBudget.requestRefresh()
                            self.watchSignaling()
                            for node in self.regions where !node.usable { node.rebind() }
                            self.rtc?.recoverAfterReconnect()
                            continue
                        }
                        switch message {
                        case .string(let text): try await self.control(text)
                        case .data(let bytes): try await self.receive(bytes)
                        @unknown default: throw URLError(.cannotParseResponse)
                        }
                    }
                } catch {
                    guard let self, self.channel === active else { return }
                    guard let id = self.current, self.resumable == id, !self.waiting,
                          self.candidate == nil,
                          active.closeCode != .normalClosure else {
                        await self.disconnect()
                        self.line = "连接中断，请检查服务器与设备凭据（\((error as NSError).code)）"
                        return
                    }
                    if deadline == nil {
                        deadline = Task { [weak self] in
                            do { try await Task.sleep(for:CallResumeWindow.limit) } catch { return }
                            guard let self, self.current == id, !self.online else { return }
                            await self.disconnect()
                        }
                    }
                    self.signalProbe?.cancel()
                    self.probeSent = nil
                    self.online = false
                    self.line = "网络中断，正在恢复通话…"
                    active.cancel()
                    failures += 1
                    // Fast failures while Wi-Fi is reassociating must not exhaust a
                    // fixed retry count. A single deadline owns the whole outage.
                    var wait = CallResumeWindow.pause(failures)
                    #if DEBUG
                    if failures == 1 { wait = max(wait,self.simulatedSignalOutage) }
                    #endif
                    do { try await Task.sleep(for:wait) } catch { return }
                    guard self.channel === active, !Task.isCancelled else { return }
                    guard self.current == id else { await self.disconnect(); return }
                    restoring = id
                    active = client.webSocketTask(with:url)
                    active.maximumMessageSize = 200000
                    self.channel = active
                    active.resume()
                }
            }
        }
    }
    public func unregister() async {
        if online { try? await channel?.send(.string("token clear")) }
        voipToken = ""
        await disconnect()
    }
    public func disconnect() async {
        let socket = channel
        channel = nil
        reader?.cancel(); reader = nil
        socket?.cancel(with:.normalClosure,reason:nil)
        online = false
        relation = ""; safety = ""
        await finish()
        line = "已断开"
    }
    private func command(_ text:String) {
        guard let socket = channel else { return }
        Task { [weak self] in
            guard self?.channel === socket else { return }
            do { try await socket.send(.string(text)) }
            catch { if self?.channel === socket { socket.cancel() } }
        }
    }
    public func dial() {
        guard online, current == nil, !waiting, incoming == nil, media?.active == false else { return }
        transferred = false
        authorized = true; waiting = true; line = "正在呼叫"
        command("dial")
    }
    public func move() {
        guard online, current != nil, !waiting else { return }
        waiting = true; line = "等待另一台设备接听，当前通话继续"
        command("move")
    }
    public func accept() {
        guard let id = incoming, media?.active == false else { return }
        transferred = false
        incoming = nil; authorized = true; waiting = true; line = "正在验证对端"
        command("accept "+id)
    }
    public func reject() {
        guard let id = incoming else { return }
        incoming = nil; command("reject "+id)
        onEnded?()
    }
    public func hangUp() async {
        if !online { await disconnect(); return }
        try? await channel?.send(.string("end"))
        await finish()
    }
    func detached() {
        guard current != nil else { return }
        command("end")
        clear()
        onEnded?()
    }
    private func clear() {
        stopRTC()
        signalProbe?.cancel(); signalProbe = nil; probeSent = nil
        resumable = nil
        cipher = nil; current = nil; candidate = nil; authorized = false
        incoming = nil; waiting = false
        line = online ? "通话服务在线" : "离线"
    }
    private func finish() async {
        let active = current != nil
        clear()
        if active, let media, media.internet === self { await media.stop() }
        onEnded?()
    }
    private func control(_ text:String) async throws {
        let fields = text.split(separator:" ",maxSplits:1)
        let id = fields.count == 2 ? String(fields[1]) : ""
        guard let event = fields.first else { return }
        switch event {
        case "online":
            online = true; line = "通话服务在线"
            NSLog("[AURUM-Call] relay online hasVoipToken=%d", voipToken.isEmpty ? 0 : 1)
            if !voipToken.isEmpty { registerPush(voipToken) }
            onConnected?()
        case "busy","unavailable":
            waiting = false; authorized = current != nil; line = "对端忙或没有备用设备"
        case "ring","transfer":
            guard UUID(uuidString:id) != nil, current == nil, !waiting, media?.active == false else {
                command("reject "+id); return
            }
            incoming = id
            line = event == "ring" ? "私人来电" : "另一台设备请求转接"
            onIncoming?(id)
        case "prepare":
            guard authorized, UUID(uuidString:id) != nil, candidate == nil,
                  media?.active == false || media?.internet === self else { command("end"); return }
            let c = Candidate(id)
            candidate = c
            let offer = AurumCallSignalChannel.Offer(host:id,mediaPort:1,relationshipId:relation,
                ephemeralPublicB64:c.mine.publicKey.rawRepresentation.base64EncodedString(),directionalKeys:true)
            try await write(0,id,AurumCallSignalChannel.seal(offer:offer,key:signalKey))
        case "resumable":
            if current == id { resumable = id; watchSignaling() }
        case "commit":
            guard let c = candidate, c.id == id, c.confirmed, let key = c.cipher,
                  let media else { throw URLError(.cannotParseResponse) }
            stopRTC()
            let replacing = current != nil
            candidate = nil; cipher = key; current = id; waiting = false
            if replacing {
                media.relayReplaced()
            } else {
                guard !media.active else { throw URLError(.cancelled) }
                await media.start(relationshipId:relation,safetyNumber:safety,relay:self)
            }
            command("hold "+id)
            line = "已接通 · 加密通话"
            media.videoBudget.beginRelay()
            if allowRTC,let voice=CallOpus() {
                codec = voice
                command("rtc "+id)
            }
        case "ice":
            if let grant=try? JSONDecoder().decode(IceGrant.self,from:Data(id.utf8)) { startRTC(grant) }
        case "cancel","abort":
            waiting = false; candidate = nil; incoming = nil; authorized = current != nil
            line = current == nil ? "呼叫已取消" : "转接未完成，原通话继续"
            if current == nil { onEnded?() }
        case "end","moved":
            guard current == id else { return }
            await finish()
            transferred = event == "moved"
            line = transferred ? "已在另一台设备接听" : "通话结束"
        default: break
        }
    }
    private var signalKey: SymmetricKey {
        AurumCallSignalChannel.deriveSignalKey(relationshipId:relation,safetyNumber:safety)
    }
    private func write(_ type:UInt8,_ id:String,_ packet:Data) async throws {
        guard online, let channel else { throw URLError(.notConnectedToInternet) }
        try await channel.send(.data(Data([type])+Data(id.utf8)+packet))
    }
    private func deliver(_ kind:AurumSFrameCipher.MediaKind,_ payload:Data,_ kid:UInt32,_ counter:UInt64) {
        lastMedia = .now
        if kind == .audioPCM16, payload.count != 640, payload.starts(with:Data("AUR-OP1:".utf8)) {
            if let pcm = codec?.decode(payload) { media?.receiveInternet(kind,pcm,kid,counter) }
            return
        }
        media?.receiveInternet(kind,payload,kid,counter)
    }
    func send(_ data:Data,kind:AurumSFrameCipher.MediaKind) async throws -> Data {
        guard let current, let cipher, data.count <= 190000 else { throw URLError(.dataLengthExceedsMaximum) }
        let voice = (kind == .audioPCM16 && rtc != nil && data.count == 640) ? codec?.encode(data) : nil
        let sealed = try cipher.seal(payload:voice ?? data,kind:kind)
        let video = kind == .videoH264
        let canProtect = video || data.count == 640
        let congested = media?.videoBudget.fullVideoBackup == false
        if mediaPath == "UDP-Relay", udp?.send(sealed,protectVideo:video && (!congested || sealed.count >= 8000)) == true {
            if let path = rtc, path.protectMedia, canProtect,
               backup.take(sealed.count,video:video,congested:congested),
               case .transmitted = path.send(sealed,video:video) { backupCount += 1 }
            return sealed
        }
        switch rtc?.send(sealed,video:kind == .videoH264) {
        case .transmitted:
            if let path = rtc, path.protectMedia, backupWrite == nil,
               canProtect, backup.take(sealed.count,video:video,congested:congested) {
                if udp?.send(sealed) == true {
                    backupCount += 1
                    return sealed
                }
                backupWrite = Task { [weak self,weak path] in
                    guard let self,let path,self.rtc === path,self.current == current else {return}
                    defer { if self.rtc === path { self.backupWrite = nil } }
                    do {
                        try await self.write(2,current,sealed)
                        if self.rtc === path { self.backupCount += 1 }
                    } catch { /* The primary copy is already on RTC. */ }
                }
            }
        case .dropped: throw URLError(.resourceUnavailable)
        default: try await write(2,current,sealed)
        }
        return sealed
    }
    private func receive(_ data:Data) async throws {
        guard data.count > 37, let id = String(data:data[1..<37],encoding:.utf8) else { return }
        let body = Data(data.dropFirst(37))
        if data[0] == 2 {
            guard id == current, !recent.contains(body),
                  let frame = try? cipher?.open(packet:body) else { return }
            if rtc != nil {recent.remember(body)}
            if frame.kind == .audioPCM16, frame.payload.starts(with:Self.icePrefix),
               let msg = try? JSONDecoder().decode(IceMessage.self,from:frame.payload.dropFirst(Self.icePrefix.count)) {
                media?.countSignalingRecord(frame.counter,kid:frame.kid)
                await rtc?.handle(msg)
                return
            }
            if frame.kind == .videoH264 { wssVideo += 1 }
            deliver(frame.kind,frame.payload,frame.kid,frame.counter)
            return
        }
        guard let c = candidate,c.id == id else { return }
        if data[0] == 0, c.cipher == nil,
           let offer = try? AurumCallSignalChannel.open(packet:body,key:signalKey,expectedRelationshipId:relation),
           offer.host == id,offer.directionalKeys,let encoded = offer.ephemeralPublicB64,
           let peer = Data(base64Encoded:encoded),
           let master = try? AurumCallMediaBridge.deriveEphemeralMaster(relationshipId:relation,safetyNumber:safety,
                    localPrivate:c.mine,peerPublicRaw:peer),
           let key = try? AurumCallMediaBridge.directionalCipher(master:master,local:c.mine.publicKey.rawRepresentation,peer:peer) {
            c.cipher = key
            try await write(1,id,key.seal(payload:Data(id.utf8),kind:.audioPCM16))
        } else if data[0] == 1,!c.confirmed,let proof = try? c.cipher?.open(packet:body),
                  proof.kind == .audioPCM16,proof.payload == Data(id.utf8) {
            c.confirmed = true
            command("ready "+id)
        }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public struct RelaySettings: View {
    @ObservedObject private var route = InternetCall.shared
    @State private var address = ""
    @State private var credential = ""
    @State private var failure = ""
    let relationship:String
    let safety:String
    public init(relationship:String,safety:String) {
        self.relationship = relationship
        self.safety = safety
    }
    public var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text("互联网通话").font(.headline)
            Text(route.line).font(.callout)
            if route.current != nil { Text(route.mediaPath).font(.caption.monospaced()) }
            if !route.online && route.current == nil {
                #if os(iOS)
                TextField("wss:// 通话服务器",text:$address)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onAppear { if address.isEmpty { address = CallWake.shared.savedRelayAddress } }
                #else
                TextField("wss:// 通话服务器",text:$address).textFieldStyle(.roundedBorder)
                #endif
                SecureField("本设备专用凭据",text:$credential).textFieldStyle(.roundedBorder)
                if relationship.isEmpty || safety.isEmpty {
                    Text("需先绑定对方，才可连接互联网通话。").font(.caption).foregroundColor(.orange)
                }
                Button("连接") {
                    do {
                        let cleanAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
                        let cleanCredential = credential.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard let url = URL(string:cleanAddress) else { throw URLError(.badURL) }
                        try route.connect(url:url,token:cleanCredential,relationship:relationship,
                                          safety:safety,media:.shared)
                        #if os(iOS)
                        CallWake.shared.enable(url:url,token:cleanCredential,relation:relationship)
                        #endif
                        credential = ""; failure = ""
                    } catch { failure = "请先绑定对方，检查 WSS 地址和设备凭据。" }
                }.disabled(relationship.isEmpty || safety.isEmpty || credential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if !failure.isEmpty { Text(failure).foregroundColor(.orange) }
            } else if route.current == nil {
                if route.incoming != nil {
                    HStack {
                        Button("接听语音") {
                            #if os(iOS)
                            CallWake.shared.answer()
                            #else
                            route.accept()
                            #endif
                        }
                        Button("拒接",role:.destructive) { route.reject() }
                    }
                } else if route.waiting {
                    Button("取消呼叫") { Task { await route.hangUp() } }
                } else {
                    Button("呼叫对方") {
                        #if os(iOS)
                        CallWake.shared.prepareAudio()
                        #endif
                        route.dial()
                    }
                }
            }
            if route.current == nil {
                Button("断开并注销本机来电") {
                    Task {
                        #if os(iOS)
                        CallWake.shared.disable()
                        #endif
                        await route.unregister()
                    }
                }.font(.caption)
            }
            #if os(iOS)
            Text(CallWake.enabled ? "系统来电已配置，设备凭据存入本机钥匙串。" : "此安装包没有推送权限，仅应用连接期间可接听。").font(.caption)
            #endif
            Text("每台设备使用不同凭据。另一台设备需要绑定同一关系并连接同一服务，才能接收转接。").font(.caption)
        }
    }
}
