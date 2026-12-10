import AVFoundation
import CoreImage
import CoreVideo
import Foundation
import WalavideoCore

/// The inputs that decide which source frame an object shows at each local time.
/// Other edits keep the player and its decoded position.
struct PreviewVideoTiming: Sendable, Equatable {
    let object: Object
    /// The object's speed from the graph evaluation of its space.
    let speed: SpeedCurve
    let frameRate: Double

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.frameRate == rhs.frameRate && lhs.object.durationFrame == rhs.object.durationFrame
            && lhs.object.mediaParams?.sourceOffsetSeconds == rhs.object.mediaParams?.sourceOffsetSeconds
            && lhs.object.mediaParams?.tailMode == rhs.object.mediaParams?.tailMode
            && lhs.speed == rhs.speed
    }
}

/// AVFoundation decodes video; the project compositor owns effects and drawing.
/// The player reads a composition in object-local time whose segments are scaled by the object's
/// source-time mapping (AVCompositionTrack.h: a scaled segment is presented at source / target rate).
/// A changing speed therefore never re-times the player, which setRate(_:time:atHostTime:)
/// would do without waiting for media data (AVPlayer.h).
@MainActor
final class PreviewVideoSource {
    let url: URL
    let timing: PreviewVideoTiming
    private let player: AVPlayer
    private let output: AVPlayerVideoOutput
    private var request: (time: CMTime, rate: Float, frameRate: Double, hostTime: CMTime, revision: UUID?)?
    private var seekID: UUID?
    private var seekTime: CMTime?
    private var statusObservation: NSKeyValueObservation?
    private var loading: Task<Void, Never>?
    private(set) var image: CIImage?
    var onFrame: () -> Void = {}
    var onError: (Error) -> Void = { _ in }

    init(url: URL, timing: PreviewVideoTiming) {
        self.url = url
        self.timing = timing
        let specification = AVVideoOutputSpecification(tagCollections: [[.stereoView([])]])
        specification.defaultOutputSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_64RGBAHalf),
            kCVPixelBufferMetalCompatibilityKey as String: true,
            AVVideoAllowWideColorKey: true,
        ]
        output = AVPlayerVideoOutput(specification: specification)
        player = AVPlayer()
        player.isMuted = true
        // The project owns the end position; do not repeatedly restart at EOF.
        player.actionAtItemEnd = .none
        // setRate(_:time:atHostTime:) requires this to be false.
        player.automaticallyWaitsToMinimizeStalling = false
        player.videoOutput = output
        // Seeks wait for the object, not only the player; a failed object reports its error.
        statusObservation = player.observe(\.currentItem?.status, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self else { return }
                if let object = player.currentItem, object.status == .failed {
                    self.onError(object.error ?? CocoaError(.fileReadUnknown))
                } else {
                    self.seekToRequestedTime()
                }
            }
        }
        loading = Task { [weak self] in
            do {
                let asset = try await Self.composition(url: url, timing: timing)
                guard let self, !Task.isCancelled else { return }
                self.player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
                self.seekToRequestedTime()
            } catch is CancellationError {
            } catch {
                self?.onError(error)
            }
        }
    }

    /// The object's frames in object-local time, from the same mapping as its audio and export.
    nonisolated static func composition(url: URL, timing: PreviewVideoTiming) async throws -> AVComposition {
        let asset = MediaDurationResolver.asset(for: url)
        guard let source = try await asset.loadTracks(withMediaType: .video).first,
              let sourceDuration = await MediaDurationResolver.seconds(for: asset)
        else { throw CocoaError(.fileReadCorruptFile) }
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .video,
                                                      preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw CocoaError(.fileWriteUnknown) }
        track.preferredTransform = try await source.load(.preferredTransform)
        let fps = max(1, timing.frameRate)
        let duration = Double(max(1, timing.object.durationFrame)) / fps
        let segments = try ExportCompositionBuilder.mappedSegments(object: timing.object, speed: timing.speed, fps: fps,
            sourceDuration: sourceDuration, outputStart: 0, localLower: 0, localUpper: duration, timeScale: 1)
        for segment in segments {
            try track.insertTimeRange(segment.source, of: source, at: segment.destination.start)
            track.scaleTimeRange(CMTimeRange(start: segment.destination.start, duration: segment.source.duration),
                                 toDuration: segment.destination.duration)
        }
        // The mapping stops at the source end; the held last frame fills the rest of the object.
        let mappedEnd = segments.last?.destination.end ?? .zero
        let objectEnd = CMTime(seconds: duration, preferredTimescale: 60_000)
        if timing.object.mediaParams?.tailMode != .loop, mappedEnd < objectEnd {
            let sourceEnd = CMTime(seconds: sourceDuration, preferredTimescale: 60_000)
            let last = CMTimeRange(start: sourceEnd - CMTime(value: 100, timescale: 60_000), end: sourceEnd)
            try track.insertTimeRange(last, of: source, at: mappedEnd)
            track.scaleTimeRange(CMTimeRange(start: mappedEnd, duration: last.duration), toDuration: objectEnd - mappedEnd)
        }
        return composition
    }

    func update(seconds: Double, isPlaying: Bool, speedPercent: Double, frameRate: Double,
                hostTime: CMTime = CMClockGetTime(CMClockGetHostTimeClock()),
                playbackRate: Float = 1, revision: UUID? = nil) {
        let time = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        let sourceRate = max(0.001, speedPercent) / 100
        let rate = isPlaying ? Float(sourceRate) * playbackRate : 0
        let previous = request
        request = (time, rate, frameRate, hostTime, revision)
        guard let previous else {
            seek(to: time)
            return
        }
        let expectedTime = previous.time.seconds
            + (hostTime - previous.hostTime).seconds * Double(previous.rate)
        // Convert project-frame rounding to source time, independent of preview speed,
        // and account for conversion to CMTime.
        let tolerance = max(1, sourceRate) / max(1, frameRate) + 1 / Double(time.timescale)
        if previous.revision != revision
            || (rate == 0 && time != previous.time)
            || (time != previous.time
                && abs(time.seconds - expectedTime) > tolerance) {
            seek(to: time)
        } else {
            synchronize()
        }
    }

    private var isReady: Bool {
        player.status == .readyToPlay && player.currentItem?.status == .readyToPlay
    }

    private func synchronize() {
        guard seekTime == nil, let request, isReady else { return }
        let (time, rate, _, hostTime, _) = request
        if rate != 0 {
            if player.rate != rate {
                // Establish the shared host-time anchor on start or rate change.
                // Repeated retiming interrupts the decoder catching up after a seek.
                player.setRate(rate, time: time, atHostTime: hostTime)
            }
            sample(at: hostTime)
        } else {
            player.pause()
            sample()
        }
    }

    private func seek(to time: CMTime) {
        seekTime = time
        image = nil
        seekToRequestedTime()
    }

    private func seekToRequestedTime() {
        // QA1820: finish one seek before chasing the newest requested position.
        guard seekID == nil, let time = seekTime, isReady else { return }
        let seekID = UUID()
        self.seekID = seekID
        player.pause()
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.seekID == seekID else { return }
                guard finished, let request = self.request, self.isReady else {
                    // Interrupted or without a ready object: the object status observation seeks again.
                    self.seekID = nil
                    return
                }
                guard self.seekTime == time else {
                    self.seekID = nil
                    self.seekToRequestedTime()
                    return
                }
                // Preroll only lowers the latency of starting playback. It reports NO when interrupted
                // or when preroll is not possible (AVPlayer.h); the completed seek still has its frame.
                self.player.preroll(atRate: request.rate == 0 ? 1 : abs(request.rate)) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.seekID == seekID else { return }
                        self.seekID = nil
                        guard self.seekTime == time else {
                            self.seekToRequestedTime()
                            return
                        }
                        self.seekTime = nil
                        self.synchronize()
                    }
                }
            }
        }
    }

    func refreshIfNeeded() {
        if image == nil { synchronize() }
    }

    private func sample(at hostTime: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        guard let frame = output.sample(forHostTime: hostTime) else { return }
        let transform = frame.activeConfiguration.preferredTransform
        for tagged in frame.taggedBuffers {
            switch tagged.content {
            case let .pixelBuffer(buffer):
                image = buffer.withUnsafeBuffer { CIImage(cvPixelBuffer: $0) }.transformed(by: transform)
                onFrame()
                return
            case let .pixelSampleBuffer(sample):
                image = sample.content.withUnsafeBuffer { CIImage(cvPixelBuffer: $0) }.transformed(by: transform)
                onFrame()
                return
            case .dataSampleBuffer: continue
            @unknown default: continue
            }
        }
    }

    func stop() {
        loading?.cancel()
        player.pause()
        player.cancelPendingPrerolls()
        player.currentItem?.cancelPendingSeeks()
        request = nil
        seekID = nil
        seekTime = nil
        onFrame = {}
        onError = { _ in }
    }
}
