import AppKit
import AVFoundation
import Combine
import CoreImage
import CoreVideo
import QuartzCore
import SwiftUI
import WalavideoCore

struct ProjectPreviewRequest: Equatable, Sendable {
    let project: Project
    var spaceID: UUID? = nil
    var frame: Int
    let isPlaying: Bool
    var pixelScale: CGFloat
    let urls: [UUID: URL]
    let videoURLs: [UUID: URL]
    let sizes: [UUID: CGSize]
    let durations: [UUID: Double]
    var playbackRate: Float = 1
    var revision = UUID()

    /// Present completed frames in order while a newer edit or seek is being prepared.
    /// Transport and output changes still invalidate the old surface.
    func canPresent(over latest: Self, renderedSize: CGSize) -> Bool {
        guard (spaceID ?? project.rootSpaceID) == (latest.spaceID ?? latest.project.rootSpaceID),
              isPlaying == latest.isPlaying, playbackRate == latest.playbackRate,
              pixelScale == latest.pixelScale,
              project.settings.frameRate == latest.project.settings.frameRate,
              project.settings.dynamicRange == latest.project.settings.dynamicRange else { return false }
        if frame == latest.frame, sizes == latest.sizes, project == latest.project { return true }
        return (try? latest.evaluatedSpaceSize()) == renderedSize
    }

    func evaluatedSpaceSize() throws -> CGSize {
        try AppObjectPlacementResolver.resolvingSpaceDimensions(in: project,
            spaceID: spaceID ?? project.rootSpaceID, frame: frame,
            mediaPixelSize: { sizes[$0.token] }).rootSpace.pixelSize
    }

    var space: Space { project.spaces[project.spaceIndex(spaceID ?? project.rootSpaceID)] }

    var media: ProjectFrameRenderer.MediaResolver {
        .init(urlForMedia: { urls[$0.token] }, pixelSizeForMedia: { sizes[$0.token] },
              waveformForMedia: { _ in nil }, durationForMedia: { durations[$0.token] })
    }

    struct Video: Sendable {
        let id: SpaceMediaPath
        let url: URL
        let timing: PreviewVideoTiming
        /// Object-local time: the position in the object's composition.
        let seconds: Double
        /// Rate of the object's composition relative to the project, from enclosing references.
        let speedPercent: Double
    }

    func videos(compositionCache: TimelineCompositionCache) -> [Video] {
        guard !videoURLs.isEmpty else { return [] }
        let fps = max(1, project.settings.frameRate)
        var evaluators: [UUID: SpaceGraphEvaluator] = [:]
        return project.visibleObjects(atFrame: frame, spaceID: spaceID,
            compositionOrder: compositionCache.compositionOrder, durationFrame: compositionCache.durationFrame,
            makeEvaluator: { id, time in
            AppObjectPlacementResolver.graphEvaluator(project: project, spaceID: id, time: time,
                mediaPixelSize: { sizes[$0.token] }, compositionCache: compositionCache)
        }).compactMap { entry in
            let object = entry.object
            guard object.kind == .video, let ref = object.media, let url = videoURLs[ref.token] else { return nil }
            let evaluator: SpaceGraphEvaluator
            if let existing = evaluators[entry.spaceID] {
                evaluator = existing
            } else {
                evaluator = AppObjectPlacementResolver.graphEvaluator(project: project, spaceID: entry.spaceID, time: 0,
                    mediaPixelSize: { sizes[$0.token] }, compositionCache: compositionCache)
                evaluators[entry.spaceID] = evaluator
            }
            return Video(id: entry.path, url: url,
                timing: PreviewVideoTiming(object: object, speed: evaluator.speedCurve(of: object),
                    frameRate: fps),
                seconds: Double(entry.frame - object.startFrame) / fps,
                speedPercent: entry.playbackRate * 100)
        }
    }
}

struct ProjectPreviewFrame: Sendable {
    let image: CVReadOnlyPixelBuffer
    let request: ProjectPreviewRequest
    let spaceSize: CGSize
    let objectBoundaries: [ProjectFrameRenderer.ObjectBoundary]
}

/// Only this actor touches its source caches. GPU work and decoding never run in a view body.
actor ProjectPreviewWorker {
    private let renderer: ProjectFrameRenderer
    private var pool: CVMutablePixelBuffer.Pool?
    private final class SurfaceRender {
        let image: CIImage
        let scale: CGFloat
        let isHDR: Bool
        let task: Task<CVReadOnlyPixelBuffer, Error>

        init(image: CIImage, scale: CGFloat, isHDR: Bool, task: Task<CVReadOnlyPixelBuffer, Error>) {
            self.image = image
            self.scale = scale
            self.isHDR = isHDR
            self.task = task
        }
    }
    private var surfaceRender: SurfaceRender?
    /// One thread and context per concurrent draw, shared by every preview of the app: a context plans
    /// one render task at a time. Its context is used only on its thread, which other threads reach
    /// only through `perform(_:on:with:waitUntilDone:)`.
    private final class DrawingLane: @unchecked Sendable {
        let thread: Thread
        let context = EffectFrameRasterizer.makeVideoContext(name: "walavideo preview")

        init() {
            // Core Image walks the compositing graph synchronously inside startTask. Its recursion
            // can exhaust a cooperative thread's stack before a render task is returned.
            thread = Thread {
                RunLoop.current.add(Port(), forMode: .default)
                CFRunLoopRun()
            }
            thread.name = "walavideo preview rendering"
            thread.qualityOfService = .userInitiated
            thread.stackSize = 8 * 1024 * 1024
            thread.start()
        }
    }
    private static let drawingLanes = (0..<EffectFrameRasterizer.concurrentVideoDraws).map { _ in DrawingLane() }
    private var draws = 0

    init(compositionCache: TimelineCompositionCache = TimelineCompositionCache()) {
        renderer = ProjectFrameRenderer(compositionCache: compositionCache)
    }

    /// `ProjectFrameRenderer` keeps mutable caches and is not reentrant. Calls arriving while the actor awaits
    /// another frame's composition wait here, in order; the GPU wait of earlier frames is not part of this.
    private var isComposing = false
    private var compositionWaiters: [CheckedContinuation<Void, Never>] = []

    private func beginComposition() async {
        if isComposing {
            await withCheckedContinuation { compositionWaiters.append($0) }
        } else {
            isComposing = true
        }
    }

    private func endComposition() {
        if compositionWaiters.isEmpty {
            isComposing = false
        } else {
            compositionWaiters.removeFirst().resume()
        }
    }

    func render(_ request: ProjectPreviewRequest, videoFrames: [SpaceMediaPath: CIImage]) async throws -> ProjectPreviewFrame {
        await beginComposition()
        let frame: ProjectFrameRenderer.CompositionFrame
        do {
            frame = try await renderer.compositionFrame(
                project: request.project, frame: request.frame, media: request.media,
                spaceID: request.spaceID,
                videoFrames: videoFrames
            )
        } catch {
            endComposition()
            throw error
        }
        endComposition()
        let image = frame.image
        try Task.checkCancellation()
        // Keep effect units in project pixels; scale only the final render target.
        let scale = min(1, max(request.pixelScale, 0.001))
        let isHDR = request.project.settings.dynamicRange == .hdrHLG
        // Consecutive requests can share the same graph even while its pixels are still being drawn.
        let render: SurfaceRender
        if let surfaceRender, surfaceRender.image === image, surfaceRender.scale == scale, surfaceRender.isHDR == isHDR {
            render = surfaceRender
        } else {
            let output = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            var attributes = CVPixelBufferCreationAttributes(
                pixelFormatType: .init(rawValue: isHDR ? kCVPixelFormatType_64RGBALE : kCVPixelFormatType_32BGRA),
                size: .init(width: max(1, Int(ceil(output.extent.width))), height: max(1, Int(ceil(output.extent.height)))),
                compatibility: [.metalTexture]
            )
            attributes.backing = .ioSurface
            let pool: CVMutablePixelBuffer.Pool
            if let existing = self.pool, existing.pixelBufferAttributes == attributes {
                pool = existing
            } else {
                pool = try CVMutablePixelBuffer.Pool(pixelBufferAttributes: attributes)
                self.pool = pool
            }
            // Lanes are taken in turn. A lane still drawing an earlier frame, of this preview or
            // another, takes the next one after it in its own run loop.
            let lane = Self.drawingLanes[draws % Self.drawingLanes.count]
            draws += 1
            let task = Task { [lane] in
                try await withCheckedThrowingContinuation { continuation in
                    let draw = BlockOperation {
                        continuation.resume(with: autoreleasepool {
                            Result { try Self.draw(output, into: pool.makeMutablePixelBuffer(), isHDR: isHDR, context: lane.context) }
                        })
                    }
                    draw.perform(#selector(Operation.start), on: lane.thread, with: nil, waitUntilDone: false)
                }
            }
            render = SurfaceRender(image: image, scale: scale, isHDR: isHDR, task: task)
            surfaceRender = render
        }

        do {
            let completed = try await render.task.value
            return .init(image: completed, request: request, spaceSize: image.extent.size,
                objectBoundaries: frame.objectBoundaries)
        } catch {
            if surfaceRender === render { surfaceRender = nil }
            throw error
        }
    }

    /// The buffer is written only inside `withUnsafeBuffer` and becomes read-only after the render task completes.
    private nonisolated static func draw(_ output: CIImage, into buffer: consuming CVMutablePixelBuffer, isHDR: Bool,
                                         context: CIContext) throws -> CVReadOnlyPixelBuffer {
        // Use 16-bit HLG for presentation: preserve highlight precision and alpha,
        // and let the compositor tone map when display headroom changes.
        try buffer.withUnsafeBuffer { buffer in
            CVBufferSetAttachments(buffer, [
                kCVImageBufferColorPrimariesKey: isHDR
                    ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_P3_D65,
                kCVImageBufferTransferFunctionKey: isHDR
                    ? kCVImageBufferTransferFunction_ITU_R_2100_HLG : kCVImageBufferTransferFunction_sRGB,
                kCVImageBufferAlphaChannelModeKey: kCVImageBufferAlphaChannelMode_PremultipliedAlpha,
            ] as CFDictionary, .shouldPropagate)
            let destination = CIRenderDestination(pixelBuffer: buffer)
            let task = try context.startTask(toRender: output, to: destination)
            try task.waitUntilCompleted()
        }
        return CVReadOnlyPixelBuffer(buffer)
    }
}

@MainActor
final class ProjectPreviewRenderer {
    private(set) var image: CVReadOnlyPixelBuffer?
    private let compositionCache = TimelineCompositionCache()
    private lazy var worker = ProjectPreviewWorker(compositionCache: compositionCache)
    private var sources: [SpaceMediaPath: PreviewVideoSource] = [:]
    private var current: ProjectPreviewRequest?
    // A display tick changes the frame of the snapshot without changing its timeline.
    private var lastFrame: Int?
    private var pending: (request: ProjectPreviewRequest, hostTime: CMTime)?
    private var preparing: ProjectPreviewRequest?
    /// Frames handed to the worker, oldest first. They are presented in this order.
    private var flights: [(id: UUID, task: Task<Void, Never>)] = []
    /// While frames are drawn, one per drawing lane of the worker, the next frame's composition is built.
    private static let maxFlights = EffectFrameRasterizer.concurrentVideoDraws
    private var updatePending = false
    private var reportedRenderFailure: (revision: UUID, domain: String, code: Int)?
    var pixelScale: CGFloat? { current?.pixelScale }
    var needsDisplayLink: Bool {
        current?.isPlaying == true || (preparing != nil && sources.values.contains { $0.image == nil })
    }
    var onSchedulingChanged: () -> Void = {}
    var onError: (Error) -> Void = { _ in }
    var onImage: (ProjectPreviewFrame) -> Void = { _ in }

    /// Layout and edits update the snapshot; playback advances only on the display link.
    func update(_ request: ProjectPreviewRequest) {
        guard request != current else { return }
        if request.isPlaying {
            lastFrame = nil
            current = request
            // A view snapshot may carry an older UI time. Playback frames are
            // submitted only by advance(to:hostTime:) on the display link.
            pending = nil
            onSchedulingChanged()
        } else {
            submit(request)
        }
    }

    func submit(_ request: ProjectPreviewRequest,
                hostTime: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        lastFrame = nil
        queue(request, hostTime: hostTime)
    }

    private func queue(_ request: ProjectPreviewRequest, hostTime: CMTime) {
        current = request
        pending = (request, hostTime)
        // A request still waiting for decoded video or a free render slot has no completed image
        // to preserve. Prepare the newest position instead of holding every later object behind it.
        preparing = nil
        prepareNext()
    }

    /// Keep the complete composition at one time while its video sources seek.
    private func prepareNext() {
        guard preparing == nil, let next = pending else { return }
        pending = nil
        let request = next.request
        preparing = request
        // Synchronous onFrame callbacks must wait for the complete source update.
        updatePending = true
        let videos = request.videos(compositionCache: compositionCache)
        let active = Set(videos.map(\.id))
        for id in sources.keys where !active.contains(id) {
            sources.removeValue(forKey: id)?.stop()
        }
        for video in videos {
            let id = video.id
            if sources[id]?.url != video.url || sources[id]?.timing != video.timing {
                sources[id]?.stop()
                let source = PreviewVideoSource(url: video.url, timing: video.timing)
                source.onFrame = { [weak self] in
                    self?.enqueue()
                    self?.onSchedulingChanged()
                }
                source.onError = { [weak self] in self?.onError($0) }
                sources[id] = source
            }
            sources[id]?.update(seconds: video.seconds, isPlaying: request.isPlaying,
                                speedPercent: video.speedPercent,
                                frameRate: request.project.settings.frameRate, hostTime: next.hostTime,
                                playbackRate: request.playbackRate, revision: request.revision)
        }
        updatePending = false
        enqueue()
        onSchedulingChanged()
    }

    /// AVPlayerVideoOutput may temporarily have no sample even after a seek completes.
    func refreshVideoFrames() {
        for source in sources.values { source.refreshIfNeeded() }
    }

    /// Advance the existing project snapshot without rebuilding its media maps in SwiftUI.
    func advance(to time: CMTime, hostTime: CMTime) {
        guard var request = current, time.seconds.isFinite else { return }
        let lastFrame = self.lastFrame ?? (request.space.timeline.durationFrame - 1)
        self.lastFrame = lastFrame
        let frame = TimelineMath.clampFrame(
            Int((time.seconds * max(1, request.project.settings.frameRate)).rounded()),
            max: lastFrame
        )
        // Retry missing video data without rebuilding an unchanged composition.
        guard pending != nil || frame != request.frame else {
            refreshVideoFrames()
            return
        }
        request.frame = frame
        queue(request, hostTime: hostTime)
    }

    /// Hands the prepared composition to the worker. While one frame renders on the GPU,
    /// the next frame's composition is built, so CPU and GPU work overlap.
    private func enqueue() {
        guard !updatePending, flights.count < Self.maxFlights, let request = preparing,
              sources.values.allSatisfy({ $0.image != nil }) else { return }
        let frames = sources.compactMapValues(\.image)
        let id = UUID()
        let previous = flights.last?.task
        let worker = worker
        let task = Task { [weak self] in
            let outcome: Result<ProjectPreviewFrame, Error>
            do {
                outcome = .success(try await worker.render(request, videoFrames: frames))
            } catch {
                outcome = .failure(error)
            }
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            self.flights.removeAll { $0.id == id }
            self.finish(outcome, of: request)
            self.prepareNext()
            self.enqueue()
        }
        flights.append((id, task))
        preparing = nil
        prepareNext()
    }

    private func finish(_ outcome: Result<ProjectPreviewFrame, Error>, of request: ProjectPreviewRequest) {
        switch outcome {
        case let .success(result):
            if let latest = current, request.canPresent(over: latest, renderedSize: result.spaceSize) {
                reportedRenderFailure = nil
                image = result.image
                onImage(result)
            }
        case let .failure(error):
            guard !(error is CancellationError) else { return }
            let failure = error as NSError
            let reported = reportedRenderFailure
            if current?.revision == request.revision,
               reported?.revision != request.revision || reported?.domain != failure.domain || reported?.code != failure.code {
                reportedRenderFailure = (request.revision, failure.domain, failure.code)
                onError(error)
            }
        }
    }

    func stop() {
        current = nil
        lastFrame = nil
        pending = nil
        preparing = nil
        updatePending = false
        reportedRenderFailure = nil
        for flight in flights { flight.task.cancel() }
        flights.removeAll()
        for source in sources.values { source.stop() }
        sources.removeAll()
        image = nil
        onSchedulingChanged()
    }
}

struct ProjectPreviewImage: View {
    let model: EditorModel
    let pixelScale: CGFloat
    var frame: Int? = nil
    var spaceID: UUID? = nil

    private func request(for objects: [Object]) -> ProjectPreviewRequest {
        var urls: [UUID: URL] = [:]
        var videoURLs: [UUID: URL] = [:]
        let videoTokens = Set(objects.lazy.filter { $0.kind == .video }.compactMap { $0.media?.token })
        func resolve(_ media: MediaRef) {
            if urls[media.token] == nil { urls[media.token] = model.resolvedURL(for: media) }
            if videoTokens.contains(media.token), videoURLs[media.token] == nil {
                videoURLs[media.token] = model.resolvedPreviewURL(for: media)
            }
        }
        for object in objects {
            for media in object.mediaReferences { resolve(media) }
        }
        for space in model.project.spaces {
            for media in space.mediaReferences { resolve(media) }
        }
        // During playback, currentFrame belongs to the timeline UI. The display
        // link advances rendering directly from the player's timebase instead.
        let isPlaying = frame == nil && spaceID == nil && model.isPlaying && !model.isSeekingTimelinePlayer
        let seconds = model.timelinePlayer.currentTime().seconds
        let displayFrame = frame ?? (isPlaying && seconds.isFinite
            ? TimelineMath.clampFrame(
                Int((seconds * max(1, model.project.settings.frameRate)).rounded()),
                max: model.lastFrame
            )
            : model.currentFrame)
        return ProjectPreviewRequest(
            project: model.evaluatedProjectSnapshot, spaceID: spaceID ?? model.editingSpaceID, frame: displayFrame, isPlaying: isPlaying,
            pixelScale: pixelScale, urls: urls, videoURLs: videoURLs,
            sizes: model.mediaPixelSizes, durations: model.mediaDurations,
            playbackRate: isPlaying ? model.timelinePlayer.rate : 0, revision: model.previewRevision
        )
    }

    var body: some View {
        let _ = model.genAIStateRefresh
        let objects = model.project.allObjects
        let mediaObjects = objects.filter { $0.media != nil }
        ProjectPreviewImageView(request: request(for: objects), model: model,
            sharesMainPreview: frame == nil && spaceID == nil)
        .task(id: mediaObjects.map { $0.media?.token }) {
            for object in mediaObjects {
                if let media = object.media {
                    await model.loadPixelSizeIfNeeded(for: media, kind: object.kind, showsProgress: false)
                }
            }
        }
    }
}

/// Display the GPU-backed surface directly, without making a per-frame NSImage.
private struct ProjectPreviewImageView: NSViewRepresentable {
    let request: ProjectPreviewRequest
    let model: EditorModel
    let sharesMainPreview: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ProjectPreviewSurface {
        let view = ProjectPreviewSurface()
        let layer = CALayer()
        layer.contentsGravity = .resize
        layer.toneMapMode = .ifSupported
        layer.actions = ["contents": NSNull()]
        // Install a hosting layer before enabling it, so AppKit does not redraw
        // its contents into a view backing store when window focus changes.
        view.layer = layer
        view.wantsLayer = true
        context.coordinator.renderer.onImage = { [weak layer, weak coordinator = context.coordinator] frame in
            guard let coordinator, let model = coordinator.model else { return }
            let request = frame.request
            if coordinator.sharesMainPreview {
                guard request.spaceID == model.editingSpaceID,
                      request.isPlaying == (model.timelinePlayer.timeControlStatus == .playing && !model.isSeekingTimelinePlayer),
                      request.playbackRate == (request.isPlaying ? model.timelinePlayer.rate : 0) else { return }
            }
            layer?.preferredDynamicRange = request.project.settings.dynamicRange == .hdrHLG ? .high : .standard
            frame.image.withUnsafeBuffer { layer?.contents = $0 }
            if coordinator.sharesMainPreview { model.previewSurface.send(frame) }
        }
        let link = view.displayLink(target: context.coordinator,
                                    selector: #selector(Coordinator.displayFrame(_:)))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        context.coordinator.displayLink = link
        context.coordinator.renderer.onSchedulingChanged = { [weak coordinator = context.coordinator] in
            guard let coordinator, let link = coordinator.displayLink else { return }
            let paused = !coordinator.renderer.needsDisplayLink
            if link.isPaused != paused { link.isPaused = paused }
        }
        return view
    }

    func updateNSView(_ view: ProjectPreviewSurface, context: Context) {
        context.coordinator.model = model
        context.coordinator.sharesMainPreview = sharesMainPreview
        context.coordinator.renderer.onError = { model.presentError($0) }
        var renderRequest = request
        // Let Core Animation resize the surface during the drag. Keep the buffer
        // pool dimensions stable, then render at the final size when the drag ends.
        if view.inLiveResize, let scale = context.coordinator.renderer.pixelScale {
            renderRequest.pixelScale = scale
        }
        context.coordinator.renderer.update(renderRequest)
        view.onEndLiveResize = { [weak coordinator = context.coordinator] in
            coordinator?.renderer.update(request)
        }
    }

    static func dismantleNSView(_ view: ProjectPreviewSurface, coordinator: Coordinator) {
        coordinator.displayLink?.invalidate()
        coordinator.renderer.stop()
        view.layer?.contents = nil
        view.onEndLiveResize = {}
    }

    @MainActor
    final class Coordinator: NSObject {
        let renderer = ProjectPreviewRenderer()
        weak var model: EditorModel?
        var sharesMainPreview = true
        var displayLink: CADisplayLink?

        @objc func displayFrame(_ link: CADisplayLink) {
            renderer.refreshVideoFrames()
            guard let model, !model.isSeekingTimelinePlayer else { return }
            let player = model.timelinePlayer
            guard player.timeControlStatus == .playing,
                  let timebase = player.currentItem?.timebase else { return }
            let hostTime = CMTime(seconds: link.targetTimestamp, preferredTimescale: 1_000_000_000)
            let time = CMSyncConvertTime(hostTime, from: CMClockGetHostTimeClock(), to: timebase)
            renderer.advance(to: time, hostTime: hostTime)
        }
    }
}

private final class ProjectPreviewSurface: NSView {
    var onEndLiveResize: () -> Void = {}

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onEndLiveResize()
    }
}

/// A second hosting layer references the same GPU surface, without a renderer or pixel copy.
struct WalavideoSharedPreviewImage: NSViewRepresentable {
    let model: EditorModel
    let spaceID: UUID

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = CALayer()
        layer.contentsGravity = .resize
        layer.toneMapMode = .ifSupported
        layer.actions = ["contents": NSNull()]
        view.layer = layer
        view.wantsLayer = true
        context.coordinator.layer = layer
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.spaceID = spaceID
        if coordinator.model !== model {
            coordinator.model = model
            coordinator.subscription = model.previewSurface.sink { [weak coordinator] surface in
                // This subject is sent only by the MainActor preview presenter.
                MainActor.assumeIsolated { coordinator?.present(surface) }
            }
        }
        coordinator.present(model.previewSurface.value)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.subscription = nil
        view.layer?.contents = nil
    }

    @MainActor
    final class Coordinator {
        weak var model: EditorModel?
        weak var layer: CALayer?
        var subscription: AnyCancellable?
        var spaceID: UUID?

        func present(_ surface: ProjectPreviewFrame?) {
            guard let model, let surface,
                  surface.request.spaceID == spaceID,
                  let currentSpace = model.evaluatedSpace(spaceID ?? model.project.rootSpaceID, at: model.currentFrame),
                  surface.spaceSize == currentSpace.pixelSize,
                  surface.request.project.settings.frameRate == model.project.settings.frameRate,
                  surface.request.project.settings.dynamicRange == model.project.settings.dynamicRange,
                  surface.request.isPlaying == (model.timelinePlayer.timeControlStatus == .playing && !model.isSeekingTimelinePlayer),
                  surface.request.playbackRate == (surface.request.isPlaying ? model.timelinePlayer.rate : 0) else {
                layer?.contents = nil
                return
            }
            layer?.preferredDynamicRange = surface.request.project.settings.dynamicRange == .hdrHLG ? .high : .standard
            surface.image.withUnsafeBuffer { layer?.contents = $0 }
        }
    }
}
