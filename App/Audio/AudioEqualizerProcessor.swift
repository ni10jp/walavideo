import AVFoundation
import Foundation

/// Complementary one-pole band split. The band outputs telescope to the input
/// exactly when every gain is 0 dB; each instance owns its filter history.
final class AudioEqualizerProcessor {
    private let coefficients: [Double]
    private var history: [[Double]]

    init(frequencies: [Double], format: AVAudioFormat) throws {
        guard frequencies.allSatisfy({ $0.isFinite && $0 > 0 && $0 < format.sampleRate / 2 }) else {
            throw CocoaError(.coderInvalidValue)
        }
        coefficients = frequencies.map { exp(-2 * Double.pi * $0 / format.sampleRate) }
        history = (0..<Int(format.channelCount)).map { _ in Array(repeating: 0, count: frequencies.count) }
    }

    /// Frames after which the history's influence on the output is below one 24-bit step.
    /// Each band's history decays by its coefficient per frame, the lowest frequency slowest.
    static func settlingFrames(frequencies: [Double], sampleRate: Double) -> Int64 {
        guard let lowest = frequencies.min() else { return 0 }
        return Int64((log(0x1p-24) / -(2 * Double.pi * lowest / sampleRate)).rounded(.up))
    }

    func process(input: AVAudioPCMBuffer, output: AVAudioPCMBuffer,
                 gains: [UnsafeBufferPointer<Float>]) throws {
        let count = Int(input.frameLength)
        guard input.format == output.format, output.frameCapacity >= input.frameLength,
              gains.count == coefficients.count + 1, gains.allSatisfy({ $0.count == count }),
              let source = input.floatChannelData, let target = output.floatChannelData else {
            throw CocoaError(.coderInvalidValue)
        }
        output.frameLength = input.frameLength
        for channel in history.indices {
            let inputSamples = source[channel]
            let outputSamples = target[channel]
            history[channel].withUnsafeMutableBufferPointer { state in
                for frame in 0..<count {
                    let sample = Double(inputSamples[frame])
                    var value = sample * Double(gains[coefficients.count][frame])
                    for boundary in coefficients.indices {
                        let a = coefficients[boundary]
                        let low = (1 - a) * sample + a * state[boundary]
                        state[boundary] = low
                        let lowerGain = Double(gains[boundary][frame])
                        let upperGain = Double(gains[boundary + 1][frame])
                        value += low * (lowerGain - upperGain)
                    }
                    outputSamples[frame] = Float(value)
                }
            }
        }
    }
}
