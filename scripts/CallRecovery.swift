// Drive the real encrypted feedback channel through the bidirectional UDP shaper.
import Foundation
import CryptoKit
@testable import AURUMCore

@MainActor final class End {
    let tx: AurumLiveMediaTransport
    let budget = CallVideoBudget()
    let link = CallLink()
    var reports = 0
    var last = ""
    init(_ cipher:AurumSFrameCipher) {
        tx = AurumLiveMediaTransport(cipher:cipher)
        budget.configure(connected:true,screen:false)
        tx.onDecryptedFrame = { [weak self] kind, bytes, kid, counter in
            Task { @MainActor in
                guard let self, kind == .audioPCM16 else { return }
                self.link.count(counter,kid:kid)
                let result = self.link.process(bytes,budget:self.budget)
                if let line = result.line { self.reports += 1; self.last = line; print(self.reports,line) }
                if let reply = result.reply {
                    _ = try? await self.tx.sendEncryptedFrame(payload:reply,kind:.audioPCM16)
                }
            }
        }
    }
}

@main struct CallRecovery {
    @MainActor static func main() async throws {
        let a = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let b = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let left = End(try AurumCallMediaBridge.directionalCipher(master:key,local:a,peer:b))
        let right = End(try AurumCallMediaBridge.directionalCipher(master:key,local:b,peer:a))
        let lp = try await left.tx.startListening(), rp = try await right.tx.startListening()
        defer { left.tx.stop(); right.tx.stop() }
        print("ports",lp,rp); fflush(stdout)
        try await left.tx.connect(host:"127.0.0.1",port:UInt16(CommandLine.arguments[2])!)
        try await right.tx.connect(host:"127.0.0.1",port:UInt16(CommandLine.arguments[3])!)
        let start = ContinuousClock.now
        var before = [Int]()
        for t in 0..<2250 {
            for peer in [left,right] {
                let data = t % 50 == 0 ? peer.link.ping(budget:peer.budget) : Data(count:640)
                _ = try await peer.tx.sendEncryptedFrame(payload:data,kind:.audioPCM16)
            }
            if t == 490 {
                for p in [left,right] {
                    print("impaired",p.last,p.reports)
                    guard p.budget.height == 480, p.reports >= 2 else { exit(2) }
                    before.append(p.reports)
                }
            }
            if t == 685 {
                guard [left.reports,right.reports] == before else { exit(3) }
            }
            try await Task.sleep(until:start + .milliseconds(t*20),clock:.continuous)
        }
        for (i,p) in [left,right].enumerated() {
            print("restored",p.last,p.reports)
            guard p.budget.height == 1080, p.reports >= before[i]+10 else { exit(4) }
        }
    }
}
