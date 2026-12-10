import AVFoundation
import MediaToolbox
import Synchronization

/// Swift DSP runs on one non-realtime producer. The player's tap is the native,
/// lock-free queue consumer; it never calls back into Swift. The producer keeps
/// the queue filled from the position the player plays, rebuilding the plan
/// with its preroll whenever that position jumps. Outside the producer, only
/// the native queue's atomic counters and the immutable tap are touched.
final class AudioPlaybackSource: @unchecked Sendable {
    let tap: MTAudioProcessingTap
    /// Frames that must be queued from a position before playback may start there.
    let readyFrames: AVAudioFrameCount
    private let queue: WalavideoAudioRenderQueue
    private let target = Target()
    private let producer: Task<Void, Never>

    /// The position the model asks for; taken once by the producer.
    private final class Target: Sendable {
        let value = Mutex<Int64?>(nil)
        let failure = Mutex<(any Error)?>(nil)
    }

    /// Ownership of the plans is the producer task's alone.
    private final class Worker: @unchecked Sendable {
        let audio: ExportCompositionBuilder.ProjectAudio
        let queue: WalavideoAudioRenderQueue
        let blockSize: Int
        var plan: AudioRenderPlan?

        init(audio: ExportCompositionBuilder.ProjectAudio, queue: WalavideoAudioRenderQueue, blockSize: Int) {
            self.audio = audio
            self.queue = queue
            self.blockSize = blockSize
        }

        /// The plan's history is rebuilt before `frame`; only later blocks are queued.
        /// A newer position abandons the preparation.
        func start(at frame: Int64, superseded: () -> Bool) async throws {
            plan = nil
            queue.reset(to: frame)
            let plan = try audio.plan(at: frame, blockSize: blockSize)
            while plan.sampleFrame < frame {
                try Task.checkCancellation()
                if superseded() { return }
                _ = try await plan.render()
            }
            self.plan = plan
        }

        /// A newer position stops the refill.
        func fill(interrupted: () -> Bool) async throws {
            guard let plan else { return }
            while queue.capacityFrames - queue.bufferedFrames >= blockSize, !interrupted() {
                try Task.checkCancellation()
                try check(queue.errorStatus)
                try check(queue.enqueue(try await plan.render()))
            }
        }
    }

    init(audio: ExportCompositionBuilder.ProjectAudio, channels: AVAudioChannelCount,
         capacityFrames: AVAudioFrameCount = 1 << 18, readyFrames: AVAudioFrameCount = 8_192,
         blockSize: Int = 256) throws {
        // Half the capacity is the kept history; the rest holds what is ahead.
        guard readyFrames + AVAudioFrameCount(blockSize) <= capacityFrames / 2 else { throw CocoaError(.coderInvalidValue) }
        let queue = try WalavideoAudioRenderQueue(channelCount: channels, capacityFrames: capacityFrames)
        self.queue = queue
        self.readyFrames = readyFrames
        tap = try queue.makeTap()
        let worker = Worker(audio: audio, queue: queue, blockSize: blockSize)
        let target = target
        producer = Task.detached(priority: .userInitiated) {
            let queue = worker.queue
            do {
                while true {
                    try Task.checkCancellation()
                    try check(queue.errorStatus)
                    // The playback owner supplies transport positions. The tap can prefetch
                    // ahead of a seek and reports a miss without discarding earlier samples.
                    let frame = target.value.withLock { value in defer { value = nil }; return value }
                    if let frame, worker.plan == nil || frame < queue.earliestFrame || frame > queue.writeFrame {
                        try await worker.start(at: frame) { target.value.withLock { $0 != nil } }
                        continue
                    }
                    try await worker.fill { target.value.withLock { $0 != nil } }
                    // Refill before half of the audio ahead of the player is spent; a
                    // twice-speed player consumes 96 000 frames a second.
                    let ahead = max(0, queue.writeFrame - queue.readFrame)
                    try await Task.sleep(for: .seconds(max(0.005, Double(ahead) / 192_000)))
                }
            } catch is CancellationError {
            } catch {
                target.failure.withLock { if $0 == nil { $0 = error } }
                let native = error as NSError
                let code = native.domain == NSOSStatusErrorDomain
                    ? (OSStatus(exactly: native.code) ?? kAudio_ParamError) : kAudio_ParamError
                queue.recordError(code)
            }
        }
    }

    deinit { producer.cancel() }

    /// Prepare from a 48 kHz timeline frame; a later request replaces it.
    func prepare(at frame: Int64) {
        target.value.withLock { $0 = frame }
    }

    /// Readable samples from `frame`, whether or not the player has fetched some already.
    func isReady(at frame: Int64) -> Bool {
        queue.earliestFrame <= frame && queue.writeFrame - frame >= Int64(readyFrames)
    }

    /// Silence the tap has had to output for want of samples, since creation.
    var missCount: UInt64 { queue.missCount }

    func checkStatus() throws {
        if let error = target.failure.withLock({ $0 }) { throw error }
        try check(queue.errorStatus)
    }

    /// Await this when replacing the source, to release DSP state promptly.
    func stop() async {
        producer.cancel()
        await producer.value
    }
}

private func check(_ status: OSStatus) throws {
    if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
}
