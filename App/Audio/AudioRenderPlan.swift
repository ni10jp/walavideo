import Accelerate
import AVFoundation
import WalavideoCore

/// Supplies complete sequential blocks on the producer's executor. Native read
/// errors are thrown; the device callback never reads a file or waits here.
protocol AudioPCMSource {
    func read(frame: Int64, into buffer: AVAudioPCMBuffer,
              isolation: isolated (any Actor)?) async throws
}

/// Executable PCM tree, independent of the editor and its presentation. Build a
/// fresh instance for each reference path and for seek/preroll. Immutable IR
/// resources may be shared; running processors and buffers never are.
final class AudioRenderPlan {
    /// Fill one value per sample without allocating or accessing editor state.
    typealias Control = (Int64, UnsafeMutableBufferPointer<Float>) -> Void

    /// One integrated spatial effect stage. Controls are evaluated per sample;
    /// the geometry controls are read once, at the last sample of each block.
    struct SpatialStage {
        var response: SpatialAudioResponse?
        var order = 3
        var amountPercent: Control
        var delaySeconds: Control
        /// The largest delay the controls give, which sizes the stage's history.
        var maximumDelaySeconds = 0.0
        var spreadDegrees: Control
        var azimuthDegrees: Control
        var elevationDegrees: Control
        var rollDegrees: Control
    }

    struct EchoStage {
        var intervalSeconds: Control
        var feedbackPercent: Control
        var gain: Control
    }

    struct FrequencyStage {
        var kind: FrequencyFilterKind
        var frequency: Control
        var q: Control
        var gain: Control
    }

    struct EqualizerStage {
        var frequencies: [Double]
        var gains: [Control]
    }

    struct PitchShiftStage {
        var cents: Control
    }

    struct VibratoStage {
        var intensityPercent: Control
        var widthMilliseconds: Control
        var rateHz: Control
    }

    indirect enum Operation {
        case source(layout: SpatialAudioLayout, reader: any AudioPCMSource)
        case mix(layout: SpatialAudioLayout, children: [Operation])
        /// The declared-meaning conversion, with ordinary stereo at the adopted ±30°.
        case convert(input: Operation, output: SpatialAudioLayout)
        case volume(input: Operation, gain: Control)
        /// Only this object's interval is audible. Its processors need no history
        /// before it starts, and no output after it ends.
        case window(input: Operation, frames: Range<Int64>, gain: Float)
        case decodeField(input: Operation, output: SpatialAudioRenderer.Output, offline: Bool)
        case spatial(input: Operation, stage: SpatialStage)
        case echo(input: Operation, stage: EchoStage, frames: Range<Int64>)
        case frequencyFilter(input: Operation, stage: FrequencyStage)
        case equalizer(input: Operation, stage: EqualizerStage)
        /// The pitch unit delays its output; the input runs ahead by that latency.
        case pitchShift(input: Operation, stage: PitchShiftStage)
        case vibrato(input: Operation, stage: VibratoStage)
    }

    let layout: SpatialAudioLayout
    let blockSize: Int
    private(set) var sampleFrame: Int64
    private let steps: [Step]
    var format: AVAudioFormat { steps[steps.count - 1].buffer.format }

    private enum Processor {
        case source(any AudioPCMSource)
        case mix
        case map(PreparedAudioMatrix)
        case volume(Control)
        case window(Float)
        case decodeField(SpatialAudioRenderer)
        case spatial(SpatialAudioProcessor, SpatialStage)
        case echo(AudioEchoProcessor, EchoStage)
        case frequencyFilter(AudioFrequencyFilterProcessor, FrequencyStage)
        case equalizer(AudioEqualizerProcessor, EqualizerStage)
        case pitchShift(AudioPitchShiftProcessor, PitchShiftStage)
        case vibrato(AudioVibratoProcessor, VibratoStage)
    }

    private final class Step {
        let layout: SpatialAudioLayout
        let inputs: [Int]
        let processor: Processor
        let buffer: AVAudioPCMBuffer
        let controls: UnsafeMutableBufferPointer<Float>
        let frames: Range<Int64>
        var isActiveInBlock = false
        /// This step runs this many frames ahead of the plan's position.
        let lead: Int64
        /// Spatial delay and geometry, or echo feedback and output gain.
        let delays: UnsafeMutableBufferPointer<Float>
        let geometry: UnsafeMutableBufferPointer<Float>
        let equalizerGains: [UnsafeBufferPointer<Float>]

        init(layout: SpatialAudioLayout, inputs: [Int], processor: Processor, blockSize: Int,
             frames range: Range<Int64>, lead: Int64 = 0) throws {
            let channels = try layout.channelCount
            let tag: AudioChannelLayoutTag
            switch layout {
            case .mono: tag = kAudioChannelLayoutTag_Mono
            case .stereo, .binaural: tag = kAudioChannelLayoutTag_Stereo
            case .ambisonics: tag = kAudioChannelLayoutTag_HOA_ACN_SN3D | UInt32(channels)
            case .speakers: tag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
            }
            guard UInt16(exactly: channels) != nil,
                  let frames = AVAudioFrameCount(exactly: blockSize),
                  let channelLayout = AVAudioChannelLayout(layoutTag: tag),
                  let buffer = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(
                    standardFormatWithSampleRate: 48_000, channelLayout: channelLayout), frameCapacity: frames)
            else { throw CocoaError(.coderInvalidValue) }
            self.layout = layout
            self.inputs = inputs
            self.processor = processor
            self.frames = range
            self.lead = lead
            self.buffer = buffer
            buffer.frameLength = frames
            for channel in 0..<channels {
                buffer.floatChannelData![channel].update(repeating: 0, count: blockSize)
            }
            func allocate(_ count: Int) -> UnsafeMutableBufferPointer<Float> {
                let values = UnsafeMutableBufferPointer<Float>.allocate(capacity: count)
                values.initialize(repeating: 0)
                return values
            }
            switch processor {
            case .volume:
                controls = allocate(blockSize)
                delays = .init(start: nil, count: 0)
                geometry = .init(start: nil, count: 0)
            case .spatial:
                controls = allocate(blockSize)
                delays = allocate(blockSize)
                geometry = allocate(4)
            case .pitchShift:
                controls = allocate(1)
                delays = .init(start: nil, count: 0)
                geometry = .init(start: nil, count: 0)
            case .vibrato:
                controls = allocate(blockSize)
                delays = allocate(blockSize)
                geometry = allocate(blockSize)
            case .echo, .frequencyFilter:
                controls = allocate(blockSize)
                delays = allocate(blockSize)
                geometry = allocate(blockSize)
            case let .equalizer(_, stage):
                controls = allocate(blockSize * stage.gains.count)
                delays = .init(start: nil, count: 0)
                geometry = .init(start: nil, count: 0)
            case .source, .mix, .map, .decodeField, .window:
                controls = .init(start: nil, count: 0)
                delays = .init(start: nil, count: 0)
                geometry = .init(start: nil, count: 0)
            }
            if case let .equalizer(_, stage) = processor {
                let controlBuffer = controls
                equalizerGains = stage.gains.indices.map { index in
                    UnsafeBufferPointer(rebasing: controlBuffer[(index * blockSize)..<((index + 1) * blockSize)])
                }
            } else {
                equalizerGains = []
            }
        }

        deinit {
            for values in [controls, delays, geometry] {
                values.deinitialize()
                values.deallocate()
            }
        }
    }

    init(_ operation: Operation, blockSize: Int = 256, startFrame: Int64 = 0) throws {
        guard blockSize > 0, AVAudioFrameCount(exactly: blockSize) != nil else {
            throw CocoaError(.coderInvalidValue)
        }
        var steps: [Step] = []
        func append(_ operation: Operation, frames: Range<Int64> = Int64.min..<Int64.max, lead: Int64 = 0) throws -> Int {
            let step: Step
            switch operation {
            case let .source(layout, read):
                step = try Step(layout: layout, inputs: [], processor: .source(read), blockSize: blockSize, frames: frames, lead: lead)
            case let .mix(layout, children):
                let inputs = try children.map { try append($0, frames: frames, lead: lead) }
                guard inputs.allSatisfy({ steps[$0].layout == layout }) else {
                    throw CocoaError(.coderInvalidValue)
                }
                step = try Step(layout: layout, inputs: inputs, processor: .mix, blockSize: blockSize, frames: frames, lead: lead)
            case let .volume(input, gain):
                let index = try append(input, frames: frames, lead: lead)
                step = try Step(layout: steps[index].layout, inputs: [index], processor: .volume(gain), blockSize: blockSize, frames: frames, lead: lead)
            case let .window(input, interval, gain):
                let interval = interval.clamped(to: frames)
                let index = try append(input, frames: interval, lead: lead)
                step = try Step(layout: steps[index].layout, inputs: [index], processor: .window(gain), blockSize: blockSize, frames: interval, lead: lead)
            case let .decodeField(input, destination, offline):
                let index = try append(input, frames: frames, lead: lead)
                guard case let .ambisonics(order) = steps[index].layout else {
                    throw CocoaError(.coderInvalidValue)
                }
                let renderer = try SpatialAudioRenderer(order: order, maximumFrames: AVAudioFrameCount(blockSize),
                                                        output: destination, offline: offline)
                step = try Step(layout: destination.layout, inputs: [index], processor: .decodeField(renderer), blockSize: blockSize, frames: frames, lead: lead)
            case let .convert(input, output):
                let index = try append(input, frames: frames, lead: lead)
                let matrix = try PreparedAudioMatrix(AmbisonicBasis.conversion(from: steps[index].layout, to: output))
                step = try Step(layout: output, inputs: [index], processor: .map(matrix), blockSize: blockSize, frames: frames, lead: lead)
            case let .echo(input, stage, active):
                let processing = active.clamped(to: frames)
                let index = try append(input, frames: processing, lead: lead)
                let processor = try AudioEchoProcessor(format: steps[index].buffer.format,
                                                       maximumFrames: AVAudioFrameCount(blockSize))
                step = try Step(layout: steps[index].layout, inputs: [index], processor: .echo(processor, stage),
                                blockSize: blockSize, frames: processing, lead: lead)
            case let .frequencyFilter(input, stage):
                let index = try append(input, frames: frames, lead: lead)
                let processor = AudioFrequencyFilterProcessor(kind: stage.kind, format: steps[index].buffer.format)
                step = try Step(layout: steps[index].layout, inputs: [index], processor: .frequencyFilter(processor, stage),
                                blockSize: blockSize, frames: frames, lead: lead)
            case let .equalizer(input, stage):
                let index = try append(input, frames: frames, lead: lead)
                let processor = try AudioEqualizerProcessor(frequencies: stage.frequencies, format: steps[index].buffer.format)
                step = try Step(layout: steps[index].layout, inputs: [index], processor: .equalizer(processor, stage),
                                blockSize: blockSize, frames: frames, lead: lead)
            case let .pitchShift(input, stage):
                let latency = AudioPitchShiftProcessor.latencyFrames
                let index = try append(input, frames: frames, lead: lead + latency)
                let processor = try AudioPitchShiftProcessor(format: steps[index].buffer.format,
                                                             maximumFrames: AVAudioFrameCount(blockSize))
                let lower = frames.lowerBound == Int64.min ? Int64.min : max(frames.lowerBound, Int64.min + latency) - latency
                let processing = frames.isEmpty ? frames : lower..<frames.upperBound
                step = try Step(layout: steps[index].layout, inputs: [index], processor: .pitchShift(processor, stage),
                                blockSize: blockSize, frames: processing, lead: lead)
            case let .vibrato(input, stage):
                let index = try append(input, frames: frames, lead: lead)
                // The phase at the first frame is that of a constant rate counted from frame 0.
                let first = lead + startFrame
                let rate = UnsafeMutableBufferPointer<Float>.allocate(capacity: 1)
                defer { rate.deallocate() }
                stage.rateHz(first, rate)
                let processor = AudioVibratoProcessor(channels: Int(steps[index].buffer.format.channelCount),
                    phase: Double(max(0, rate[0])) * Double(first) / 48_000)
                step = try Step(layout: steps[index].layout, inputs: [index], processor: .vibrato(processor, stage),
                                blockSize: blockSize, frames: frames, lead: lead)
            case let .spatial(input, stage):
                let index = try append(input, frames: frames, lead: lead)
                // The processor reads negative delays as zero.
                let delay = (max(0, stage.maximumDelaySeconds) * 48_000).rounded(.up)
                guard delay < Double(Int.max) else { throw CocoaError(.coderInvalidValue) }
                let processor = try SpatialAudioProcessor(input: steps[index].layout, order: stage.order,
                    response: stage.response, blockSize: blockSize,
                    maximumDelayFrames: stage.response == nil ? 0 : Int(delay))
                // One silent block establishes the initial geometry matrix so
                // the first audible block keeps its existing interpolation.
                let lower = max(frames.lowerBound, Int64.min + Int64(blockSize)) - Int64(blockSize)
                let processing = frames.isEmpty ? frames : lower..<frames.upperBound
                step = try Step(layout: .ambisonics(order: stage.order), inputs: [index],
                                processor: .spatial(processor, stage), blockSize: blockSize, frames: processing, lead: lead)
            }
            steps.append(step)
            return steps.count - 1
        }
        let root = try append(operation)
        self.steps = steps
        layout = steps[root].layout
        self.blockSize = blockSize
        sampleFrame = startFrame
    }

    /// Sequential blocks at 48 kHz. The returned buffer is owned by this plan
    /// and remains valid until the next call. Discard the plan after an error:
    /// already executed children may have advanced convolution history.
    nonisolated(nonsending) func render() async throws -> AVAudioPCMBuffer {
        let (following, overflow) = sampleFrame.addingReportingOverflow(Int64(blockSize))
        guard !overflow else { throw CocoaError(.coderInvalidValue) }
        for step in steps {
            let sampleFrame = self.sampleFrame + step.lead
            let nextFrame = sampleFrame + Int64(blockSize)
            step.isActiveInBlock = !step.frames.isEmpty && sampleFrame < step.frames.upperBound
                && nextFrame > step.frames.lowerBound
            guard step.isActiveInBlock else {
                // Buffers start silent. Clear once after the last active block;
                // later inactive blocks keep those exact zero samples.
                let (sinceEnd, overflow) = sampleFrame.subtractingReportingOverflow(step.frames.upperBound)
                if !overflow, sinceEnd >= 0, sinceEnd < Int64(blockSize) {
                    for channel in 0..<Int(step.buffer.format.channelCount) {
                        step.buffer.floatChannelData![channel].update(repeating: 0, count: blockSize)
                    }
                }
                continue
            }
            let output = step.buffer.floatChannelData!
            let channels = Int(step.buffer.format.channelCount)
            switch step.processor {
            case let .source(read):
                try await read.read(frame: sampleFrame, into: step.buffer, isolation: #isolation)
                guard step.buffer.frameLength == AVAudioFrameCount(blockSize) else {
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_TooManyFramesToProcess))
                }
            case .mix:
                for channel in 0..<channels { output[channel].update(repeating: 0, count: blockSize) }
                for index in step.inputs {
                    let child = steps[index]
                    // Inactive children have already left a silent block.
                    guard child.isActiveInBlock else { continue }
                    let input = child.buffer.floatChannelData!
                    for channel in 0..<channels {
                        vDSP_vadd(output[channel], 1, input[channel], 1, output[channel], 1, vDSP_Length(blockSize))
                    }
                }
            case let .volume(gain):
                gain(sampleFrame, step.controls)
                let input = steps[step.inputs[0]].buffer.floatChannelData!
                for channel in 0..<channels {
                    vDSP_vmul(input[channel], 1, step.controls.baseAddress!, 1,
                              output[channel], 1, vDSP_Length(blockSize))
                }
            case var .window(gain):
                let first = Int(max(sampleFrame, step.frames.lowerBound) - sampleFrame)
                let end = Int(min(nextFrame, step.frames.upperBound) - sampleFrame)
                let input = steps[step.inputs[0]].buffer.floatChannelData!
                for channel in 0..<channels {
                    output[channel].update(repeating: 0, count: blockSize)
                    vDSP_vsmul(input[channel] + first, 1, &gain, output[channel] + first, 1, vDSP_Length(end - first))
                }
            case let .decodeField(renderer):
                try renderer.render(input: steps[step.inputs[0]].buffer, output: step.buffer)
            case let .map(matrix):
                matrix.process(input: steps[step.inputs[0]].buffer.floatChannelData!, output: output, frameCount: blockSize)
            case let .echo(processor, stage):
                stage.intervalSeconds(sampleFrame, step.controls)
                stage.feedbackPercent(sampleFrame, step.delays)
                stage.gain(sampleFrame, step.geometry)
                try processor.process(input: steps[step.inputs[0]].buffer, output: step.buffer,
                                      intervals: UnsafeBufferPointer(step.controls),
                                      feedback: UnsafeBufferPointer(step.delays), volume: UnsafeBufferPointer(step.geometry))
            case let .frequencyFilter(processor, stage):
                stage.frequency(sampleFrame, step.controls)
                stage.q(sampleFrame, step.delays)
                stage.gain(sampleFrame, step.geometry)
                try processor.process(input: steps[step.inputs[0]].buffer, output: step.buffer,
                                      frequencies: UnsafeBufferPointer(step.controls),
                                      qs: UnsafeBufferPointer(step.delays), gains: UnsafeBufferPointer(step.geometry))
            case let .equalizer(processor, stage):
                for index in stage.gains.indices {
                    let values = UnsafeMutableBufferPointer(rebasing: step.controls[(index * blockSize)..<((index + 1) * blockSize)])
                    stage.gains[index](sampleFrame, values)
                    guard values.allSatisfy(\.isFinite) else { throw CocoaError(.coderInvalidValue) }
                }
                try processor.process(input: steps[step.inputs[0]].buffer, output: step.buffer, gains: step.equalizerGains)
            case let .pitchShift(processor, stage):
                stage.cents(sampleFrame, step.controls)
                try processor.process(input: steps[step.inputs[0]].buffer, output: step.buffer, cents: step.controls[0])
            case let .vibrato(processor, stage):
                stage.intensityPercent(sampleFrame, step.controls)
                stage.widthMilliseconds(sampleFrame, step.delays)
                stage.rateHz(sampleFrame, step.geometry)
                try processor.process(input: steps[step.inputs[0]].buffer.floatChannelData!, output: output,
                                      frames: blockSize, intensityPercent: UnsafeBufferPointer(step.controls),
                                      widthMilliseconds: UnsafeBufferPointer(step.delays),
                                      rateHz: UnsafeBufferPointer(step.geometry))
            case let .spatial(processor, stage):
                stage.amountPercent(sampleFrame, step.controls)
                stage.delaySeconds(sampleFrame, step.delays)
                var rate = Float(48_000)
                vDSP_vsmul(step.delays.baseAddress!, 1, &rate, step.delays.baseAddress!, 1, vDSP_Length(blockSize))
                let last = sampleFrame + Int64(blockSize - 1)
                let geometry = step.geometry
                stage.spreadDegrees(last, .init(rebasing: geometry[0..<1]))
                stage.azimuthDegrees(last, .init(rebasing: geometry[1..<2]))
                stage.elevationDegrees(last, .init(rebasing: geometry[2..<3]))
                stage.rollDegrees(last, .init(rebasing: geometry[3..<4]))
                try processor.process(input: steps[step.inputs[0]].buffer.floatChannelData!, output: output,
                    amountPercent: step.controls.baseAddress!, delayFrames: step.delays.baseAddress!,
                    geometry: .init(spread: Double(geometry[0]), azimuth: Double(geometry[1]),
                                    elevation: Double(geometry[2]), roll: Double(geometry[3])))
            }
        }
        sampleFrame = following
        return steps[steps.count - 1].buffer
    }
}
