import CryptoKit
import Foundation
import Network

/// Minimal RFC 9605 SFrame (`AES_256_GCM_SHA512_128`, suite 0x0003) for iOS screen-share / media uplink.
/// Honesty: compact 1-byte header; 1:1 private only; not a group SFU.
public enum AurumSFrameLite {
    public static func seal(baseKey: Data, kid: UInt8, ctr: UInt8, payload: Data) throws -> Data {
        let (key, salt) = derive(baseKey: baseKey, kid: UInt64(kid))
        let header = Data([((kid & 0x07) << 4) | (ctr & 0x07)])
        var nonce = salt
        nonce[11] ^= ctr
        let sealed = try AES.GCM.seal(
            payload,
            using: key,
            nonce: try AES.GCM.Nonce(data: nonce),
            authenticating: header
        )
        var out = Data()
        out.append(header)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    public static func open(baseKey: Data, packet: Data) throws -> Data {
        guard packet.count >= 17 else {
            throw NSError(domain: "AURUM.SFrame", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "short RFC9605 packet",
            ])
        }
        let cfg = packet[0]
        let kid = UInt64((cfg >> 4) & 0x07)
        let ctr = UInt64(cfg & 0x07)
        let (key, salt) = derive(baseKey: baseKey, kid: kid)
        var nonce = salt
        nonce[11] ^= UInt8(ctr)
        let header = packet.subdata(in: 0..<1)
        let ct = packet.subdata(in: 1..<(packet.count - 16))
        let tag = packet.subdata(in: (packet.count - 16)..<packet.count)
        let box = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: nonce), ciphertext: ct, tag: tag)
        return try AES.GCM.open(box, using: key, authenticating: header)
    }

    private static func derive(baseKey: Data, kid: UInt64) -> (key: SymmetricKey, salt: [UInt8]) {
        let prk = HKDF<SHA512>.extract(inputKeyMaterial: SymmetricKey(data: baseKey), salt: Data())
        var kidBe = kid.bigEndian
        var suiteBe = UInt16(0x0003).bigEndian
        var kInfo = Data("SFrame 1.0 Secret key ".utf8)
        withUnsafeBytes(of: &kidBe) { kInfo.append(contentsOf: $0) }
        withUnsafeBytes(of: &suiteBe) { kInfo.append(contentsOf: $0) }
        let key = HKDF<SHA512>.expand(pseudoRandomKey: prk, info: kInfo, outputByteCount: 32)
        var sInfo = Data("SFrame 1.0 Secret salt ".utf8)
        withUnsafeBytes(of: &kidBe) { sInfo.append(contentsOf: $0) }
        withUnsafeBytes(of: &suiteBe) { sInfo.append(contentsOf: $0) }
        let saltKey = HKDF<SHA512>.expand(pseudoRandomKey: prk, info: sInfo, outputByteCount: 12)
        return (key, saltKey.withUnsafeBytes { Array($0) })
    }
}

/// Fire-and-forget UDP SFrame video uplink for iOS screen share (no SFU).
@MainActor
public final class AurumScreenShareUplink: ObservableObject {
    public static let shared = AurumScreenShareUplink()

    @Published public var peerHost: String = ""
    @Published public var peerPort: UInt16 = 0
    @Published public var configured: Bool = false
    @Published public var framesSent: Int = 0
    @Published public var lastError: String = ""

    private var baseKey: Data = Data()
    private var ctr: UInt8 = 0
    private let queue = DispatchQueue(label: "com.veltrix.aurum.ios.screen.uplink", qos: .userInitiated)

    public init() {}

    public func configure(host: String, port: UInt16, baseKey: Data) {
        peerHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        peerPort = port
        self.baseKey = baseKey
        configured = !peerHost.isEmpty && port > 0 && baseKey.count >= 16
        lastError = configured ? "" : "媒体对端未完整配置"
        framesSent = 0
        ctr = 0
    }

    public func clear() {
        peerHost = ""
        peerPort = 0
        baseKey = Data()
        configured = false
        framesSent = 0
        ctr = 0
    }

    public func sendEncodedVideo(_ packet: Data) {
        guard configured, !peerHost.isEmpty, peerPort > 0 else { return }
        let host = peerHost
        let port = peerPort
        let key = baseKey
        ctr &+= 1
        let useCtr = ctr
        queue.async { [weak self] in
            do {
                let sealed = try AurumSFrameLite.seal(baseKey: key, kid: 1, ctr: useCtr, payload: packet)
                Self.sendUDP(host: host, port: port, payload: sealed)
                Task { @MainActor in
                    self?.framesSent += 1
                    self?.lastError = ""
                }
            } catch {
                Task { @MainActor in
                    self?.lastError = error.localizedDescription
                }
            }
        }
    }

    nonisolated private static func sendUDP(host: String, port: UInt16, payload: Data) {
        let conn = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port)!,
            using: .udp
        )
        let q = DispatchQueue(label: "com.veltrix.aurum.ios.screen.udp")
        conn.stateUpdateHandler = { state in
            if case .ready = state {
                conn.send(content: payload, completion: .contentProcessed { _ in
                    conn.cancel()
                })
            } else if case .failed = state {
                conn.cancel()
            }
        }
        conn.start(queue: q)
        q.asyncAfter(deadline: .now() + 2) { conn.cancel() }
    }
}
