import Foundation
import Network
import CryptoKit

/// Datagram transport only. The payload remains an opaque SFrame packet.
struct RelayFragments {
    private struct Assembly {
        let created: ContinuousClock.Instant
        var parts: [Data?]
        var remaining: Int
    }
    private var frames = [Data:Assembly]()
    static let mtu = 1080
    static func split(_ packet:Data, id:UInt32) -> [Data] {
        guard !packet.isEmpty, packet.count <= 192000 else {return []}
        let count = (packet.count + mtu - 1) / mtu
        let prefix = Data([2]) + withUnsafeBytes(of:id.bigEndian) { Data($0) } + Data([UInt8(count)])
        return (0..<count).map { index in
            prefix + Data([UInt8(index)]) + packet.dropFirst(index*mtu).prefix(mtu)
        }
    }

    mutating func accept(_ data:Data, at now:ContinuousClock.Instant = .now) -> Data? {
        guard data.count > 7, data.count <= Self.mtu+7, data.first == 2 else {return nil}
        let id = Data(data.dropFirst().prefix(4))
        let count = Int(data[data.startIndex+5]), n = Int(data[data.startIndex+6])
        guard n < count, count <= 178, n == count-1 || data.count == Self.mtu+7 else {return nil}
        frames = frames.filter { $0.value.created.duration(to:now) < .milliseconds(230) }
        if count == 1 { return Data(data.dropFirst(7)) }
        if frames[id] == nil {
            guard frames.count < 12 else {return nil}
            frames[id] = Assembly(created:now,parts:Array(repeating:nil,count:count),remaining:count)
        }
        guard frames[id]?.parts.count == count, frames[id]?.parts[n] == nil else {return nil}
        frames[id]?.parts[n] = Data(data.dropFirst(7))
        frames[id]?.remaining -= 1
        guard frames[id]?.remaining == 0,let full = frames.removeValue(forKey:id) else {return nil}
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

@MainActor final class DatagramPath {
    private let connection:NWConnection
    private let route:Data
    private let key:SymmetricKey
    private var timer:Task<Void,Never>?
    private var nonce:UInt64 = 0
    private var message:UInt32 = 0
    private var window = DatagramWindow()
    private var fragments = RelayFragments()
    private var probe:UInt8 = 0
    private var probes = [UInt8:ContinuousClock.Instant]()
    private var lastReply = ContinuousClock.now
    private var good = 0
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
        connection = NWConnection(host:NWEndpoint.Host(host),port:49191,using:.udp)
    }

    func start() {
        guard !running else {return}
        running = true
        connection.start(queue:.main)
        read()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do {try await Task.sleep(for:.milliseconds(150))} catch {return}
                guard let self, self.running else {return}
                if self.lastReply.duration(to:.now) > .milliseconds(930) {
                    self.good = 0
                    if self.usable { self.usable = false; self.changed?() }
                }
                self.probes = self.probes.filter { $0.value.duration(to:.now) < .milliseconds(1400) }
                self.probe &+= 1
                self.probes[self.probe] = .now
                self.write(Data([0,self.probe]))
            }
        }
    }

    func stop() {
        running = false
        timer?.cancel()
        timer = nil
        connection.cancel()
        if usable { usable = false; changed?() }
    }

    private func read() {
        connection.receiveMessage { [weak self] bytes,_,_,error in
            Task { @MainActor in
                guard let self, self.running else {return}
                guard error == nil else {self.stop();return}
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
                    start.duration(to:.now) < .milliseconds(1250) {
                let d = start.duration(to:.now).components
                let rtt = Double(d.seconds) + Double(d.attoseconds) / 1e18
                smoothedRTT = (smoothedRTT ?? rtt) * 0.8 + rtt * 0.2
                lastReply = .now
                good += 1
                if good >= 4 && !usable {usable = true; changed?()}
                else if good % 5 == 0 {changed?()}
            }
        } else if let sealed = fragments.accept(packet) { received?(sealed) }
    }

    func send(_ packet:Data) -> Bool {
        guard running,usable else {return false}
        message &+= 1
        let pieces = RelayFragments.split(packet,id:message)
        guard !pieces.isEmpty,pending + pieces.count <= 64 else {return false}
        for piece in pieces {write(piece)}
        return true
    }

    private func write(_ payload:Data) {
        guard running,pending < 72 else {return}
        nonce &+= 1
        let body = route + withUnsafeBytes(of:nonce.bigEndian) {Data($0)} + payload
        let mac = HMAC<SHA256>.authenticationCode(for:Data([85])+body,using:key)
        pending += 1
        connection.send(content:body+Data(mac),completion:.contentProcessed { [weak self] error in
            Task { @MainActor in
                guard let self else {return}
                self.pending -= 1
                if error != nil && self.running { self.stop() }
            }
        })
    }
}
