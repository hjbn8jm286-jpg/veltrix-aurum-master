import Foundation
import AVFoundation
import CryptoKit
@testable import AURUMCore

final class Receiver: @unchecked Sendable {
    private let decoder = AurumH264Decoder()
    private let lock = NSLock()
    private var counts = [0,0,0,0,0]
    func receive(_ kind: AurumSFrameCipher.MediaKind, _ bytes: Data, _ kid: UInt32, _ index: UInt64) {
        let bucket: Int = autoreleasepool {
            if kind == .audioPCM16 { return bytes.count == 640 ? 0 : 4 }
            guard let frame = decoder.decode(bytes),
                  let pos = [1080,720,480].firstIndex(of: CVPixelBufferGetHeight(frame)) else { return 4 }
            return pos + 1
        }
        lock.withLock { counts[bucket] += 1 }
    }
    var totals: [Int] { lock.withLock { counts } }
}

@main struct CallSoak {
    @MainActor static func main() async throws {
        let seconds = Int(CommandLine.arguments[1])!
        let a = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let b = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let left = AurumLiveMediaTransport(cipher: try AurumCallMediaBridge.directionalCipher(master: secret, local: a, peer: b))
        let right = AurumLiveMediaTransport(cipher: try AurumCallMediaBridge.directionalCipher(master: secret, local: b, peer: a))
        let x = Receiver(), y = Receiver()
        left.onDecryptedFrame = x.receive
        right.onDecryptedFrame = y.receive
        defer { left.stop(); right.stop() }
        let lp = try await left.startListening(), rp = try await right.startListening()
        print("ports",lp,rp); fflush(stdout)
        let proxy = CommandLine.arguments.count > 2
        try await left.connect(host:"127.0.0.1",port:proxy ? UInt16(CommandLine.arguments[2])! : rp)
        try await right.connect(host:"127.0.0.1",port:proxy ? UInt16(CommandLine.arguments[3])! : lp)
        let encoders = [AurumH264Encoder(),AurumH264Encoder()]
        let frames = try [(1920,1080),(1280,720),(854,480)].map { w,h -> CVPixelBuffer in
            var frame: CVPixelBuffer?
            guard CVPixelBufferCreate(nil,w,h,kCVPixelFormatType_32BGRA,[kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,&frame) == 0, let frame else { throw URLError(.cannotCreateFile) }
            return frame
        }
        let start = ContinuousClock.now
        var tick = 0, videos = 0, stalls = 0
        var prior = [x.totals,y.totals]
        while ContinuousClock.now < start + .seconds(seconds) {
            let pcm = Data(repeating: UInt8(truncatingIfNeeded: tick),count:640)
            let phase = (tick / 150) % 5
            for (i,peer) in [left,right].enumerated() {
                _ = try await peer.sendEncryptedFrame(payload:pcm,kind:.audioPCM16)
                if tick % 7 == 0 && phase != 3 {
                    let frame = frames[phase % 3]
                    CVPixelBufferLockBaseAddress(frame,[])
                    memset(CVPixelBufferGetBaseAddress(frame)!.advanced(by: (tick % 450) * CVPixelBufferGetBytesPerRow(frame)), Int32((i+1)*85), CVPixelBufferGetBytesPerRow(frame))
                    CVPixelBufferUnlockBaseAddress(frame,[])
                    guard let packet = encoders[i].encode(frame,time:CMTime(value:Int64(tick),timescale:50),framesPerSecond:8) else { throw URLError(.cannotDecodeContentData) }
                    _ = try await peer.sendEncryptedFrame(payload:packet, kind:.videoH264)
                    if i == 0 { videos += 1 }
                }
            }
            tick += 1
            if tick % 1500 == 0 {
                let now = [x.totals,y.totals]
                for j in 0...1 where (0...3).contains(where:{now[j][$0] <= prior[j][$0]}) { stalls += 1 }
                prior = now
                print(start.duration(to:.now),tick,videos,now,"stalls",stalls); fflush(stdout)
            }
            try await Task.sleep(until:start + .milliseconds(tick * 20),clock:.continuous)
        }
        try await Task.sleep(for:.seconds(1))
        print("end",tick,videos,x.totals,y.totals,"stalls",stalls); fflush(stdout)
        let fraction = proxy ? 0.6 : 0.99
        for data in [x.totals,y.totals] {
            if stalls > 0 || tick < seconds*49 || Double(data[0]) < fraction*Double(tick) || Double(data[1...3].reduce(0,+)) < fraction*Double(videos) { exit(1) }
        }
    }
}
