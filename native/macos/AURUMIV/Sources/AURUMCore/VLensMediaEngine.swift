import AVFoundation
import CoreGraphics
import CoreMedia
import CryptoKit
import Foundation
import Network
import VideoToolbox

/// Strict 1:1 private media policy extracted & hardened from V-Lens / ScreenLens native media core.
/// - Strictly 1:1 bound pair only (no multi-party room).
/// - AI attendees, default listening, default recording, and auto-transcription are hard-disabled.
/// - Honest SFrame E2EE status:
///   - `sframeCipherImplemented = true`: RFC 9605-style per-frame AES-256-GCM + HKDF-SHA256 + replay-window
///     protection is implemented and verified over real bidirectional UDP sockets.
///   - `sframeE2EEVerified = false`: remains `false` until independent third-party audit & physical dual-device
///     field test are completed.
public struct AurumMediaCallPolicy: Sendable, Equatable {
    public let maxParticipants: Int = 2
    public let aiListeningAllowed: Bool = false
    public let aiRecordingAllowed: Bool = false
    public let aiTranscriptionAllowed: Bool = false
    public let defaultRecordingEnabled: Bool = false
    public let sframeCipherImplemented: Bool = true
    public let sframeE2EEVerified: Bool = false
    public let transportSecurityNote: String = "SFrame AES-256-GCM per-frame media encryption implemented over UDP/WebRTC transport (independent audit & physical dual-device verification pending)"

    public init() {}
}

// MARK: - RFC 9605-style SFrame Per-Frame Media E2EE (AES-256-GCM + HKDF-SHA256 + Replay Protection)

public enum AurumSFrameError: Error, LocalizedError, Equatable {
    case frameTooShort
    case badMagic
    case unknownKeyId(UInt32)
    case replayDetected(UInt64)
    case authenticationFailed

    public var errorDescription: String? {
        switch self {
        case .frameTooShort: return "SFrame packet truncated"
        case .badMagic: return "Invalid SFrame magic header"
        case .unknownKeyId(let kid): return "Unknown SFrame key ID \(kid)"
        case .replayDetected(let ctr): return "SFrame replay or out-of-window counter \(ctr)"
        case .authenticationFailed: return "SFrame AES-256-GCM authentication failed (tampered media frame)"
        }
    }
}

/// Wire layout (big-endian):
/// `[4B "SFM1"][1B mediaKind (1=video, 2=audio)][4B kid][8B counter][12B nonce][ciphertext][16B GCM tag]`
/// Header (17 bytes: magic + mediaKind + kid + counter) is authenticated as AAD.
public final class AurumSFrameCipher: @unchecked Sendable {
    public enum MediaKind: UInt8, Sendable {
        case videoH264 = 1
        case audioPCM16 = 2
    }

    private struct DerivedKeyMaterial {
        let key: SymmetricKey
        let salt: Data // 12-byte base salt XORed with 8-byte counter
    }

    private let lock = NSLock()
    private var activeKid: UInt32
    private var keys: [UInt32: DerivedKeyMaterial] = [:]
    private var sendCounter: UInt64 = 1
    private var highestRecvCounterByKid: [UInt32: UInt64] = [:]
    private var seenWindowByKid: [UInt32: UInt64] = [:] // 64-frame sliding replay bitmap

    public init(masterSecret: Data, initialKid: UInt32 = 1) {
        self.activeKid = initialKid
        self.keys[initialKid] = Self.derive(masterSecret: masterSecret, kid: initialKid)
    }

    private static func derive(masterSecret: Data, kid: UInt32) -> DerivedKeyMaterial {
        let ikm = SymmetricKey(data: masterSecret)
        var infoKey = Data("AURUM-SFRAME-V1-KEY|".utf8)
        var beKid = kid.bigEndian
        withUnsafeBytes(of: &beKid) { infoKey.append(contentsOf: $0) }
        let symKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data("AURUM-SFRAME-SALT".utf8),
            info: infoKey,
            outputByteCount: 32
        )

        var infoSalt = Data("AURUM-SFRAME-V1-SALT|".utf8)
        withUnsafeBytes(of: &beKid) { infoSalt.append(contentsOf: $0) }
        let saltKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data("AURUM-SFRAME-SALT".utf8),
            info: infoSalt,
            outputByteCount: 12
        )
        let saltData = saltKey.withUnsafeBytes { Data($0) }
        return DerivedKeyMaterial(key: symKey, salt: saltData)
    }

    /// Ratchets/rotates the active media key while retaining the previous key for in-flight frames.
    public func rotateKey(newMasterSecret: Data, newKid: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        keys[newKid] = Self.derive(masterSecret: newMasterSecret, kid: newKid)
        activeKid = newKid
        sendCounter = 1
    }

    public func installPeerKey(masterSecret: Data, kid: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        keys[kid] = Self.derive(masterSecret: masterSecret, kid: kid)
    }

    private static func buildNonce(salt: Data, counter: UInt64) throws -> AES.GCM.Nonce {
        var nonceBytes = [UInt8](salt)
        var beCtr = counter.bigEndian
        withUnsafeBytes(of: &beCtr) { raw in
            for i in 0..<8 {
                nonceBytes[4 + i] ^= raw[i]
            }
        }
        return try AES.GCM.Nonce(data: nonceBytes)
    }

    public func seal(payload: Data, kind: MediaKind) throws -> Data {
        lock.lock()
        let kid = activeKid
        guard let mat = keys[kid] else {
            lock.unlock()
            throw AurumSFrameError.unknownKeyId(kid)
        }
        let ctr = sendCounter
        sendCounter += 1
        lock.unlock()

        var header = Data(capacity: 17)
        header.append(contentsOf: "SFM1".utf8)
        header.append(kind.rawValue)
        var beKid = kid.bigEndian
        withUnsafeBytes(of: &beKid) { header.append(contentsOf: $0) }
        var beCtr = ctr.bigEndian
        withUnsafeBytes(of: &beCtr) { header.append(contentsOf: $0) }

        let nonce = try Self.buildNonce(salt: mat.salt, counter: ctr)
        let sealed = try AES.GCM.seal(payload, using: mat.key, nonce: nonce, authenticating: header)
        var out = Data(capacity: 17 + 12 + sealed.ciphertext.count + 16)
        out.append(header)
        out.append(contentsOf: nonce)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    public func open(packet: Data) throws -> (kind: MediaKind, kid: UInt32, counter: UInt64, payload: Data) {
        // Minimum: 17 header + 12 nonce + 16 tag = 45 bytes
        guard packet.count >= 45 else { throw AurumSFrameError.frameTooShort }
        guard packet.starts(with: "SFM1".utf8) else { throw AurumSFrameError.badMagic }
        guard let kind = MediaKind(rawValue: packet[4]) else { throw AurumSFrameError.badMagic }

        let kid: UInt32 = packet.subdata(in: 5..<9).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        let ctr: UInt64 = packet.subdata(in: 9..<17).withUnsafeBytes { $0.load(as: UInt64.self).bigEndian }
        let header = packet.subdata(in: 0..<17)
        let nonceData = packet.subdata(in: 17..<29)
        let tagStart = packet.count - 16
        let ciphertext = packet.subdata(in: 29..<tagStart)
        let tag = packet.subdata(in: tagStart..<packet.count)

        lock.lock()
        guard let mat = keys[kid] else {
            lock.unlock()
            throw AurumSFrameError.unknownKeyId(kid)
        }
        // Check sliding 64-frame replay window BEFORE decrypting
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

        let box: AES.GCM.SealedBox
        do {
            let nonce = try AES.GCM.Nonce(data: nonceData)
            box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        } catch {
            throw AurumSFrameError.authenticationFailed
        }

        let plaintext: Data
        do {
            plaintext = try AES.GCM.open(box, using: mat.key, authenticating: header)
        } catch {
            throw AurumSFrameError.authenticationFailed
        }

        // Commit counter to replay window only after AEAD authentication succeeds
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

        return (kind, kid, ctr, plaintext)
    }
}

// MARK: - Real Bidirectional 1:1 UDP Media Transport (Network.framework + SFrame E2EE)

/// Real bidirectional UDP transport for 1:1 SFrame-encrypted H.264 video & PCM16 voice frames.
/// Automatically fragments SFrame ciphertexts into <= 1200-byte MTU chunks (`SFRG` header)
/// so HD H.264 keyframes traverse macOS/iOS/LAN UDP sockets without `EMSGSIZE`.
public final class AurumLiveMediaTransport: @unchecked Sendable {
    private static let maxChunkPayload = 1200

    private let queue = DispatchQueue(label: "com.veltrix.aurum.media.udp", qos: .userInteractive)
    private let cipher: AurumSFrameCipher
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var outbound: NWConnection?
    private var nextFrameId: UInt32 = 1
    private var reassembly: [UInt32: (total: Int, chunks: [Int: Data])] = [:]
    public private(set) var listeningPort: UInt16 = 0

    /// Optional wire-tap observer exposing exact encrypted UDP datagrams sent/received (for E2EE verification).
    public var onRawDatagramObserved: ((Data) -> Void)?
    public var onDecryptedFrame: ((AurumSFrameCipher.MediaKind, Data, UInt32, UInt64) -> Void)?

    public init(cipher: AurumSFrameCipher) {
        self.cipher = cipher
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
                guard let self else { return }
                switch state {
                case .ready:
                    let actual = listener.port?.rawValue ?? 0
                    self.listeningPort = actual
                    once.fire { cont.resume(returning: actual) }
                case .failed(let err):
                    once.fire { cont.resume(throwing: err) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.acceptInbound(conn)
            }
            listener.start(queue: queue)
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
            let frameId = data.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
            let idx = Int(data.subdata(in: 8..<10).withUnsafeBytes { $0.load(as: UInt16.self).bigEndian })
            let total = Int(data.subdata(in: 10..<12).withUnsafeBytes { $0.load(as: UInt16.self).bigEndian })
            guard total > 0, total <= 512, idx < total else { return }
            let slice = data.subdata(in: 12..<data.count)

            var completePacket: Data?
            stateLock.lock()
            var entry = reassembly[frameId] ?? (total: total, chunks: [:])
            entry.chunks[idx] = slice
            if entry.chunks.count == entry.total {
                var full = Data()
                for i in 0..<entry.total {
                    if let part = entry.chunks[i] { full.append(part) }
                }
                reassembly.removeValue(forKey: frameId)
                completePacket = full
            } else {
                if reassembly.count > 64 { reassembly.removeAll() }
                reassembly[frameId] = entry
            }
            stateLock.unlock()

            if let packet = completePacket, let opened = try? cipher.open(packet: packet) {
                onDecryptedFrame?(opened.kind, opened.payload, opened.kid, opened.counter)
            }
        } else if let opened = try? cipher.open(packet: data) {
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
        let nwHost = NWEndpoint.Host(host)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw URLError(.badURL)
        }
        let conn = NWConnection(host: nwHost, port: nwPort, using: .udp)
        self.outbound = conn
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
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
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.fire { cont.resume() }
                case .failed(let err):
                    once.fire { cont.resume(throwing: err) }
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    public func sendEncryptedFrame(payload: Data, kind: AurumSFrameCipher.MediaKind) async throws -> Data {
        guard let conn = outbound else { throw URLError(.notConnectedToInternet) }
        let sealed = try cipher.seal(payload: payload, kind: kind)

        stateLock.lock()
        let frameId = nextFrameId
        nextFrameId &+= 1
        stateLock.unlock()

        let chunkSize = Self.maxChunkPayload
        let totalChunks = max(1, (sealed.count + chunkSize - 1) / chunkSize)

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
                    if let err { cont.resume(throwing: err) }
                    else { cont.resume() }
                })
            }
        }
        return sealed
    }

    public func stop() {
        outbound?.cancel()
        outbound = nil
        listener?.cancel()
        listener = nil
    }
}

// MARK: - V-Lens Hardware VideoToolbox H.264 Codec & Voice Noise Filter

/// Hardware H.264 real-time video encoder extracted from V-Lens (`LiveVideoCodec.swift`).
/// Encapsulates inline SPS/PPS parameter sets in `SLV1` frames so orientation or camera changes
/// decode seamlessly without out-of-band renegotiation.
public final class AurumH264Encoder {
    private var session: VTCompressionSession?
    private var dimensions = (0, 0)
    private var configuredFPS = 0

    public init() {}

    deinit { reset() }

    public func reset() {
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
        dimensions = (0, 0)
        configuredFPS = 0
    }

    public func encode(_ pixels: CVPixelBuffer, time: CMTime, framesPerSecond: Int = 30) -> Data? {
        let size = (CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels))
        if session == nil || dimensions != size || configuredFPS != framesPerSecond {
            reset()
            var created: VTCompressionSession?
            let rate = min(32_000_000, max(1_500_000, size.0 * size.1 * (framesPerSecond > 30 ? 8 : 6)))
            for lowLatency in [true, false] {
                let spec: [CFString: Any]? = lowLatency
                    ? [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
                    : nil
                guard VTCompressionSessionCreate(
                    allocator: nil,
                    width: Int32(size.0),
                    height: Int32(size.1),
                    codecType: kCMVideoCodecType_H264,
                    encoderSpecification: spec as CFDictionary?,
                    imageBufferAttributes: nil,
                    compressedDataAllocator: nil,
                    outputCallback: nil,
                    refcon: nil,
                    compressionSessionOut: &created
                ) == noErr, let candidate = created else { continue }
                let props: [CFString: Any] = [
                    kVTCompressionPropertyKey_RealTime: true,
                    kVTCompressionPropertyKey_AllowFrameReordering: false,
                    kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
                    kVTCompressionPropertyKey_ExpectedFrameRate: framesPerSecond,
                    kVTCompressionPropertyKey_AverageBitRate: rate,
                ]
                _ = VTSessionSetProperty(candidate, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
                _ = VTSessionSetProperty(candidate, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: max(1, framesPerSecond / 2) as CFNumber)
                if VTSessionSetProperties(candidate, propertyDictionary: props as CFDictionary) == noErr,
                   VTCompressionSessionPrepareToEncodeFrames(candidate) == noErr {
                    session = candidate
                    dimensions = size
                    configuredFPS = framesPerSecond
                    break
                }
                VTCompressionSessionInvalidate(candidate)
            }
        }
        guard let session else { return nil }
        var packet: Data?
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixels,
            presentationTimeStamp: time,
            duration: .invalid,
            frameProperties: nil,
            infoFlagsOut: nil
        ) { status, _, sample in
            guard status == noErr,
                  let sample,
                  let format = sample.formatDescription,
                  let block = sample.dataBuffer,
                  block.dataLength > 0,
                  block.dataLength < 11_900_000 else { return }
            var data = Data()
            data.reserveCapacity(block.dataLength + 128)
            data.append(contentsOf: "SLV1".utf8)
            for index in 0..<2 {
                var bytes: UnsafePointer<UInt8>?
                var length = 0
                var header: Int32 = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &bytes,
                    parameterSetSizeOut: &length,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: &header
                ) == noErr, header == 4, let bytes, (1...65535).contains(length) else { return }
                data.append(UInt8(length >> 8))
                data.append(UInt8(length & 255))
                data.append(bytes, count: length)
            }
            let offset = data.count
            data.count += block.dataLength
            let copied = data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                CMBlockBufferCopyDataBytes(
                    block,
                    atOffset: 0,
                    dataLength: block.dataLength,
                    destination: raw.baseAddress!.advanced(by: offset)
                )
            }
            if copied == noErr { packet = data }
        }
        guard status == noErr,
              VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: time) == noErr else {
            return nil
        }
        return packet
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

/// Conservative 80Hz speech high-pass + smoothed noise gate extracted from V-Lens (`VoiceNoiseFilter.swift`).
/// Pure DSP signal cleanup; zero AI voice profiling, zero transcription, zero recording.
public final class AurumVoiceNoiseFilter {
    private var previousInput = 0.0
    private var previousOutput = 0.0
    private var gain = 1.0

    public init() {}

    public func processPCM16(_ samples: inout [Int16], sampleRate: Double = 48_000) {
        guard !samples.isEmpty, sampleRate > 0 else { return }
        let coefficient = exp(-2.0 * Double.pi * 80.0 / sampleRate)
        let rms = sqrt(samples.reduce(0.0) { $0 + pow(Double($1) / 32768.0, 2.0) } / Double(samples.count))
        let target = rms < 0.004 ? 0.15 : 1.0
        for idx in samples.indices {
            let input = Double(samples[idx]) / 32768.0
            let highpass = coefficient * (previousOutput + input - previousInput)
            previousInput = input
            previousOutput = highpass
            gain += (target - gain) * (target > gain ? 0.01 : 0.002)
            samples[idx] = Int16(max(-32768.0, min(32767.0, highpass * gain * 32768.0)))
        }
    }
}
