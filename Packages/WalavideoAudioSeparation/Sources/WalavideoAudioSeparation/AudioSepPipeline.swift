import AVFoundation
import Foundation

/// Runs AudioSep's CLAP text branch and spectral mask on Core AI.
public actor AudioSepPipeline {
    public static let sampleRate = 48_000
    public static let windowFrames = 5 * sampleRate
    public static let hopFrames = 3 * sampleRate
    private static let modelSampleRate = 32_000

    private let tokenizer: AudioSepTokenizer
    private let text: CoreAIModel
    private let mask: CoreAIModel
    private let spectrum: AudioSepSpectrum
    private let downsample: AVAudioConverter
    private let upsample: AVAudioConverter

    public init(directory: URL) async throws {
        tokenizer = try AudioSepTokenizer(contentsOf: directory.appending(path: "tokenizer.json"))
        text = try await CoreAIModel(url: directory.appending(path: "text.aimodel"), output: "condition")
        mask = try await CoreAIModel(url: directory.appending(path: "mask.aimodel"), output: "mask")
        spectrum = try AudioSepSpectrum()
        guard let projectFormat = AVAudioFormat(standardFormatWithSampleRate: Double(Self.sampleRate), channels: 1),
              let modelFormat = AVAudioFormat(standardFormatWithSampleRate: Double(Self.modelSampleRate), channels: 1),
              let downsample = AVAudioConverter(from: projectFormat, to: modelFormat),
              let upsample = AVAudioConverter(from: modelFormat, to: projectFormat) else {
            throw CocoaError(.featureUnsupported)
        }
        // Normal priming keeps sample time aligned with the original PCM.
        downsample.primeMethod = .normal
        upsample.primeMethod = .normal
        self.downsample = downsample
        self.upsample = upsample
    }

    /// One text embedding serves every window and channel for this classification.
    public func condition(for description: String) async throws -> [Float] {
        let tokens = try tokenizer.encode(description)
        let shape = [1, AudioSepTokenizer.length]
        return try await text.run(["token_ids": .integers(tokens.ids, shape), "mask": .floats(tokens.mask, shape)])
    }

    public func separate(_ audio: [Float], condition: [Float]) async throws -> [Float] {
        guard audio.count == Self.windowFrames, condition.count == 512 else { throw CocoaError(.coderInvalidValue) }
        let input = try Self.resample(audio, with: downsample, frames: spectrum.count)
        let features = try spectrum.transform(input)
        let result = try await mask.run([
            "magnitude": .floats(features.magnitudes, [1, 1, spectrum.frames, spectrum.bins]),
            "condition": .floats(condition, [1, 512])
        ])
        let target = try spectrum.reconstruct(result, reals: features.reals, imags: features.imags)
        return try Self.resample(target, with: upsample, frames: Self.windowFrames)
    }

    private static func resample(_ samples: [Float], with converter: AVAudioConverter, frames: Int) throws -> [Float] {
        guard let input = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: AVAudioFrameCount(frames)),
              let source = input.floatChannelData?[0], let destination = output.floatChannelData?[0] else {
            throw CocoaError(.coderInvalidValue)
        }
        input.frameLength = input.frameCapacity
        source.update(from: samples, count: samples.count)
        converter.reset()
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .endOfStream; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        if let error { throw error }
        guard status != .error, output.frameLength == output.frameCapacity else { throw CocoaError(.fileReadCorruptFile) }
        return Array(UnsafeBufferPointer(start: destination, count: frames))
    }
}
