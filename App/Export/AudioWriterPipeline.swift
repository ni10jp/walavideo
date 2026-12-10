import AVFoundation

/// One PCM-to-encoder path, owned exclusively by the export's audio task.
final class AudioWriterPipeline: @unchecked Sendable {
    private let samples: RenderedAudioSamples
    private let receiver: AVAssetWriterInput.SampleBufferReceiver
    private let processingErrors: [AudioProcessingStatus]
    let durationSeconds: Double

    private init(
        samples: RenderedAudioSamples,
        receiver: AVAssetWriterInput.SampleBufferReceiver,
        processingErrors: [AudioProcessingStatus],
        durationSeconds: Double
    ) {
        self.samples = samples
        self.receiver = receiver
        self.processingErrors = processingErrors
        self.durationSeconds = durationSeconds
    }

    /// Takes exclusive ownership of the sequential plan. The caller must not
    /// render it again while this writer runs.
    static func make(
        writer: AVAssetWriter, plan: AudioRenderPlan, frameCount: Int64, startFrame: Int64 = 0,
        outputSettings: [String: Any],
        processingErrors: [AudioProcessingStatus] = []
    ) throws -> AudioWriterPipeline {
        let samples = try RenderedAudioSamples(plan: plan, frameCount: frameCount, startFrame: startFrame)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: outputSettings,
                                      sourceFormatHint: samples.format.formatDescription)
        return AudioWriterPipeline(samples: samples, receiver: writer.inputReceiver(for: input),
                                   processingErrors: processingErrors, durationSeconds: Double(frameCount) / 48_000)
    }

    func appendAll(progress: @escaping @Sendable (Double, Bool) async -> Void) async throws {
        var completedSeconds = 0.0
        var lastProgressUpdate = ContinuousClock.now
        while let sample = try await samples.next() {
            try Task.checkCancellation()
            let end = sample.outputPresentationTimeStamp + sample.outputDuration
            for status in processingErrors { try status.check() }
            let ready = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(sample)
            // Keep the wait cancellable even when the video input cannot supply more frames.
            while try !receiver.appendImmediately(ready) {
                try await Task.sleep(for: .milliseconds(1))
            }
            if end.isNumeric { completedSeconds = max(completedSeconds, end.seconds) }
            let now = ContinuousClock.now
            if lastProgressUpdate.duration(to: now) >= .milliseconds(100) {
                await progress(completedSeconds, false)
                lastProgressUpdate = now
            }
        }
        for status in processingErrors { try status.check() }
        receiver.finish()
        await progress(completedSeconds, true)
    }
}

