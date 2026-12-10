import Accelerate
import AVFoundation
import CoreGraphics
import CoreImage
import WalavideoCore

/// Preview and export evaluate the same PSD state and mixed audio samples.
actor TachiePlaybackRenderer {
    static let shared = TachiePlaybackRenderer()
    private struct AudioInput: Equatable {
        let clips: [ExportCompositionBuilder.AudioClip]
        let frameRate: Double
        let output: ProjectAudioOutput
        let durationFrame: Int
        let urls: [UUID: URL]
    }
    private final class LevelJob {
        let id = UUID()
        let layerID: UUID
        let input: AudioInput
        let task: Task<[Float], Error>
        var waiters: Set<UUID>

        init(layerID: UUID, input: AudioInput, waiterID: UUID, task: Task<[Float], Error>) {
            self.layerID = layerID
            self.input = input
            self.waiters = [waiterID]
            self.task = task
        }
    }
    private var levels: [UUID: (input: AudioInput, values: [Float])] = [:]
    private var inFlight: [UUID: LevelJob] = [:]
    /// A composed frame is named by what decides it: the asset, the layers' visibility and the flips.
    private final class FrameKey: NSObject {
        let url: URL
        let layers: [PSDLayerNode]
        let horizontal: Bool
        let vertical: Bool

        init(url: URL, layers: [PSDLayerNode], horizontal: Bool, vertical: Bool) {
            self.url = url
            self.layers = layers
            self.horizontal = horizontal
            self.vertical = vertical
        }

        override var hash: Int {
            var hasher = Hasher()
            hasher.combine(url)
            hasher.combine(horizontal)
            hasher.combine(vertical)
            func combine(_ nodes: [PSDLayerNode]) {
                for node in nodes {
                    hasher.combine(node.isVisible)
                    combine(node.children)
                }
            }
            combine(layers)
            return hasher.finalize()
        }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? FrameKey else { return false }
            return url == other.url && horizontal == other.horizontal && vertical == other.vertical
                && layers == other.layers
        }
    }
    // Assets are immutable per URL. Speech and blinking take a few combinations of layers again and
    // again, so each composed frame is kept, up to a memory budget; NSCache may also evict it under
    // memory pressure. Keep CIImage's source across GPU renders.
    private let frames: NSCache<FrameKey, CIImage> = {
        let cache = NSCache<FrameKey, CIImage>()
        cache.totalCostLimit = 256 << 20
        return cache
    }()

    func render(settings: TachiePlayback, asset: TachieAsset, url: URL, objectID: UUID,
                time: Double, level: Float) throws -> CIImage {
        // A provisional common dBFS response, tuned with reference speech at sensitivity 40%.
        let db = level > 0 ? 20 * log10(Double(level)) : -.infinity
        let mouth = min(1, max(0, (db + 48 + (settings.sensitivity - 40) * 0.6) / 30))
        let start: Double
        if settings.randomBlink {
            var state = Self.blinkSeed(for: objectID)
            var current = Self.nextBlinkInterval(state: &state)
            var latest = current <= time ? current : -.infinity
            while current < time {
                current += Self.nextBlinkInterval(state: &state)
                if current <= time { latest = current }
            }
            start = latest
        } else if settings.blinkInterval > 0 {
            start = floor(time / settings.blinkInterval) * settings.blinkInterval
        } else {
            start = -.infinity
        }
        let phase = (time - start) / 0.1
        let eyes = phase >= 0 && phase < 1 ? 1 - abs(2 * phase - 1) : 1
        let document = TachiePlayback.animate(settings.applying(to: asset.document), mouth: mouth, eyes: eyes)
        try Task.checkCancellation()
        let horizontal = settings.flipHorizontal
        let vertical = settings.flipVertical
        let key = FrameKey(url: url, layers: document.layers, horizontal: horizontal, vertical: vertical)
        if let cached = frames.object(forKey: key) { return cached }
        let raster = try asset.compositor.render(document, flipHorizontal: horizontal, flipVertical: vertical)
        let image = CIImage(cgImage: raster)
        frames.setObject(image, forKey: key, cost: raster.bytesPerRow * raster.height)
        return image
    }

    private static func blinkSeed(for id: UUID) -> UInt64 {
        let bytes = id.uuid
        let high = UInt64(bytes.0) << 56 | UInt64(bytes.1) << 48 | UInt64(bytes.2) << 40 | UInt64(bytes.3) << 32
            | UInt64(bytes.4) << 24 | UInt64(bytes.5) << 16 | UInt64(bytes.6) << 8 | UInt64(bytes.7)
        let low = UInt64(bytes.8) << 56 | UInt64(bytes.9) << 48 | UInt64(bytes.10) << 40 | UInt64(bytes.11) << 32
            | UInt64(bytes.12) << 24 | UInt64(bytes.13) << 16 | UInt64(bytes.14) << 8 | UInt64(bytes.15)
        let mixed = high ^ low &* 0x9E3779B97F4A7C15
        return mixed == 0 ? 1 : mixed
    }

    private static func nextBlinkInterval(state: inout UInt64) -> Double {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        z = z ^ (z >> 31)
        let unit = Double(z >> 11) / Double(1 << 53)
        return 3.0 + unit * 3.0
    }

    private func cancelWaiter(_ waiterID: UUID, jobID: UUID) {
        guard let job = inFlight[jobID] else { return }
        job.waiters.remove(waiterID)
        if job.waiters.isEmpty {
            inFlight.removeValue(forKey: jobID)
            job.task.cancel()
        }
    }

    private func finishWaiter(_ waiterID: UUID, jobID: UUID) {
        guard let job = inFlight[jobID] else { return }
        job.waiters.remove(waiterID)
        inFlight.removeValue(forKey: jobID)
    }

    func audioLevel(monitorLayer: Int?, project: Project, frame: Int,
                            mediaURL: @escaping @Sendable (MediaRef) -> URL?,
                            mediaPixelSize: @escaping @Sendable (MediaRef) -> CGSize?) async throws -> Float {
        try Task.checkCancellation()
        guard let number = monitorLayer, number > 0 else { return 0 }
        guard project.timeline.layers.indices.contains(number - 1) else { return 0 }
        let layer = project.timeline.layers[number - 1]
        // Only the other layers in the containing space are excluded. A monitored space
        // reference still contributes the full mix from its own space.
        let excluded = Set(project.timeline.layers.lazy.filter { $0.id != layer.id }.flatMap { $0.objects.map(\.id) })
        let shouldInclude: @Sendable (Object) -> Bool = { !excluded.contains($0.id) }
        let clips = ExportCompositionBuilder.audioClips(in: project, mediaPixelSize: mediaPixelSize, shouldInclude: shouldInclude)
        var urls: [UUID: URL] = [:]
        for object in project.allObjects {
            for media in object.mediaReferences where media.kind == .audio || media.kind == .video {
                urls[media.token] = mediaURL(media)
            }
        }
        let input = AudioInput(clips: clips, frameRate: project.settings.frameRate, output: project.audioOutput,
            durationFrame: project.timeline.durationFrame, urls: urls)
        let values: [Float]
        if let cached = levels[layer.id], cached.input == input {
            values = cached.values
        } else {
            let waiterID = UUID()
            let job: LevelJob
            if let existing = inFlight.values.first(where: { $0.layerID == layer.id && $0.input == input }) {
                existing.waiters.insert(waiterID)
                job = existing
            } else {
                let task = Task.detached(priority: .userInitiated) { [urls] in
                    try await Self.analyze(project: project, mediaURL: { urls[$0.token] },
                                           mediaPixelSize: mediaPixelSize, shouldInclude: shouldInclude)
                }
                let created = LevelJob(layerID: layer.id, input: input, waiterID: waiterID, task: task)
                inFlight[created.id] = created
                job = created
            }
            let jobID = job.id
            let task = job.task
            let analyzed: [Float]
            do {
                analyzed = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    Task { await self.cancelWaiter(waiterID, jobID: jobID) }
                }
            } catch {
                finishWaiter(waiterID, jobID: jobID)
                throw error
            }
            finishWaiter(waiterID, jobID: jobID)
            try Task.checkCancellation()
            let activeLayers = Set(project.spaces.lazy.flatMap { $0.timeline.layers.lazy.map(\.id) })
            for id in levels.keys where !activeLayers.contains(id) {
                levels.removeValue(forKey: id)
            }
            levels[layer.id] = (input, analyzed)
            values = analyzed
        }
        let index = Int(Double(frame) / project.settings.frameRate * 50)
        return values.indices.contains(index) ? values[index] : 0
    }
    private nonisolated static func analyze(project: Project,
        mediaURL: @escaping @Sendable (MediaRef) -> URL?,
        mediaPixelSize: @escaping @Sendable (MediaRef) -> CGSize?,
        shouldInclude: @escaping @Sendable (Object) -> Bool) async throws -> [Float] {
        guard let audio = try await ExportCompositionBuilder.projectAudio(project: project,
            output: project.audioOutput == .ambisonics ? .binaural : project.audioOutput,
            mediaURL: mediaURL, shouldInclude: shouldInclude, mediaPixelSize: mediaPixelSize) else { return [] }
        let plan = try audio.plan(at: 0)
        let bins = Int((audio.frameCount + 959) / 960)
        var sums = [Double](repeating: 0, count: bins)
        var counts = [Int](repeating: 0, count: bins)
        while plan.sampleFrame < audio.frameCount {
            try Task.checkCancellation()
            let start = plan.sampleFrame
            let pcm = try await plan.render()
            for status in audio.processingErrors { try status.check() }
            let count = Int(min(Int64(pcm.frameLength), audio.frameCount - start))
            let channels = Int(pcm.format.channelCount)
            var offset = 0
            while offset < count {
                let position = Int(start) + offset
                let bin = position / 960
                let length = min(count - offset, 960 - position % 960)
                for channel in 0..<channels {
                    let samples = UnsafeBufferPointer(start: pcm.floatChannelData![channel] + offset, count: length)
                    sums[bin] += vDSP.sumOfSquares(vDSP.floatToDouble(samples))
                }
                counts[bin] += length * channels
                offset += length
            }
        }
        for status in audio.processingErrors { try status.check() }
        return zip(sums, counts).map { Float(sqrt($0 / Double($1))) }
    }

}
