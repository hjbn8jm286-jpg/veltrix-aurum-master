import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Hardware H.264 real-time encoder (Mac `AurumH264Encoder` parity) — SLV1 SPS/PPS in-band envelope.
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
                _ = VTSessionSetProperty(
                    candidate,
                    key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                    value: max(1, framesPerSecond / 2) as CFNumber
                )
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
