import Foundation
import Network
import CryptoKit

/// Datagram transport only. The payload remains an opaque SFrame packet.
struct RelayFragments {
    private struct Assembly {
        let created: ContinuousClock.Instant
        var parts: [Data?]
        var remaining: Int
        var repair: Data?
    }
    private var frames = [Data:Assembly]()
    private var completed = [Data:ContinuousClock.Instant]()
    private(set) var recovered = 0
    static let mtu = 1080
    // Index 255 is outside the legacy fragment range. Older receivers discard
    // this optional fragment. Only opaque, already sealed records are handled.
    static func parity(_ pieces:[Data]) -> Data? {
        guard (3...48).contains(pieces.count), let last = pieces.last,
              (8...mtu+7).contains(last.count) else { return nil }
        var bytes = [UInt8](repeating:0,count:mtu)
        for piece in pieces {
            guard (8...mtu+7).contains(piece.count) else {return nil}
            combine(piece.dropFirst(7),into:&bytes)
        }
        let tail = last.count - 7
        return Data(last.prefix(6)) + Data([255,UInt8(tail >> 8),UInt8(tail & 255)]) + Data(bytes)
    }

    private static func combine(_ part:Data, into bytes:inout [UInt8]) {
        part.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
            for i in raw.indices { bytes[i] ^= raw[i] }
        }
    }

    static func split(_ packet:Data, id:UInt32) -> [Data] {
        guard !packet.isEmpty, packet.count <= 192000 else {return []}
        let count = (packet.count + mtu - 1) / mtu
        let prefix = Data([2]) + withUnsafeBytes(of:id.bigEndian) { Data($0) } + Data([UInt8(count)])
        return (0..<count).map { index in
            prefix + Data([UInt8(index)]) + packet.dropFirst(index*mtu).prefix(mtu)
        }
    }

    mutating func accept(_ data:Data, at now:ContinuousClock.Instant = .now) -> Data? {
        guard data.count > 7, data.count <= Self.mtu+9, data.first == 2 else {return nil}
        let id = Data(data.dropFirst().prefix(4))
        let count = Int(data[data.startIndex+5]), n = Int(data[data.startIndex+6])
        let repair = n == 255
        if repair {
            guard (3...48).contains(count), data.count == Self.mtu+9 else {return nil}
            let tail = Int(data[data.startIndex+7])*256 + Int(data[data.startIndex+8])
            guard (1...Self.mtu).contains(tail) else {return nil}
        } else {
            guard n < count, count <= 178, data.count <= Self.mtu+7,
                  n == count-1 || data.count == Self.mtu+7 else {return nil}
        }
        frames = frames.filter { $0.value.created.duration(to:now) < .milliseconds(230) }
        if count == 1 { return Data(data.dropFirst(7)) }
        completed = completed.filter { $0.value.duration(to:now) < .milliseconds(500) }
        guard completed[id] == nil else {return nil}
        if frames[id] == nil {
            guard frames.count < 12 else {return nil}
            frames[id] = Assembly(created:now,parts:Array(repeating:nil,count:count),remaining:count)
        }
        guard frames[id]?.parts.count == count else {return nil}
        if repair {
            guard frames[id]?.repair == nil else {return nil}
            frames[id]?.repair = Data(data.dropFirst(7))
        } else {
            guard frames[id]?.parts[n] == nil else {return nil}
            frames[id]?.parts[n] = Data(data.dropFirst(7))
            frames[id]?.remaining -= 1
        }
        if frames[id]?.remaining == 1, let parity = frames[id]?.repair,
           let parts = frames[id]?.parts, let missing = parts.firstIndex(where:{$0 == nil}) {
            let tail = Int(parity[0])*256 + Int(parity[1])
            guard missing == count-1 || parts[count-1]?.count == tail else {return nil}
            var bytes = Array(parity.dropFirst(2))
            for case let part? in parts {Self.combine(part,into:&bytes)}
            frames[id]?.parts[missing] = Data(bytes.prefix(missing == count-1 ? tail : Self.mtu))
            frames[id]?.remaining = 0
            recovered += 1
        }
        guard frames[id]?.remaining == 0,let full = frames.removeValue(forKey:id) else {return nil}
        if completed.count >= 64,let oldest = completed.min(by:{$0.value < $1.value})?.key {
            completed.removeValue(forKey:oldest)
        }
        completed[id] = now
        return full.parts.compactMap { $0 }.reduce(into:Data()) { $0.append($1) }
    }
}

struct DatagramWindow {
    private var seen = Set<UInt64>()
    private var high:UInt64 = 0
    mutating func accept(_ n: UInt64) -> Bool {
        guard n > 0, n > high || high-n < 128, seen.insert(n).inserted else {return false}
        high = max(high,n)
        if seen.count > 192 { seen = seen.filter { high-$0 < 128 } }
        return true
    }
}

/// The challenger has to beat the current path by a full margin.
struct RelayChoice {
    static func useDatagrams(usable:Bool, preferred:Bool, current:Bool,
                             rtcActive:Bool, udp:Double?, rtc:Double?) -> Bool {
        guard usable else {return false}
        if preferred || !rtcActive {return true}
        guard let udp, let rtc else {return current}
        return current ? udp < rtc + 0.12 : udp + 0.12 < rtc
    }
}

struct RegionScore {
    private var mean: Double?
    private var variation = 0.0
    private var loss = 0.0
    var cost: Double { (mean ?? 10) + 2 * variation + loss * 1.5 }
    mutating func sample(_ seconds: Double?) {
        loss *= 0.9
        guard let seconds else { loss += 0.1; return }
        let old = mean ?? seconds
        variation = 0.8 * variation + 0.2 * abs(seconds - old)
        mean = old * 0.8 + seconds * 0.2
    }
    static func choose(_ costs: [Double?], current: Int?) -> Int? {
        let valid = costs.indices.filter { costs[$0] != nil }
        guard let best = valid.min(by:{ (costs[$0] ?? .infinity) < (costs[$1] ?? .infinity) }),
              let cost = costs[best] else { return nil }
        if let current, valid.contains(current), let old = costs[current], old <= cost + 0.055 { return current }
        return best
    }
}

struct RelayDeadlines {
    let silent: Duration
    let probe: Duration
    init(rtt: Double?) {
        let seconds = rtt.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
        silent = .milliseconds(Int(min(1800, max(930, seconds * 1400 + 240)).rounded()))
        // Permit bootstrap on a distant relay, but bound outstanding probes.
        probe = .milliseconds(seconds == 0 ? 2200 : Int(min(2400, max(1250, seconds * 1700 + 300)).rounded()))
    }
}

@MainActor final class DatagramPath {
    private var connection:NWConnection
    private let host: NWEndpoint.Host
    private var reconnect: Task<Void,Never>?
    private var retryCount = 0
    private var proven = false
    private let route:Data
    private let key:SymmetricKey
    private var timer:Task<Void,Never>?
    private var nonce:UInt64 = 0
    private var message:UInt32 = 0
    private var window = DatagramWindow()
    private var fragments = RelayFragments()
    private var priorRepairs = 0
    var repaired: Int { priorRepairs + fragments.recovered }
    private var lastParity = ContinuousClock.now - .seconds(1)
    private(set) var paritySent = 0
    private var probe:UInt8 = 0
    private var probes = [UInt8:ContinuousClock.Instant]()
    private var lastReply = ContinuousClock.now
    private var good = 0
    private(set) var score = RegionScore()
    private(set) var smoothedRTT: Double?
    private var pending = 0
    private var running = false
    private(set) var usable = false
    var changed:(()->Void)?
    var received:((Data)->Void)?

    init?(host:String, ticket:String) {
        guard let bytes = Data(base64Encoded:ticket),bytes.count == 40 else {return nil}
        key = SymmetricKey(data:bytes.suffix(32))
        route = Data(bytes.prefix(8))
        self.host = NWEndpoint.Host(host)
        connection = NWConnection(host:self.host,port:49191,using:.udp)
    }

    func start() {
        guard !running else {return}
        running = true
        lastReply = .now
        connection.viabilityUpdateHandler = { [weak self, weak connection] viable in
            guard !viable else { return }
            Task { @MainActor in
                guard let self, self.running, self.connection === connection, self.proven else {return}
                self.rebind()
            }
        }
        connection.betterPathUpdateHandler = { [weak self, weak connection] better in
            guard better else {return}
            Task { @MainActor in
                guard let self, self.running, self.connection === connection,
                      !self.usable, self.proven else {return}
                self.rebind()
            }
        }
        connection.start(queue:.main)
        read()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do {try await Task.sleep(for:.milliseconds(150))} catch {return}
                guard let self, self.running else {return}
                if self.lastReply.duration(to:.now) > (self.proven ? .seconds(3) : .seconds(10)) {
                    self.rebind()
                    return
                }
                let deadlines = RelayDeadlines(rtt:self.smoothedRTT)
                if self.lastReply.duration(to:.now) > deadlines.silent {
                    self.good = 0
                    if self.usable { self.usable = false; self.changed?() }
                }
                let expired = self.probes.filter { $0.value.duration(to:.now) >= deadlines.probe }
                for id in expired.keys {
                    self.probes.removeValue(forKey:id)
                    self.score.sample(nil)
                }
                self.probe &+= 1
                self.probes[self.probe] = .now
                self.write(Data([0,self.probe]))
            }
        }
    }

    // Keep the session counters and replay window across local socket replacement.
    func rebind() {
        guard running else { return }
        stop()
        pending = 0
        probes.removeAll()
        priorRepairs += fragments.recovered
        fragments = RelayFragments()
        score = RegionScore()
        smoothedRTT = nil
        good = 0
        connection = NWConnection(host:host,port:49191,using:.udp)
        retryCount = min(5,retryCount + 1)
        let delay = 150 << (retryCount - 1)
        reconnect = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(delay)) } catch { return }
            self?.start()
        }
    }

    func stop() {
        reconnect?.cancel()
        reconnect = nil
        running = false
        timer?.cancel()
        timer = nil
        connection.cancel()
        if usable { usable = false; changed?() }
    }

    private func read() {
        connection.receiveMessage { [weak self, weak connection] bytes,_,_,error in
            Task { @MainActor in
                guard let self, self.running, self.connection === connection else {return}
                guard error == nil else {self.rebind();return}
                if let bytes {self.handle(bytes)}
                self.read()
            }
        }
    }

    private func handle(_ data:Data) {
        guard (50...1200).contains(data.count),data.starts(with:route) else {return}
        let body = data.dropLast(32)
        guard HMAC<SHA256>.isValidAuthenticationCode(data.suffix(32),authenticating:Data([68])+body,using:key) else {return}
        let n = body.dropFirst(8).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard window.accept(n) else {return}
        let packet = Data(body.dropFirst(16))
        if packet.count == 17 && packet.first == 3 {
            write(packet)
            return
        }
        if packet.count == 2 {
            if packet[0] == 0 {write(Data([1,packet[1]]))}
            else if packet[0] == 1,let start = probes.removeValue(forKey:packet[1]),
                    start.duration(to:.now) < RelayDeadlines(rtt:smoothedRTT).probe {
                let d = start.duration(to:.now).components
                let rtt = Double(d.seconds) + Double(d.attoseconds) / 1e18
                score.sample(rtt)
                smoothedRTT = (smoothedRTT ?? rtt) * 0.8 + rtt * 0.2
                lastReply = .now
                proven = true
                good += 1
                if good >= (retryCount == 0 ? 4 : 2) && !usable {usable = true; changed?()}
                else if good % 5 == 0 {changed?()}
                if usable {retryCount = 0}
            }
        } else if let sealed = fragments.accept(packet) { received?(sealed) }
    }

    func send(_ packet:Data, protectVideo:Bool = false) -> Bool {
        guard running,usable else {return false}
        message &+= 1
        let pieces = RelayFragments.split(packet,id:message)
        guard !pieces.isEmpty,pending + pieces.count <= 64 else {return false}
        for piece in pieces {write(piece)}
        // No more than one extra datagram per 32 ms, with queue space reserved for voice.
        if protectVideo, pending < 56, lastParity.duration(to:.now) >= .milliseconds(32),
           let parity = RelayFragments.parity(pieces) {
            lastParity = .now
            paritySent += 1
            write(parity)
        }
        return true
    }

    private func write(_ payload:Data) {
        guard running,pending < 72 else {return}
        nonce &+= 1
        let body = route + withUnsafeBytes(of:nonce.bigEndian) {Data($0)} + payload
        let mac = HMAC<SHA256>.authenticationCode(for:Data([85])+body,using:key)
        pending += 1
        connection.send(content:body+Data(mac),completion:.contentProcessed { [weak self, weak connection] error in
            Task { @MainActor in
                guard let self, self.connection === connection else {return}
                self.pending -= 1
                if error != nil && self.running { self.rebind() }
            }
        })
    }
}
