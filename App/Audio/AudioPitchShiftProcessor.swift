import AVFoundation
import AudioToolbox

/// Apple's time-pitch unit at rate 1, pulled one block at a time. The unit delays its
/// output by `latencyFrames`; the render plan compensates by running the input that far
/// ahead, so the output of a block belongs to the same frames as the block it is given.
/// The unit and its history belong to one effect instance in one render plan.
final class AudioPitchShiftProcessor {
    static let latencyFrames: Int64 = 4096

    private final class Input {
        var buffer: AVAudioPCMBuffer?
        var sampleTime: Double = 0
    }

    private let unit: AudioUnit
    private let input = Input()
    private var sampleTime = 0.0

    init(format: AVAudioFormat, maximumFrames: AVAudioFrameCount) throws {
        var description = AudioComponentDescription(componentType: kAudioUnitType_FormatConverter,
            componentSubType: kAudioUnitSubType_NewTimePitch, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw CocoaError(.featureUnsupported) }
        var instance: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &instance))
        guard let instance else { throw CocoaError(.featureUnsupported) }
        unit = instance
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
        try Self.check(AudioUnitInitialize(unit))
    }

    deinit {
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    /// The unit's own reported latency, in frames at its sample rate.
    func reportedLatencyFrames(sampleRate: Double) throws -> Double {
        var seconds: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        try Self.check(AudioUnitGetProperty(unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &seconds, &size))
        return seconds * sampleRate
    }

    func process(input buffer: AVAudioPCMBuffer, output: AVAudioPCMBuffer, cents: Float) throws {
        guard buffer.frameLength > 0, cents.isFinite, output.frameCapacity >= buffer.frameLength,
              output.format == buffer.format else { throw CocoaError(.coderInvalidValue) }
        // The unit's documented range.
        try Self.check(AudioUnitSetParameter(unit, kNewTimePitchParam_Pitch, kAudioUnitScope_Global, 0,
                                             min(2400, max(-2400, cents)), 0))
        input.buffer = buffer
        input.sampleTime = sampleTime
        defer { input.buffer = nil }
        output.frameLength = buffer.frameLength
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .sampleTimeValid
        timestamp.mSampleTime = sampleTime
        var flags: AudioUnitRenderActionFlags = []
        try Self.check(AudioUnitRender(unit, &flags, &timestamp, 0, buffer.frameLength, output.mutableAudioBufferList))
        sampleTime += Double(buffer.frameLength)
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
