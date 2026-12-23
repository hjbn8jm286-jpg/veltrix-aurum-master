import Foundation

/// Encrypted non-PCM probes on the existing media channel. Older players
/// only accept 640-byte audio, so probes never reach their speakers.
@MainActor final class CallLink {
    private var sent: [Data:ContinuousClock.Instant] = [:]
    private var high: UInt64?
    private var gaps = Set<UInt64>()
    private var received = 0, expected = 0
    private var lastReply = ContinuousClock.now
    private var answered = false
    private var lastEcho = ContinuousClock.Instant.now - .seconds(1)
    private var lastImage = ContinuousClock.now
    private var lastKid: UInt32?
    var imageExpired: Bool { lastImage.duration(to:.now) > .seconds(2) }
    private var hasVideo = false
    private var lastRequest: ContinuousClock.Instant?
    private var lastRefresh: ContinuousClock.Instant?
    static let refresh = Data("AVK1".utf8)
    func image() { lastImage = .now; hasVideo = true }
    func needsRefresh(failed: Bool, at now:ContinuousClock.Instant = .now) -> Bool {
        guard failed || (hasVideo && lastImage.duration(to:now) >= .milliseconds(750)),
              lastRequest.map({ $0.duration(to:now) >= .seconds(2) }) ?? true else {return false}
        lastRequest = now
        hasVideo = false
        return true
    }
    func allowRefresh(at now:ContinuousClock.Instant = .now) -> Bool {
        guard lastRefresh.map({ $0.duration(to:now) >= .seconds(1) }) ?? true else {return false}
        lastRefresh = now
        return true
    }

    func count(_ counter: UInt64, kid: UInt32) {
        defer { high = max(high ?? counter,counter); lastKid = kid }
        if lastKid != kid { high = nil; received = 0; expected = 0; gaps.removeAll() }
        if gaps.remove(counter) != nil { received += 1; return }
        guard let old = high, old < counter else { return }
        // A channel is unordered. Count late arrivals once within this probe window.
        if counter - old <= 128 && gaps.count < 256 {
            gaps.formUnion((old+1)..<counter)
        }
        expected += Int(min(1000,counter-old))
        received += 1
    }

    func ping(budget: CallVideoBudget) -> Data {
        sent = sent.filter { $0.value.duration(to:.now) < .seconds(5) }
        if answered && lastReply.duration(to:.now) > .seconds(3) {
            budget.observeLink(loss:1, rtt:.seconds(3))
        }
        var id = UUID().uuid
        let key = withUnsafeBytes(of:&id) { Data($0) }
        sent[key] = .now
        return Data("AVQ1".utf8) + key
    }

    func process(_ data: Data, budget: CallVideoBudget) -> (reply: Data?, line: String?) {
        guard data.count == 20 || data.count == 21 else { return (nil,nil) }
        let key = Data(data.dropFirst(4).prefix(16))
        if data.count == 20, data.starts(with:"AVQ1".utf8),
           lastEcho.duration(to:.now) >= .milliseconds(400) {
            lastEcho = .now
            let loss = expected > 0 ? 100*(expected-received)/expected : 0
            expected = 0; received = 0; gaps.removeAll()
            return (Data("AVR1".utf8) + key + Data([UInt8(loss)]),nil)
        }
        guard data.count == 21, data.starts(with:"AVR1".utf8), let start = sent.removeValue(forKey:key),
              let loss = data.last, loss <= 100 else { return (nil,nil) }
        let delay = start.duration(to:.now)
        answered = true
        lastReply = .now
        budget.observeLink(loss:Double(loss)/100, rtt:delay)
        let ms = delay.components.seconds*1000 + delay.components.attoseconds/1_000_000_000_000_000
        return (nil,"RTT \(ms) ms · 估计缺帧 \(loss)% · 上限 \(budget.height)p")
    }
}
