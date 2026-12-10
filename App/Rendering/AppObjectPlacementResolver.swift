import CoreGraphics
import Foundation
import simd
import WalavideoCore

/// Uses the complete padded output surface, including effects outside the object boundary.
/// Cull only after the object's own transforms, before the space output is cropped.
enum PreviewRenderBounds {
    static func intersectsProject(renderSize: CGSize, padding: CGFloat,
                                  placement: ResolvedObjectPlacement, projectSize: CGSize) -> Bool {
        // Media dimensions load asynchronously; unknown extents cannot prove invisibility.
        guard renderSize.width > 0, renderSize.height > 0 else { return true }
        let output = CGRect(origin: .zero, size: renderSize)
            .insetBy(dx: -padding, dy: -padding)
            .applying(placement.drawingTransform)
        guard output.minX.isFinite, output.maxX.isFinite,
              output.minY.isFinite, output.maxY.isFinite else { return true }
        return output.intersects(CGRect(origin: .zero, size: projectSize))
    }
}

struct BoundaryRenderRequest: Error, Hashable {
    let objectID: UUID
    let frame: Int
}

/// 現在フレームの配置基準チェーンとオブジェクト境界を、全描画経路で共通評価する。
/// 欄の値はスペースのグラフの評価を読む。
final class AppObjectPlacementResolver {
    typealias BoundaryMeasurements = (BoundaryRenderRequest) throws -> [UUID: ContourBoundaryMeasurement]

    static func resolvingSpaceDimensions(in project: Project, spaceID: UUID, frame: Int,
        mediaPixelSize: @escaping (MediaRef) -> CGSize?, graphIndex: SpaceGraphEvaluator.Index? = nil,
        compositionCache: TimelineCompositionCache? = nil,
        boundaryMeasurements: BoundaryMeasurements? = nil) throws -> Project {
        var snapshot = project
        guard let index = snapshot.spaces.firstIndex(where: { $0.id == spaceID }) else { throw CocoaError(.fileReadCorruptFile) }
        snapshot.rootSpaceID = spaceID
        let space = snapshot.spaces[index]
        let matchingIndex = graphIndex.flatMap { $0.matches(space) ? $0 : nil }
        guard matchingIndex?.hasLinkedDimensions ?? SpaceGraphEvaluator.Index.hasLinkedDimensions(in: space)
        else { return snapshot }
        if matchingIndex == nil { try space.graph.validate(in: space.timeline, spaceID: spaceID) }
        let resolver = AppObjectPlacementResolver(project: snapshot, frame: frame,
            mediaPixelSize: mediaPixelSize, graphIndex: matchingIndex, compositionCache: compositionCache, boundaryMeasurements: boundaryMeasurements)
        for dimension in SpaceDimension.allCases {
            guard case let .number(value) = resolver.graph.value(of: GraphPort(owner: spaceID, key: dimension.rawValue)),
                  let integer = Int(exactly: value) else {
                throw resolver.graph.evaluationError ?? CocoaError(.fileReadCorruptFile)
            }
            snapshot.spaces[index][keyPath: dimension.keyPath] = integer
        }
        if let error = resolver.graph.evaluationError { throw error }
        return snapshot
    }
    static func graphEvaluator(project: Project, spaceID: UUID, time: Double,
        mediaPixelSize: @escaping (MediaRef) -> CGSize?,
        compositionCache: TimelineCompositionCache? = nil,
        boundaryMeasurements: BoundaryMeasurements? = nil,
        renderedBoundary: @escaping (BoundaryRenderRequest) -> SpatialObjectBoundary? = { _ in nil }) -> SpaceGraphEvaluator {
        var snapshot = project
        snapshot.rootSpaceID = spaceID
        return AppObjectPlacementResolver(project: snapshot,
            frame: TimelineMath.frame(containingTime: time, frameRate: project.settings.frameRate), mediaPixelSize: mediaPixelSize,
            compositionCache: compositionCache, boundaryMeasurements: boundaryMeasurements,
            renderedBoundary: renderedBoundary).graph
    }
    private let boundaryMeasurements: BoundaryMeasurements?
    private let renderedBoundary: (BoundaryRenderRequest) -> SpatialObjectBoundary?
    private let project: Project
    private let frame: Int
    let graph: SpaceGraphEvaluator
    private let mediaPixelSize: (MediaRef) -> CGSize?
    private let compositionCache: TimelineCompositionCache?
    private let visibleEntries: [CompositedObject]?
    private let shouldInclude: (Object) -> Bool
    private var evaluatedOverrides: [UUID: Object] = [:]
    private var effectBaseBoundsCache: [UUID: CGRect] = [:]
    // A nil effects entry is geometry supplied by resolveEvaluated.
    private var effectGeometryCache: [UUID: (effects: [VideoEffect]?, geometry: VideoEffectGeometry)] = [:]
    private var placementCache: [UUID: ResolvedObjectPlacement] = [:]
    private var stageCache: [UUID: EffectStage] = [:]
    private var resolvingPlacement: Set<UUID> = []
    private var camerasByLayer: [UUID: ResolvedCamera?] = [:]
    private var lightsByLayer: [UUID: [ResolvedSpatialLight]] = [:]
    private lazy var objectAddresses = compositionCache?.objectAddresses(of: project.rootSpace)
    private lazy var layerIndices = compositionCache?.layerIndices(of: project.rootSpace) ?? Dictionary(
        project.timeline.layers.enumerated().map { ($0.element.id, $0.offset) },
        uniquingKeysWith: { first, _ in first })
    private lazy var spatialSources: [(layer: Int, objects: [Object])] = {
        if let visibleEntries {
            var sources: [(layer: Int, objects: [Object])] = []
            for entry in visibleEntries where entry.object.kind == .camera || entry.object.kind == .parallelLight {
                if let last = sources.indices.last, sources[last].layer == entry.layerIndex {
                    sources[last].objects.append(entry.object)
                } else {
                    sources.append((entry.layerIndex, [entry.object]))
                }
            }
            return sources
        }
        return project.timeline.layers.enumerated().compactMap { index, layer in
            guard !layer.isHidden else { return nil }
            let sources = layer.objects.filter {
                ($0.kind == .camera || $0.kind == .parallelLight) && $0.isVisible(atFrame: frame)
            }
            return sources.isEmpty ? nil : (index, sources)
        }
    }()

    /// Resolves the objects of `project.rootSpaceID`.
    init(
        project: Project,
        frame: Int,
        mediaPixelSize: @escaping (MediaRef) -> CGSize?,
        visibleEntries: [CompositedObject]? = nil,
        graphIndex: SpaceGraphEvaluator.Index? = nil,
        compositionCache: TimelineCompositionCache? = nil,
        shouldInclude: @escaping (Object) -> Bool = { _ in true },
        boundaryMeasurements: BoundaryMeasurements? = nil,
        renderedBoundary: @escaping (BoundaryRenderRequest) -> SpatialObjectBoundary? = { _ in nil }
    ) {
        self.project = project
        self.boundaryMeasurements = boundaryMeasurements
        self.renderedBoundary = renderedBoundary
        self.frame = frame
        self.visibleEntries = visibleEntries
        self.shouldInclude = shouldInclude
        graph = SpaceGraphEvaluator(project: project, spaceID: project.rootSpaceID,
                                    time: Double(frame) / project.settings.frameRate, index: graphIndex)
        self.mediaPixelSize = mediaPixelSize
        self.compositionCache = compositionCache
        graph.boundaryResolver = { [weak self, project, mediaPixelSize, graphIndex, compositionCache, shouldInclude, boundaryMeasurements, renderedBoundary] id, time in
            let space = project.rootSpace
            let addresses = self?.objectAddresses ?? compositionCache?.objectAddresses(of: space)
            guard let source = Self.object(withID: id, in: space.timeline, addresses: addresses) else { return nil }
            let requestedFrame = Int((time * project.settings.frameRate).rounded())
            let request = BoundaryRenderRequest(objectID: id, frame: requestedFrame)
            if let boundary = renderedBoundary(request) { return boundary }
            if let self, requestedFrame == self.frame { return try self.boundary(of: source) }
            let snapshot = try Self.resolvingSpaceDimensions(in: project, spaceID: project.rootSpaceID,
                frame: requestedFrame, mediaPixelSize: mediaPixelSize, graphIndex: graphIndex,
                compositionCache: compositionCache, boundaryMeasurements: boundaryMeasurements)
            let resolver = AppObjectPlacementResolver(project: snapshot, frame: requestedFrame,
                mediaPixelSize: mediaPixelSize, graphIndex: graphIndex, compositionCache: compositionCache,
                shouldInclude: shouldInclude, boundaryMeasurements: boundaryMeasurements, renderedBoundary: renderedBoundary)
            return try resolver.boundary(of: source)
        }
    }

    private static func object(withID id: UUID, in timeline: Timeline,
                               addresses: [UUID: TimelineCompositionCache.ObjectAddress]?) -> Object? {
        guard let addresses else { return timeline.find(id) }
        return addresses[id].map { timeline.layers[$0.layer].objects[$0.object] }
    }

    func evaluated(_ source: Object) -> Object {
        evaluatedOverrides[source.id] ?? graph.object(source)
    }

    /// The effects a target receives from the group controls acting on it, after its own list and in
    /// evaluation order. Each effect keeps the control whose clock and settings it uses.
    struct EffectStage {
        var effects: [VideoEffect] = []
        var owners: [UUID: EffectOwner] = [:]
    }

    struct EffectOwner {
        /// The owner with its fields evaluated at this frame.
        let evaluated: Object
        let source: Object
    }

    private(set) lazy var compositionItems: [CompositionItem] = {
        let order = visibleEntries ?? compositionCache?.compositionOrder(of: project.rootSpace, frame: frame)
            ?? project.timeline.compositionOrder(atFrame: frame)
        let included = order.filter { shouldInclude($0.object) }
        let items = project.timeline.compositionItems(in: order)
        if included.count == order.count { return items }
        let includedIDs = Set(included.map(\.id))
        return CompositionItem.selecting(from: items, in: included) { includedIDs.contains($0.id) }
    }()

    private lazy var controlsByObjectID: [UUID: [CompositedObject]] = {
        var controls: [UUID: [CompositedObject]] = [:]
        func collect(_ items: [CompositionItem]) {
            for item in items {
                if !item.controls.isEmpty { controls[item.entry.id] = item.controls }
                if let segment = item.segment { collect(segment.members) }
            }
        }
        collect(compositionItems)
        return controls
    }()

    /// A boundary belongs to the drawing at its own level of the composition. Stages
    /// applied to a containing composite belong to that composite's boundary.
    func stage(of object: Object, forBoundary: Bool = false) -> EffectStage {
        if !forBoundary, let cached = stageCache[object.id] { return cached }
        let owners = controlsByObjectID[object.id, default: []]
        let boundaryKeys = forBoundary && !owners.isEmpty ? graph.boundaryEffectInputKeys(of: object,
            followedBy: owners.flatMap { $0.object.groupControlTargetEffects }, effectOwners: owners.map(\.id)) : nil
        var stage = EffectStage()
        for control in owners {
            let evaluated = graph.object(control.object, applying: control.object.groupControlTargetEffects,
                boundaryInputKeys: boundaryKeys)
            let owner = EffectOwner(evaluated: evaluated, source: control.object)
            for effect in owner.evaluated.groupControlTargetEffects {
                stage.effects.append(effect)
                stage.owners[effect.id] = owner
            }
        }
        if !forBoundary { stageCache[object.id] = stage }
        return stage
    }

    func drawingInputs(of source: Object, forBoundary: Bool = false) -> (object: Object, stage: EffectStage) {
        let stage = stage(of: source, forBoundary: forBoundary)
        if source.groupControl?.compositesTargets == true {
            // The members have their own drawing inputs. The composite consumes the body alone.
            let boundaryKeys = forBoundary ? graph.boundaryEffectInputKeys(of: source,
                followedBy: stage.effects, effectOwners: [source.id]) : nil
            return (graph.object(source, applying: source.imageVideoEffects, boundaryInputKeys: boundaryKeys), stage)
        }
        let object = forBoundary
            ? evaluatedOverrides[source.id] ?? graph.objectForBoundary(source, followedBy: stage.effects)
            : evaluated(source)
        return (object, stage)
    }

    /// External inputs for the image and the scopes drawn with it. The group interior is
    /// represented only by the stages attached to its targets.
    func effectsRequiringInputs(of object: Object) -> [VideoEffect] {
        effectsRequiringInputs(of: object, followedBy: stage(of: object).effects)
    }

    func effectsRequiringInputs(of object: Object, followedBy stageEffects: [VideoEffect]) -> [VideoEffect] {
        let sourceEffects = object.effectScopes.filter { $0 != .image && $0 != .groupInterior }
            .flatMap { object[effects: $0].compactMap(\.video) }
        return object.imageVideoEffects + sourceEffects + stageEffects
    }

    func resolve(_ source: Object) throws -> ResolvedObjectPlacement {
        if let cached = placementCache[source.id] { return cached }
        guard resolvingPlacement.insert(source.id).inserted else { throw CocoaError(.fileReadCorruptFile) }
        defer { resolvingPlacement.remove(source.id) }
        let (object, stage) = drawingInputs(of: source, forBoundary: true)
        if let error = graph.evaluationError { throw error }
        let geometry = try effectGeometry(of: object, followedBy: stage.effects)
        let result = drawingPlacement(of: object, geometry: geometry)
        placementCache[object.id] = result
        return result
    }

    /// The drawing origin is anchored to the source. Measured boundaries are evaluated after drawing.
    func drawingPlacement(of object: Object, geometry: VideoEffectGeometry? = nil) -> ResolvedObjectPlacement {
        let size = project.rootSpace.pixelSize
        let bounds = effectBaseBounds(of: object)
        let origin = object.kind == .partialEffect
            ? CGPoint(x: bounds.midX / size.width, y: bounds.midY / size.height)
            : CGPoint(x: 0.5, y: 0.5)
        return ObjectPlacement.resolvedPlacement(localBounds: bounds,
            relativeOrigin: origin, anchor: CGPoint(x: 0.5, y: 0.5), projectSize: size,
            localObjectBoundary: geometry?.objectBoundary,
            localAnchor: CGPoint(x: bounds.midX, y: bounds.midY),
            effectSyncedRotationDegrees: geometry?.syncedRotationDegrees ?? 0,
            effectSyncsObjectBounds: geometry?.syncsObjectBounds ?? false,
            localSpatialBoundary: geometry?.spatialBoundary)
    }

    func boundary(of object: Object) throws -> SpatialObjectBoundary {
        let request = BoundaryRenderRequest(objectID: object.id, frame: frame)
        if let boundary = renderedBoundary(request) { return boundary }
        return try resolve(object).spatialBoundary
    }

    func placementBoundaries(of object: Object) throws -> [UUID: SpatialObjectBoundary] {
        try placementBoundaries(for: effectsRequiringInputs(of: object))
    }

    func placementBoundaries(for effects: [VideoEffect]) throws -> [UUID: SpatialObjectBoundary] {
        let size = project.rootSpace.pixelSize
        let canvas = SpatialObjectBoundary(size: SIMD3(Double(size.width), Double(size.height), 0),
            transform: SpatialGeometry.translation(Double(size.width / 2), Double(size.height / 2), 0))
        var result: [UUID: SpatialObjectBoundary] = [:]
        for effect in effects where effect.isEnabled {
            guard case let .placement(settings) = effect.settings else { continue }
            if let id = settings.targetObjectID {
                guard let source = Self.object(withID: id, in: project.timeline, addresses: objectAddresses) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                result[effect.id] = try boundary(of: source)
            } else {
                result[effect.id] = canvas
            }
        }
        return result
    }

    /// For each enclosing effect, the boundary of the object active on every enclosed layer at this
    /// frame, in ascending layer number. A layer with nothing active gives no boundary.
    func enclosureBoundaries(of object: Object) throws -> [UUID: [SpatialObjectBoundary]] {
        try enclosureBoundaries(for: effectsRequiringInputs(of: object))
    }

    func enclosureBoundaries(for effects: [VideoEffect]) throws -> [UUID: [SpatialObjectBoundary]] {
        var result: [UUID: [SpatialObjectBoundary]] = [:]
        for effect in effects where effect.isEnabled {
            guard case let .enclosure(settings) = effect.settings else { continue }
            result[effect.id] = try project.timeline.layers.filter { settings.layerIDs.contains($0.id) }
                .compactMap { layer in
                    try layer.objectBoundarySource(atFrame: frame).map { try boundary(of: $0) }
                }
        }
        return result
    }

    struct ResolvedCamera {
        let id: UUID
        let settings: CameraSettings
    }

    /// Scope ownership stays here; effects never search a timeline for a camera or its target.
    func camera(for layerID: UUID) throws -> ResolvedCamera? {
        if let cached = camerasByLayer[layerID] { return cached }
        let camera = try resolveCamera(for: layerID)
        camerasByLayer.updateValue(camera, forKey: layerID)
        return camera
    }

    private func resolveCamera(for layerID: UUID) throws -> ResolvedCamera? {
        guard let targetIndex = layerIndices[layerID] else { return nil }
        // Layers nearest the target take precedence, with original order within each layer.
        for (index, sources) in spatialSources.reversed() where index < targetIndex {
            for source in sources where source.kind == .camera {
                guard var settings = evaluated(source).camera else { continue }
                if let end = settings.lastLayerID {
                    guard let endIndex = layerIndices[end], targetIndex <= endIndex else { continue }
                }
                if settings.targetKind == .layer {
                    guard let target = try point(on: settings.targetLayerID) else { continue }
                    settings.targetX = target.x; settings.targetY = target.y; settings.targetZ = target.z
                }
                if settings.focusKind == .layer {
                    guard let target = try point(on: settings.focusLayerID) else { continue }
                    let forward = SIMD3(settings.targetX - settings.x, settings.targetY - settings.y, settings.targetZ - settings.z)
                    let length = simd_length(forward)
                    guard length > 0 else { continue }
                    settings.focusDistance = simd_dot(target - SIMD3(settings.x, settings.y, settings.z), forward / length)
                }
                return ResolvedCamera(id: source.id, settings: settings)
            }
        }
        return nil
    }

    func lights(for layerID: UUID) -> [ResolvedSpatialLight] {
        if let cached = lightsByLayer[layerID] { return cached }
        guard let targetIndex = layerIndices[layerID] else { return [] }
        var lights: [ResolvedSpatialLight] = []
        for (index, sources) in spatialSources where index < targetIndex {
            for source in sources where source.kind == .parallelLight {
                guard let settings = evaluated(source).parallelLight else { continue }
                if let end = settings.lastLayerID {
                    guard let endIndex = layerIndices[end], targetIndex <= endIndex else { continue }
                }
                lights.append(ResolvedSpatialLight(id: source.id, settings: settings))
            }
        }
        lightsByLayer[layerID] = lights
        return lights
    }

    private func point(on layerID: UUID?) throws -> SIMD3<Double>? {
        guard let layerID, let layerIndex = layerIndices[layerID],
              let source = project.timeline.layers[layerIndex].objects.first(where: { !$0.isHidden && $0.supportsDrawing
                  && $0.startFrame <= frame && frame < $0.endFrame }) else { return nil }
        let object = evaluated(source)
        let center = try SpatialGeometry.point(effectGeometry(of: object).spatialPlane.origin,
            applying: resolve(object).spatialTransform)
        return center - SIMD3(Double(project.rootSpace.width) / 2, Double(project.rootSpace.height) / 2, 0)
    }

    /// 呼び出し側ですでにアニメーション・追跡を評価したオブジェクトを二重評価せず解決する。
    func resolveEvaluated(
        _ object: Object,
        bounds: CGRect? = nil,
        geometry: VideoEffectGeometry? = nil
    ) throws -> ResolvedObjectPlacement {
        evaluatedOverrides[object.id] = object
        camerasByLayer.removeAll(keepingCapacity: true)
        lightsByLayer.removeAll(keepingCapacity: true)
        placementCache[object.id] = nil
        effectBaseBoundsCache[object.id] = bounds
        effectGeometryCache[object.id] = geometry.map { (effects: nil, geometry: $0) }
        return try resolve(object)
    }

    func localBounds(of object: Object) throws -> CGRect {
        try effectGeometry(of: object).objectBounds
    }

    func effectGeometry(of object: Object, followedBy stageEffects: [VideoEffect]? = nil) throws -> VideoEffectGeometry {
        if let error = graph.evaluationError { throw error }
        let cached = effectGeometryCache[object.id]
        if let cached, cached.effects == nil { return cached.geometry }
        let stageEffects = stageEffects ?? stage(of: object).effects
        if let error = graph.evaluationError { throw error }
        let effects = object.boundaryVideoEffects + stageEffects
        // Resolving only the boundary may have left appearance links on their own values.
        if let cached, cached.effects == effects { return cached.geometry }
        let references = try placementBoundaries(for: effects)
        let enclosures = try enclosureBoundaries(for: effects)
        let measurements: [UUID: ContourBoundaryMeasurement]
        if effects.contains(where: { $0.isEnabled && $0.measuresContour }) {
            let request = BoundaryRenderRequest(objectID: object.id, frame: frame)
            guard let boundaryMeasurements else { throw request }
            measurements = try boundaryMeasurements(request)
        } else {
            measurements = [:]
        }
        let geometry = object.videoEffectGeometry(from: effectBaseBounds(of: object),
            projectSize: project.rootSpace.pixelSize, placementBoundaries: references, contourMeasurements: measurements,
            enclosureBoundaries: enclosures, followedBy: stageEffects)
        effectGeometryCache[object.id] = (effects, geometry)
        return geometry
    }

    /// The bounds the effects of one scope start from; nil when a part of a text has nothing to measure.
    func effectBaseBounds(of object: Object, scope: EffectScope) -> CGRect? {
        let projectSize = project.rootSpace.pixelSize
        if case let .textPartCustomization(id) = scope, let text = object.text,
           let customization = text.partCustomizations.first(where: { $0.id == id }) {
            let bounds = EffectFrameRasterizer.textPartBounds(customization.range, in: text)
            return bounds.isNull || bounds.isEmpty ? nil : bounds
        }
        if let region = object.partialEffect {
            return scope == .region ? region.bounds(in: projectSize) : CGRect(origin: .zero, size: projectSize)
        }
        return effectBaseBounds(of: object)
    }

    func effectBaseBounds(of object: Object) -> CGRect {
        if let cached = effectBaseBoundsCache[object.id] { return cached }
        let projectSize = project.rootSpace.pixelSize

        let bounds: CGRect
        switch object.kind {
        case .spaceReference:
            guard let id = object.spaceID else { return .zero }
            let sourceSpace = project.spaces[project.spaceIndex(id)]
            let local = frame - object.startFrame
            let duration = compositionCache?.durationFrame(of: sourceSpace) ?? sourceSpace.timeline.durationFrame
            guard let sourceFrame = object.spaceSourceFrame(localFrame: local,
                frameRate: project.settings.frameRate, durationFrame: duration,
                speed: graph.speedCurve(of: object)) else { return .zero }
            // The referenced space is already constrained by the common space-reference DAG.
            // Measurement only reads its evaluated dimensions, never its rendered pixels.
            do {
                let resolved = try Self.resolvingSpaceDimensions(in: project, spaceID: id,
                    frame: sourceFrame, mediaPixelSize: mediaPixelSize, compositionCache: compositionCache)
                bounds = CGRect(origin: .zero, size: resolved.rootSpace.pixelSize)
            } catch {
                graph.recordEvaluationError(error)
                return .null
            }
        case .partialEffect:
            bounds = object.partialEffect?.bounds(in: projectSize) ?? CGRect(origin: .zero, size: projectSize)
        case .groupControl:
            // The composited group is a picture of the whole space.
            bounds = CGRect(origin: .zero, size: projectSize)
        default:
            let size = ObjectPlacement.objectDrawSize(
                for: object,
                projectSize: projectSize,
                mediaPixelSize: mediaPixelSize,
                spacePixelSize: { self.project.spaces[self.project.spaceIndex($0)].pixelSize },
                textLayoutSize: { TextLayoutEngine.layout($0).size }
            )
            bounds = CGRect(origin: .zero, size: size)
        }
        effectBaseBoundsCache[object.id] = bounds
        return bounds
    }
}
