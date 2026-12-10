import AVFoundation

// Run with xcrun swift outside the app sandbox: codec services must be reachable.
print(ProcessInfo.processInfo.operatingSystemVersionString)
let directory = FileManager.default.temporaryDirectory.appending(path: "walavideo-aac-capabilities-\(UUID())")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
for rate in [48_000.0, 88_200.0, 96_000.0] {
    let input = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
    let output = AVAudioFormat(settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: rate, AVNumberOfChannelsKey: 2])!
    guard let converter = AVAudioConverter(from: input, to: output) else {
        print("Unavailable: \(rate)")
        continue
    }
    for strategy in [AVAudioBitRateStrategy_Constant, AVAudioBitRateStrategy_LongTermAverage, AVAudioBitRateStrategy_VariableConstrained, AVAudioBitRateStrategy_Variable] {
        converter.bitRateStrategy = strategy
        print("rate=\(rate), strategy=\(strategy), bitrates=\(converter.applicableEncodeBitRates ?? []), sampleRates=\(converter.applicableEncodeSampleRates ?? [])")
    }
}
for bitrate in [320_000, 384_000, 576_000] {
    let url = directory.appending(path: "walavideo-aac-\(bitrate).m4a")
    do {
        do {
            let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: bitrate])
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000)!
            buffer.frameLength = 48_000
            for c in 0..<2 { for f in 0..<48_000 { buffer.floatChannelData![c][f] = Float(sin(Double(f) * 2 * .pi * 440 / 48_000)) * 0.2 } }
            try file.write(from: buffer)
        }
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .audio)[0]
        print("requested=\(bitrate), actual=\(try await track.load(.estimatedDataRate))")
    } catch { print("requested=\(bitrate), error=\(error)") }
}
