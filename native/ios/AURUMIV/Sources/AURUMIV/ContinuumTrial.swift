import Foundation
import CryptoKit
import CoreMedia
import CoreVideo

/// A separate, short-lived media check. No user audio, screen or camera enters the check.
/// The listener learns its return port only from the authenticated audio challenge.
@MainActor
final class ContinuumTrial {
    private let transport: AurumLiveMediaTransport
    private let initiator: Bool
    private let host: String
    private let peerKid: UInt32
    private var returnPort: UInt16?
    private let marker: Data
    private var remoteVideo = false
    private var remoteAudio = false
    private var acknowledged = false
    private var connected = false
    private var closed = false
    private var started = false
    private var expires: Task<Void,Never>?
    private var clip = Data()
    var progress: String { "audio=\(remoteAudio) video=\(remoteVideo) connected=\(connected) closed=\(closed)" }
    nonisolated private static let fixture = Result { try video() }
    nonisolated static func prepare() async throws -> Data {
        try await Task.detached(priority:.userInitiated) { try fixture.get() }.value
    }
    private(set) var verified = false
    private let decoder = AurumH264Decoder()

    init(transfer:UUID, nonce:UUID, safety:String, initiator:Bool, host:String) throws {
        guard !host.isEmpty, !safety.isEmpty else { throw URLError(.badURL) }
        self.initiator = initiator
        self.host = host
        let salt = Data((transfer.uuidString + nonce.uuidString).utf8)
        func key(_ label:String) -> Data {
            let derived = HKDF<SHA256>.deriveKey(inputKeyMaterial:SymmetricKey(data:Data(safety.utf8)),
                salt:salt,info:Data(("AURUM-IV-trial-1/" + label).utf8),outputByteCount:32)
            return derived.withUnsafeBytes { Data($0) }
        }
        let tx = AurumSFrameCipher(masterSecret:key(initiator ? "mac" : "pad"), initialKid:initiator ? 1 : 2)
        let rx: UInt32 = initiator ? 2 : 1
        peerKid = rx
        tx.installPeerKey(masterSecret:key(initiator ? "pad" : "mac"),kid:rx)
        marker = Data(SHA256.hash(data:salt))
        transport = AurumLiveMediaTransport(cipher:tx)
    }

    func listen() async throws -> UInt16 {
        guard !started, !closed else { throw CancellationError() }
        started = true
        clip = try await Self.prepare()
        guard !Task.isCancelled, !closed else { throw CancellationError() }
        transport.onDecryptedFrame = { [weak self] kind, data, kid, _ in
            Task { @MainActor in self?.received(kind, data, kid) }
        }
        expires = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(8)) } catch { return }
            self?.stop()
        }
        let port = try await transport.startListening()
        guard !closed, port > 0 else { throw URLError(.cannotConnectToHost) }
        return port
    }

    private func received(_ kind:AurumSFrameCipher.MediaKind, _ data:Data, _ kid:UInt32) {
        guard !closed, kid == peerKid, !verified else { return }
        switch kind {
        case .audioPCM16:
            guard data.count == 640, data.prefix(32) == marker, data[34] <= 1, data.dropFirst(35).allSatisfy({$0 == 0}) else { return }
            let port = UInt16(data[32]) << 8 | UInt16(data[33])
            guard port > 0, returnPort == nil || returnPort == port else { return }
            if data[34] == 1 {
                if !initiator && remoteAudio && remoteVideo { acknowledged = true }
                return
            }
            returnPort = port
            remoteAudio = true
        case .videoH264:
            guard !remoteVideo, let pixels = decoder.decode(data),
                  CVPixelBufferGetWidth(pixels) == 320, CVPixelBufferGetHeight(pixels) == 240 else { return }
            remoteVideo = true
        }
    }

    nonisolated private static func video() throws -> Data {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault,320,240,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,nil,&buffer) == kCVReturnSuccess,
              let buffer, CVPixelBufferLockBaseAddress(buffer,[]) == kCVReturnSuccess else { throw URLError(.cannotCreateFile) }
        for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
            if let base = CVPixelBufferGetBaseAddressOfPlane(buffer,plane) {
                memset(base, plane == 0 ? 64 : 128, CVPixelBufferGetBytesPerRowOfPlane(buffer,plane) * CVPixelBufferGetHeightOfPlane(buffer,plane))
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer,[])
        let encoder = AurumH264Encoder()
        guard let frame = encoder.encode(buffer,time:CMTime(value:1,timescale:10),framesPerSecond:10) else {
            throw URLError(.cannotCreateFile)
        }
        return frame
    }

    func verify(peerPort:UInt16? = nil) async throws {
        guard started, !closed, !connected, initiator == (peerPort != nil) else { throw CancellationError() }
        connected = true
        defer { stop() }
        if let peerPort { returnPort = peerPort }
        var audio = marker
        audio.append(UInt8(transport.listeningPort >> 8))
        audio.append(UInt8(truncatingIfNeeded:transport.listeningPort))
        audio.append(Data(repeating:0,count:606))
        let until = ContinuousClock.now + .seconds(5)
        var sent = false
        while !closed, ContinuousClock.now < until {
            try Task.checkCancellation()
            if let port = returnPort, initiator || (remoteAudio && remoteVideo) {
                if sent && remoteAudio && remoteVideo {
                    if initiator {
                        // Explicit receipt. A successful local UDP send alone cannot certify the return path.
                        audio[34] = 1
                        for _ in 0..<3 {
                            _ = try await transport.sendEncryptedFrame(payload:audio,kind:.audioPCM16)
                        }
                    }
                    if initiator || acknowledged {
                        verified = true
                        return
                    }
                }
                if !sent { try await transport.connect(host:host,port:port) }
                guard !closed else { throw CancellationError() }
                _ = try await transport.sendEncryptedFrame(payload:audio, kind:.audioPCM16)
                _ = try await transport.sendEncryptedFrame(payload:clip, kind:.videoH264)
                sent = true
            }
            try await Task.sleep(for:.milliseconds(140))
        }
        throw URLError(.timedOut)
    }

    func stop() {
        guard !closed else { return }
        closed = true
        expires?.cancel()
        expires = nil
        transport.stop()
        decoder.reset()
        clip = Data()
    }
}
