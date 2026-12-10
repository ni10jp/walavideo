import AVFoundation

/// Keeps the timeline player's audio the shared PCM tree's. The player's own
/// clock stays the master; playback starts, or continues, only where that
/// audio is prepared. While preparing, video and audio wait together
/// (the design owner's choice of 2026-10-25); silence is never a substitute.
@MainActor
final class TimelineAudioPlayback {
    private let player: AVPlayer
    /// Whether the owner's own seek is in flight; a seek here would interrupt it.
    private let isSeeking: () -> Bool
    /// The producer's failure found while the player waits; no time passes then to report it.
    private let failed: () -> Void
    /// Whether a wait long enough to be noticed is in progress.
    private let waitingChanged: (Bool) -> Void
    private(set) var source: AudioPlaybackSource?
    private var rateObservation: NSKeyValueObservation?
    private var jumpObserver: NSObjectProtocol?
    private var waiting: (rate: Float, task: Task<Void, Never>)?
    private var monitor: Task<Void, Never>?
    private var settling: Task<Void, Never>?
    /// Misses before this count were flushed out of the player by a seek.
    private var flushedMisses: UInt64 = 0

    init(player: AVPlayer, isSeeking: @escaping () -> Bool, failed: @escaping () -> Void,
         waitingChanged: @escaping (Bool) -> Void) {
        self.player = player
        self.isSeeking = isSeeking
        self.failed = failed
        self.waitingChanged = waitingChanged
        rateObservation = player.observe(\.rate, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.rateChanged() }
        }
        jumpObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.timeJumpedNotification, object: nil, queue: .main
        ) { [weak self] note in
            let object = note.object as? AVPlayerItem
            Task { @MainActor in
                guard let self, object === self.player.currentItem else { return }
                self.source?.prepare(at: Self.frame(self.player.currentTime()))
                self.settle()
            }
        }
    }

    isolated deinit {
        if let jumpObserver { NotificationCenter.default.removeObserver(jumpObserver) }
        waiting?.task.cancel()
        monitor?.cancel()
        settling?.cancel()
    }

    /// Waits shorter than this finish before people become aware of them (HIG: Loading).
    private static let noticeableWait = Duration.seconds(1)

    static func frame(_ time: CMTime) -> Int64 {
        CMTimeConvertScale(time, timescale: 48_000, method: .roundHalfAwayFromZero).value
    }

    /// Preserve the requested playback speed when an edited clock replaces an
    /// object that is temporarily paused to prepare its audio.
    var playbackRate: Float { waiting?.rate ?? player.rate }

    /// The source belongs to the player's current object; the previous one is released.
    func attach(_ source: AudioPlaybackSource?) {
        waiting?.task.cancel()
        waiting = nil
        monitor?.cancel()
        monitor = nil
        waitingChanged(false)
        let previous = self.source
        self.source = source
        flushedMisses = source?.missCount ?? 0
        source?.prepare(at: Self.frame(player.currentTime()))
        if let previous { Task { await previous.stop() } }
        rateChanged()
        settle()
    }

    /// Start preparing where a seek is going, before the player reports the jump.
    func prepare(at time: CMTime) { source?.prepare(at: Self.frame(time)) }

    func checkStatus() throws { try source?.checkStatus() }

    private func isPrepared(_ source: AudioPlaybackSource) -> Bool {
        source.isReady(at: Self.frame(player.currentTime())) && source.missCount == flushedMisses
    }

    private func rateChanged() {
        guard let source else { return }
        let rate = player.rate
        if waiting != nil {
            if rate != 0 {
                waiting?.rate = rate
                player.pause()
            }
            return
        }
        guard rate != 0 else {
            monitor?.cancel()
            monitor = nil
            return
        }
        guard isPrepared(source) else { return hold(rate: rate, source: source) }
        if monitor == nil {
            // A shortfall while playing is handled like a start before preparation.
            monitor = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                    guard let self, let source = self.source, self.waiting == nil, self.player.rate != 0 else { continue }
                    if source.missCount != self.flushedMisses { self.hold(rate: self.player.rate, source: source) }
                }
            }
        }
    }

    /// While stopped, the player fetches audio after each seek, usually before the
    /// position is prepared. Once it is, fetch again in place so that pressing play
    /// finds prepared audio rather than waiting.
    private func settle() {
        settling?.cancel()
        guard let source else { return }
        let object = player.currentItem
        settling = Task { [weak self] in
            while let self, !Task.isCancelled, self.player.currentItem === object,
                  self.player.rate == 0, self.waiting == nil {
                let time = self.player.currentTime()
                if !self.isSeeking(), source.isReady(at: Self.frame(time)) {
                    let misses = source.missCount
                    guard misses != self.flushedMisses else { return }
                    if await self.player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero),
                       !Task.isCancelled {
                        self.flushedMisses = misses
                    }
                    // The fetch after this seek may itself have outrun the producer.
                    continue
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    private func hold(rate: Float, source: AudioPlaybackSource) {
        monitor?.cancel()
        monitor = nil
        player.pause()
        let object = player.currentItem
        let began = ContinuousClock.now
        waiting = (rate, Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.waiting = nil
                    self.waitingChanged(false)
                }
            }
            // Another seek may interrupt the one in place; prepare again from where the player is.
            while !Task.isCancelled, self.player.currentItem === object {
                let time = self.player.currentTime()
                let frame = Self.frame(time)
                source.prepare(at: frame)
                while !source.isReady(at: frame) || self.isSeeking() {
                    guard !Task.isCancelled else { return }
                    do { try source.checkStatus() } catch { return self.failed() }
                    try? await Task.sleep(for: .milliseconds(10))
                    guard !Task.isCancelled else { return }
                    if began.duration(to: .now) >= Self.noticeableWait { self.waitingChanged(true) }
                    if Self.frame(self.player.currentTime()) != frame { break }
                }
                // A seek during preparation supersedes this position. Wait for
                // the owner's seek to finish before flushing audio in place.
                guard !self.isSeeking(), Self.frame(self.player.currentTime()) == frame else { continue }
                // Silence the player fetched before preparation is discarded by seeking
                // in place. Without such silence its fetched audio is kept.
                let misses = source.missCount
                if misses != self.flushedMisses {
                    guard await self.player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) else { continue }
                }
                guard !Task.isCancelled, self.player.currentItem === object else { return }
                self.flushedMisses = misses
                guard let rate = self.waiting?.rate else { return }
                self.waiting = nil
                self.player.rate = rate
                return
            }
        })
    }
}
