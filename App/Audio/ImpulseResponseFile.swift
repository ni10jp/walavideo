import AVFoundation
import Foundation
import WalavideoCore

struct ImpulseResponseSamples: Sendable {
    let routing: ImpulseResponseRouting
    let sampleRate: Double
    /// Every output/input pair, output-major; the source file's channel order is resolved
    /// at this boundary. A pair the routing does not declare carries nothing: silence.
    let responses: [[Float]]

    func prepare(blockSize: Int = 256) throws -> PreparedImpulseResponse {
        try PreparedImpulseResponse(inputCount: routing.input.channelCount,
                                    outputCount: routing.output.channelCount,
                                    responses: responses, blockSize: blockSize)
    }
}

enum ImpulseResponseFile {
    /// Whole-file IR reading is off the render thread. A response is not trimmed or peak-normalized.
    static func read(url: URL, routing: ImpulseResponseRouting,
                     sampleRate: Double = 48_000) throws -> ImpulseResponseSamples {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        try routing.validate(fileChannelCount: Int(file.processingFormat.channelCount))
        guard sampleRate.isFinite, sampleRate > 0,
              let frames = AVAudioFrameCount(exactly: file.length), frames > 0,
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames)
        else { throw CocoaError(.fileReadCorruptFile) }
        try file.read(into: input)
        guard input.frameLength == frames, let channels = input.floatChannelData else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var samples: [[Float]]
        if file.processingFormat.sampleRate == sampleRate {
            samples = (0..<Int(input.format.channelCount)).map {
                Array(UnsafeBufferPointer(start: channels[$0], count: Int(frames)))
            }
        } else {
            samples = try convert(input, sampleRate: sampleRate)
        }
        guard samples.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isFinite) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let inputs = try routing.input.channelCount
        var responses = [[Float]](repeating: [Float](repeating: 0, count: samples[0].count),
                                  count: inputs * (try routing.output.channelCount))
        for path in routing.paths { responses[path.output * inputs + path.input] = samples[path.fileChannel] }
        return ImpulseResponseSamples(routing: routing, sampleRate: sampleRate, responses: responses)
    }

    /// Canonical response files store the declared paths in their file channels, not speaker order.
    static func write(_ response: ImpulseResponseSamples, to url: URL) throws {
        let count = response.routing.paths.count
        try response.routing.validate(fileChannelCount: count)
        guard response.responses.count == (try response.routing.input.channelCount)
                * (try response.routing.output.channelCount) else { throw CocoaError(.fileWriteUnknown) }
        guard response.sampleRate.isFinite, response.sampleRate > 0,
              let length = response.responses.first?.count,
              let frames = AVAudioFrameCount(exactly: length), frames > 0,
              response.responses.allSatisfy({ $0.count == length && $0.allSatisfy(\.isFinite) }),
              let format = pathFormat(sampleRate: response.sampleRate, channels: count),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let data = buffer.floatChannelData else { throw CocoaError(.fileWriteUnknown) }
        let inputs = try response.routing.input.channelCount
        for path in response.routing.paths {
            response.responses[path.output * inputs + path.input].withUnsafeBufferPointer {
                data[path.fileChannel].update(from: $0.baseAddress!, count: length)
            }
        }
        buffer.frameLength = frames
        var fileSettings = format.settings
        fileSettings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: url, settings: fileSettings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    private static func convert(_ input: AVAudioPCMBuffer, sampleRate: Double) throws -> [[Float]] {
        guard let format = pathFormat(sampleRate: sampleRate, channels: Int(input.format.channelCount)),
              let converter = AVAudioConverter(from: input.format, to: format),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // File channels are declared transfer paths, even if an imported file
        // carries a speaker layout. Override the converter's layout-based mapping.
        converter.channelMap = (0..<Int(input.format.channelCount)).map { NSNumber(value: $0) }
        var sent = false
        var result = [[Float]](repeating: [], count: Int(format.channelCount))
        // A sampled IR defines a convolution sum, not a continuously held audio level.
        // Resampling its time axis must preserve the integral (discrete DC gain).
        let coefficientScale = Float(input.format.sampleRate / sampleRate)
        while true {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                if sent { state.pointee = .endOfStream; return nil }
                sent = true
                state.pointee = .haveData
                return input
            }
            if let error { throw error }
            guard status != .error, let data = output.floatChannelData else {
                throw CocoaError(.fileReadCorruptFile)
            }
            for channel in result.indices {
                for index in 0..<Int(output.frameLength) {
                    result[channel].append(data[channel][index] * coefficientScale)
                }
            }
            if status == .endOfStream { return result }
        }
    }

    private static func pathFormat(sampleRate: Double, channels: Int) -> AVAudioFormat? {
        // An IR's file channels are transfer paths, not a standard speaker configuration.
        guard (1...Int(UInt16.max)).contains(channels),
              let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))
        else { return nil }
        return AVAudioFormat(standardFormatWithSampleRate: sampleRate, channelLayout: layout)
    }
}
