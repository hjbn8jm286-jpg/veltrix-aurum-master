import AVFoundation

/// Converts a single authenticated 20 ms voice block. Never touches keys.
final class CallOpus {
    private let pcm: AVAudioFormat
    private let opus: AVAudioFormat
    private let encoder: AVAudioConverter
    private let decoder: AVAudioConverter
    private static let prefix = Data("AUR-OP1:".utf8)
    init?() {
        guard let pcm = AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:16000,channels:1,interleaved:true),
              let opus = AVAudioFormat(settings:[AVFormatIDKey:kAudioFormatOpus,AVSampleRateKey:16000,
                  AVNumberOfChannelsKey:1,AVEncoderBitRateKey:24000]),
              let encoder = AVAudioConverter(from:pcm,to:opus),
              let decoder = AVAudioConverter(from:opus,to:pcm) else {return nil}
        self.pcm=pcm; self.opus=opus
        self.encoder=encoder; self.decoder=decoder
        encoder.primeMethod = .none
        decoder.primeMethod = .none
        encoder.bitRate = 24000
    }
    private func convert(_ input:AVAudioBuffer, _ output:AVAudioBuffer, _ converter:AVAudioConverter) -> Bool {
        var supplied = false
        var error:NSError?
        let status = converter.convert(to:output,error:&error) { _,state in
            if supplied { state.pointee = .noDataNow;return nil }
            supplied=true;state.pointee = .haveData;return input
        }
        return error == nil && status != .error
    }
    func encode(_ data:Data) -> Data? {
        guard data.count==640, let input=AVAudioPCMBuffer(pcmFormat:pcm,frameCapacity:320),
              let samples=input.int16ChannelData?[0] else {return nil}
        input.frameLength=320
        data.copyBytes(to:UnsafeMutableRawBufferPointer(start:samples,count:640))
        let frame=AVAudioCompressedBuffer(format:opus,packetCapacity:1,maximumPacketSize:1500)
        guard convert(input,frame,encoder),frame.packetCount==1,frame.byteLength>0,frame.byteLength<600 else {return nil}
        return Self.prefix + Data(bytes:frame.data,count:Int(frame.byteLength))
    }
    func decode(_ data:Data) -> Data? {
        guard data.count>Self.prefix.count,data.count<620,data.starts(with:Self.prefix),
              let output=AVAudioPCMBuffer(pcmFormat:pcm,frameCapacity:320) else {return nil}
        let packet=data.dropFirst(Self.prefix.count)
        let frame=AVAudioCompressedBuffer(format:opus,packetCapacity:1,maximumPacketSize:1500)
        packet.copyBytes(to:UnsafeMutableRawBufferPointer(start:frame.data,count:packet.count))
        frame.packetCount=1;frame.byteLength=UInt32(packet.count)
        frame.packetDescriptions?[0]=AudioStreamPacketDescription(mStartOffset:0,mVariableFramesInPacket:320,mDataByteSize:frame.byteLength)
        guard convert(frame,output,decoder),output.frameLength==320,let ptr=output.int16ChannelData?[0] else {return nil}
        return Data(bytes:ptr,count:640)
    }
}
