import AppKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreVideo
import Foundation
import ImageIO
import Synchronization
import WalavideoCore
import simd

/// Each entry represents one timeline snapshot. The object addresses are built on demand.
final class TimelineCompositionCache: @unchecked Sendable {
    struct ObjectAddress: Sendable {
        let layer: Int
        let object: Int
    }

    private final class Entry: Sendable {
        let timeline: Timeline
        let index: Timeline.CompositionIndex
        let durationFrame: Int
        let layerIndices: [UUID: Int]
        private let addresses = Mutex<[UUID: ObjectAddress]?>(nil)

        init(_ timeline: Timeline) {
            self.timeline = timeline
            index = Timeline.CompositionIndex(timeline)
            durationFrame = timeline.durationFrame
            layerIndices = Dictionary(timeline.layers.enumerated().map { ($0.element.id, $0.offset) },
                                      uniquingKeysWith: { first, _ in first })
        }

        func objectAddresses() -> [UUID: ObjectAddress] {
            addresses.withLock { cached in
                if let cached { return cached }
                var result: [UUID: ObjectAddress] = [:]
                for (layerIndex, layer) in timeline.layers.enumerated() {
                    for index in layer.objects.indices {
                        let id = layer.objects[index].id
                        if result[id] == nil { result[id] = ObjectAddress(layer: layerIndex, object: index) }
                    }
                }
                cached = result
                return result
            }
        }
    }

    private let entries = NSCache<NSUUID, Entry>()

    func compositionOrder(of space: Space, frame: Int) -> [CompositedObject] {
        entry(for: space).index.compositionOrder(atFrame: frame)
    }

    func durationFrame(of space: Space) -> Int {
        entry(for: space).durationFrame
    }

    func layerIndices(of space: Space) -> [UUID: Int] {
        entry(for: space).layerIndices
    }

    func objectAddresses(of space: Space) -> [UUID: ObjectAddress] {
        entry(for: space).objectAddresses()
    }

    private func entry(for space: Space) -> Entry {
        let key = space.id as NSUUID
        if let entry = entries.object(forKey: key), entry.timeline == space.timeline {
            return entry
        }
        let entry = Entry(space.timeline)
        entries.setObject(entry, forKey: key)
        return entry
    }
}

/// プロジェクト1フレームの合成グラフをプレビュー・書き出しで共有する。
///
/// 線形作業空間の共有 `CIContext` で合成グラフを最後に描画する。
final class ProjectFrameRenderer: @unchecked Sendable {
    struct MediaResolver: Sendable {
        let urlForMedia: @Sendable (MediaRef) -> URL?
        let pixelSizeForMedia: @Sendable (MediaRef) -> CGSize?
        let waveformForMedia: @Sendable (MediaRef) -> AudioWaveform?
        let durationForMedia: @Sendable (MediaRef) -> Double?
    }

    /// A still is read for the project's dynamic range, so each range has its own decoded image.
    private struct ImageCacheKey: Hashable {
        let token: UUID
        let range: ProjectDynamicRange
    }
    // Image I/O and Core Image can retain decoded pixels for as long as the image
    // graph is alive. Keep the sources and graphs used by this composition alive
    // for the next frame, and drop the rest when the frame is built.
    private struct FrameCache<Key: Hashable, Value> {
        private var previous: [Key: Value] = [:]
        private var active: [Key: Value] = [:]

        subscript(key: Key) -> Value? {
            mutating get {
                if let value = active[key] { return value }
                let value = previous[key]
                active[key] = value
                return value
            }
            set { active[key] = newValue }
        }

        mutating func finishFrame() {
            swap(&previous, &active)
            active.removeAll(keepingCapacity: true)
        }

        func valueFromLastFrame(for key: Key) -> Value? { previous[key] }
    }

    private var imageCache = FrameCache<ImageCacheKey, CIImage>()
    private var vectorImageCache = FrameCache<UUID, ScalableImage>()
    private var videoReaders = FrameCache<SpaceMediaPath, VideoFrameReader>()
    private var videoSources: [URL: VideoFrameReader.Source] = [:]
    private var durationCache: [URL: Double] = [:]
    private let compositionCache: TimelineCompositionCache?
    private let cachesExportReferences: Bool
    private let graphIndices = NSCache<NSUUID, SpaceGraphEvaluator.Index>()
    private struct AIWatermarkKey: Equatable {
        let placement: WatermarkPlacement
        let size: CGSize
        let dynamicRange: ProjectDynamicRange
    }
    private var aiWatermark: (key: AIWatermarkKey, image: CIImage)?
    /// Objects drawn as black silhouettes in their own layer position, for frames shown to AI.
    private let blackedOutObjectIDs: Set<UUID>

    init(blackedOutObjectIDs: Set<UUID> = [], cachesExportReferences: Bool = false,
         compositionCache: TimelineCompositionCache? = nil) {
        self.blackedOutObjectIDs = blackedOutObjectIDs
        self.cachesExportReferences = cachesExportReferences
        self.compositionCache = compositionCache ?? (cachesExportReferences ? TimelineCompositionCache() : nil)
    }

    @concurrent
    static func inspectionImage(project: Project, frame: Int, media: MediaResolver) async throws -> CGImage {
        let image = try await ProjectFrameRenderer().compositionImage(project: project, frame: frame, media: media)
        try Task.checkCancellation()
        let scale = min(1, 768 / max(image.extent.width, image.extent.height))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let output = EffectFrameRasterizer.context(for: project.settings.dynamicRange).createCGImage(
            scaled, from: scaled.extent, format: .RGBA8, colorSpace: EffectFrameRasterizer.colorSpace(for: .sdr)
        ) else { throw CocoaError(.fileReadUnknown) }
        return output
    }

    /// Relative luminance over the entire finished frame. The opaque black backing keeps
    /// transparent pixels in the area denominator. Floating point preserves HDR headroom.
    static func meanBrightness(of image: CIImage, range: ProjectDynamicRange) throws -> Double {
        let filter = CIFilter.areaAverage()
        filter.inputImage = image.composited(over: CIImage(color: .black).cropped(to: image.extent))
        filter.extent = image.extent
        guard let reduced = filter.outputImage,
              let linearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else {
            throw CocoaError(.coderInvalidValue)
        }
        var rgba = SIMD4<Float>.zero
        EffectFrameRasterizer.context(for: range).render(reduced, toBitmap: &rgba,
            rowBytes: MemoryLayout<SIMD4<Float>>.stride, bounds: reduced.extent,
            format: .RGBAf, colorSpace: linearP3)
        return 100 * simd_dot(SIMD3<Double>(Double(rgba.x), Double(rgba.y), Double(rgba.z)),
                              SIMD3(0.22897456, 0.69173852, 0.07928692))
    }

    /// Compose the immutable image graph and render it once into the output buffer.
    func renderFrame(
        project: Project,
        frame: Int,
        media: MediaResolver,
        into pixelBuffer: CVPixelBuffer,
        shouldInclude: @escaping @Sendable (Object) -> Bool = { _ in true },
        watermarkPlacement: WatermarkPlacement? = nil
    ) async throws {
        let image = try await compositionImage(
            project: project, frame: frame, media: media,
            shouldInclude: shouldInclude, watermarkPlacement: watermarkPlacement
        )
        Self.renderCompositionImage(image, project: project, into: pixelBuffer)
    }

    /// Keep the native buffer borrow synchronous, after asynchronous source loading finishes.
    static func renderCompositionImage(_ image: CIImage, project: Project, into pixelBuffer: CVPixelBuffer,
                                colorSpace: CGColorSpace? = nil, scale: CGFloat = 1, context: CIContext? = nil) {
        let dynamicRange = project.settings.dynamicRange
        let workingColorSpace = EffectFrameRasterizer.colorSpace(for: dynamicRange)
        let size = image.extent.size
        let bounds = CGRect(x: 0, y: 0, width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let image = scale == 1 ? image : image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let outputColorSpace = dynamicRange == .hdrHLG
            && format != kCVPixelFormatType_32BGRA && format != kCVPixelFormatType_64RGBAHalf
            ? (CGColorSpace(name: CGColorSpace.itur_2100_HLG) ?? workingColorSpace)
            : colorSpace ?? workingColorSpace
        (context ?? EffectFrameRasterizer.context(for: dynamicRange)).render(
            image, to: pixelBuffer, bounds: bounds, colorSpace: outputColorSpace
        )
    }

    /// Encode the composed frame in the supplied SDR color space, preserving alpha and its profile.
    func webPData(project: Project, frame: Int, media: MediaResolver,
                  colorSpace: CGColorSpace,
                  shouldInclude: @escaping @Sendable (Object) -> Bool = { _ in true },
                  watermarkPlacement: WatermarkPlacement? = nil) async throws -> Data {
        let image = try await compositionImage(project: project, frame: frame, media: media,
            shouldInclude: shouldInclude, watermarkPlacement: watermarkPlacement)
        guard let width = Int(exactly: image.extent.width), let height = Int(exactly: image.extent.height),
              (1...16384).contains(width), (1...16384).contains(height),
              let profile = colorSpace.copyICCData() else { throw CocoaError(.fileWriteUnknown) }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var premultiplied = [Float](repeating: 0, count: width * height * 4)
        EffectFrameRasterizer.context(for: project.settings.dynamicRange).render(
            image, toBitmap: &premultiplied, rowBytes: width * 16,
            bounds: bounds, format: .RGBAf, colorSpace: colorSpace
        )
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        func byte(_ value: Float) throws -> UInt8 {
            guard value.isFinite else { throw CocoaError(.fileWriteUnknown) }
            return UInt8((min(1, max(0, value)) * 255).rounded())
        }
        for y in 0..<height {
            for x in 0..<width {
                let source = (y * width + x) * 4
                let alpha = premultiplied[source + 3]
                if alpha > 0 {
                    for channel in 0..<3 { rgba[source + channel] = try byte(premultiplied[source + channel] / alpha) }
                }
                rgba[source + 3] = try byte(alpha)
            }
        }
        return try WalavideoWebPEncoder.encode(width: width, height: height, rgba: rgba, iccProfile: profile as Data)
    }

    /// Preview supplies decoded video frames; export requests exact frames from the asset.
    /// Both use project-pixel coordinates and the same composition graph.
    func compositionImage(
        project: Project, frame: Int, media: MediaResolver,
        spaceID: UUID? = nil,
        videoFrames: [SpaceMediaPath: CIImage]? = nil,
        shouldInclude: @escaping @Sendable (Object) -> Bool = { _ in true },
        watermarkPlacement: WatermarkPlacement? = nil
    ) async throws -> CIImage {
        try await compositionFrame(project: project, frame: frame, media: media, spaceID: spaceID,
            videoFrames: videoFrames, shouldInclude: shouldInclude, watermarkPlacement: watermarkPlacement).image
    }

    struct ObjectBoundary: Sendable {
        let objectID: UUID
        let boundary: RenderedObjectBoundary
        let camera: CameraSettings?
    }

    struct CompositionFrame {
        let image: CIImage
        let objectBoundaries: [ObjectBoundary]
    }

    func compositionFrame(
        project: Project, frame: Int, media: MediaResolver,
        spaceID: UUID? = nil,
        videoFrames: [SpaceMediaPath: CIImage]? = nil,
        shouldInclude: @escaping @Sendable (Object) -> Bool = { _ in true },
        watermarkPlacement: WatermarkPlacement? = nil
    ) async throws -> CompositionFrame {
        let dynamicRange = project.settings.dynamicRange
        let id = spaceID ?? project.rootSpaceID
        let project = try await WalavideoAPI.preparingSpaceOutputs(in: project, spaceID: id, media: media)
        let (resolvedProject, index) = try resolveSpace(in: project, spaceID: id, frame: frame, media: media)
        let space = resolvedProject.rootSpace
        let projectSize = space.pixelSize
        let bounds = CGRect(origin: .zero, size: projectSize)
        var images: [SpaceFrameKey: SpaceImage] = [:]
        defer { finishFrame() }
        let spaceImage = try await composeSpace(project: resolvedProject, frame: frame,
            path: [id], media: media, videoFrames: videoFrames,
            images: &images, shouldInclude: shouldInclude, graphIndex: index)
        var image = surface(for: space, range: dynamicRange).compositeWatermarks(of: spaceImage)
        if let watermarkPlacement {
            let key = AIWatermarkKey(placement: watermarkPlacement, size: projectSize, dynamicRange: dynamicRange)
            image = try aiWatermarkImage(for: key).composited(over: image)
        }
        return CompositionFrame(image: image.extent == bounds ? image : image.cropped(to: bounds),
            objectBoundaries: spaceImage.objectBoundaries)
    }

    private func aiWatermarkImage(for key: AIWatermarkKey) throws -> CIImage {
        if let aiWatermark, aiWatermark.key == key { return aiWatermark.image }
        guard let context = EffectFrameRasterizer.makeContext(
            width: Int(key.size.width), height: Int(key.size.height),
            colorSpace: EffectFrameRasterizer.colorSpace(for: key.dynamicRange)
        ) else { throw CocoaError(.fileWriteUnknown) }
        context.translateBy(x: 0, y: key.size.height)
        context.scaleBy(x: 1, y: -1)
        AIWatermarkRenderer.draw(placement: key.placement, projectSize: key.size, in: context)
        guard let bitmap = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        let image = CIImage(cgImage: bitmap)
        aiWatermark = (key, image)
        return image
    }

    private struct SpaceFrameKey: Hashable {
        let id: UUID
        let frame: Int
    }

    private struct ContrastReferenceKey: Hashable {
        let layerID: UUID
        let suppressedEffects: Set<UUID>
    }

    private final class ReferenceTransforms {
        struct Value {let source:CIImage;let transform:CGAffineTransform;let image:CIImage}
        var values:[EffectImageSlot:Value]=[:]
        func image(_ source:CIImage,by transform:CGAffineTransform,slot:EffectImageSlot) -> CIImage {
            if let saved=values[slot],saved.source === source,saved.transform==transform {return saved.image}
            let image=source.transformed(by:transform)
            values[slot]=Value(source:source,transform:transform,image:image)
            return image
        }
    }
    private var referenceTransforms = FrameCache<UUID, ReferenceTransforms>()

    private func transformedReference(_ image: CIImage, by transform: CGAffineTransform,
                                      effectID: UUID, slot: EffectImageSlot) -> CIImage {
        let cache = referenceTransforms[effectID] ?? ReferenceTransforms()
        referenceTransforms[effectID] = cache
        return cache.image(image, by: transform, slot: slot)
    }

    private final class SpaceSurface {
        struct Key:Equatable {let bounds:CGRect;let color:OKLCHColor;let range:ProjectDynamicRange}
        let key:Key
        let clear:CIImage
        let background:CIImage
        private var backdropInput: (source: CIImage, image: CIImage)?
        var input:CIImage?
        var completed:CIImage?
        var rightsWatermark: (settings: RightsWatermark, source: CIImage?, image: CIImage)?
        private var watermarked: (base: CIImage, overlays: [CIImage], image: CIImage)?
        init(key:Key,background:CIImage) {
            self.key=key;self.background=background
            clear=CIImage(color:.clear).cropped(to:key.bounds)
        }
        func finish(_ image:CIImage) -> CIImage {
            if input === image,let completed {return completed}
            let result=image.composited(over:background).cropped(to:key.bounds)
            input=image;completed=result;return result
        }

        func extendedBackdrop(_ image: CIImage) -> CIImage {
            if let backdropInput, backdropInput.source === image { return backdropInput.image }
            let extended = image.cropped(to: key.bounds).clampedToExtent()
            backdropInput = (image, extended)
            return extended
        }

        func compositeWatermarks(of frame: SpaceImage) -> CIImage {
            guard !frame.watermarks.isEmpty else {
                watermarked = nil
                return frame.image
            }
            if let watermarked, watermarked.base === frame.image,
               watermarked.overlays.elementsEqual(frame.watermarks, by: { $0 === $1 }) {
                return watermarked.image
            }
            let image = frame.withWatermarks
            watermarked = (frame.image, frame.watermarks, image)
            return image
        }
    }
    private var spaceSurfaces = FrameCache<UUID, SpaceSurface>()
    private func surface(for space:Space,range:ProjectDynamicRange) -> SpaceSurface {
        let key=SpaceSurface.Key(bounds:CGRect(origin:.zero,size:space.pixelSize),color:space.backgroundColor,range:range)
        if let saved=spaceSurfaces[space.id],saved.key==key {return saved}
        let background=CIImage(color:CIColor(cgColor:cgColor(space.backgroundColor,in:EffectFrameRasterizer.colorSpace(for:range)))).cropped(to:key.bounds)
        let result=SpaceSurface(key:key,background:background)
        spaceSurfaces[space.id] = result
        return result
    }

    private struct SpaceImage {
        let image: CIImage
        let watermarks: [CIImage]
        var objectBoundaries: [ObjectBoundary] = []

        var withWatermarks: CIImage {
            watermarks.reduce(image) { $1.composited(over: $0) }
        }
    }

    private func compositionOrder(of space: Space, frame: Int) -> [CompositedObject] {
        compositionCache?.compositionOrder(of: space, frame: frame) ?? space.timeline.compositionOrder(atFrame: frame)
    }

    private func durationFrame(of space: Space) -> Int {
        compositionCache?.durationFrame(of: space) ?? space.timeline.durationFrame
    }

    private func graphIndex(for space: Space) throws -> SpaceGraphEvaluator.Index? {
        let key = space.id as NSUUID
        guard !space.graph.links.isEmpty else {
            graphIndices.removeObject(forKey: key)
            return nil
        }
        if let index = graphIndices.object(forKey: key), index.matches(space) { return index }
        let index = try SpaceGraphEvaluator.Index(space: space)
        graphIndices.setObject(index, forKey: key)
        return index
    }

    private func resolveSpace(in project: Project, spaceID: UUID, frame: Int, media: MediaResolver)
        throws -> (Project, SpaceGraphEvaluator.Index?) {
        guard let space = project.spaces.first(where: { $0.id == spaceID }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let index = try graphIndex(for: space)
        let resolved = try AppObjectPlacementResolver.resolvingSpaceDimensions(in: project,
            spaceID: spaceID, frame: frame, mediaPixelSize: media.pixelSizeForMedia, graphIndex: index,
            compositionCache: compositionCache)
        return (resolved, index)
    }

    func spaceImage(project: Project, spaceID: UUID, frame: Int,
                    media: MediaResolver) async throws -> CIImage {
        defer { finishFrame() }
        var images: [SpaceFrameKey: SpaceImage] = [:]
        let result = try await spaceImage(project: project, spaceID: spaceID, frame: frame,
            path: [spaceID], media: media, videoFrames: nil, images: &images, shouldInclude: { _ in true })
        return result.withWatermarks.cropped(to: result.image.extent)
    }

    private func spaceImage(project: Project, spaceID: UUID, frame: Int, path: [UUID],
        media: MediaResolver, videoFrames: [SpaceMediaPath: CIImage]?,
        images: inout [SpaceFrameKey: SpaceImage], shouldInclude: @escaping @Sendable (Object) -> Bool
    ) async throws -> SpaceImage {
        let key = SpaceFrameKey(id: spaceID, frame: frame)
        if let image = images[key] { return image }
        let (scopedProject, index) = try resolveSpace(in: project, spaceID: spaceID, frame: frame, media: media)
        return try await composeSpace(project: scopedProject, frame: frame, path: path, media: media,
            videoFrames: videoFrames, images: &images, shouldInclude: shouldInclude, graphIndex: index)
    }

    private func composeSpace(project scopedProject: Project, frame: Int, path: [UUID],
        media: MediaResolver, videoFrames: [SpaceMediaPath: CIImage]?,
        images: inout [SpaceFrameKey: SpaceImage], shouldInclude: @escaping @Sendable (Object) -> Bool,
        graphIndex: SpaceGraphEvaluator.Index?
    ) async throws -> SpaceImage {
        let space = scopedProject.rootSpace
        let key = RenderSourceFrame(reference: .space(space.id), frame: frame)
        var active = Self.activeRenderSources
        guard active.insert(key).inserted else { throw CocoaError(.fileReadCorruptFile) }
        return try await Self.$activeRenderSources.withValue(active) {
            let entries = compositionOrder(of: space, frame: frame)
            let surface = surface(for: space, range: scopedProject.settings.dynamicRange)
            let boundaries = FrameBoundaries()
            var result = try await composeEntries(entries, project: scopedProject, frame: frame,
                path: path, media: media, videoFrames: videoFrames, images: &images,
                shouldInclude: shouldInclude, graphIndex: graphIndex, boundaries: boundaries)
            if let overlay = try rightsWatermarkImage(space.rightsWatermark, on: surface, media: media) {
                result.watermarks.append(overlay)
            }
            let outputBoundaries = entries.compactMap {
                boundaries.rendered[BoundaryRenderRequest(objectID: $0.id, frame: frame)]
            }
            let completed = SpaceImage(image: surface.finish(result.image), watermarks: result.watermarks,
                objectBoundaries: outputBoundaries)
            images[SpaceFrameKey(id: space.id, frame: frame)] = completed
            return completed
        }
    }

    private final class FrameBoundaries {
        var measurements: [BoundaryRenderRequest: [UUID: ContourBoundaryMeasurement]] = [:]
        var rendered: [BoundaryRenderRequest: ObjectBoundary] = [:]
        var active: Set<BoundaryRenderRequest> = []

        func read(_ request: BoundaryRenderRequest) throws -> [UUID: ContourBoundaryMeasurement] {
            guard let value = measurements[request] else { throw request }
            return value
        }
    }

    private func composeEntries(_ allEntries: [CompositedObject],
        project: Project, frame: Int, path: [UUID], media: MediaResolver,
        videoFrames: [SpaceMediaPath: CIImage]?, images: inout [SpaceFrameKey: SpaceImage],
        shouldInclude: @escaping @Sendable (Object) -> Bool, graphIndex: SpaceGraphEvaluator.Index?,
        boundaries: FrameBoundaries = FrameBoundaries(),
        measuring measurement: (request: BoundaryRenderRequest, entry: CompositedObject)? = nil,
        sourceLayerID: UUID? = nil
    ) async throws -> (image: CIImage, watermarks: [CIImage]) {
        let clear = surface(for: project.rootSpace, range: project.settings.dynamicRange).clear
        while true {
            try Task.checkCancellation()
            let resolver = AppObjectPlacementResolver(project: project, frame: frame,
                mediaPixelSize: media.pixelSizeForMedia, visibleEntries: allEntries, graphIndex: graphIndex,
                compositionCache: compositionCache, shouldInclude: shouldInclude, boundaryMeasurements: boundaries.read,
                renderedBoundary: { boundaries.rendered[$0]?.boundary.spatial })
            var contrastReferences: [ContrastReferenceKey: CIImage] = [:]
            do {
                let items: [CompositionItem]
                var collecting: ScalableImage.Composition?
                if let target = measurement?.entry {
                    func scope(in items: [CompositionItem]) -> (items: [CompositionItem], insideGroup: Bool)? {
                        for (index, item) in items.enumerated() {
                            if item.entry.id == target.id { return (Array(items[...index]), false) }
                            if let segment = item.segment, let found = scope(in: segment.members) {
                                return (found.items, true)
                            }
                        }
                        return nil
                    }
                    let found = scope(in: resolver.compositionItems)
                    guard found != nil || target.object.supportsDrawing else { throw CocoaError(.fileReadCorruptFile) }
                    if found?.insideGroup == true { collecting = ScalableImage.Composition() }
                    let (input, stage) = resolver.drawingInputs(of: target.object, forBoundary: true)
                    if let error = resolver.graph.evaluationError { throw error }
                    let needsBackdrop = Self.usesBackdrop(input,
                        effects: resolver.effectsRequiringInputs(of: input, followedBy: stage.effects), excluding: [])
                    // Use the backdrop of the immediate composition that draws this item.
                    let scopeItems = found?.items ?? (
                        CompositionItem.selecting(from: resolver.compositionItems,
                            in: allEntries.filter { $0.layerIndex <= target.layerIndex }) + [CompositionItem(entry: target)]
                    )
                    items = needsBackdrop ? scopeItems : Array(scopeItems.suffix(1))
                } else if let sourceLayerID {
                    items = CompositionItem.selecting(layerID: sourceLayerID, from: resolver.compositionItems, in: allEntries)
                } else {
                    items = resolver.compositionItems
                }
                return try await composite(items, onto: clear, project: project, frame: frame,
                    media: media, resolver: resolver, videoFrames: videoFrames, path: path,
                    images: &images, shouldInclude: shouldInclude, allEntries: allEntries,
                    suppressedEffects: [], contrastReferences: &contrastReferences,
                    boundaries: boundaries, measuring: measurement?.request, collecting: collecting)
            } catch let needed as BoundaryRenderRequest {
                try await measureBoundary(needed, project: project, currentFrame: frame, path: path,
                    media: media, videoFrames: videoFrames, images: &images, shouldInclude: shouldInclude,
                    graphIndex: graphIndex, boundaries: boundaries)
            }
        }
    }

    struct BoundaryEvaluation: Sendable {
        let spatial: SpatialObjectBoundary
        let measurements: [UUID: ContourBoundaryMeasurement]
    }

    @concurrent
    static func boundaryEvaluation(for request: BoundaryRenderRequest, in project: Project,
        spaceID: UUID, media: MediaResolver
    ) async throws -> BoundaryEvaluation {
        let renderer = ProjectFrameRenderer()
        let (scoped, index) = try renderer.resolveSpace(in: project, spaceID: spaceID, frame: request.frame, media: media)
        let boundaries = FrameBoundaries()
        var images: [SpaceFrameKey: SpaceImage] = [:]
        try await renderer.measureBoundary(request, project: scoped, currentFrame: request.frame, path: [spaceID],
            media: media, videoFrames: nil, images: &images, shouldInclude: { _ in true },
            graphIndex: index, boundaries: boundaries)
        guard let boundary = boundaries.rendered[request] else { throw CocoaError(.fileReadCorruptFile) }
        return BoundaryEvaluation(spatial: boundary.boundary.spatial, measurements: try boundaries.read(request))
    }

    private func measureBoundary(_ request: BoundaryRenderRequest, project: Project, currentFrame: Int,
        path: [UUID], media: MediaResolver, videoFrames: [SpaceMediaPath: CIImage]?,
        images: inout [SpaceFrameKey: SpaceImage], shouldInclude: @escaping @Sendable (Object) -> Bool,
        graphIndex: SpaceGraphEvaluator.Index?, boundaries: FrameBoundaries
    ) async throws {
        guard boundaries.active.insert(request).inserted else { throw CocoaError(.fileReadCorruptFile) }
        defer { boundaries.active.remove(request) }
        let space = project.rootSpace
        guard let object = space.timeline.find(request.objectID),
              let layerIndex = space.timeline.layers.firstIndex(where: {
                  $0.objects.contains(where: { $0.id == request.objectID })
              }), shouldInclude(object) else { throw CocoaError(.fileReadCorruptFile) }
        let layer = space.timeline.layers[layerIndex]
        let sampleFrame = min(request.frame, max(object.startFrame, object.endFrame - 1))
        let all = compositionOrder(of: space, frame: sampleFrame)
        let target = all.first(where: { $0.id == object.id }) ?? CompositedObject(object: object,
            layerID: layer.id, layerIndex: layerIndex, layerOpacityPercent: layer.opacityPercent,
            layerEffectiveVolumePercent: 100)
        let frameImages = sampleFrame == currentFrame && all.contains(where: { $0.id == object.id }) ? videoFrames : nil
        _ = try await composeEntries(all, project: project, frame: sampleFrame,
            path: path, media: media, videoFrames: frameImages, images: &images,
            shouldInclude: shouldInclude, graphIndex: graphIndex, boundaries: boundaries,
            measuring: (request, target))
        guard boundaries.measurements[request] != nil else { throw CocoaError(.fileReadCorruptFile) }
    }

    private func rightsWatermarkImage(_ settings: RightsWatermark?, on surface: SpaceSurface,
                                      media: MediaResolver) throws -> CIImage? {
        guard let watermark = settings else {
            surface.rightsWatermark = nil
            return nil
        }
        let source: CIImage?
        switch watermark.kind {
        case .text:
            guard !watermark.text.isEmpty else { return nil }
            source = nil
        case .logo:
            guard let ref = watermark.logo else { return nil }
            guard let url = media.urlForMedia(ref),
                  let image = cachedImage(token: ref.token, url: url, range: surface.key.range,
                      vector: ref.kind == .vectorImage)
            else { throw CocoaError(.fileReadUnknown) }
            source = image
        }
        if let cached = surface.rightsWatermark, cached.settings == watermark, cached.source === source {
            return cached.image
        }
        let size = surface.key.bounds.size
        let colorSpace = EffectFrameRasterizer.colorSpace(for: surface.key.range)
        let mask: CIImage
        if let source {
            guard source.extent.width > 0, source.extent.height > 0 else { return nil }
            mask = source.transformed(by: CGAffineTransform(scaleX: watermark.logoSize.width / source.extent.width,
                                                           y: watermark.logoSize.height / source.extent.height))
        } else {
            let layout = TextLayoutEngine.layout(TextSpec(content: watermark.text, style: watermark.style))
            let width = max(1, Int(ceil(layout.size.width)))
            let height = max(1, Int(ceil(layout.size.height)))
            guard let context = EffectFrameRasterizer.makeContext(width: width, height: height, colorSpace: colorSpace)
            else { throw CocoaError(.fileWriteUnknown) }
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            layout.drawSource(in: context)
            guard let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
            mask = CIImage(cgImage: image)
        }
        let bounds = mask.extent
        let origin = watermark.placement.origin(of: bounds.size, in: size)
        let y = size.height - origin.y - bounds.height
        let translated = mask.transformed(by: CGAffineTransform(translationX: origin.x - bounds.minX, y: y - bounds.minY))
        var color = watermark.color
        color.alpha = 1
        let paint = CIImage(color: CIColor(cgColor: cgColor(color, in: colorSpace))).cropped(to: translated.extent)
        let image = paint.applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: translated])
        surface.rightsWatermark = (watermark, source, image)
        return image
    }

    func makePixelBuffer(
        width: Int,
        height: Int,
        pixelFormat: OSType = kCVPixelFormatType_32BGRA
    ) throws -> CVPixelBuffer {
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, pixelFormat,
            attributes as CFDictionary, &buffer
        )
        guard status == kCVReturnSuccess, let buffer else {
            throw CocoaError(.fileWriteUnknown)
        }
        return buffer
    }

    // MARK: - Composition

    private var objectCaches = FrameCache<UUID, ObjectRenderCache>()

    private func finishFrame() {
        objectCaches.finishFrame()
        referenceTransforms.finishFrame()
        spaceSurfaces.finishFrame()
        imageCache.finishFrame()
        vectorImageCache.finishFrame()
        videoReaders.finishFrame()
    }

    /// Inspect a completed stage without rerunning or changing its source or effect order.
    func evaluatedEffectFrame(objectID:UUID,effectID:UUID) -> EffectFrame? {
        guard let cache = objectCaches.valueFromLastFrame(for: objectID) else { return nil }
        return cache.effects.evaluatedFrame(effectID:effectID) ?? cache.regionEffects.evaluatedFrame(effectID:effectID)
    }

    private func renderCache(for id: UUID) -> ObjectRenderCache {
        if let cache = objectCaches[id] { return cache }
        let cache = ObjectRenderCache()
        objectCaches[id] = cache
        return cache
    }

    private struct RenderSourceFrame: Hashable, Sendable {
        let reference: RenderSourceReference
        let frame: Int
    }

    @TaskLocal private static var activeRenderSources: Set<RenderSourceFrame> = []

    /// All consumers receive a resolved image; target kinds are confined to acquiring that image.
    private func renderSourceImage(_ reference: RenderSourceReference, project: Project, frame: Int,
        media: MediaResolver, videoFrames: [SpaceMediaPath: CIImage]?, path: [UUID],
        images: inout [SpaceFrameKey: SpaceImage], shouldInclude: @escaping @Sendable (Object) -> Bool
    ) async throws -> CIImage {
        switch reference {
        case let .background(id):
            let (scoped, _) = try resolveSpace(in: project, spaceID: id, frame: frame, media: media)
            return surface(for: scoped.rootSpace, range: project.settings.dynamicRange).background
        case let .space(id):
            return try await spaceImage(project: project, spaceID: id, frame: frame, path: path,
                media: media, videoFrames: videoFrames, images: &images, shouldInclude: shouldInclude).image
        case let .layer(spaceID, layerID):
            // A layer slice may contain a complete segment whose owner is on another layer.
            // Guard recursion through that picture as well as the stored layer references.
            let key = RenderSourceFrame(reference: reference, frame: frame)
            var active = Self.activeRenderSources
            guard active.insert(key).inserted else { throw CocoaError(.fileReadCorruptFile) }
            guard let space = project.spaces.first(where: { $0.id == spaceID }),
                  space.timeline.layers.contains(where: { $0.id == layerID })
            else { throw CocoaError(.fileReadCorruptFile) }
            let (scoped, index) = try resolveSpace(in: project, spaceID: spaceID, frame: frame, media: media)
            let bounds = CGRect(origin: .zero, size: scoped.rootSpace.pixelSize)
            let all = compositionOrder(of: space, frame: frame)
            return try await Self.$activeRenderSources.withValue(active) {
                try await composeEntries(all,
                    project: scoped, frame: frame, path: path, media: media, videoFrames: videoFrames,
                    images: &images, shouldInclude: shouldInclude, graphIndex: index,
                    sourceLayerID: layerID).image.cropped(to: bounds)
            }
        }
    }

    /// Returns whether `object` blends with or samples the composition behind it.
    private static func usesBackdrop(_ object: Object, effects: [VideoEffect], excluding excluded: Set<UUID>) -> Bool {
        if object.drawsFromBackdrop || object.blendMode != .normal {
            return true
        }
        return effects.contains(where: { item in
            guard item.isEnabled, !excluded.contains(item.id) else { return false }
            return VideoEffectRuntimeRegistry.definition(for: item.typeID)?.blendsWithBackdrop(item) == true
        })
    }

    private func composite(
        _ items: [CompositionItem], onto initial: CIImage,
        project: Project, frame: Int,
        media: MediaResolver, resolver: AppObjectPlacementResolver,
        videoFrames: [SpaceMediaPath: CIImage]?, path: [UUID],
        images: inout [SpaceFrameKey: SpaceImage],
        shouldInclude: @escaping @Sendable (Object) -> Bool,
        allEntries: [CompositedObject], suppressedEffects: Set<UUID>,
        referenceLayerID: UUID? = nil,
        contrastReferences: inout [ContrastReferenceKey: CIImage],
        boundaries: FrameBoundaries, measuring request: BoundaryRenderRequest? = nil,
        collecting: ScalableImage.Composition? = nil
    ) async throws -> (image: CIImage, watermarks: [CIImage]) {
        let projectSize = project.rootSpace.pixelSize
        let bounds = CGRect(origin: .zero, size: projectSize)
        let dynamicRange = project.settings.dynamicRange
        var result = initial
        var watermarks: [CIImage] = []
        typealias PlaneInput = (content: PreparedEffectImage, spatialPlacement: simd_double4x4, opacity: CGFloat, lights: [ResolvedSpatialLight])
        var inputs: [PlaneInput] = []
        var projected: [SpatialComposition.Group] = []
        var usesDepth = false
        var pendingDepthComposition = false
        var groupBackdrop = initial
        var cameraID: UUID?

        // Projection accumulates in order. Build the depth composite only when a later stage needs it.
        func currentImage() throws -> CIImage {
            if pendingDepthComposition {
                if projected.allSatisfy({ $0.surfaces.count == 1 && $0.surfaces[0].planes.count == 1 }) {
                    result = try SpatialComposition.composite(projected.flatMap { $0.surfaces.flatMap(\.planes) }, over: groupBackdrop)
                } else {
                    result = try SpatialComposition.composite(projected, over: groupBackdrop)
                }
                pendingDepthComposition = false
            }
            return result
        }

        for item in items {
            let entry = item.entry
            let composedSource: ImageSource?
            if let segment = item.segment {
                // Use the same compositor inside each segment. Preserve drawing commands
                // and rights notices beside its pixels for the next stage.
                let layers = ScalableImage.Composition()
                let composed = try await composite(segment.members,
                    onto: surface(for: project.rootSpace, range: dynamicRange).clear,
                    project: project, frame: frame, media: media, resolver: resolver,
                    videoFrames: videoFrames, path: path, images: &images, shouldInclude: shouldInclude,
                    allEntries: allEntries, suppressedEffects: suppressedEffects, referenceLayerID: referenceLayerID,
                    contrastReferences: &contrastReferences, boundaries: boundaries, collecting: layers)
                let image = composed.image.cropped(to: bounds)
                composedSource = ImageSource(image: image, bounds: image.extent,
                    drawing: layers.scalableImage(bounds: image.extent), watermarks: composed.watermarks)
            } else {
                composedSource = nil
            }
            let measuringEntry = entry.id == request?.objectID
            let (evaluatedObject, stage) = resolver.drawingInputs(of: entry.object, forBoundary: measuringEntry)
            if let error = resolver.graph.evaluationError { throw error }
            var object = evaluatedObject
            if !suppressedEffects.isEmpty {
                for scope in object.effectScopes where scope != .groupInterior {
                    var effects = object[effects: scope]
                    for index in effects.indices where suppressedEffects.contains(effects[index].id) {
                        effects[index].isEnabled = false
                    }
                    object[effects: scope] = effects
                }
            }
            let placement = resolver.drawingPlacement(of: object)
            let camera = try collecting == nil ? resolver.camera(for: entry.layerID) : nil
            if cameraID != camera?.id {
                groupBackdrop = try currentImage()
                inputs.removeAll(); projected.removeAll(); usesDepth = false
                cameraID = camera?.id
            }
            let layerOpacity = entry.layerID == referenceLayerID ? 100 : entry.layerOpacityPercent
            let backdrop = BackdropFrame(
                object: object, projectSize: projectSize, placement: placement.drawingTransform,
                layerOpacityPercent: layerOpacity, dynamicRange: dynamicRange
            )
            // The group controls acting on this object append their effects after its own list. Each
            // effect is read at its owner's time; the object is not changed.
            // A reference prepass that suppresses an effect suppresses it here too, whichever list owns it.
            let stageEffects = stage.effects.filter { !suppressedEffects.contains($0.id) }
            let chainEffects = object.imageVideoEffects + stageEffects
            let measuresBoundary = (object.boundaryVideoEffects + stageEffects)
                .contains { $0.isEnabled && $0.measuresContour }
            func effectOwner(of effect: VideoEffect) -> AppObjectPlacementResolver.EffectOwner {
                stage.owners[effect.id] ?? .init(evaluated: object, source: entry.object)
            }
            let enabledEffects = resolver.effectsRequiringInputs(of: object, followedBy: stageEffects).filter {
                $0.isEnabled && !suppressedEffects.contains($0.id)
            }
            // Resolve the requested layer in the common compositor before the effect receives it.
            // A prepass suppresses the requesting effect, so a foreground reference has no cycle.
            var contrastImages: [UUID: CIImage] = [:]
            let layers = project.rootSpace.timeline.layers
            for effect in enabledEffects {
                guard let content = effect.settings.colorContent, content.kind == .material,
                      content.material.preset == .plastic, content.material.plastic.isTransparent,
                      content.material.plastic.adjustsContrast,
                      let number = content.material.plastic.contentLayer,
                      number > 0, number <= layers.count else { continue }
                let target = layers[number - 1]
                guard target.id != entry.layerID, !target.isHidden else { continue }
                var excluded = suppressedEffects
                excluded.insert(effect.id)
                let key = ContrastReferenceKey(layerID: target.id, suppressedEffects: excluded)
                if let cached = contrastReferences[key] {
                    contrastImages[effect.id] = cached
                    continue
                }
                let targetEntries = allEntries.filter { $0.layerID == target.id }
                let targetItems = CompositionItem.selecting(from: resolver.compositionItems, in: targetEntries)
                let targetUsesBackdrop = targetItems.contains { candidate in
                    let (evaluated, stage) = resolver.drawingInputs(of: candidate.entry.object)
                    return Self.usesBackdrop(evaluated,
                        effects: resolver.effectsRequiringInputs(of: evaluated, followedBy: stage.effects), excluding: excluded)
                }
                let referenceItems: [CompositionItem]
                if targetUsesBackdrop {
                    let allowed = Set(layers.prefix(number).map(\.id))
                    referenceItems = CompositionItem.selecting(from: resolver.compositionItems,
                        in: allEntries.filter { allowed.contains($0.layerID) })
                } else {
                    referenceItems = targetItems
                }
                var referenceImages: [SpaceFrameKey: SpaceImage] = [:]
                let clear = surface(for: project.rootSpace, range: dynamicRange).clear
                let reference = try await composite(referenceItems, onto: clear,
                    project: project, frame: frame, media: media, resolver: resolver,
                    videoFrames: videoFrames, path: path, images: &referenceImages,
                    shouldInclude: shouldInclude, allEntries: allEntries, suppressedEffects: excluded,
                    referenceLayerID: target.id,
                    contrastReferences: &contrastReferences, boundaries: boundaries).image.cropped(to: bounds)
                contrastReferences[key] = reference
                contrastImages[effect.id] = reference
            }
            // Images effects read by their identifiers: displacement maps, and colour parts' images or videos.
            var maps: EffectInputImages = [:]
            maps.placementBoundaries = try resolver.placementBoundaries(for: enabledEffects)
            maps.enclosureBoundaries = try resolver.enclosureBoundaries(for: enabledEffects)
            for effect in enabledEffects {
                guard let content = effect.settings.colorContent, content.paint.kind == .media,
                      let ref = content.media.media else { continue }
                guard let url = media.urlForMedia(ref) else { throw CocoaError(.fileReadUnknown) }
                switch ref.kind {
                case .video:
                    let fps = max(1, project.settings.frameRate)
                    let duration = await sourceDuration(url: url) ?? 0
                    let owned = effectOwner(of: effect).evaluated
                    let seconds = content.media.repetition.sourceTime(
                        local: Double(frame - owned.startFrame) / fps, objectDuration: Double(owned.durationFrame) / fps,
                        sourceDuration: duration, speedPercent: content.media.speedPercent)
                    // Short of the end, as a held last frame is read.
                    maps[effect.id] = try await videoFrame(key: SpaceMediaPath(path + [object.id, effect.id]), url: url,
                                                           seconds: min(seconds, max(0, duration - 1 / fps)))
                default:
                    maps[effect.id] = cachedImage(token: ref.token, url: url, range: dynamicRange)
                }
            }
            func safeInverse(_ transform: CGAffineTransform) -> CGAffineTransform? {
                let det = transform.a * transform.d - transform.b * transform.c
                return abs(det) > 1e-12 && det.isFinite ? transform.inverted() : nil
            }
            func localReferenceTransform(inverseDrawing: CGAffineTransform) -> CGAffineTransform {
                let localBounds = resolver.effectBaseBounds(of: object)
                return CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: projectSize.height)
                    .concatenating(inverseDrawing)
                    .concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: localBounds.height))
            }
            let toCanvas = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: projectSize.height)
            let inverseDrawing = safeInverse(placement.drawingTransform)
            let inverseCanvasDrawing = safeInverse(placement.drawingTransform.concatenating(toCanvas))
            // A clear plastic reads its contrast reference in the same drawing coordinates as the backdrop.
            for (effectID, reference) in contrastImages {
                if let inverseCanvasDrawing {
                    contrastImages[effectID] = reference.transformed(by: inverseCanvasDrawing)
                } else {
                    contrastImages[effectID] = CIImage.empty()
                }
            }
            // The composition behind the object, for the effects that read it: as the backdrop in drawing
            // coordinates, and as a material's own input over the background.
            let readsComposition = enabledEffects.contains { effect in
                VideoEffectRuntimeRegistry.definition(for: effect.typeID)?.needsBackdrop(effect) == true
                    || effect.settings.compositionImageInput?.source == EffectImageSource.none
            }
            func setComposition(_ composition: CIImage) {
                for effect in enabledEffects {
                    if VideoEffectRuntimeRegistry.definition(for: effect.typeID)?.needsBackdrop(effect) == true {
                        if let inverseCanvasDrawing {
                            maps[effect.id, .backdrop] = transformedReference(
                                surface(for: project.rootSpace, range: dynamicRange).extendedBackdrop(composition),
                                by: inverseCanvasDrawing,
                                effectID: effect.id, slot: .backdrop)
                        } else {
                            maps[effect.id, .backdrop] = CIImage.empty()
                        }
                    }
                    if let (slot, source) = effect.settings.compositionImageInput, source == .none {
                        let localBounds = resolver.effectBaseBounds(of: object)
                        let toLocal = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: projectSize.height)
                            .concatenating(placement.drawingTransform.inverted())
                            .concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: localBounds.height))
                        maps[effect.id, slot] = transformedReference(
                            composition.composited(over: surface(for: project.rootSpace, range: dynamicRange).background)
                                .cropped(to: bounds),
                            by: toLocal, effectID: effect.id, slot: slot)
                    }
                }
            }
            if readsComposition { setComposition(try currentImage()) }
            for effect in enabledEffects {
                guard let input = effect.timedImageInput, input.isActive else { continue }
                let owned = effectOwner(of: effect)
                switch input.source {
                case let .image(ref):
                    guard let ref else { continue }
                    guard let url = media.urlForMedia(ref) else { throw CocoaError(.fileReadUnknown) }
                    if ref.kind == .video {
                        guard let duration = await sourceDuration(url: url), duration.isFinite, duration > 0,
                              let durationFrames = Int(exactly: (duration * project.settings.frameRate).rounded(.up)),
                              let sourceFrame = resolver.graph.timedImageSourceFrame(of: owned.source, input: input,
                                localFrame: frame - owned.evaluated.startFrame, durationFrame: durationFrames),
                              let image = try await videoFrame(key: SpaceMediaPath(path + [object.id, effect.id]),
                                url: url, seconds: Double(sourceFrame) / project.settings.frameRate)
                        else { throw CocoaError(.fileReadUnknown) }
                        maps[effect.id] = image
                    } else {
                        guard let image = cachedImage(token: ref.token, url: url, range: dynamicRange, vector: ref.kind == .vectorImage)
                        else { throw CocoaError(.fileReadUnknown) }
                        maps[effect.id] = image
                    }
                case let .space(id):
                    guard let id else { continue }
                    guard let space = project.spaces.first(where: { $0.id == id }) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    let duration = durationFrame(of: space)
                    if let sourceFrame = resolver.graph.timedImageSourceFrame(of: owned.source, input: input,
                        localFrame: frame - owned.evaluated.startFrame, durationFrame: duration) {
                        maps[effect.id] = try await spaceImage(project: project, spaceID: id, frame: sourceFrame,
                            path: path + [object.id, effect.id], media: media, videoFrames: videoFrames,
                            images: &images, shouldInclude: shouldInclude).image
                    } else { maps[effect.id] = CIImage(color: .clear).cropped(to: bounds) }
                }
            }
            for effect in enabledEffects {
                let owned = effectOwner(of: effect)
                for (slot, source) in effect.settings.localImageInputs {
                    if case let .image(ref) = source, let ref {
                        guard let url = media.urlForMedia(ref) else { throw CocoaError(.fileReadUnknown) }
                        let image: CIImage
                        if ref.kind == .video {
                            guard let duration = await sourceDuration(url: url) else { throw CocoaError(.fileReadUnknown) }
                            let seconds = min(max(0, Double(frame - owned.evaluated.startFrame) / project.settings.frameRate),
                                max(0, duration - 1 / project.settings.frameRate))
                            guard let loaded = try await videoFrame(
                                key: SpaceMediaPath(path + [object.id, effect.id, slot.pathComponent]),
                                url: url, seconds: seconds) else { throw CocoaError(.fileReadUnknown) }
                            image = loaded
                        } else {
                            guard let loaded = cachedImage(token: ref.token, url: url,
                                range: dynamicRange, vector: ref.kind == .vectorImage)
                            else { throw CocoaError(.fileReadUnknown) }
                            image = loaded
                        }
                        maps[effect.id, slot] = image
                    } else if let reference = source.reference {
                        guard let space = project.spaces.first(where: { $0.id == reference.spaceID })
                        else { throw CocoaError(.fileReadCorruptFile) }
                        guard let inverseDrawing else {
                            maps[effect.id, slot] = CIImage.empty()
                            continue
                        }
                        let sourceFrame = min(max(frame - owned.evaluated.startFrame, 0), max(0, durationFrame(of: space) - 1))
                        let image = try await renderSourceImage(reference, project: project, frame: sourceFrame,
                            media: media, videoFrames: videoFrames, path: path + [object.id, effect.id, slot.pathComponent],
                            images: &images, shouldInclude: shouldInclude)
                        maps[effect.id, slot] = transformedReference(image, by: localReferenceTransform(inverseDrawing: inverseDrawing),
                            effectID: effect.id, slot: slot)
                    }
                }
            }
            for effect in enabledEffects {
                guard case let .contourMorph(settings) = effect.settings, settings.amount != 0 || settings.timeShiftSeconds != 0,
                      settings.targetKind != .shape, let reference = settings.reference else { continue }
                let owned = effectOwner(of: effect)
                guard let targetSpace = project.spaces.first(where: { $0.id == reference.spaceID })
                else { throw CocoaError(.fileReadCorruptFile) }
                let position = resolver.graph.referenceSourcePosition(of: owned.source,
                    timing: settings.timing(effectID: effect.id), localFrame: Double(frame - owned.evaluated.startFrame))
                guard let sourceFrame = settings.sourceFrame(atPosition: position,
                    duration: max(1, durationFrame(of: targetSpace))) else { continue }
                guard let inverseDrawing else {
                    maps[effect.id] = CIImage.empty()
                    continue
                }
                let target = try await renderSourceImage(reference, project: project, frame: sourceFrame,
                    media: media, videoFrames: videoFrames, path: path + [object.id, effect.id],
                    images: &images, shouldInclude: shouldInclude)
                maps[effect.id] = transformedReference(target, by: localReferenceTransform(inverseDrawing: inverseDrawing),
                    effectID: effect.id, slot: .primary)
            }
            for effect in enabledEffects {
                guard case let .contourMorph(settings) = effect.settings else { continue }
                if settings.timeShiftSeconds != 0 {
                    let key=ContourMorphParameter.amount.animationKey(effect.id)
                    guard let value=resolver.graph.preparedValue(of:GraphPort(owner:effectOwner(of:effect).evaluated.id,key:key)) else {throw CocoaError(.coderInvalidValue)}
                    let count=1025,time=Double(frame)/project.settings.frameRate
                    var pixels=[Float](repeating:0,count:count*4)
                    for i in 0..<count {
                        pixels[i*4]=Float(value.number(at:time-settings.timeShiftSeconds*Double(i)/Double(count-1))/100)
                        pixels[i*4+3]=1
                    }
                    let image=CIImage(bitmapData:pixels.withUnsafeBytes {Data($0)},bytesPerRow:count*16,
                        size:CGSize(width:count,height:1),format:.RGBAf,colorSpace:nil)
                    let amounts=stride(from:0,to:pixels.count,by:4).map {Double(pixels[$0])*100}
                    let range=(amounts.min() ?? settings.amount)...(amounts.max() ?? settings.amount)
                    maps.set(image,range:range,for:effect.id,slot:.progress)
                }
            }
            // Resolve the material's visual input at this composition position, then express it
            // in object coordinates so the painting stage and every later effect keep their order.
            for effect in enabledEffects {
                guard let (slot, source) = effect.settings.compositionImageInput else { continue }
                let owned = effectOwner(of: effect)
                if source == .none {
                    // Set with the backdrop, from the composition behind the object.
                    continue
                } else if case let .image(reference) = source, let reference {
                    guard let url = media.urlForMedia(reference) else { throw CocoaError(.fileReadUnknown) }
                    let image: CIImage
                    if reference.kind == .video {
                        guard let duration = await sourceDuration(url: url) else { throw CocoaError(.fileReadUnknown) }
                        let seconds = min(max(0, Double(frame - owned.evaluated.startFrame) / project.settings.frameRate),
                            max(0, duration - 1 / project.settings.frameRate))
                        guard let loaded = try await videoFrame(
                            key: SpaceMediaPath(path + [object.id, effect.id, slot.pathComponent]),
                            url: url, seconds: seconds) else { throw CocoaError(.fileReadUnknown) }
                        image = loaded
                    } else {
                        guard let loaded = cachedImage(token: reference.token, url: url,
                            range: dynamicRange, vector: reference.kind == .vectorImage)
                        else { throw CocoaError(.fileReadUnknown) }
                        image = loaded
                    }
                    maps[effect.id, slot] = MediaTextureLayout.image(image, crop: .init(), in: bounds)
                } else if let reference = source.reference {
                    maps[effect.id, slot] = try await renderSourceImage(reference, project: project, frame: frame,
                        media: media, videoFrames: videoFrames, path: path + [object.id, effect.id, slot.pathComponent],
                        images: &images, shouldInclude: shouldInclude)
                }
                if let image = maps[effect.id, slot] {
                    let localBounds = resolver.effectBaseBounds(of: object)
                    let toLocal = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: projectSize.height)
                        .concatenating(placement.drawingTransform.inverted())
                        .concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: localBounds.height))
                    maps[effect.id, slot] = transformedReference(image.cropped(to: bounds), by: toLocal,
                        effectID: effect.id, slot: slot)
                }
            }
            // Culling uses the same resolved input bounds as the effect evaluator.
            let suppressesBoundaryEffects = !suppressedEffects.isEmpty
                && (evaluatedObject.boundaryVideoEffects + stage.effects).contains {
                    $0.isEnabled && suppressedEffects.contains($0.id)
                }
            if backdrop == nil && !measuresBoundary && !object.sourceDrawsBeyondBoundary && camera == nil
                && !suppressesBoundaryEffects
                && placement.spatialTransform == SpatialGeometry.affine(placement.drawingTransform) {
                let cullingGeometry = try resolver.effectGeometry(of: evaluatedObject, followedBy: stage.effects)
                if !cullingGeometry.hasSpatialDeformation && cullingGeometry.spatialPlane.isFlat {
                    let sourceBounds = resolver.effectBaseBounds(of: object)
                    // Without external inputs the resolver's geometry is the same evaluation the padding would repeat.
                    let padding: CGFloat
                    if maps.isEmpty && object.boundaryVideoEffects == object.imageVideoEffects {
                        padding = EffectFrameRasterizer.PaddingEvaluation.padding(of: cullingGeometry, bounds: sourceBounds)
                    } else {
                        padding = EffectFrameRasterizer.effectPadding(for: chainEffects, bounds: sourceBounds,
                            projectSize: projectSize, effectInputs: maps)
                    }
                    if !PreviewRenderBounds.intersectsProject(
                        renderSize: sourceBounds.size, padding: padding,
                        placement: placement, projectSize: projectSize
                    ) { continue }
                }
            }

            func storeBoundary(_ boundary: RenderedObjectBoundary) {
                guard suppressedEffects.isEmpty else { return }
                let key = measuringEntry ? request : BoundaryRenderRequest(objectID: object.id, frame: frame)
                guard let key else { return }
                boundaries.rendered[key] = ObjectBoundary(objectID: object.id, boundary: boundary,
                    camera: camera?.settings)
                if measuresBoundary {
                    let cache = renderCache(for: object.id)
                    let effects = object.kind == .partialEffect ? cache.regionEffects : cache.effects
                    boundaries.measurements[key] = effects.contourMeasurements
                }
            }

            if let backdrop {
                guard let output = try backdrop.outputImage(
                    for: try currentImage(), mask: backdrop.makeMask(cache: renderCache(for: object.id).source), effectImages: maps,
                    contrastImages: contrastImages, cache: renderCache(for: object.id),
                    spatialPlacement: placement.spatialTransform, camera: camera?.settings, lights: resolver.lights(for: entry.layerID),
                    onBoundary: storeBoundary
                ) else { throw CocoaError(.fileWriteUnknown) }
                if measuringEntry { return (output, []) }
                result = output
                collecting?.fixPixels()
                groupBackdrop = result
                inputs.removeAll(); projected.removeAll(); usesDepth = false
                continue
            }

            let flip = SpatialGeometry.affine(toCanvas)
            let inherited = placement.spatialTransform * SpatialGeometry.affine(placement.drawingTransform).inverse
            let lights = collecting == nil ? resolver.lights(for: entry.layerID) : []
            func placed(_ source: PreparedSource) -> (transform: CGAffineTransform, spatial: simd_double4x4) {
                let fromImage = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: source.height)
                let unpad = CGAffineTransform(translationX: -source.image.padding, y: -source.image.padding)
                let transform = unpad.concatenating(fromImage).concatenating(placement.drawingTransform).concatenating(toCanvas)
                return (transform, flip * inherited * flip.inverse * SpatialGeometry.affine(transform))
            }
            func prepared(watermarks marks: inout [CIImage]) async throws -> PreparedSource? {
                try await prepareSource(
                    object, entry: entry, placement: placement, camera: camera, project: project, frame: frame,
                    resolver: resolver, media: media, videoFrames: videoFrames, path: path,
                    effects: chainEffects, composedSource: composedSource,
                    effectImages: maps, contrastImages: contrastImages, images: &images,
                    shouldInclude: shouldInclude, watermarks: &marks
                )
            }
            // In a depth composition, what lies behind an object excludes the planes nearer than it. Its
            // depth is known once its effects have placed it, so it is evaluated once to find its planes,
            // then again with the composition behind them.
            if readsComposition, usesDepth || camera != nil || !lights.isEmpty || inherited != matrix_identity_double4x4 {
                var probeWatermarks: [CIImage] = []
                if let probe = try await prepared(watermarks: &probeWatermarks) {
                    let reference = try SpatialComposition.projectGroup(probe.image, by: placed(probe).spatial,
                        camera: camera?.settings, projectSize: projectSize, opacity: 1, lights: lights)
                    // Before the first plane in depth, the objects composited flat join the depth composition with it.
                    let groups = usesDepth ? projected : try inputs.map {
                        try SpatialComposition.projectGroup($0.content, by: $0.spatialPlacement,
                            camera: camera?.settings, projectSize: projectSize, opacity: $0.opacity, lights: $0.lights)
                    }.filter { !$0.surfaces.isEmpty }
                    setComposition(try SpatialComposition.composite(SpatialComposition.behind(groups, reference: reference),
                        over: groupBackdrop))
                }
            }
            guard let source = try await prepared(watermarks: &watermarks) else { continue }
            let output = source.image
            let drawn = blackedOutObjectIDs.contains(entry.object.id) ? output.blackSilhouette() : output
            let (transform, spatial) = placed(source)
            if let boundary = output.objectBoundary {
                storeBoundary(boundary.placedFromImage(by: flip.inverse * spatial))
            }
            if measuringEntry { return (output.image, []) }
            let opacity = CGFloat(min(max(layerOpacity / 100, 0), 1))
            inputs.append((drawn, spatial, opacity, lights))
            let needsDepth = camera != nil || !lights.isEmpty || drawn.needsProjection
                || inherited != matrix_identity_double4x4
            if usesDepth || needsDepth {
                collecting?.fixPixels()
                let pending = usesDepth ? Array(inputs.suffix(1)) : inputs
                for input in pending {
                    let group = try SpatialComposition.projectGroup(input.content, by: input.spatialPlacement,
                        camera: camera?.settings, projectSize: projectSize, opacity: input.opacity, lights: input.lights)
                    if !group.surfaces.isEmpty { projected.append(group) }
                }
                usesDepth = true
                pendingDepthComposition = true
            } else {
                let compositionCache = renderCache(for: object.id).composition
                collecting?.append(compositionCache.placed(drawn, transform: transform), opacity: opacity)
                result = compositionCache.composite(drawn, over: result,
                    transform: transform, opacity: opacity, croppedTo: bounds)
            }
        }
        return (try currentImage(), watermarks)
    }

    private struct ImageSource {
        let image: CIImage
        let bounds: CGRect
        let drawing: ScalableImage?
        let watermarks: [CIImage]
    }

    /// The rights notices of a picture that is placed as one object: they move with the position the
    /// object's effects and placement give their centres, and are not scaled, rotated or faded with it.
    private func movedWatermarks(
        _ marks: [CIImage], childSize: CGSize, effectBounds: CGRect, effects: [VideoEffect],
        placement: ResolvedObjectPlacement, camera: AppObjectPlacementResolver.ResolvedCamera?,
        projectSize: CGSize, effectImages maps: EffectInputImages
    ) throws -> [CIImage] {
        guard !marks.isEmpty else { return [] }
        var geometry = VideoEffectGeometry(bounds: effectBounds, yAxisPointsDown: false)
        let effectTransform = geometry.applyEnabled(effects, projectSize: projectSize,
            placementBoundaries: maps.placementBoundaries, enclosureBoundaries: maps.enclosureBoundaries)
        let fromChild = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: childSize.height)
        let toCanvas = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: projectSize.height)
        let placementMatrix = SpatialGeometry.affine(toCanvas) * placement.spatialTransform * SpatialGeometry.affine(fromChild)
        let world = placementMatrix * geometry.spatialPlane.matrix * SpatialGeometry.affine(effectTransform)
        let view = try SpatialView(origin:SpatialGeometry.point(geometry.spatialPlane.origin,applying:placementMatrix),
            size:projectSize,camera:camera?.settings)
        return marks.compactMap { watermark in
            let center = CGPoint(x: watermark.extent.midX, y: watermark.extent.midY)
            let q = view.worldToScreen * world * SIMD4(center.x,center.y,0,1)
            guard q.w > 0, q.w >= view.nearDistance else { return nil }
            return watermark.transformed(by:CGAffineTransform(translationX:q.x/q.w-center.x,y:q.y/q.w-center.y))
        }
    }

    /// What an object's source becomes once its effects have been evaluated.
    private struct PreparedSource {
        let image: PreparedEffectImage
        /// The height of the source surface, which maps the image onto the canvas.
        let height: CGFloat
    }

    /// Acquires the source of one object and evaluates its effects. The kind of the object is
    /// decided here and nowhere in the compositor.
    private func prepareSource(
        _ object: Object, entry: CompositedObject, placement: ResolvedObjectPlacement,
        camera: AppObjectPlacementResolver.ResolvedCamera?, project: Project, frame: Int,
        resolver: AppObjectPlacementResolver, media: MediaResolver,
        videoFrames: [SpaceMediaPath: CIImage]?, path: [UUID],
        effects: [VideoEffect], composedSource: ImageSource?,
        effectImages maps: EffectInputImages, contrastImages: [UUID: CIImage],
        images: inout [SpaceFrameKey: SpaceImage],
        shouldInclude: @escaping @Sendable (Object) -> Bool,
        watermarks: inout [CIImage]
    ) async throws -> PreparedSource? {
        let projectSize = project.rootSpace.pixelSize
        let dynamicRange = project.settings.dynamicRange
        // The kind of the object decides only where its input comes from. Once there is an image, its
        // bounds, the drawing commands that remain and the rights notices, the effect list and the
        // notices are evaluated once, the same way for every such source.
        let input: ImageSource
        if let composedSource {
            input = composedSource
        } else if object.kind == .spaceReference {
            guard let target = object.spaceID else { return nil }
            guard let space = project.spaces.first(where: { $0.id == target }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            guard let sourceFrame = entry.object.spaceSourceFrame(localFrame: frame - object.startFrame,
                      frameRate: project.settings.frameRate,
                      durationFrame: durationFrame(of: space),
                      speed: resolver.graph.speedCurve(of: entry.object)) else { return nil }
            let child = try await spaceImage(project: project, spaceID: target, frame: sourceFrame,
                path: path + [object.id], media: media, videoFrames: videoFrames,
                images: &images, shouldInclude: shouldInclude)
            let childSize = child.image.extent.size
            let topBounds = resolver.effectBaseBounds(of: object)
            let bounds = CGRect(x: topBounds.minX, y: childSize.height - topBounds.maxY,
                                width: topBounds.width, height: topBounds.height)
            input = ImageSource(image: child.image, bounds: bounds, drawing: nil, watermarks: child.watermarks)
        } else {
            guard let prepared = try await prepareLeaf(
                object, project: project, frame: frame, graph: resolver.graph,
                media: media, videoFrames: videoFrames, path: path, effects: effects,
                effectImages: maps, contrastImages: contrastImages
            ) else { return nil }
            // Source bitmaps round fractional dimensions up. Flip the actual
            // surface so that this rounding does not move its top-left origin.
            return PreparedSource(image: prepared, height: prepared.extent.height - 2 * prepared.padding)
        }
        let size = input.image.extent.size
        try watermarks.append(contentsOf: movedWatermarks(input.watermarks, childSize: size,
            effectBounds: input.bounds, effects: effects, placement: placement, camera: camera,
            projectSize: projectSize, effectImages: maps))
        var effectFrame = EffectFrame(currentImage: input.image, alphaMask: input.image,
            drawingBounds: input.bounds, objectBounds: input.bounds, blendMode: object.blendMode)
        effectFrame.drawings[0].scalableImage = input.drawing
        effectFrame.drawings[0].scalableAlpha = input.drawing
        let output = try renderCache(for: object.id).effects.prepare(
            effectFrame, effects: effects, size: size, sourcePadding: 0,
            dynamicRange: dynamicRange, effectImages: maps, contrastImages: contrastImages, projectSize: projectSize,
            boundaryCornerRadius: object.boundaryCornerRadius)
        return PreparedSource(image: output, height: size.height)
    }

    /// Resolve the monitored audio and the PSD asset before the object's raster operation.
    static func tachieSource(
        _ object: Object, project: Project, frame: Int, renderer: TachiePlaybackRenderer = .shared,
        mediaURL: @escaping @Sendable (MediaRef) -> URL?,
        mediaPixelSize: @escaping @Sendable (MediaRef) -> CGSize?
    ) async throws -> CIImage? {
        try Task.checkCancellation()
        guard let settings = object.tachie, let media = object.media, let url = mediaURL(media) else { return nil }
        let asset = try await TachieAssets.shared.asset(at: url)
        let level = try await renderer.audioLevel(monitorLayer: settings.monitorLayer, project: project, frame: frame,
                                                  mediaURL: mediaURL, mediaPixelSize: mediaPixelSize)
        let time = Double(frame - object.startFrame) / max(1, project.settings.frameRate)
        return try await renderer.render(settings: settings, asset: asset, url: url,
                                         objectID: object.id, time: time, level: level)
    }

    private func prepareLeaf(
        _ object: Object, project: Project, frame: Int, graph: SpaceGraphEvaluator, media: MediaResolver,
        videoFrames: [SpaceMediaPath: CIImage]?, path: [UUID], effects: [VideoEffect],
        effectImages: EffectInputImages, contrastImages: [UUID: CIImage]
    ) async throws -> PreparedEffectImage? {
        let dynamicRange = project.settings.dynamicRange
        let projectSize = project.rootSpace.pixelSize
        switch object.kind {
        case .shape:
            let size = ObjectPlacement.shapeSize(object.shape, projectSize: project.rootSpace.pixelSize)
            return try EffectFrameRasterizer.prepareShape(object.shape ?? ShapeSpec(), effects: effects,
                size: size, dynamicRange: dynamicRange, cache: renderCache(for: object.id), effectImages: effectImages,
                contrastImages: contrastImages, projectSize: projectSize, boundaryCornerRadius: object.boundaryCornerRadius)
        case .text:
            guard let text = object.text else { return nil }
            return try EffectFrameRasterizer.prepareText(text, effects: effects,
                layout: TextLayoutEngine.layout(text), dynamicRange: dynamicRange, cache: renderCache(for: object.id),
                effectImages: effectImages, contrastImages: contrastImages, projectSize: projectSize,
                boundaryCornerRadius: object.boundaryCornerRadius)
        case .image:
            let image: CIImage?
            if object.tachie != nil {
                image = try await Self.tachieSource(
                    object, project: project, frame: frame,
                    mediaURL: media.urlForMedia, mediaPixelSize: media.pixelSizeForMedia
                )
            } else {
                guard let ref = object.media, let url = media.urlForMedia(ref) else { return nil }
                image = cachedImage(token: ref.token, url: url, range: dynamicRange)
            }
            return try image.map {
                try EffectFrameRasterizer.prepareImage($0, effects: effects, dynamicRange: dynamicRange, blendMode: object.blendMode, effectImages: effectImages, contrastImages: contrastImages, projectSize: projectSize, cache: renderCache(for: object.id).effects,
                    boundaryCornerRadius: object.boundaryCornerRadius)
            }
        case .vectorImage:
            guard let ref = object.media, let url = media.urlForMedia(ref) else { return nil }
            let vector: ScalableImage
            if let cached = vectorImageCache[ref.token] { vector = cached }
            else {
                guard let loaded = VectorImageLoader.scalableImage(url: url) else { throw CocoaError(.fileReadCorruptFile) }
                vectorImageCache[ref.token] = loaded
                vector = loaded
            }
            return try EffectFrameRasterizer.prepareScalableImage(vector, effects: effects,
                dynamicRange: dynamicRange, blendMode: object.blendMode, effectImages: effectImages,
                contrastImages: contrastImages, projectSize: projectSize, cache: renderCache(for: object.id))
        case .video:
            let key = SpaceMediaPath(path + [object.id])
            let frameImage: CIImage?
            if let videoFrames {
                frameImage = videoFrames[key]
            } else {
                guard let ref = object.media, let url = media.urlForMedia(ref) else { return nil }
                let local = ObjectPlacement.mediaLocalSeconds(object: object,
                                                            currentFrame: frame, frameRate: project.settings.frameRate)
                let duration = await sourceDuration(url: url)
                let seconds = object.mediaSourceTime(
                    localTime: local,
                    durationSeconds: Double(max(1, object.durationFrame)) / max(1, project.settings.frameRate),
                    sourceDurationSeconds: duration,
                    speed: graph.speedCurve(of: object)
                )
                frameImage = try await videoFrame(key: key, url: url, seconds: seconds)
            }
            return try frameImage.map { source in
                guard source.extent.width > 0, source.extent.height > 0 else {
                    return try EffectFrameRasterizer.prepareImage(.empty(), effects: effects, dynamicRange: dynamicRange, blendMode: object.blendMode, effectImages: effectImages, contrastImages: contrastImages, projectSize: projectSize, cache: renderCache(for: object.id).effects,
                    boundaryCornerRadius: object.boundaryCornerRadius)
                }
                let size = object.media.flatMap(media.pixelSizeForMedia) ?? source.extent.size
                let image = source.transformed(by: CGAffineTransform(
                    translationX: -source.extent.minX, y: -source.extent.minY
                )).transformed(by: CGAffineTransform(
                    scaleX: size.width / source.extent.width,
                    y: size.height / source.extent.height
                ))
                return try EffectFrameRasterizer.prepareImage(image, effects: effects, dynamicRange: dynamicRange, blendMode: object.blendMode, effectImages: effectImages, contrastImages: contrastImages, projectSize: projectSize, cache: renderCache(for: object.id).effects,
                    boundaryCornerRadius: object.boundaryCornerRadius)
            }
        default:
            return nil
        }
    }

    private func cachedImage(token: UUID, url: URL, range: ProjectDynamicRange, vector: Bool = false) -> CIImage? {
        let key = ImageCacheKey(token: token, range: range)
        if let cached = imageCache[key] { return cached }
        guard let image = vector ? VectorImageLoader.cgImage(url: url).map({ CIImage(cgImage: $0) })
            : Self.decodedImage(url: url, range: range)
        else { return nil }
        imageCache[key] = image
        return image
    }

    /// An SDR project reads the SDR rendition the file defines, such as the base image of a gain
    /// map image, instead of tone mapping the HDR rendition.
    private static func decodedImage(url: URL, range: ProjectDynamicRange) -> CIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let bitmap = CGImageSourceCreateImageAtIndex(source, 0, [
                  kCGImageSourceDecodeRequest: range == .sdr ? kCGImageSourceDecodeToSDR : kCGImageSourceDecodeToHDR,
              ] as CFDictionary) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = imageOrientation(in: properties)
        return CIImage(cgImage: bitmap).oriented(orientation)
    }

    nonisolated static func sourceImagePixelSize(at url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
              width > 0, height > 0 else { return nil }
        switch imageOrientation(in: properties) {
        case .left, .leftMirrored, .right, .rightMirrored:
            return CGSize(width: height, height: width)
        default:
            return CGSize(width: width, height: height)
        }
    }

    nonisolated private static func imageOrientation(in properties: [CFString: Any]?) -> CGImagePropertyOrientation {
        guard let value = properties?[kCGImagePropertyOrientation] as? UInt32,
              let orientation = CGImagePropertyOrientation(rawValue: value) else { return .up }
        return orientation
    }

    private func videoFrame(key: SpaceMediaPath, url: URL, seconds: Double) async throws -> CIImage? {
        let reader: VideoFrameReader
        if let cached = videoReaders[key], cached.url == url {
            reader = cached
        } else {
            let source: VideoFrameReader.Source
            if let cached = videoSources[url] {
                source = cached
            } else {
                source = try await VideoFrameReader.Source(url: url)
                if cachesExportReferences { videoSources[url] = source }
            }
            reader = VideoFrameReader(source: source)
            videoReaders[key] = reader
        }
        return try await reader.image(at: CMTime(seconds: max(0, seconds), preferredTimescale: 600))
    }

    private func sourceDuration(url: URL) async -> Double? {
        if let cached = durationCache[url] { return cached }
        guard let seconds = await MediaDurationResolver.seconds(for: url) else { return nil }
        durationCache[url] = seconds
        return seconds
    }

    private func cgColor(_ color: OKLCHColor, in workingColorSpace: CGColorSpace) -> CGColor {
        let usesLinearEDR = workingColorSpace.name == CGColorSpace.extendedLinearDisplayP3
            || workingColorSpace.name == CGColorSpace.extendedLinearSRGB
        let rgb: DisplayRGB
        if usesLinearEDR {
            let unmapped = OKLCHConversion.unmappedLinearRGB(from: color)
            rgb = OKLCHConversion.linearRGB(
                from: color,
                headroom: max(1, unmapped.maxComponent)
            )
        } else {
            rgb = OKLCHConversion.displayRGB(from: color)
        }
        return CGColor(
            colorSpace: workingColorSpace,
            components: [
                CGFloat(max(rgb.red, 0)),
                CGFloat(max(rgb.green, 0)),
                CGFloat(max(rgb.blue, 0)),
                CGFloat(min(max(color.alpha, 0), 1)),
            ]
        ) ?? CGColor(gray: 0, alpha: 1)
    }

}

/// 書き出し用に素材を時刻順に復号し、要求時刻に表示中のフレームを返す。
private final class VideoFrameReader {
    struct Source {
        let url: URL
        let asset: AVURLAsset
        let track: AVAssetTrack
        let transform: CGAffineTransform

        init(url: URL) async throws {
            self.url = url
            asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw CocoaError(.fileReadCorruptFile)
            }
            self.track = track
            transform = try await track.load(.preferredTransform)
        }
    }

    let source: Source
    var url: URL { source.url }
    private var reader: AVAssetReader?
    private var provider: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>?
    private var reachedEnd = false
    private var current: (time: CMTime, image: CIImage)?
    private var upcoming: (time: CMTime, image: CIImage)?

    init(source: Source) { self.source = source }

    func image(at time: CMTime) async throws -> CIImage? {
        // A reader only moves forward; earlier times start a new reader there.
        if (reader == nil && !reachedEnd) || current.map({ time < $0.time }) == true { try start(at: time) }
        while true {
            if upcoming == nil, let provider {
                upcoming = try await nextFrame(from: provider)
                if upcoming == nil {
                    reachedEnd = true
                    self.provider = nil
                    reader = nil
                }
            }
            guard let next = upcoming, next.time <= time else { break }
            current = next
            upcoming = nil
        }
        return current?.image
    }

    private func start(at time: CMTime) throws {
        let reader = try AVAssetReader(asset: source.asset)
        reader.timeRange = CMTimeRange(start: time, duration: .positiveInfinity)
        // Same decoded format as the preview's AVPlayerVideoOutput.
        let output = AVAssetReaderTrackOutput(track: source.track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_64RGBAHalf),
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
            AVVideoAllowWideColorKey: true,
        ])
        provider = reader.outputProvider(for: output)
        try reader.start()
        // Keep the reader that feeds the provider alive.
        self.reader = reader
        reachedEnd = false
        current = nil
        upcoming = nil
    }

    private func nextFrame(
        from provider: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>
    ) async throws -> (time: CMTime, image: CIImage)? {
        while let sample = try await provider.next() {
            // Marker-only samples carry no image.
            guard case let .pixelBuffer(buffer) = sample.content else { continue }
            let image = buffer.withUnsafeBuffer { CIImage(cvPixelBuffer: $0) }.transformed(by: source.transform)
            return (sample.presentationTimeStamp, image)
        }
        return nil
    }
}

extension ExportColorGamut {
    var cgColorSpace: CGColorSpace? {
        let name: CFString = switch self {
        case .rec709: CGColorSpace.itur_709
        case .displayP3: CGColorSpace.displayP3
        case .rec2020: CGColorSpace.itur_2020
        }
        return CGColorSpace(name: name)
    }
}
