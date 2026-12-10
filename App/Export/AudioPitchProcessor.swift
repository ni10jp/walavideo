import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation
import MediaToolbox
import Synchronization

/// The tap cannot throw. Its consumer reads the native failure outside the audio callback.
final class AudioProcessingStatus: Sendable {
    private let failure = Atomic<OSStatus>(noErr)

    func record(_ status: OSStatus) {
        _ = failure.compareExchange(expected: noErr, desired: status, ordering: .relaxed)
    }

    func check() throws {
        let code = failure.load(ordering: .relaxed)
        if code != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(code)) }
    }
}

/// Corrects only the pitch that cannot be expressed by the track's native time-pitch algorithm.
/// Units, buffers and pull blocks are prepared once, outside the render callback.
final class AudioPitchProcessor: @unchecked Sendable {
    typealias ParameterProvider = @Sendable (Double) -> Double

    let status = AudioProcessingStatus()
    private let units: [AVAudioUnitTimePitch]
    private let parameterProvider: ParameterProvider
    private let pitchLimits: [(minimum: Double, maximum: Double)]
    private var schedules: [AUScheduleParameterBlock] = []
    private var inputs: [Input] = []
    private var format = AudioStreamBasicDescription()
    private var buffer: AVAudioPCMBuffer?
    private var initialInput: AVAudioPCMBuffer?
    private var initialInputOffset = 0
    private var render: AURenderPullInputBlock?
    // The tap owns this processor. Retain the tap only during one process call.
    private var sourceTap: MTAudioProcessingTap?
    private var sourceFrames: CMItemCount = 0
    private var outputFrames: CMItemCount = 0
    private var renderedFrames: Double = 0
    private var sourceStart: Double?
    private var sourceEnded = false
    private var latencyFrames: CMItemCount = 0
    private var framesToDiscard: CMItemCount = 0

    private final class Input {
        let pull: AURenderPullInputBlock
        init(pull: @escaping AURenderPullInputBlock) { self.pull = pull }
    }

    init(maximumPitchCents: Double, parameterProvider: @escaping ParameterProvider) throws {
        guard maximumPitchCents.isFinite, maximumPitchCents > 0 else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_InvalidParameter))
        }
        self.parameterProvider = parameterProvider
        var remaining = maximumPitchCents
        var processors: [AVAudioUnitTimePitch] = []
        var limits: [(Double, Double)] = []
        // Each system unit has a bounded pitch parameter. Split only when that contract requires it.
        while remaining != 0 {
            let unit = AVAudioUnitTimePitch()
            let bounds = try unit.withAUAudioUnit { audioUnit in
                guard let pitch = audioUnit.parameterTree?.parameter(withAddress: AUParameterAddress(kNewTimePitchParam_Pitch)),
                      let rate = audioUnit.parameterTree?.parameter(withAddress: AUParameterAddress(kNewTimePitchParam_Rate)),
                      pitch.minValue < 0, pitch.maxValue > 0 else {
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_InvalidProperty))
                }
                pitch.value = 0
                rate.value = 1
                return (minimum: Double(pitch.minValue), maximum: Double(pitch.maxValue))
            }
            processors.append(unit)
            limits.append(bounds)
            remaining -= min(max(remaining, bounds.minimum), bounds.maximum)
        }
        units = processors
        pitchLimits = limits
    }

    func makeTap() throws -> MTAudioProcessingTap {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(self).toOpaque(),
            init: { _, info, storage in storage.pointee = info },
            finalize: { tap in
                Unmanaged<AudioPitchProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, count, format in
                AudioPitchProcessor.processor(tap).prepare(format: format.pointee, maximumFrames: count)
            },
            unprepare: { tap in AudioPitchProcessor.processor(tap).unprepare() },
            process: { tap, count, flags, buffers, framesOut, flagsOut in
                AudioPitchProcessor.processor(tap).process(tap: tap, count: count, flags: flags,
                    buffers: buffers, framesOut: framesOut, flagsOut: flagsOut)
            })
        var tap: MTAudioProcessingTap?
        let code = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard code == noErr, let tap else {
            Unmanaged.passUnretained(self).release()
            throw NSError(domain: NSOSStatusErrorDomain,
                code: Int(code == noErr ? kAudioUnitErr_FailedInitialization : code))
        }
        return tap
    }

    private static func processor(_ tap: MTAudioProcessingTap) -> AudioPitchProcessor {
        Unmanaged<AudioPitchProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }

    private func prepare(format: AudioStreamBasicDescription, maximumFrames: CMItemCount) {
        do {
            self.format = format
            var description = format
            guard maximumFrames > 0, maximumFrames <= UInt32.max,
                  let audioFormat = AVAudioFormat(streamDescription: &description),
                  let buffer = AVAudioPCMBuffer(pcmFormat: audioFormat,
                    frameCapacity: AVAudioFrameCount(maximumFrames)) else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
            }
            self.buffer = buffer
            guard let initialInput = AVAudioPCMBuffer(pcmFormat: audioFormat,
                frameCapacity: AVAudioFrameCount(maximumFrames)) else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FailedInitialization))
            }
            self.initialInput = initialInput
            var pull: AURenderPullInputBlock = { [unowned self] _, _, frames, _, data in
                self.pullSource(frames: frames, data: data)
            }
            var latency: Double = 0
            for unit in units {
                try unit.withAUAudioUnit { audioUnit in
                    try audioUnit.inputBusses[0].setFormat(audioFormat)
                    try audioUnit.outputBusses[0].setFormat(audioFormat)
                    audioUnit.maximumFramesToRender = AUAudioFrameCount(maximumFrames)
                }
                let input = Input(pull: pull)
                var callback = AURenderCallbackStruct(inputProc: { context, flags, time, bus, frames, data in
                    guard let data else { return kAudioUnitErr_InvalidParameter }
                    return Unmanaged<Input>.fromOpaque(context).takeUnretainedValue()
                        .pull(flags, time, frames, Int(bus), data)
                }, inputProcRefCon: Unmanaged.passUnretained(input).toOpaque())
                let code = unit.withAudioUnit { audioUnit in
                    AudioUnitSetProperty(audioUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input,
                                         0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
                }
                guard code == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(code)) }
                inputs.append(input)
                let block = try unit.withAUAudioUnit { audioUnit in
                    let block = audioUnit.renderBlock
                    schedules.append(audioUnit.scheduleParameterBlock)
                    try audioUnit.allocateRenderResources()
                    latency += audioUnit.latency * format.mSampleRate
                    return block
                }
                pull = { flags, time, frames, _, data in block(flags, time, frames, 0, data, nil) }
            }
            guard latency.isFinite, latency >= 0, latency < Double(Int.max) else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_InvalidPropertyValue))
            }
            latencyFrames = Int(ceil(latency))
            render = pull
            reset()
        } catch {
            status.record(OSStatus((error as NSError).code))
            unprepare()
        }
    }

    private func unprepare() {
        render = nil
        schedules = []
        buffer = nil
        initialInput = nil
        for unit in units { unit.withAUAudioUnit { $0.deallocateRenderResources() } }
        inputs = []
    }

    private func reset() {
        for unit in units { unit.withAUAudioUnit { $0.reset() } }
        sourceFrames = 0
        outputFrames = 0
        renderedFrames = 0
        sourceStart = nil
        initialInput?.frameLength = 0
        initialInputOffset = 0
        sourceEnded = false
        framesToDiscard = latencyFrames
    }

    private func pullSource(frames: AUAudioFrameCount, data: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let available = Int(initialInput?.frameLength ?? 0) - initialInputOffset
        let copied = min(Int(frames), available)
        let buffers = UnsafeMutableAudioBufferListPointer(data)
        let bytesPerFrame = Int(format.mBytesPerFrame)
        if copied > 0, let initialInput {
            let initial = UnsafeMutableAudioBufferListPointer(initialInput.mutableAudioBufferList)
            for index in buffers.indices {
                guard let target = buffers[index].mData, let source = initial[index].mData else {
                    return kAudioUnitErr_InvalidPropertyValue
                }
                memcpy(target, source.advanced(by: initialInputOffset * bytesPerFrame), copied * bytesPerFrame)
            }
            initialInputOffset += copied
        }
        // Pull blocks may ask for a different block size than the tap. Consume the
        // initial block first, then request the remaining samples into the same buffer.
        if copied < Int(frames) {
            for index in buffers.indices {
                buffers[index].mData = buffers[index].mData?.advanced(by: copied * bytesPerFrame)
                buffers[index].mDataByteSize = UInt32(Int(frames) - copied) * format.mBytesPerFrame
            }
            let code = readSource(frames: CMItemCount(frames) - copied, data: data)
            for index in buffers.indices {
                buffers[index].mData = buffers[index].mData?.advanced(by: -copied * bytesPerFrame)
                buffers[index].mDataByteSize = frames * format.mBytesPerFrame
            }
            return code
        }
        for index in buffers.indices { buffers[index].mDataByteSize = frames * format.mBytesPerFrame }
        return noErr
    }

    private func readSource(frames: CMItemCount, data: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        guard let sourceTap else { return kAudioUnitErr_CannotDoInCurrentContext }
        var count: CMItemCount = 0
        if !sourceEnded {
            var range = CMTimeRange.zero
            var flags: MTAudioProcessingTapFlags = 0
            let code = MTAudioProcessingTapGetSourceAudio(sourceTap, frames, data,
                &flags, &range, &count)
            guard code == noErr else { return code }
            sourceFrames += count
            if sourceStart == nil, count > 0, range.start.isNumeric { sourceStart = range.start.seconds }
            sourceEnded = flags & kMTAudioProcessingTapFlag_EndOfStream != 0
        }
        // Supply the unit's requested buffer, including silence while its latency drains.
        let bytesPerFrame = Int(format.mBytesPerFrame)
        let buffers = UnsafeMutableAudioBufferListPointer(data)
        for index in buffers.indices {
            guard let pointer = buffers[index].mData else { return kAudioUnitErr_InvalidPropertyValue }
            if count < frames {
                memset(pointer.advanced(by: count * bytesPerFrame), 0, (frames - count) * bytesPerFrame)
            }
            buffers[index].mDataByteSize = UInt32(frames) * format.mBytesPerFrame
        }
        return noErr
    }

    private func process(tap: MTAudioProcessingTap, count: CMItemCount, flags: MTAudioProcessingTapFlags,
                         buffers: UnsafeMutablePointer<AudioBufferList>,
                         framesOut: UnsafeMutablePointer<CMItemCount>,
                         flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>) {
        framesOut.pointee = 0
        flagsOut.pointee = flags & kMTAudioProcessingTapFlag_StartOfStream
        guard let buffer, let initialInput, let render else {
            flagsOut.pointee |= kMTAudioProcessingTapFlag_EndOfStream
            return
        }
        guard count <= CMItemCount(buffer.frameCapacity) else {
            status.record(kAudioUnitErr_TooManyFramesToProcess)
            flagsOut.pointee |= kMTAudioProcessingTapFlag_EndOfStream
            return
        }
        if flags & kMTAudioProcessingTapFlag_StartOfStream != 0 { reset() }
        sourceTap = tap
        defer { sourceTap = nil }
        // Read the first block before scheduling parameters: after a seek its
        // actual asset time is known only from GetSourceAudio, never from time zero.
        if sourceStart == nil {
            initialInputOffset = 0
            initialInput.frameLength = AVAudioFrameCount(count)
            let code = readSource(frames: count, data: initialInput.mutableAudioBufferList)
            guard code == noErr else {
                status.record(code)
                flagsOut.pointee |= kMTAudioProcessingTapFlag_EndOfStream
                return
            }
        }

        // A gap has no asset timestamp. Return its system-provided silence,
        // then anchor the next real audio block independently of that gap.
        if sourceStart == nil {
            let source = UnsafeMutableAudioBufferListPointer(initialInput.mutableAudioBufferList)
            let destination = UnsafeMutableAudioBufferListPointer(buffers)
            let provided = min(count, sourceFrames)
            for index in destination.indices {
                destination[index] = source[index]
                destination[index].mDataByteSize = UInt32(provided) * format.mBytesPerFrame
            }
            framesOut.pointee = provided
            if sourceEnded { flagsOut.pointee |= kMTAudioProcessingTapFlag_EndOfStream }
            // These gap samples never reached a unit; consume only their input.
            sourceFrames = 0
            initialInput.frameLength = 0
            initialInputOffset = 0
            sourceEnded = false
            return
        }

        // The tap's contract requires removing processing latency, also after every seek.
        while framesToDiscard > 0 {
            let discard = min(framesToDiscard, CMItemCount(buffer.frameCapacity))
            let code = renderFrames(discard, into: buffer, using: render)
            guard code == noErr else {
                status.record(code)
                flagsOut.pointee |= kMTAudioProcessingTapFlag_EndOfStream
                return
            }
            framesToDiscard -= discard
        }
        let code = renderFrames(count, into: buffer, using: render)
        guard code == noErr else {
            status.record(code)
            flagsOut.pointee |= kMTAudioProcessingTapFlag_EndOfStream
            return
        }
        let provided = sourceEnded ? min(count, max(0, sourceFrames - outputFrames)) : count
        let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let destination = UnsafeMutableAudioBufferListPointer(buffers)
        for index in destination.indices {
            destination[index] = source[index]
            destination[index].mDataByteSize = UInt32(provided) * format.mBytesPerFrame
        }
        outputFrames += provided
        framesOut.pointee = provided
        if sourceEnded, outputFrames >= sourceFrames { flagsOut.pointee |= kMTAudioProcessingTapFlag_EndOfStream }
    }

    private func renderFrames(_ count: CMItemCount, into buffer: AVAudioPCMBuffer,
                              using render: AURenderPullInputBlock) -> OSStatus {
        buffer.frameLength = AVAudioFrameCount(count)
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .sampleTimeValid
        timestamp.mSampleTime = renderedFrames
        var flags: AudioUnitRenderActionFlags = []
        var cents = parameterProvider((sourceStart ?? 0) + renderedFrames / format.mSampleRate)
        for index in schedules.indices {
            let amount = min(max(cents, pitchLimits[index].minimum), pitchLimits[index].maximum)
            schedules[index](AUEventSampleTimeImmediate, 0, AUParameterAddress(kNewTimePitchParam_Pitch), AUValue(amount))
            cents -= amount
        }
        let code = render(&flags, &timestamp, AUAudioFrameCount(count), 0, buffer.mutableAudioBufferList)
        renderedFrames += Double(count)
        return code
    }
}
