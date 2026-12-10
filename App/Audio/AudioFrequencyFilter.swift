import Foundation
import AVFoundation
import WalavideoCore

/// One biquadratic filter. Each instance owns the history of every channel.
/// Coefficients use the Audio EQ Cookbook's digital filter definitions.
struct AudioFrequencyFilter {
    typealias Kind = FrequencyFilterKind

    struct Coefficients {
        let b0: Double
        let b1: Double
        let b2: Double
        let a1: Double
        let a2: Double
    }

    private struct State {
        var x1 = 0.0
        var x2 = 0.0
        var y1 = 0.0
        var y2 = 0.0
    }

    private var states: [State]

    init(channels: Int) {
        precondition(channels > 0)
        states = Array(repeating: State(), count: channels)
    }

    static func coefficients(kind: Kind, frequency: Double, q: Double, gainDB: Double,
                             sampleRate: Double) -> Coefficients? {
        guard sampleRate.isFinite, sampleRate > 0, frequency.isFinite,
              frequency > 0, frequency < sampleRate / 2, q.isFinite, q > 0,
              gainDB.isFinite else { return nil }
        let w = 2 * Double.pi * frequency / sampleRate
        let c = cos(w)
        let alpha = sin(w) / (2 * q)
        let a = pow(10, gainDB / 40)
        let root = 2 * sqrt(a) * alpha
        let b0: Double, b1: Double, b2: Double, a0: Double, a1: Double, a2: Double
        switch kind {
        case .lowPass:
            b0 = (1 - c) / 2; b1 = 1 - c; b2 = b0
            a0 = 1 + alpha; a1 = -2 * c; a2 = 1 - alpha
        case .highPass:
            b0 = (1 + c) / 2; b1 = -(1 + c); b2 = b0
            a0 = 1 + alpha; a1 = -2 * c; a2 = 1 - alpha
        case .bandPass:
            b0 = alpha; b1 = 0; b2 = -alpha
            a0 = 1 + alpha; a1 = -2 * c; a2 = 1 - alpha
        case .notch:
            b0 = 1; b1 = -2 * c; b2 = 1
            a0 = 1 + alpha; a1 = -2 * c; a2 = 1 - alpha
        case .peak:
            b0 = 1 + alpha * a; b1 = -2 * c; b2 = 1 - alpha * a
            a0 = 1 + alpha / a; a1 = -2 * c; a2 = 1 - alpha / a
        case .lowShelf:
            b0 = a * ((a + 1) - (a - 1) * c + root)
            b1 = 2 * a * ((a - 1) - (a + 1) * c)
            b2 = a * ((a + 1) - (a - 1) * c - root)
            a0 = (a + 1) + (a - 1) * c + root
            a1 = -2 * ((a - 1) + (a + 1) * c)
            a2 = (a + 1) + (a - 1) * c - root
        case .highShelf:
            b0 = a * ((a + 1) + (a - 1) * c + root)
            b1 = -2 * a * ((a - 1) + (a + 1) * c)
            b2 = a * ((a + 1) + (a - 1) * c - root)
            a0 = (a + 1) - (a - 1) * c + root
            a1 = 2 * ((a - 1) - (a + 1) * c)
            a2 = (a + 1) - (a - 1) * c - root
        }
        let result = Coefficients(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
        guard result.b0.isFinite, result.b1.isFinite, result.b2.isFinite,
              result.a1.isFinite, result.a2.isFinite else { return nil }
        return result
    }

    /// Frames after which the history's influence on the output is below one 24-bit step:
    /// the slowest pole of the denominator z² + a1·z + a2 decays by its radius each frame.
    static func settlingFrames(_ c: Coefficients) -> Double {
        let discriminant = c.a1 * c.a1 - 4 * c.a2
        let radius = discriminant < 0 ? c.a2.squareRoot() : (abs(c.a1) + discriminant.squareRoot()) / 2
        return radius < 1 ? (log(0x1p-24) / log(radius)).rounded(.up) : .infinity
    }

    mutating func process(_ sample: Float, channel: Int, coefficients c: Coefficients) -> Float {
        Self.process(sample, state: &states[channel], coefficients: c)
    }

    mutating func process(_ frames: Range<Int>, source: UnsafePointer<UnsafeMutablePointer<Float>>,
                          target: UnsafePointer<UnsafeMutablePointer<Float>>, stride: Int,
                          coefficients: Coefficients) {
        states.withUnsafeMutableBufferPointer { states in
            for frame in frames {
                let index = frame * stride
                for channel in states.indices {
                    target[channel][index] = Self.process(source[channel][index], state: &states[channel],
                                                          coefficients: coefficients)
                }
            }
        }
    }

    private static func process(_ sample: Float, state: inout State, coefficients c: Coefficients) -> Float {
        let x = Double(sample)
        let y = c.b0 * x + c.b1 * state.x1 + c.b2 * state.x2 - c.a1 * state.y1 - c.a2 * state.y2
        state = State(x1: x, x2: state.x1, y1: y, y2: state.y1)
        return Float(y)
    }
}

/// Runs on the existing PCM producer. Every stage owns its own filter history.
final class AudioFrequencyFilterProcessor {
    private let kind: FrequencyFilterKind
    private let format: AVAudioFormat
    private var filter: AudioFrequencyFilter
    private var previous: (Float, Float, Float)?
    private var coefficients: AudioFrequencyFilter.Coefficients?

    init(kind: FrequencyFilterKind, format: AVAudioFormat) {
        self.kind = kind
        self.format = format
        filter = AudioFrequencyFilter(channels: Int(format.channelCount))
    }

    func process(input: AVAudioPCMBuffer, output: AVAudioPCMBuffer,
                 frequencies: UnsafeBufferPointer<Float>, qs: UnsafeBufferPointer<Float>,
                 gains: UnsafeBufferPointer<Float>) throws {
        let count = Int(input.frameLength)
        guard output.frameCapacity >= input.frameLength, input.format == format, output.format == format,
              frequencies.count == count, qs.count == count, gains.count == count,
              let source = input.floatChannelData, let target = output.floatChannelData else {
            throw CocoaError(.coderInvalidValue)
        }
        output.frameLength = input.frameLength
        let stride = input.stride
        let sampleRate = format.sampleRate
        var frame = 0
        while frame < count {
            let parameters = (frequencies[frame], qs[frame], gains[frame])
            if previous?.0 != parameters.0 || previous?.1 != parameters.1 || previous?.2 != parameters.2 {
                coefficients = AudioFrequencyFilter.coefficients(kind: kind, frequency: Double(parameters.0),
                    q: Double(parameters.1), gainDB: Double(parameters.2), sampleRate: sampleRate)
                previous = parameters
            }
            guard let coefficients else { throw CocoaError(.coderInvalidValue) }
            var end = frame + 1
            while end < count, frequencies[end] == parameters.0, qs[end] == parameters.1, gains[end] == parameters.2 {
                end += 1
            }
            filter.process(frame..<end, source: source, target: target, stride: stride, coefficients: coefficients)
            frame = end
        }
    }
}
