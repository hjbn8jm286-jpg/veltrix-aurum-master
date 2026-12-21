import AVFoundation
import CoreGraphics
import CoreMedia
import CryptoKit
import Foundation
import Network
import VideoToolbox

// MARK: - RFC 9605 Standard SFrame Per-Frame Media E2EE (AES_256_GCM_SHA512_128 + HKDF + Replay + Monotonic Counter)

public enum AurumSFrameError: Error, LocalizedError, Equatable {
    case frameTooShort
    case badMagic
    case invalidHeader
    case unknownKeyId(UInt64)
    case replayDetected(UInt64)
    case authenticationFailed
    case peerSignatureInvalid
    case sessionRevoked

    public var errorDescription: String? {
        switch self {
        case .frameTooShort: return "RFC 9605 SFrame packet truncated"
        case .badMagic: return "Invalid SFrame inner media framing"
        case .invalidHeader: return "Malformed RFC 9605 SFrame header"
        case .unknownKeyId(let kid): return "Unknown RFC 9605 SFrame KID \(kid)"
        case .replayDetected(let ctr): return "RFC 9605 SFrame replay or out-of-window counter \(ctr)"
        case .authenticationFailed: return "RFC 9605 SFrame AES-256-GCM authentication failed"
        case .peerSignatureInvalid: return "Peer Ed25519 signature verification failed for media key agreement"
        case .sessionRevoked: return "Media session has been revoked"
        }
    }
}

/// RFC 9605 compliant SFrame Cipher (`AES_256_GCM_SHA512_128`, Cipher Suite 0x0003).
/// Wire layout strictly follows RFC 9605 Section 4.2:
/// `[RFC 9605 Compact Header (ConfigByte + varint KID + varint CTR)][Ciphertext(1B MediaKind || payload)][16B GCM Tag]`
/// - ZERO plaintext nonce on the wire: 12-byte nonce is reconstructed via `salt XOR big_endian_12B(CTR)` (RFC 9605 Section 4.4.1).
/// - Entire RFC 9605 Header is authenticated as AEAD AAD.
/// - Key derivation strictly follows RFC 9605 Section 4.3 (`"SFrame 1.0 Secret key "` / `"SFrame 1.0 Secret salt "` with SHA-512).
/// - Optional disk persistence of monotonic send counter prevents `(key, nonce)` reuse across restarts.
public final class AurumSFrameCipher: @unchecked Sendable {
    /// Official IANA / RFC 9605 Section 4.5.1 Table 1 cipher suite ID for AES_256_GCM_SHA512_128.
    public static let rfc9605CipherSuiteId: UInt16 = 0x0005 // AES_256_GCM_SHA512_128
    public static let rfcVersionString: String = "RFC-9605-0x0005-AES_256_GCM_SHA512_128"

    public enum MediaKind: UInt8, Sendable {
        case videoH264 = 1
        case audioPCM16 = 2
    }

    private struct DerivedKeyMaterial {
        let key: SymmetricKey
        let salt: [UInt8] // 12-byte base salt
    }

    private let lock = NSLock()
    private var activeKid: UInt64
    private var requiredPeerKid: UInt64?

    /// One sending key and one distinct receiving key. Reject reflected local frames
    /// before authentication, including a valid packet sent by this same object.
    convenience init(outbound: Data, sendKid: UInt32, inbound: Data, receiveKid: UInt32) {
        precondition(sendKid != receiveKid && outbound != inbound)
        self.init(masterSecret: outbound, initialKid: sendKid)
        requiredPeerKid = UInt64(receiveKid)
        installPeerKey(masterSecret: inbound, kid: receiveKid)
    }
    private var keys: [UInt64: DerivedKeyMaterial] = [:]
    private var sendCounter: UInt64 = 1
    private let counterPersistURL: URL?
    private var highestRecvCounterByKid: [UInt64: UInt64] = [:]
    private var seenWindowByKid: [UInt64: UInt64] = [:]
    private var revoked: Bool = false

    public init(masterSecret: Data, initialKid: UInt32 = 1, counterPersistURL: URL? = nil) {
        self.activeKid = UInt64(initialKid)
        self.counterPersistURL = counterPersistURL
        if let url = counterPersistURL,
           let text = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let saved = UInt64(text), saved > 0 {
            self.sendCounter = saved + 1
        }
        self.keys[self.activeKid] = Self.deriveRFC9605(baseKey: masterSecret, kid: self.activeKid)
    }

    /// RFC 9605 Section 4.3 HKDF-SHA512 Key & Salt derivation.
    private static func deriveRFC9605(baseKey: Data, kid: UInt64) -> DerivedKeyMaterial {
        let prk = HKDF<SHA512>.extract(inputKeyMaterial: SymmetricKey(data: baseKey), salt: Data())
        var kidBe = kid.bigEndian
        var suiteBe = rfc9605CipherSuiteId.bigEndian

        var keyLabel = Data("SFrame 1.0 Secret key ".utf8)
        withUnsafeBytes(of: &kidBe) { keyLabel.append(contentsOf: $0) }
        withUnsafeBytes(of: &suiteBe) { keyLabel.append(contentsOf: $0) }
        let symKey = HKDF<SHA512>.expand(pseudoRandomKey: prk, info: keyLabel, outputByteCount: 32)

        var saltLabel = Data("SFrame 1.0 Secret salt ".utf8)
        withUnsafeBytes(of: &kidBe) { saltLabel.append(contentsOf: $0) }
        withUnsafeBytes(of: &suiteBe) { saltLabel.append(contentsOf: $0) }
        let saltKey = HKDF<SHA512>.expand(pseudoRandomKey: prk, info: saltLabel, outputByteCount: 12)
        let saltBytes = saltKey.withUnsafeBytes { Array($0) }
        return DerivedKeyMaterial(key: symKey, salt: saltBytes)
    }

    /// Minimal big-endian encoding with no leading zero bytes (RFC 9605 Section 4.2).
    private static func encodeMinimalBE(_ value: UInt64) -> [UInt8] {
        var be = value.bigEndian
        let raw = withUnsafeBytes(of: &be) { Array($0) }
        if let firstNonZero = raw.firstIndex(where: { $0 != 0 }) {
            return Array(raw[firstNonZero...])
        }
        return [0]
    }

    /// Encodes RFC 9605 Section 4.2 bit-packed header: `[X|K/KLEN|S|LEN][KID?][CTR?]`.
    public static func encodeRFC9605Header(kid: UInt64, counter: UInt64) -> Data {
        var config: UInt8 = 0
        var kidBytes: [UInt8] = []
        var ctrBytes: [UInt8] = []

        if kid < 8 {
            config |= UInt8(kid & 0x07) << 4
        } else {
            kidBytes = encodeMinimalBE(kid)
            config |= 0x80 // X = 1
            config |= UInt8((kidBytes.count - 1) & 0x07) << 4
        }

        if counter < 8 {
            config |= UInt8(counter & 0x07)
        } else {
            ctrBytes = encodeMinimalBE(counter)
            config |= 0x08 // S = 1
            config |= UInt8((ctrBytes.count - 1) & 0x07)
        }

        var out = Data(capacity: 1 + kidBytes.count + ctrBytes.count)
        out.append(config)
        out.append(contentsOf: kidBytes)
        out.append(contentsOf: ctrBytes)
        return out
    }

    /// Decodes RFC 9605 Section 4.2 bit-packed header.
    public static func decodeRFC9605Header(_ data: Data) throws -> (kid: UInt64, counter: UInt64, headerLength: Int) {
        guard !data.isEmpty else { throw AurumSFrameError.frameTooShort }
        let config = data[data.startIndex]
        let xFlag = (config & 0x80) != 0
        let kField = Int((config >> 4) & 0x07)
        let sFlag = (config & 0x08) != 0
        let lField = Int(config & 0x07)

        var cursor = 1
        let kid: UInt64
        if !xFlag {
            kid = UInt64(kField)
        } else {
            let kLen = kField + 1
            guard cursor + kLen <= data.count else { throw AurumSFrameError.invalidHeader }
            // RFC 9605 Section 4.2: enforce minimal big-endian encoding (no leading zero byte, no extended form for < 8)
            if data[data.startIndex + cursor] == 0 {
                throw AurumSFrameError.invalidHeader
            }
            var v: UInt64 = 0
            for b in data[data.startIndex + cursor ..< data.startIndex + cursor + kLen] {
                v = (v << 8) | UInt64(b)
            }
            if v < 8 {
                throw AurumSFrameError.invalidHeader
            }
            kid = v
            cursor += kLen
        }

        let ctr: UInt64
        if !sFlag {
            ctr = UInt64(lField)
        } else {
            let cLen = lField + 1
            guard cursor + cLen <= data.count else { throw AurumSFrameError.invalidHeader }
            if data[data.startIndex + cursor] == 0 {
                throw AurumSFrameError.invalidHeader
            }
            var v: UInt64 = 0
            for b in data[data.startIndex + cursor ..< data.startIndex + cursor + cLen] {
                v = (v << 8) | UInt64(b)
            }
            if v < 8 {
                throw AurumSFrameError.invalidHeader
            }
            ctr = v
            cursor += cLen
        }
        return (kid, ctr, cursor)
    }

    /// Pure RFC 9605 Section 4.4 raw frame encryption (Header || AES-256-GCM Ciphertext || 16B Tag, AAD = Header || metadata).
    public static func sealRawRFC9605(
        baseKey: Data,
        kid: UInt64,
        counter: UInt64,
        plaintext: Data,
        metadata: Data = Data()
    ) throws -> Data {
        let mat = deriveRFC9605(baseKey: baseKey, kid: kid)
        let header = encodeRFC9605Header(kid: kid, counter: counter)
        var aad = Data(capacity: header.count + metadata.count)
        aad.append(header)
        aad.append(metadata)
        let nonce = try buildRFC9605Nonce(salt: mat.salt, counter: counter)
        let sealed = try AES.GCM.seal(plaintext, using: mat.key, nonce: nonce, authenticating: aad)
        var out = Data(capacity: header.count + sealed.ciphertext.count + 16)
        out.append(header)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    /// Pure RFC 9605 Section 4.4 raw frame decryption & authentication.
    public static func openRawRFC9605(
        baseKey: Data,
        packet: Data,
        metadata: Data = Data()
    ) throws -> (kid: UInt64, counter: UInt64, plaintext: Data) {
        let (kid, ctr, headerLen) = try decodeRFC9605Header(packet)
        guard packet.count >= headerLen + 16 else { throw AurumSFrameError.frameTooShort }
        let header = packet.subdata(in: 0..<headerLen)
        let tagStart = packet.count - 16
        let ciphertext = packet.subdata(in: headerLen..<tagStart)
        let tag = packet.subdata(in: tagStart..<packet.count)
        var aad = Data(capacity: header.count + metadata.count)
        aad.append(header)
        aad.append(metadata)
        let mat = deriveRFC9605(baseKey: baseKey, kid: kid)
        let nonce = try buildRFC9605Nonce(salt: mat.salt, counter: ctr)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        let pt = try AES.GCM.open(box, using: mat.key, authenticating: aad)
        return (kid, ctr, pt)
    }

    /// RFC 9605 Section 4.4.1 XOR Nonce construction (`salt XOR zero_pad_12B(CTR)`).
    private static func buildRFC9605Nonce(salt: [UInt8], counter: UInt64) throws -> AES.GCM.Nonce {
        var nonceBytes = salt
        var beCtr = counter.bigEndian
        withUnsafeBytes(of: &beCtr) { raw in
            for i in 0..<8 {
                nonceBytes[4 + i] ^= raw[i]
            }
        }
        return try AES.GCM.Nonce(data: nonceBytes)
    }

    public func revoke() {
        lock.lock()
        defer { lock.unlock() }
        revoked = true
        keys.removeAll()
    }

    /// Ratchets/rotates active send key while retaining prior key for in-flight packets.
    public func rotateKey(newMasterSecret: Data, newKid: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        let k64 = UInt64(newKid)
        keys[k64] = Self.deriveRFC9605(baseKey: newMasterSecret, kid: k64)
        activeKid = k64
        sendCounter = 1
        persistCounterLocked()
    }

    /// Installs distinct peer RX key (enforcing strict bidirectional TX/RX key separation).
    public func installPeerKey(masterSecret: Data, kid: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        let k64 = UInt64(kid)
        keys[k64] = Self.deriveRFC9605(baseKey: masterSecret, kid: k64)
    }

    private func persistCounterLocked() {
        if let url = counterPersistURL {
            try? "\(sendCounter)".write(to: url, atomically: true, encoding: .utf8)
        }
    }

    public func currentSendCounter() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return sendCounter
    }

    public func seal(payload: Data, kind: MediaKind) throws -> Data {
        lock.lock()
        if revoked {
            lock.unlock()
            throw AurumSFrameError.sessionRevoked
        }
        let kid = activeKid
        guard let mat = keys[kid] else {
            lock.unlock()
            throw AurumSFrameError.unknownKeyId(kid)
        }
        let ctr = sendCounter
        sendCounter += 1
        persistCounterLocked()
        lock.unlock()

        let header = Self.encodeRFC9605Header(kid: kid, counter: ctr)
        var inner = Data(capacity: 1 + payload.count)
        inner.append(kind.rawValue)
        inner.append(payload)

        let nonce = try Self.buildRFC9605Nonce(salt: mat.salt, counter: ctr)
        let sealed = try AES.GCM.seal(inner, using: mat.key, nonce: nonce, authenticating: header)
        // Strict RFC 9605 wire output: Header || Ciphertext || 16B Tag (ZERO plaintext nonce on wire!)
        var out = Data(capacity: header.count + sealed.ciphertext.count + 16)
        out.append(header)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    public func open(packet: Data) throws -> (kind: MediaKind, kid: UInt32, counter: UInt64, payload: Data) {
        let (kid, ctr, headerLen) = try Self.decodeRFC9605Header(packet)
        if let requiredPeerKid, kid != requiredPeerKid { throw AurumSFrameError.unknownKeyId(kid) }
        // Minimum: headerLen + 1B inner mediaKind + 16B GCM tag
        guard packet.count >= headerLen + 17 else { throw AurumSFrameError.frameTooShort }

        let header = packet.subdata(in: 0..<headerLen)
        let tagStart = packet.count - 16
        let ciphertext = packet.subdata(in: headerLen..<tagStart)
        let tag = packet.subdata(in: tagStart..<packet.count)

        lock.lock()
        if revoked {
            lock.unlock()
            throw AurumSFrameError.sessionRevoked
        }
        guard let mat = keys[kid] else {
            lock.unlock()
            throw AurumSFrameError.unknownKeyId(kid)
        }
        let highest = highestRecvCounterByKid[kid] ?? 0
        let window = seenWindowByKid[kid] ?? 0
        if ctr == 0 {
            lock.unlock()
            throw AurumSFrameError.replayDetected(ctr)
        }
        if ctr <= highest {
            let diff = highest - ctr
            if diff >= 64 || ((window >> diff) & 1) != 0 {
                lock.unlock()
                throw AurumSFrameError.replayDetected(ctr)
            }
        }
        lock.unlock()

        let nonce = try Self.buildRFC9605Nonce(salt: mat.salt, counter: ctr)
        let box: AES.GCM.SealedBox
        do {
            box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        } catch {
            throw AurumSFrameError.authenticationFailed
        }

        let inner: Data
        do {
            inner = try AES.GCM.open(box, using: mat.key, authenticating: header)
        } catch {
            throw AurumSFrameError.authenticationFailed
        }
        guard let kindByte = inner.first, let kind = MediaKind(rawValue: kindByte) else {
            throw AurumSFrameError.badMagic
        }
        let payload = inner.dropFirst()

        // Commit counter to replay window ONLY after AEAD authentication succeeds
        lock.lock()
        let curHigh = highestRecvCounterByKid[kid] ?? 0
        var curWin = seenWindowByKid[kid] ?? 0
        if ctr > curHigh {
            let shift = ctr - curHigh
            curWin = shift >= 64 ? 1 : ((curWin << shift) | 1)
            highestRecvCounterByKid[kid] = ctr
        } else {
            let diff = curHigh - ctr
            if diff < 64 { curWin |= (1 << diff) }
        }
        seenWindowByKid[kid] = curWin
        lock.unlock()

        return (kind, UInt32(truncatingIfNeeded: kid), ctr, Data(payload))
    }
}

// MARK: - Real Bidirectional 1:1 UDP Media Transport (Network.framework + SFrame E2EE)

/// Real bidirectional UDP transport for 1:1 SFrame-encrypted H.264 video & PCM16 voice frames.
/// Automatically fragments SFrame ciphertexts into <= 1200-byte MTU chunks (`SFRG` header)
/// so HD H.264 keyframes traverse macOS/iOS/LAN UDP sockets without `EMSGSIZE`.
public final class AurumLiveMediaTransport: @unchecked Sendable {
    private static let maxChunkPayload = 1200

    private let queue = DispatchQueue(label: "com.veltrix.aurum.media.udp", qos: .userInteractive)
    private var cipher: AurumSFrameCipher
    private let stateLock = NSLock()
    private var listener: NWListener?
    let path = MediaPath()
    private var nextFrameId: UInt32 = 1
    private var reassembly: [UInt32: (total: Int, chunks: [Int: Data])] = [:]
    public private(set) var listeningPort: UInt16 = 0

    /// Optional wire-tap observer exposing exact encrypted UDP datagrams sent/received (for E2EE verification).
    public var onRawDatagramObserved: ((Data) -> Void)?
    public var onDecryptedFrame: ((AurumSFrameCipher.MediaKind, Data, UInt32, UInt64) -> Void)?

    public init(cipher: AurumSFrameCipher) {
        self.cipher = cipher
    }

    /// Switch to a new per-call key. In-flight v1 frames fail closed instead of decrypting.
    public func installCipher(_ next: AurumSFrameCipher) {
        stateLock.lock()
        cipher = next
        stateLock.unlock()
    }

    deinit { stop() }

    public func startListening(port: UInt16 = 0) async throws -> UInt16 {
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: params, on: nwPort)
        self.listener = listener

        return try await withCheckedThrowingContinuation { cont in
            final class Once: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func fire(_ body: () -> Void) {
                    lock.lock()
                    defer { lock.unlock() }
                    if !done { done = true; body() }
                }
            }
            let once = Once()
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { once.fire { cont.resume(throwing: CancellationError()) }; return }
                switch state {
                case .ready:
                    let actual = listener.port?.rawValue ?? 0
                    self.listeningPort = actual
                    once.fire { cont.resume(returning: actual) }
                case .failed(let err):
                    once.fire { cont.resume(throwing: err) }
                case .cancelled:
                    once.fire { cont.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.acceptInbound(conn)
            }
            listener.start(queue: queue)
            queue.asyncAfter(deadline:.now() + 3) {
                once.fire { listener.cancel(); cont.resume(throwing: URLError(.timedOut)) }
            }
        }
    }

    private func acceptInbound(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveLoop(on: conn)
    }

    private func handleInboundDatagram(_ data: Data) {
        onRawDatagramObserved?(data)
        // Reassemble `SFRG` MTU fragments: [4B "SFRG"][4B frameId][2B idx][2B total][slice]
        if data.count >= 12, data.starts(with: "SFRG".utf8) {
            let frameId = data.subdata(in: 4..<8).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
            let idx = Int(data.subdata(in: 8..<10).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).bigEndian })
            let total = Int(data.subdata(in: 10..<12).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).bigEndian })
            guard total > 0, total <= 128, idx < total else { return }
            let slice = data.subdata(in: 12..<data.count)
            guard slice.count <= Self.maxChunkPayload else { return }

            var completePacket: Data?
            stateLock.lock()
            var entry = reassembly[frameId] ?? (total: total, chunks: [:])
            if entry.total != total {
                stateLock.unlock()
                return
            }
            entry.chunks[idx] = slice
            if entry.chunks.count == entry.total {
                var full = Data()
                for i in 0..<entry.total {
                    if let part = entry.chunks[i] { full.append(part) }
                }
                reassembly.removeValue(forKey: frameId)
                completePacket = full
            } else {
                if reassembly.count >= 32 { reassembly.removeAll() }
                reassembly[frameId] = entry
            }
            stateLock.unlock()

            if let packet = completePacket, let opened = try? (stateLock.withLock { cipher }).open(packet: packet) {
                onDecryptedFrame?(opened.kind, opened.payload, opened.kid, opened.counter)
            }
        } else if let opened = try? (stateLock.withLock { cipher }).open(packet: data) {
            onDecryptedFrame?(opened.kind, opened.payload, opened.kid, opened.counter)
        }
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.handleInboundDatagram(data)
            }
            if error == nil {
                self.receiveLoop(on: conn)
            }
        }
    }

    public func connect(host: String, port: UInt16) async throws {
        try await path.connect(host: host, port: port)
    }

    public func sendEncryptedFrame(payload: Data, kind: AurumSFrameCipher.MediaKind) async throws -> Data {
        guard let conn = path.current else { throw URLError(.notConnectedToInternet) }
        let sealed = try stateLock.withLock { cipher }.seal(payload: payload, kind: kind)

        let frameId = stateLock.withLock {
            defer { nextFrameId &+= 1 }
            return nextFrameId
        }

        let chunkSize = Self.maxChunkPayload
        let totalChunks = max(1, (sealed.count + chunkSize - 1) / chunkSize)
        guard totalChunks <= 128 else { throw URLError(.dataLengthExceedsMaximum) }

        for idx in 0..<totalChunks {
            let start = idx * chunkSize
            let end = min(sealed.count, start + chunkSize)
            var datagram = Data(capacity: 12 + (end - start))
            datagram.append(contentsOf: "SFRG".utf8)
            var beFid = frameId.bigEndian
            var beIdx = UInt16(idx).bigEndian
            var beTot = UInt16(totalChunks).bigEndian
            withUnsafeBytes(of: &beFid) { datagram.append(contentsOf: $0) }
            withUnsafeBytes(of: &beIdx) { datagram.append(contentsOf: $0) }
            withUnsafeBytes(of: &beTot) { datagram.append(contentsOf: $0) }
            datagram.append(sealed.subdata(in: start..<end))

            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                conn.send(content: datagram, completion: .contentProcessed { err in
                    if let err {
                        if case .posix(.EMSGSIZE) = err { /* payload failure, keep the path */ }
                        else { self.path.sendFailed(conn, error: err) }
                        cont.resume(throwing: err)
                    } else { cont.resume() }
                })
            }
        }
        return sealed
    }

    public func stop() {
        path.stop()
        listener?.cancel()
        listener = nil
    }
}

/// Hardware H.264 real-time video decoder extracted from V-Lens (`LiveVideoCodec.swift`).
public final class AurumH264Decoder {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameterSets = Data()

    public init() {}

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    public func reset() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        parameterSets = Data()
    }

    public func decode(_ packet: Data) -> CVPixelBuffer? {
        guard packet.count > 12, packet.count <= 12_000_000, packet.starts(with: "SLV1".utf8) else { return nil }
        return packet.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> CVPixelBuffer? in
            let bytes = raw.bindMemory(to: UInt8.self)
            var offset = 4
            var pointers: [UnsafePointer<UInt8>] = []
            var lengths: [Int] = []
            for nalType: UInt8 in [7, 8] {
                guard offset + 2 <= bytes.count else { return nil }
                let length = Int(bytes[offset]) * 256 + Int(bytes[offset + 1])
                offset += 2
                guard length > 0, offset + length < bytes.count, (bytes[offset] & 31) == nalType else { return nil }
                pointers.append(bytes.baseAddress!.advanced(by: offset))
                lengths.append(length)
                offset += length
            }
            let parameters = Data(bytes[4..<offset])
            if session == nil || parameters != parameterSets {
                var description: CMVideoFormatDescription?
                guard CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: lengths,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description
                ) == noErr, let description else { return nil }
                let size = CMVideoFormatDescriptionGetDimensions(description)
                guard size.width > 0, size.height > 0, max(size.width, size.height) <= 4096 else { return nil }
                if let session { VTDecompressionSessionInvalidate(session) }
                session = nil
                let attrs: [CFString: Any] = [
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                ]
                guard VTDecompressionSessionCreate(
                    allocator: nil,
                    formatDescription: description,
                    decoderSpecification: nil,
                    imageBufferAttributes: attrs as CFDictionary,
                    outputCallback: nil,
                    decompressionSessionOut: &session
                ) == noErr else { return nil }
                if let session {
                    _ = VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
                }
                format = description
                parameterSets = parameters
            }
            guard let session, let format else { return nil }
            let length = raw.count - offset
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: nil,
                memoryBlock: nil,
                blockLength: length,
                blockAllocator: nil,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: length,
                flags: 0,
                blockBufferOut: &block
            ) == noErr, let block,
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!.advanced(by: offset),
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: length
            ) == noErr else { return nil }
            var sample: CMSampleBuffer?
            var sampleSize = length
            guard CMSampleBufferCreateReady(
                allocator: nil,
                dataBuffer: block,
                formatDescription: format,
                sampleCount: 1,
                sampleTimingEntryCount: 0,
                sampleTimingArray: nil,
                sampleSizeEntryCount: 1,
                sampleSizeArray: &sampleSize,
                sampleBufferOut: &sample
            ) == noErr, let sample else { return nil }
            var decoded: CVPixelBuffer?
            let status = VTDecompressionSessionDecodeFrame(
                session,
                sampleBuffer: sample,
                flags: [],
                infoFlagsOut: nil
            ) { status, _, pixels, _, _ in
                if status == noErr { decoded = pixels }
            }
            return status == noErr ? decoded : nil
        }
    }

    public func makeCGImage(from pixels: CVPixelBuffer) -> CGImage? {
        var img: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &img) == noErr else { return nil }
        return img
    }
}
