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

// MARK: - Ed25519 Peer-Authenticated Bidirectional Media Key Agreement + 1:1 Call State Machine

public struct AurumMediaKeyOffer: Sendable, Codable {
    public let domainId: String
    public let senderVid: String
    public let ephemeralX25519B64: String
    public let ed25519SignatureB64: String
    public let txKid: UInt32
}

public enum AurumAuthenticatedMediaKeyAgreement {
    /// Creates an Ed25519-signed X25519 ephemeral offer bound to the AURUM private domain ID.
    public static func createOffer(
        domainId: String,
        senderVid: String,
        identityKey: Curve25519.Signing.PrivateKey,
        txKid: UInt32
    ) throws -> (ephemeralPrivate: Curve25519.KeyAgreement.PrivateKey, offer: AurumMediaKeyOffer) {
        let eph = Curve25519.KeyAgreement.PrivateKey()
        let ephPubB64 = eph.publicKey.rawRepresentation.base64EncodedString()
        let transcript = Data("AURUM-RFC9605-CALL|\(domainId)|\(senderVid)|\(txKid)|\(ephPubB64)".utf8)
        let sig = try identityKey.signature(for: transcript)
        let offer = AurumMediaKeyOffer(
            domainId: domainId,
            senderVid: senderVid,
            ephemeralX25519B64: ephPubB64,
            ed25519SignatureB64: sig.base64EncodedString(),
            txKid: txKid
        )
        return (eph, offer)
    }

    /// Verifies peer's Ed25519 signature over the domain-bound offer and derives separated TX/RX SFrame base secrets.
    public static func verifyAndDeriveBidirectionalKeys(
        domainId: String,
        localVid: String,
        localEphemeral: Curve25519.KeyAgreement.PrivateKey,
        peerOffer: AurumMediaKeyOffer,
        peerIdentityPublicKey: Curve25519.Signing.PublicKey
    ) throws -> (txSecret: Data, rxSecret: Data) {
        guard peerOffer.domainId == domainId else { throw AurumSFrameError.peerSignatureInvalid }
        guard let sig = Data(base64Encoded: peerOffer.ed25519SignatureB64),
              let peerEphRaw = Data(base64Encoded: peerOffer.ephemeralX25519B64) else {
            throw AurumSFrameError.peerSignatureInvalid
        }
        let transcript = Data("AURUM-RFC9605-CALL|\(domainId)|\(peerOffer.senderVid)|\(peerOffer.txKid)|\(peerOffer.ephemeralX25519B64)".utf8)
        guard peerIdentityPublicKey.isValidSignature(sig, for: transcript) else {
            throw AurumSFrameError.peerSignatureInvalid
        }
        let peerEph = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerEphRaw)
        let shared = try localEphemeral.sharedSecretFromKeyAgreement(with: peerEph)
        // Strict directional separation: A->B and B->A derive independent 32B base secrets
        let txInfo = Data("AURUM-SFRAME-DIR|\(domainId)|\(localVid)->\(peerOffer.senderVid)".utf8)
        let rxInfo = Data("AURUM-SFRAME-DIR|\(domainId)|\(peerOffer.senderVid)->\(localVid)".utf8)
        let txKey = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(domainId.utf8), sharedInfo: txInfo, outputByteCount: 32)
        let rxKey = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(domainId.utf8), sharedInfo: rxInfo, outputByteCount: 32)
        return (txKey.withUnsafeBytes { Data($0) }, rxKey.withUnsafeBytes { Data($0) })
    }
}

public enum AurumCallState: String, Sendable, Equatable {
    case idle
    case ringingOut
    case ringingIn
    case active
    case reconnecting
    case ended
    case rejected
    case revoked
}

public final class AurumPrivateCallStateMachine: @unchecked Sendable {
    private let lock = NSLock()
    public let policy = AurumMediaCallPolicy()
    public private(set) var state: AurumCallState = .idle
    public private(set) var isMuted: Bool = false
    public private(set) var isCameraEnabled: Bool = true
    public private(set) var activeCameraPosition: String = "front"
    public private(set) var activeAudioRoute: String = "system-default"
    public private(set) var peerVid: String?

    public init() {}

    public func startOutgoingCall(to peerVid: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == .idle || state == .ended || state == .rejected else { return false }
        self.peerVid = peerVid
        self.state = .ringingOut
        return true
    }

    public func receiveIncomingCall(from peerVid: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == .idle || state == .ended || state == .rejected else { return false }
        self.peerVid = peerVid
        self.state = .ringingIn
        return true
    }

    public func acceptCall() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == .ringingIn || state == .ringingOut else { return false }
        state = .active
        return true
    }

    public func rejectCall() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == .ringingIn || state == .ringingOut else { return false }
        state = .rejected
        return true
    }

    public func toggleMute(_ muted: Bool) { lock.lock(); isMuted = muted; lock.unlock() }
    public func toggleCamera(_ enabled: Bool) { lock.lock(); isCameraEnabled = enabled; lock.unlock() }
    public func switchCamera() -> String {
        lock.lock(); defer { lock.unlock() }
        activeCameraPosition = (activeCameraPosition == "front") ? "back" : "front"
        return activeCameraPosition
    }
    public func selectAudioRoute(_ route: String) { lock.lock(); activeAudioRoute = route; lock.unlock() }

    public func beginNetworkRecovery() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == .active else { return false }
        state = .reconnecting
        return true
    }

    public func completeNetworkRecovery() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == .reconnecting else { return false }
        state = .active
        return true
    }

    public func hangup() { lock.lock(); state = .ended; lock.unlock() }
    public func revokeSession() { lock.lock(); state = .revoked; lock.unlock() }
}

// MARK: - V-Lens Hardware VideoToolbox H.264 Codec & Voice Noise Filter

/// Hardware H.264 real-time video encoder extracted from V-Lens (`LiveVideoCodec.swift`).
/// Encapsulates inline SPS/PPS parameter sets in `SLV1` frames so orientation or camera changes
/// decode seamlessly without out-of-band renegotiation.
public final class AurumH264Encoder {
    private var session: VTCompressionSession?
    private var dimensions = (0, 0)
    private var configuredFPS = 0
    private var configuredLimit: Int?

    public init() {}

    deinit { reset() }

    public func reset() {
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
        dimensions = (0, 0)
        configuredFPS = 0
    }

    public func encode(_ pixels: CVPixelBuffer, time: CMTime, framesPerSecond: Int = 30, bitRateLimit: Int? = nil, forceKeyFrame: Bool = false) -> Data? {
        let size = (CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels))
        // Avoid tearing down the reference chain on every AIMD bitrate update.
        if let session, dimensions == size, configuredFPS == framesPerSecond,
           configuredLimit != nil, let limit = bitRateLimit, limit != configuredLimit,
           limit > 0, limit <= 1_600_000,
           VTSessionSetProperty(session, key:kVTCompressionPropertyKey_AverageBitRate,
                                value:limit as CFNumber) == noErr {
            configuredLimit = limit
        }
        if session == nil || dimensions != size || configuredFPS != framesPerSecond || configuredLimit != bitRateLimit {
            reset()
            var created: VTCompressionSession?
            let baseRate = min(32_000_000, max(1_500_000, size.0 * size.1 * (framesPerSecond > 30 ? 8 : 6)))
            let nominal = framesPerSecond < 8 ? max(250_000, baseRate * max(1, framesPerSecond) / 8) : baseRate
            let rate = min(nominal,bitRateLimit ?? nominal)
            for lowLatency in (bitRateLimit == nil ? [true, false] : [false]) {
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
                    configuredLimit = bitRateLimit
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
            frameProperties: forceKeyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame:true] as CFDictionary : nil,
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
