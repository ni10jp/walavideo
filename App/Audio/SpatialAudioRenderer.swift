import AVFoundation
import AudioToolbox
import Foundation
import WalavideoCore

/// Final ACN/SN3D output boundary. Room response stays in the effect chain;
/// Apple's spatial mixer decodes the completed field for the declared destination.
final class SpatialAudioRenderer {
    enum Output: Equatable {
        case stereo, binaural

        var layout: SpatialAudioLayout {
            switch self { case .stereo: .stereo; case .binaural: .binaural }
        }
    }

    let inputFormat: AVAudioFormat
    let outputFormat: AVAudioFormat
    let maximumFrames: AVAudioFrameCount
    private let unit: AudioUnit
    private let source = Source()
    private var sampleTime = 0.0

    private final class Source {
        var input: AVAudioPCMBuffer?
        var startSample = 0.0
    }

    init(order: Int, maximumFrames: AVAudioFrameCount = 256, output: Output, offline: Bool) throws {
        let channels = try SpatialAudioLayout.ambisonics(order: order).channelCount
        guard maximumFrames > 0, maximumFrames <= UInt32.max / UInt32(MemoryLayout<Float>.size),
              let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_HOA_ACN_SN3D | UInt32(channels)),
              let outputFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw CocoaError(.coderInvalidValue)
        }
        inputFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        self.outputFormat = outputFormat
        self.maximumFrames = maximumFrames
        var description = AudioComponentDescription(componentType: kAudioUnitType_Mixer,
            componentSubType: kAudioUnitSubType_SpatialMixer, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw CocoaError(.featureUnsupported) }
        var instance: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &instance))
        guard let instance else { throw CocoaError(.featureUnsupported) }
        unit = instance
        // From this point every stored property is initialized; a throwing
        // initializer runs deinit, which owns the AudioUnit cleanup exactly once.
        try set(kAudioUnitProperty_MaximumFramesPerSlice, scope: kAudioUnitScope_Global, value: maximumFrames)
        try set(kAudioUnitProperty_StreamFormat, scope: kAudioUnitScope_Input, value: inputFormat.streamDescription.pointee)
        try set(kAudioUnitProperty_StreamFormat, scope: kAudioUnitScope_Output, value: outputFormat.streamDescription.pointee)
        try Self.check(AudioUnitSetProperty(unit, kAudioUnitProperty_AudioChannelLayout,
            kAudioUnitScope_Input, 0, layout.layout, UInt32(MemoryLayout<AudioChannelLayout>.size)))
        var outputLayout = AudioChannelLayout()
        outputLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        try set(kAudioUnitProperty_AudioChannelLayout, scope: kAudioUnitScope_Output, value: outputLayout)
        try set(kAudioUnitProperty_SpatialMixerSourceMode, scope: kAudioUnitScope_Input,
                value: AUSpatialMixerSourceMode.spatialMixerSourceMode_AmbienceBed.rawValue)
        try set(kAudioUnitProperty_SpatializationAlgorithm, scope: kAudioUnitScope_Input,
                value: AUSpatializationAlgorithm.spatializationAlgorithm_UseOutputType.rawValue)
        try set(kAudioUnitProperty_SpatialMixerOutputType, scope: kAudioUnitScope_Global,
                value: (output == .binaural ? AUSpatialMixerOutputType.spatialMixerOutputType_Headphones
                    : AUSpatialMixerOutputType.spatialMixerOutputType_ExternalSpeakers).rawValue)
        try set(kAudioUnitProperty_UsesInternalReverb, scope: kAudioUnitScope_Global, value: UInt32(0))
        try set(kAudioUnitProperty_SpatialMixerPersonalizedHRTFMode, scope: kAudioUnitScope_Global,
                value: AUSpatialMixerPersonalizedHRTFMode.off.rawValue)
        try set(kAudioUnitProperty_SpatialMixerEnableHeadTracking, scope: kAudioUnitScope_Global, value: UInt32(0))
        try set(kAudioUnitProperty_OfflineRender, scope: kAudioUnitScope_Global, value: UInt32(offline ? 1 : 0))
        let callback = AURenderCallbackStruct(inputProc: { ref, _, timestamp, _, frames, data in
            let source = Unmanaged<Source>.fromOpaque(ref).takeUnretainedValue()
            guard let data, let input = source.input, let samples = input.floatChannelData,
                  timestamp.pointee.mFlags.contains(.sampleTimeValid),
                  let offset = Int(exactly: timestamp.pointee.mSampleTime - source.startSample), offset >= 0,
                  offset <= Int(input.frameLength), Int(frames) <= Int(input.frameLength) - offset else {
                return kAudio_ParamError
            }
            let buffers = UnsafeMutableAudioBufferListPointer(data)
            guard buffers.count == Int(input.format.channelCount) else { return kAudio_ParamError }
            for channel in buffers.indices {
                buffers[channel].mData = UnsafeMutableRawPointer(samples[channel] + offset)
                buffers[channel].mDataByteSize = frames * UInt32(MemoryLayout<Float>.size)
                buffers[channel].mNumberChannels = 1
            }
            return noErr
        }, inputProcRefCon: Unmanaged.passUnretained(source).toOpaque())
        try set(kAudioUnitProperty_SetRenderCallback, scope: kAudioUnitScope_Input, value: callback)
        try Self.check(AudioUnitInitialize(unit))
    }

    deinit {
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    /// The unit's own history, from its declared tail and latency, in 48 kHz frames.
    /// A unit without a tail does not support the tail property (AUComponent.h).
    static func prerollFrames(order: Int, output: Output) throws -> Int64 {
        let renderer = try SpatialAudioRenderer(order: order, output: output, offline: true)
        var seconds = 0.0
        for property in [kAudioUnitProperty_TailTime, kAudioUnitProperty_Latency] {
            var value = 0.0
            var size = UInt32(MemoryLayout<Float64>.size)
            let status = AudioUnitGetProperty(renderer.unit, property, kAudioUnitScope_Global, 0, &value, &size)
            if property == kAudioUnitProperty_TailTime, status == kAudioUnitErr_InvalidProperty { continue }
            try check(status)
            guard value.isFinite, value >= 0 else { throw CocoaError(.coderInvalidValue) }
            seconds += value
        }
        return Int64((seconds * 48_000).rounded(.up))
    }

    /// Sequential blocks, including zero input when draining the native decoder.
    /// Source samples remain alive for the whole synchronous AudioUnitRender call.
    func render(input: AVAudioPCMBuffer, output: AVAudioPCMBuffer) throws {
        guard input.format == inputFormat, output.format == outputFormat,
              input.frameLength > 0, input.frameLength <= maximumFrames,
              output.frameCapacity >= input.frameLength else { throw CocoaError(.coderInvalidValue) }
        source.input = input
        source.startSample = sampleTime
        defer { source.input = nil }
        output.frameLength = input.frameLength
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .sampleTimeValid
        timestamp.mSampleTime = sampleTime
        var flags: AudioUnitRenderActionFlags = []
        try Self.check(AudioUnitRender(unit, &flags, &timestamp, 0, input.frameLength, output.mutableAudioBufferList))
        sampleTime += Double(input.frameLength)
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
