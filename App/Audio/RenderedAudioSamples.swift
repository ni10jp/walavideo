import AVFoundation

/// Sequential, non-realtime boundary from the common PCM graph to Core Media.
/// Core Media owns a copy of each block: encoder backpressure must not retain
/// pointers into the plan's reused buffers. No intermediate audio file or codec.
final class RenderedAudioSamples {
    var format: AVAudioFormat { plan.format }
    private let plan: AudioRenderPlan
    private let frameCount: Int64
    private let startFrame: Int64
    private var position: Int64 = 0

    /// `startFrame` is where the first delivered sample sits; earlier blocks only rebuild effect history.
    init(plan: AudioRenderPlan, frameCount: Int64, startFrame: Int64 = 0) throws {
        guard plan.sampleFrame <= startFrame, (startFrame - plan.sampleFrame) % Int64(plan.blockSize) == 0,
              frameCount > 0 else { throw CocoaError(.coderInvalidValue) }
        self.plan = plan
        self.frameCount = frameCount
        self.startFrame = startFrame
    }

    nonisolated(nonsending) func next() async throws -> CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>? {
        try Task.checkCancellation()
        guard position < frameCount else { return nil }
        while plan.sampleFrame < startFrame { _ = try await plan.render() }
        let pcm = try await plan.render()
        let count = AVAudioFrameCount(min(Int64(plan.blockSize), frameCount - position))
        let fullLength = pcm.frameLength
        pcm.frameLength = count
        defer { pcm.frameLength = fullLength }
        let data = CMReadOnlyDataBlockBuffer(CMMutableDataBlockBuffer(copying: pcm.audioBufferList))
        let sample = CMReadySampleBuffer(audioDataBuffer: data, formatDescription: format.formatDescription,
                                        sampleCount: Int(count),
                                        presentationTimeStamp: CMTime(value: position, timescale: 48_000))
        position += Int64(count)
        return sample
    }
}
