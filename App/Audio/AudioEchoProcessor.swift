import Accelerate
import AVFoundation
import AudioToolbox

/// A delay unit and its history belong to one effect instance in one render plan.
final class AudioEchoProcessor {
    private final class Input {
        var buffer: AVAudioPCMBuffer?
        var sampleTime: Double = 0
        let unit: AudioUnit
        var events = [AudioUnitParameterEvent]()
        init(unit: AudioUnit) { self.unit = unit }
    }

    private let unit: AudioUnit
    private let scratch: AVAudioPCMBuffer
    private let input: Input
    private var sampleTime = 0.0

    init(format: AVAudioFormat, maximumFrames: AVAudioFrameCount) throws {
        guard let scratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maximumFrames) else {
            throw CocoaError(.coderInvalidValue)
        }
        self.scratch = scratch
        var description = AudioComponentDescription(componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_Delay, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw CocoaError(.featureUnsupported) }
        var instance: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &instance))
        guard let instance else { throw CocoaError(.featureUnsupported) }
        unit = instance
        input = Input(unit: instance)
        input.events.reserveCapacity(Int(maximumFrames) * 2)
        try set(kAudioUnitProperty_MaximumFramesPerSlice, scope: kAudioUnitScope_Global, value: maximumFrames)
        try set(kAudioUnitProperty_StreamFormat, scope: kAudioUnitScope_Input, value: format.streamDescription.pointee)
        try set(kAudioUnitProperty_StreamFormat, scope: kAudioUnitScope_Output, value: format.streamDescription.pointee)
        let callback = AURenderCallbackStruct(inputProc: { ref, _, timestamp, _, frames, data in
            let source = Unmanaged<Input>.fromOpaque(ref).takeUnretainedValue()
            guard let data, let buffer = source.buffer, let samples = buffer.floatChannelData,
                  timestamp.pointee.mFlags.contains(.sampleTimeValid),
                  let offset = Int(exactly: timestamp.pointee.mSampleTime - source.sampleTime),
                  offset >= 0, offset + Int(frames) <= Int(buffer.frameLength) else { return kAudio_ParamError }
            let buffers = UnsafeMutableAudioBufferListPointer(data)
            guard buffers.count == Int(buffer.format.channelCount) else { return kAudio_ParamError }
            for channel in buffers.indices {
                buffers[channel].mData = UnsafeMutableRawPointer(samples[channel] + offset)
                buffers[channel].mDataByteSize = frames * UInt32(MemoryLayout<Float>.size)
                buffers[channel].mNumberChannels = 1
            }
            return noErr
        }, inputProcRefCon: Unmanaged.passUnretained(input).toOpaque())
        try set(kAudioUnitProperty_SetRenderCallback, scope: kAudioUnitScope_Input, value: callback)
        try Self.check(AudioUnitAddRenderNotify(unit, { ref, flags, _, _, _, _ in
            let input = Unmanaged<Input>.fromOpaque(ref).takeUnretainedValue()
            if flags.pointee.contains(.unitRenderAction_PreRender) {
                return input.events.withUnsafeBufferPointer {
                    guard let events = $0.baseAddress else { return kAudio_ParamError }
                    return AudioUnitScheduleParameters(input.unit, events, UInt32($0.count))
                }
            }
            return noErr
        }, Unmanaged.passUnretained(input).toOpaque()))
        try Self.check(AudioUnitInitialize(unit))
        try Self.check(AudioUnitSetParameter(unit, kDelayParam_WetDryMix, kAudioUnitScope_Global, 0, 100, 0))
        try Self.check(AudioUnitSetParameter(unit, kDelayParam_LopassCutoff, kAudioUnitScope_Global, 0,
                                             Float(format.sampleRate / 2), 0))
    }

    deinit {
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    /// Input is mixed back unchanged; volume affects the delayed signal only.
    func process(input buffer: AVAudioPCMBuffer, output: AVAudioPCMBuffer,
                 intervals: UnsafeBufferPointer<Float>, feedback: UnsafeBufferPointer<Float>,
                 volume: UnsafeBufferPointer<Float>) throws {
        let frames = Int(buffer.frameLength)
        guard frames > 0, intervals.count == frames, feedback.count == frames, volume.count == frames,
              output.frameCapacity >= buffer.frameLength, scratch.frameCapacity >= buffer.frameLength,
              output.format == buffer.format, scratch.format == buffer.format,
              let source = buffer.floatChannelData, let destination = output.floatChannelData,
              let work = scratch.floatChannelData, let volumeValues = volume.baseAddress else {
            throw CocoaError(.coderInvalidValue)
        }
        input.events.removeAll(keepingCapacity: true)
        func append(_ parameter: AudioUnitParameterID, value: Float, offset: Int) {
            var event = AudioUnitParameterEvent()
            event.scope = kAudioUnitScope_Global
            event.parameter = parameter
            event.eventType = .parameterEvent_Immediate
            event.eventValues.immediate.bufferOffset = UInt32(offset)
            event.eventValues.immediate.value = value
            input.events.append(event)
        }
        var previousInterval: Float?
        var previousFeedback: Float?
        for index in 0..<frames {
            guard intervals[index].isFinite, feedback[index].isFinite else { throw CocoaError(.coderInvalidValue) }
            let interval = min(2, max(0.0001, intervals[index]))
            let amount = min(99.9, max(0, feedback[index]))
            if interval != previousInterval { append(kDelayParam_DelayTime, value: interval, offset: index) }
            if amount != previousFeedback { append(kDelayParam_Feedback, value: amount, offset: index) }
            previousInterval = interval
            previousFeedback = amount
        }
        scratch.frameLength = buffer.frameLength
        for channel in 0..<Int(buffer.format.channelCount) {
            work[channel].update(from: source[channel], count: frames)
        }
        input.buffer = scratch
        input.sampleTime = sampleTime
        defer { input.buffer = nil }
        output.frameLength = buffer.frameLength
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .sampleTimeValid
        timestamp.mSampleTime = sampleTime
        var flags: AudioUnitRenderActionFlags = []
        try Self.check(AudioUnitRender(unit, &flags, &timestamp, 0, buffer.frameLength, output.mutableAudioBufferList))
        for channel in 0..<Int(buffer.format.channelCount) {
            vDSP_vma(destination[channel], 1, volumeValues, 1, source[channel], 1,
                     destination[channel], 1, vDSP_Length(frames))
        }
        sampleTime += Double(frames)
    }

    private func set<Value>(_ property: AudioUnitPropertyID, scope: AudioUnitScope, value: Value) throws {
        var value = value
        try withUnsafeBytes(of: &value) {
            try Self.check(AudioUnitSetProperty(unit, property, scope, 0, $0.baseAddress!, UInt32($0.count)))
        }
    }

    private static func check(_ status: OSStatus) throws {
        if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
