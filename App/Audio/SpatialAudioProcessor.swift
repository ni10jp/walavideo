import Accelerate
import AVFoundation
import Foundation
import WalavideoCore

/// Immutable linear channel mapping, prepared outside the render callback.
final class PreparedAudioMatrix {
    let inputCount: Int
    let outputCount: Int
    private struct Term {
        let input: Int
        let gain: Float
    }
    private let rows: [[Term]]

    init(_ rows: [[Double]]) throws {
        guard let count = rows.first?.count, count > 0,
              rows.allSatisfy({ $0.count == count && $0.allSatisfy({ Float($0).isFinite }) })
        else { throw CocoaError(.coderInvalidValue) }
        inputCount = count
        outputCount = rows.count
        self.rows = rows.map { row in
            row.enumerated().compactMap { column, value in
                // Exact zeros only: never quantize small acoustic coefficients.
                let gain = Float(value)
                return gain == 0 ? nil : Term(input: column, gain: gain)
            }
        }
    }

    /// Input and output must be distinct planar buffers with the declared counts.
    func process(input: UnsafePointer<UnsafeMutablePointer<Float>>,
                 output: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        for row in 0..<outputCount {
            let terms = rows[row]
            guard let first = terms.first else {
                output[row].update(repeating: 0, count: frameCount)
                continue
            }
            var gain = first.gain
            if gain == 1 {
                output[row].update(from: input[first.input], count: frameCount)
            } else {
                vDSP_vsmul(input[first.input], 1, &gain, output[row], 1, vDSP_Length(frameCount))
            }
            for index in 1..<terms.count {
                gain = terms[index].gain
                vDSP_vsma(input[terms[index].input], 1, &gain, output[row], 1, output[row], 1, vDSP_Length(frameCount))
            }
        }
    }
}

/// One response as its routing declares it. D and E are not stored: they follow
/// from the declared channel meanings, so a response never guesses its routing.
struct SpatialAudioResponse {
    let kernel: PreparedImpulseResponse
    let input: SpatialAudioLayout
    let output: SpatialAudioLayout
}

/// The stage values that define its channel mappings, in degrees. As in Apple's 3D
/// audio (AVAudio3DAngularOrientation), azimuth is positive clockwise (to the
/// listener's right), elevation positive up and roll positive to the right.
struct SpatialAudioGeometry: Equatable {
    var spread: Double
    var azimuth: Double
    var elevation: Double
    var roll: Double
}

/// A channel mapping that may change once per block. A change is crossfaded
/// over the block from the previous mapping; an unchanged one is applied once.
private final class MatrixRamp {
    private var current: PreparedAudioMatrix?
    private var next: PreparedAudioMatrix?
    private let previous: AVAudioPCMBuffer
    private let ramp: UnsafeMutableBufferPointer<Float>

    init(outputs: Int, blockSize: Int) throws {
        previous = try SpatialAudioProcessor.buffer(channels: outputs, frames: blockSize)
        ramp = .allocate(capacity: blockSize)
        for frame in 0..<blockSize { ramp[frame] = Float(frame + 1) / Float(blockSize) }
    }

    deinit { ramp.deallocate() }

    func set(_ matrix: PreparedAudioMatrix) {
        if current == nil { current = matrix } else { next = matrix }
    }

    /// Input and output must be distinct planar buffers.
    func process(input: UnsafePointer<UnsafeMutablePointer<Float>>,
                 output: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        let matrix = current!
        guard let next else {
            matrix.process(input: input, output: output, frameCount: frameCount)
            return
        }
        let old = previous.floatChannelData!
        matrix.process(input: input, output: UnsafePointer(old), frameCount: frameCount)
        next.process(input: input, output: output, frameCount: frameCount)
        let count = vDSP_Length(frameCount)
        for channel in 0..<next.outputCount {
            vDSP_vsub(old[channel], 1, output[channel], 1, output[channel], 1, count)
            vDSP_vma(output[channel], 1, ramp.baseAddress!, 1, old[channel], 1, output[channel], 1, count)
        }
        current = next
        self.next = nil
    }
}

/// One ordered sound-field operation. History belongs to this instance, never to
/// the shared response. Its input is always the preceding operation's actual PCM.
final class SpatialAudioProcessor {
    let blockSize: Int
    let channelCount: Int
    private let inputLayout: SpatialAudioLayout
    private let order: Int
    private let response: ResponseState?
    private let encode: MatrixRamp
    private let rotation: MatrixRamp
    private let mixed: AVAudioPCMBuffer
    private let dryWeights: UnsafeMutablePointer<Float>
    private let wetWeights: UnsafeMutablePointer<Float>
    private var geometry: SpatialAudioGeometry?

    /// A delay of the response that may change at every sample. Fractional
    /// positions interpolate linearly between the stored 48 kHz samples.
    private final class DelayState {
        let capacity: Int
        let samples: UnsafeMutableBufferPointer<Float>
        private var position = 0

        init(maximumFrames: Int, channels: Int) throws {
            let (capacity, capacityOverflow) = maximumFrames.addingReportingOverflow(2)
            let (count, overflow) = capacity.multipliedReportingOverflow(by: channels)
            guard !capacityOverflow, !overflow, count <= Int.max / MemoryLayout<Float>.stride else {
                throw CocoaError(.coderInvalidValue)
            }
            self.capacity = capacity
            samples = .allocate(capacity: count)
            samples.initialize(repeating: 0)
        }

        deinit {
            samples.deinitialize()
            samples.deallocate()
        }

        func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, channelCount: Int, count: Int,
                     delays: UnsafePointer<Float>) {
            let limit = Float(capacity - 2)
            for channel in 0..<channelCount {
                let history = samples.baseAddress! + channel * capacity
                var cursor = position
                for frame in 0..<count {
                    history[cursor] = channels[channel][frame]
                    let delay = min(limit, max(0, delays[frame]))
                    let whole = Int(delay)
                    let fraction = delay - Float(whole)
                    var newer = cursor - whole
                    if newer < 0 { newer += capacity }
                    let older = newer == 0 ? capacity - 1 : newer - 1
                    channels[channel][frame] = history[newer] + fraction * (history[older] - history[newer])
                    cursor += 1
                    if cursor == capacity { cursor = 0 }
                }
            }
            position = (position + count) % capacity
        }
    }

    private struct ResponseState {
        let response: SpatialAudioResponse
        let convolver: PartitionedConvolver
        let decode: MatrixRamp
        let encode: MatrixRamp
        let decoded: AVAudioPCMBuffer
        let convolved: AVAudioPCMBuffer
        let field: AVAudioPCMBuffer
        let decodedPointers: [UnsafePointer<Float>]
        let delay: DelayState?

        init(_ response: SpatialAudioResponse, fieldChannels: Int, maximumDelayFrames: Int) throws {
            self.response = response
            let kernel = response.kernel
            guard kernel.inputCount == (try response.input.channelCount),
                  kernel.outputCount == (try response.output.channelCount) else { throw CocoaError(.coderInvalidValue) }
            convolver = PartitionedConvolver(response: kernel)
            decode = try MatrixRamp(outputs: kernel.inputCount, blockSize: kernel.blockSize)
            encode = try MatrixRamp(outputs: fieldChannels, blockSize: kernel.blockSize)
            let inputBuffer = try SpatialAudioProcessor.buffer(channels: kernel.inputCount, frames: kernel.blockSize)
            decoded = inputBuffer
            convolved = try SpatialAudioProcessor.buffer(channels: kernel.outputCount, frames: kernel.blockSize)
            field = try SpatialAudioProcessor.buffer(channels: fieldChannels, frames: kernel.blockSize)
            decodedPointers = (0..<kernel.inputCount).map { UnsafePointer(inputBuffer.floatChannelData![$0]) }
            delay = maximumDelayFrames == 0 ? nil : try DelayState(maximumFrames: maximumDelayFrames, channels: fieldChannels)
        }

        func process(input: UnsafePointer<UnsafeMutablePointer<Float>>,
                     delays: UnsafePointer<Float>) -> UnsafePointer<UnsafeMutablePointer<Float>> {
            let frames = response.kernel.blockSize
            decode.process(input: input, output: decoded.floatChannelData!, frameCount: frames)
            decodedPointers.withUnsafeBufferPointer { sources in
                convolver.process(input: sources, output: UnsafeBufferPointer(
                    start: convolved.floatChannelData!, count: response.kernel.outputCount))
            }
            encode.process(input: convolved.floatChannelData!, output: field.floatChannelData!, frameCount: frames)
            delay?.process(field.floatChannelData!, channelCount: Int(field.format.channelCount),
                           count: frames, delays: delays)
            return UnsafePointer(field.floatChannelData!)
        }
    }

    /// `input` is the declared meaning of the preceding operation's channels;
    /// the result is a field of `order`. The delay history exists only for a
    /// response; without one, amount and delay leave the sound unchanged.
    init(input: SpatialAudioLayout, order: Int, response: SpatialAudioResponse? = nil, blockSize: Int = 256,
         maximumDelayFrames: Int = 0) throws {
        _ = try AmbisonicBasis.conversion(from: input, to: .ambisonics(order: order))
        channelCount = try SpatialAudioLayout.ambisonics(order: order).channelCount
        guard blockSize > 0, maximumDelayFrames >= 0 else { throw CocoaError(.coderInvalidValue) }
        inputLayout = input
        self.order = order
        self.blockSize = blockSize
        encode = try MatrixRamp(outputs: channelCount, blockSize: blockSize)
        rotation = try MatrixRamp(outputs: channelCount, blockSize: blockSize)
        mixed = try Self.buffer(channels: channelCount, frames: blockSize)
        if let response {
            guard response.kernel.blockSize == blockSize else { throw CocoaError(.coderInvalidValue) }
            _ = try AmbisonicBasis.conversion(from: input, to: response.input)
            _ = try AmbisonicBasis.conversion(from: response.output, to: .ambisonics(order: order))
            self.response = try ResponseState(response, fieldChannels: channelCount, maximumDelayFrames: maximumDelayFrames)
        } else {
            self.response = nil
        }
        wetWeights = .allocate(capacity: blockSize)
        dryWeights = .allocate(capacity: blockSize)
        wetWeights.initialize(repeating: 0, count: blockSize)
        dryWeights.initialize(repeating: 0, count: blockSize)
    }

    deinit {
        wetWeights.deinitialize(count: blockSize)
        dryWeights.deinitialize(count: blockSize)
        wetWeights.deallocate()
        dryWeights.deallocate()
    }

    /// Amount and delay (in 48 kHz frames) affect only the response. The
    /// orientation always applies to the resulting field, including the dry
    /// signal at zero amount. `geometry` is the value at the end of the block.
    func process(input: UnsafePointer<UnsafeMutablePointer<Float>>,
                 output: UnsafePointer<UnsafeMutablePointer<Float>>,
                 amountPercent: UnsafePointer<Float>, delayFrames: UnsafePointer<Float>,
                 geometry next: SpatialAudioGeometry) throws {
        if next != geometry {
            if next.spread != geometry?.spread {
                let field = SpatialAudioLayout.ambisonics(order: order)
                encode.set(try PreparedAudioMatrix(AmbisonicBasis.conversion(from: inputLayout, to: field, spreadDegrees: next.spread)))
                if let response {
                    response.decode.set(try PreparedAudioMatrix(AmbisonicBasis.conversion(
                        from: inputLayout, to: response.response.input, spreadDegrees: next.spread)))
                    response.encode.set(try PreparedAudioMatrix(AmbisonicBasis.conversion(
                        from: response.response.output, to: field, spreadDegrees: next.spread)))
                }
            }
            if next.azimuth != geometry?.azimuth || next.elevation != geometry?.elevation || next.roll != geometry?.roll {
                // The ACN/SN3D basis measures azimuth counter-clockwise; this is the only place it is converted.
                rotation.set(try PreparedAudioMatrix(AmbisonicBasis.rotation(
                    order: order, azimuth: -next.azimuth * .pi / 180, elevation: next.elevation * .pi / 180,
                    roll: next.roll * .pi / 180)))
            }
            geometry = next
        }
        let field = mixed.floatChannelData!
        encode.process(input: input, output: field, frameCount: blockSize)
        if let response {
            let wet = response.process(input: input, delays: delayFrames)
            for frame in 0..<blockSize {
                let amount = min(1, max(0, amountPercent[frame] / 100))
                wetWeights[frame] = amount
                dryWeights[frame] = 1 - amount
            }
            for channel in 0..<channelCount {
                vDSP_vmul(field[channel], 1, dryWeights, 1, field[channel], 1, vDSP_Length(blockSize))
                vDSP_vma(wet[channel], 1, wetWeights, 1, field[channel], 1,
                         field[channel], 1, vDSP_Length(blockSize))
            }
        }
        rotation.process(input: UnsafePointer(field), output: output, frameCount: blockSize)
    }

    fileprivate static func buffer(channels: Int, frames: Int) throws -> AVAudioPCMBuffer {
        guard let count = UInt16(exactly: channels),
              let frameCount = AVAudioFrameCount(exactly: frames),
              let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(count)) else {
            throw CocoaError(.coderInvalidValue)
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        guard let result = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              result.floatChannelData != nil else { throw CocoaError(.coderInvalidValue) }
        result.frameLength = frameCount
        return result
    }
}
