import Foundation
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
