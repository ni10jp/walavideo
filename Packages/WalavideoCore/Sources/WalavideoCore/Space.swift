import Foundation

private typealias RenderSourceGraph = [RenderSourceReference: Set<RenderSourceDependency>]

/// Editable content. Placement, playback and effects belong to its references.
public struct Space: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var name: String
    public var width: Int
    public var height: Int
    public var backgroundColor: OKLCHColor
    public var memo: String
    /// 権利表記。このスペースの合成後に重ねる。
    public var rightsWatermark: RightsWatermark?
    /// このスペースを書き出すとき、AI出力の透かしを置く位置。
    public var aiWatermarkPlacement: WatermarkPlacement
    public var pixelSize: CGSize { CGSize(width: width, height: height) }
    public var timeline: Timeline
    /// The one graph of this space. Links stay inside the space.
    public var graph: SpaceGraph

    public init(id: UUID = UUID(), name: String, width: Int = 3840, height: Int = 2160,
                backgroundColor: OKLCHColor = .clear, memo: String = "", rightsWatermark: RightsWatermark? = nil,
                aiWatermarkPlacement: WatermarkPlacement = .middleCenter,
                timeline: Timeline = Timeline(), graph: SpaceGraph = SpaceGraph()) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.backgroundColor = backgroundColor
        self.memo = memo
        self.rightsWatermark = rightsWatermark
        self.aiWatermarkPlacement = aiWatermarkPlacement
        self.timeline = timeline
        self.graph = graph
    }
}

public extension Space {
    var mediaReferences: [MediaRef] { rightsWatermark?.logo.map { [$0] } ?? [] }

    mutating func mutateMediaReferences(_ body: (inout MediaRef) throws -> Void) rethrows {
        if var value = rightsWatermark?.logo { try body(&value); rightsWatermark?.logo = value }
    }
}

/// Where a displayed reference starts in its space and what happens after the space ends.
/// A space always uses the project's frame rate. Speed belongs to speed effects.
public struct SpacePlayback: Codable, Sendable, Equatable, Hashable {
    public var sourceOffsetSeconds: Double
    public var tailMode: MediaTailMode

    public init(sourceOffsetSeconds: Double = 0, tailMode: MediaTailMode = .holdLastFrame) {
        self.sourceOffsetSeconds = sourceOffsetSeconds
        self.tailMode = tailMode
    }
}

public extension Object {
    func spaceSourcePosition(localFrame: Double, frameRate: Double, speed: SpeedCurve) -> Double {
        unwrappedMediaSourceTime(localTime: localFrame / frameRate,
            durationSeconds: Double(durationFrame) / frameRate, speed: speed) * frameRate
    }

    func spaceSourceFrame(localFrame: Int, frameRate: Double, durationFrame: Int, speed: SpeedCurve) -> Int? {
        guard durationFrame > 0 else { return nil }
        let position = spaceSourcePosition(localFrame: Double(localFrame), frameRate: frameRate, speed: speed)
        switch spacePlayback?.tailMode ?? .holdLastFrame {
        case .loop: return Int(position.truncatingRemainder(dividingBy: Double(durationFrame)).rounded(.down))
        case .holdLastFrame: return Int(min(position.rounded(.down), Double(durationFrame - 1)))
        }
    }

}

/// Stable decoder identity. Time is deliberately excluded so playback reuses its player.
public struct SpaceMediaPath: Hashable, Sendable {
    public let ids: [UUID]
    public init(_ ids: [UUID]) { self.ids = ids }
}

public struct SpaceObjectFrame: Sendable {
    public let object: Object
    /// The object with every field at this frame, as its space is shown here.
    public let evaluated: Object
    /// The space whose timeline holds the object.
    public let spaceID: UUID
    public let frame: Int
    public let path: SpaceMediaPath
    public let playbackRate: Double
    public let volumePercent: Double
}

public extension Project {
    func canReferenceSpace(_ targetID: UUID, from sourceID: UUID) -> Bool {
        canReferenceRenderSource(.space(targetID), from: .space(sourceID))
    }

    func validateSpaceReferences() throws {
        let ids = Set(spaces.map(\.id))
        guard ids.count == spaces.count, ids.contains(rootSpaceID) else { throw CocoaError(.fileReadCorruptFile) }
        let layerIDsBySpace = Dictionary(uniqueKeysWithValues: spaces.map { ($0.id, Set($0.timeline.layers.map(\.id))) })
        var objectIDs: Set<UUID> = []
        for space in spaces {
            try space.graph.validate(in: space.timeline, spaceID: space.id)
            let objects = space.timeline.topLevelObjects
            let drawingIDs = Set(objects.lazy.filter(\.supportsDrawing).map(\.id))
            let layerIDs = layerIDsBySpace[space.id, default: []]
            for object in objects {
                // SpaceGraph.validate checks cycles, including the edges between drawing boundaries.
                guard objectIDs.insert(object.id).inserted,
                      object.hasValidGroupControlSettings,
                      object.placementTargetIDs.isSubset(of: drawingIDs),
                      object.enclosureLayerIDs.isSubset(of: layerIDs) else { throw CocoaError(.fileReadCorruptFile) }
                if object.spaceID != nil, object.kind != .spaceReference { throw CocoaError(.fileReadCorruptFile) }
                for reference in object.renderSourceReferences {
                    guard ids.contains(reference.spaceID) else { throw CocoaError(.fileReadCorruptFile) }
                    if case let .layer(id, layerID) = reference,
                       !layerIDsBySpace[id, default: []].contains(layerID) {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                }
            }
        }
        try validateRenderSourceCycles()
    }

    private func validateRenderSourceCycles() throws {
        var dependencies: RenderSourceGraph = [:]
        var addressedLayers: [UUID: Set<UUID>] = [:]
        var referencedLayers: [UUID: Set<UUID>] = [:]
        for space in spaces {
            var layers: Set<RenderSourceDependency> = []
            for layer in space.timeline.layers where !layer.objects.isEmpty {
                var leafEdges: Set<RenderSourceDependency> = []
                for object in layer.objects {
                    let edges = object.drawingRenderSourceDependencies
                    if object.supportsDrawing { leafEdges.formUnion(edges) }
                    for edge in edges {
                        if case let .layer(id, layerID) = edge.reference {
                            addressedLayers[id, default: []].insert(layerID)
                            referencedLayers[id, default: []].insert(layerID)
                        }
                    }
                }
                guard !leafEdges.isEmpty else { continue }
                let address = RenderSourceReference.layer(spaceID: space.id, layerID: layer.id)
                addressedLayers[space.id, default: []].insert(layer.id)
                dependencies[address, default: []].formUnion(leafEdges)
                layers.insert(RenderSourceDependency(reference: address, timing: .sameFrame))
            }
            if !layers.isEmpty { dependencies[.space(space.id)] = layers }
        }

        var stageDependencies: RenderSourceGraph = [:]
        var stageChanges: [Int: RenderSourceGraph] = [:]
        for space in spaces {
            let layerIDs = referencedLayers[space.id, default: []]
            for (frame, changes) in space.timeline.renderSourceStageDependencies(in: space.id, for: layerIDs) {
                for (address, edges) in changes {
                    stageDependencies[address, default: []].formUnion(edges)
                    stageChanges[frame, default: [:]][address] = edges
                }
            }
        }

        for space in spaces {
            guard let addressed = addressedLayers[space.id] else { continue }
            var pending = addressed
            for layer in space.timeline.layers where addressed.contains(layer.id) {
                // Ambiguous addresses have always resolved to the first matching layer.
                if pending.remove(layer.id) == nil {
                    try validateAmbiguousRenderSourceReferences(
                        stageDependencies: stageDependencies.mapValues { Set($0.map(\.reference)) })
                    return
                }
            }
        }

        var allDependencies = dependencies
        for (address, edges) in stageDependencies {
            allDependencies[address, default: []].formUnion(edges)
        }
        let remaining = renderSourceCycleCandidates(in: allDependencies)
        guard !remaining.isEmpty else { return }

        // Leaf dependencies keep their existing static check. A time-shifting edge can
        // close a cycle across any of the represented intervals.
        guard renderSourceCycleCandidates(in: dependencies).isEmpty,
              !hasTimeShiftingRenderSourceCycle(in: allDependencies, among: remaining) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // The remaining cycles use one frame throughout. Apply all changes at a boundary
        // before checking, including changes in other spaces at that same frame.
        var active = dependencies.filter { remaining.contains($0.key) }
        for frame in stageChanges.keys.sorted() {
            let changes = stageChanges[frame, default: [:]].filter { remaining.contains($0.key) }
            guard !changes.isEmpty else { continue }
            for (address, edges) in changes {
                active[address] = dependencies[address, default: []].union(edges)
            }
            guard renderSourceCycleCandidates(in: active).isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        }
    }

    private func renderSourceCycleCandidates(in dependencies: RenderSourceGraph) -> Set<RenderSourceReference> {
        var incoming = dependencies.mapValues { _ in 0 }
        for edge in dependencies.values.joined() {
            incoming[edge.reference, default: 0] += 1
        }
        // An acyclic graph can be removed from its roots without leaving any edges.
        var ready = incoming.compactMap { address, count in count == 0 ? address : nil }
        while let owner = ready.popLast() {
            for edge in dependencies[owner, default: []] {
                incoming[edge.reference, default: 0] -= 1
                if incoming[edge.reference] == 0 { ready.append(edge.reference) }
            }
        }
        return Set(incoming.compactMap { address, count in count > 0 ? address : nil })
    }

    private func hasTimeShiftingRenderSourceCycle(in dependencies: RenderSourceGraph,
                                                  among candidates: Set<RenderSourceReference>) -> Bool {
        for owner in candidates {
            for edge in dependencies[owner, default: []] where edge.timing == .sourceFrame {
                // The remainder can include edges downstream of a cycle. Require a path back to the owner.
                var pending = [edge.reference]
                var visited: Set<RenderSourceReference> = []
                while let reference = pending.popLast() {
                    if reference == owner { return true }
                    guard candidates.contains(reference), visited.insert(reference).inserted else { continue }
                    pending.append(contentsOf: dependencies[reference, default: []].lazy.map(\.reference))
                }
            }
        }
        return false
    }

    private func validateAmbiguousRenderSourceReferences(
        stageDependencies: [RenderSourceReference: Set<RenderSourceReference>]
    ) throws {
        for space in spaces {
            for layer in space.timeline.layers {
                let owner = RenderSourceReference.layer(spaceID: space.id, layerID: layer.id)
                guard layer.objects.lazy.filter(\.supportsDrawing).flatMap(\.drawingRenderSourceDependencies)
                    .allSatisfy({ canReferenceRenderSource($0.reference, from: owner, stageDependencies: stageDependencies) })
                else { throw CocoaError(.fileReadCorruptFile) }
            }
        }
        for (address, references) in stageDependencies {
            guard references.allSatisfy({ canReferenceRenderSource($0, from: address, stageDependencies: stageDependencies) })
            else { throw CocoaError(.fileReadCorruptFile) }
        }
    }

    func visibleObjects(atFrame frame: Int, spaceID: UUID? = nil,
                      compositionOrder: ((Space, Int) -> [CompositedObject])? = nil,
                      durationFrame: ((Space) -> Int)? = nil,
                      makeEvaluator: ((UUID, Double) -> SpaceGraphEvaluator)? = nil,
                      shouldInclude: (Object) -> Bool = { _ in true }) -> [SpaceObjectFrame] {
        var result: [SpaceObjectFrame] = []
        var activeFrames: [RenderSourceReference: Set<Int>] = [:]
        func referencedDuration(of id: UUID) -> Int {
            let space = spaces[spaceIndex(id)]
            return durationFrame?(space) ?? space.timeline.durationFrame
        }
        func visit(_ id: UUID, frame: Int, path: [UUID], rate: Double, volume: Double, selectedLayerID: UUID? = nil) {
            let address = selectedLayerID.map { RenderSourceReference.layer(spaceID: id, layerID: $0) } ?? .space(id)
            guard activeFrames[address, default: []].insert(frame).inserted else { return }
            defer { activeFrames[address]?.remove(frame) }
            let time = Double(frame) / settings.frameRate
            let evaluator = makeEvaluator?(id, time) ?? SpaceGraphEvaluator(project: self, spaceID: id, time: time)
            let space = spaces[spaceIndex(id)]
            let entries = compositionOrder?(space, frame) ?? space.timeline.compositionOrder(atFrame: frame)
            let included = entries.filter { shouldInclude($0.object) }
            let selected = selectedLayerID.map { layerID in included.filter { $0.layerID == layerID } } ?? included
            func visitEffects(_ effects: [VideoEffect], ownedBy object: Object, path objectPath: [UUID]) {
                for effect in effects where effect.isEnabled {
                    if case let .contourMorph(settings) = effect.settings, settings.targetKind != .shape,
                       (settings.amount != 0 || settings.timeShiftSeconds != 0), let reference = settings.reference, reference.containsObjects {
                        let duration = max(1, referencedDuration(of: reference.spaceID))
                        let position = evaluator.referenceSourcePosition(of: object,
                            timing: settings.timing(effectID: effect.id), localFrame: Double(frame - object.startFrame))
                        if let sourceFrame = settings.sourceFrame(atPosition: position, duration: duration) {
                            let layer: UUID?
                            if case let .layer(_, id) = reference { layer = id } else { layer = nil }
                            let holds = !settings.followsTargetTime || (settings.tailMode != .loop && position >= Double(duration))
                            visit(reference.spaceID, frame: sourceFrame, path: objectPath + [effect.id],
                                  rate: holds ? 0 : rate * settings.speedPercent / 100, volume: 0, selectedLayerID: layer)
                        }
                    }
                    if let reference = effect.settings.fluentMaterialSource?.reference, reference.containsObjects {
                        let selectedLayer: UUID?
                        if case let .layer(_, id) = reference { selectedLayer = id } else { selectedLayer = nil }
                        visit(reference.spaceID, frame: frame,
                              path: objectPath + [effect.id, EffectImageSlot.material.pathComponent],
                              rate: rate, volume: 0, selectedLayerID: selectedLayer)
                    }
                    for (slot, source) in effect.settings.localImageInputs {
                        guard let reference = source.reference, reference.containsObjects else { continue }
                        let duration = referencedDuration(of: reference.spaceID)
                        let sourceFrame = min(max(frame - object.startFrame, 0), max(0, duration - 1))
                        let layer: UUID?
                        if case let .layer(_, id) = reference { layer = id } else { layer = nil }
                        visit(reference.spaceID, frame: sourceFrame, path: objectPath + [effect.id, slot.pathComponent],
                              rate: frame - object.startFrame >= duration ? 0 : rate, volume: 0, selectedLayerID: layer)
                    }
                    guard let input = effect.timedImageInput else { continue }
                    let local = frame - object.startFrame
                    guard input.isActive, case let .space(selected) = input.source,
                          let target = selected else { continue }
                    let duration = referencedDuration(of: target)
                    if let sourceFrame = evaluator.timedImageSourceFrame(of: object, input: input, localFrame: local,
                        durationFrame: duration) {
                        let position = evaluator.timedImageSourcePosition(of: object, input: input, localFrame: Double(local))
                        let holds = input.playback.tailMode != .loop && position >= Double(duration)
                        visit(target, frame: sourceFrame, path: objectPath + [effect.id],
                              rate: holds ? 0 : rate * input.playback.speedPercent / 100, volume: 0)
                    }
                }
            }
            for entry in selected {
                let object = entry.object
                let evaluated = evaluator.object(object)
                let objectPath = path + [object.id]
                let gain = volume * entry.layerEffectiveVolumePercent / 100
                result.append(SpaceObjectFrame(object: object, evaluated: evaluated, spaceID: id, frame: frame,
                    path: SpaceMediaPath(objectPath), playbackRate: rate, volumePercent: gain))
                if object.supportsDrawing {
                    visitEffects(evaluated.allVideoEffects, ownedBy: object, path: objectPath)
                }
                if let target = object.spaceID {
                    let duration = referencedDuration(of: target)
                    let local = frame - object.startFrame
                    let curve = evaluator.speedCurve(of: object)
                    if let sourceFrame = object.spaceSourceFrame(localFrame: local,
                        frameRate: settings.frameRate, durationFrame: duration, speed: curve) {
                        let speed = curve.factor(atLocalFrame: Double(local))
                        let position = object.spaceSourcePosition(localFrame: Double(local), frameRate: settings.frameRate,
                                                                speed: curve)
                        let holds = object.spacePlayback?.tailMode != .loop && position >= Double(duration)
                        visit(target, frame: sourceFrame, path: objectPath,
                              rate: holds ? 0 : rate * speed,
                              volume: holds ? 0 : gain * evaluated.audioVolumeGain(atLocalFrame: Double(local)))
                    }
                }
            }
            if included.contains(where: { $0.object.groupControl != nil }) {
                let items = space.timeline.compositionItems(in: entries)
                let includedIDs = Set(included.map(\.id))
                let slice = CompositionItem.selecting(from: items, in: selected) { includedIDs.contains($0.id) }
                for item in slice {
                    item.forEachControlStage { entry, owner, effects in
                        guard effects.contains(where: { !$0.drawingRenderSourceDependencies.isEmpty }) else { return }
                        let evaluated = evaluator.object(owner, applying: effects)
                        let effectIDs = Set(effects.map(\.id))
                        visitEffects(evaluated.allVideoEffects.filter { effectIDs.contains($0.id) },
                                     ownedBy: owner, path: path + [entry.id])
                    }
                }
            }
        }
        let id = spaceID ?? rootSpaceID
        visit(id, frame: frame, path: [id], rate: 1, volume: 100)
        return result
    }
}

public extension Project {
    func contributingObjects(makeEvaluator: ((UUID, Double) -> SpaceGraphEvaluator)? = nil) -> [Object] {
        var result: [UUID: Object] = [:]
        var stageFrames: [UUID: [Int]] = [:]
        func visitInterval(_ target: UUID, start: Double, end: Double,
                           duration: Double, loops: Bool, includesAudio: Bool, selectedLayerID: UUID? = nil) {
            if loops {
                if end - start >= duration {
                    visit(target, lower: 0, upper: duration, includesAudio: includesAudio, selectedLayerID: selectedLayerID)
                } else {
                    let offset = start.truncatingRemainder(dividingBy: duration)
                    let limit = offset + end - start
                    visit(target, lower: offset, upper: min(duration, limit), includesAudio: includesAudio, selectedLayerID: selectedLayerID)
                    if limit > duration {
                        visit(target, lower: 0, upper: limit - duration, includesAudio: includesAudio, selectedLayerID: selectedLayerID)
                    }
                }
            } else {
                visit(target, lower: min(start, duration - 1), upper: min(max(end, start + 1), duration),
                      includesAudio: includesAudio, selectedLayerID: selectedLayerID)
            }
        }
        func visitReference(_ reference: RenderSourceReference, localStart: Double, localEnd: Double) {
            switch reference {
            case .background: break
            case let .space(target):
                let duration = Double(spaces[spaceIndex(target)].timeline.durationFrame)
                guard duration > 0 else { return }
                visitInterval(target, start: max(0, localStart), end: max(localStart + 1, localEnd),
                              duration: duration, loops: false, includesAudio: false)
            case let .layer(spaceID, layerID):
                let duration = Double(spaces[spaceIndex(spaceID)].timeline.durationFrame)
                guard duration > 0 else { return }
                visitInterval(spaceID, start: max(0, localStart), end: max(localStart + 1, localEnd),
                              duration: duration, loops: false, includesAudio: false, selectedLayerID: layerID)
            }
        }
        func visit(_ id: UUID, lower: Double, upper: Double, includesAudio: Bool = true, selectedLayerID: UUID? = nil) {
            let evaluator = makeEvaluator?(id, 0) ?? SpaceGraphEvaluator(project: self, spaceID: id, time: 0)
            let timeline = spaces[spaceIndex(id)].timeline
            for layer in timeline.layers where !layer.isHidden && (selectedLayerID == nil || layer.id == selectedLayerID) {
                for object in layer.objects {
                    visitObject(object, in: id, lower: lower, upper: upper, includesAudio: includesAudio, evaluator: evaluator)
                }
            }
            let frames = stageFrames[id] ?? timeline.renderSourceStageBoundaryFrames()
            stageFrames[id] = frames
            for (start, end) in zip(frames, frames.dropFirst()) where Double(start) < upper && lower < Double(end) {
                let entries = timeline.compositionOrder(atFrame: start)
                let items = timeline.compositionItems(in: entries)
                let slice = selectedLayerID.map { CompositionItem.selecting(layerID: $0, from: items, in: entries) } ?? items
                var stages: [UUID: (owner: Object, effects: Set<UUID>)] = [:]
                for item in slice {
                    item.forEachControlStage { _, owner, effects in
                        let references = effects.filter { !$0.drawingRenderSourceDependencies.isEmpty }
                        guard !references.isEmpty else { return }
                        stages[owner.id, default: (owner, [])].effects.formUnion(references.map(\.id))
                    }
                }
                for (owner, effects) in stages.values {
                    visitObject(owner, in: id, lower: max(lower, Double(start)), upper: min(upper, Double(end)),
                                includesAudio: false, evaluator: evaluator, stageEffects: effects)
                }
            }
        }
        func visitObject(_ object: Object, in id: UUID, lower: Double, upper: Double,
                       includesAudio: Bool, evaluator: SpaceGraphEvaluator, stageEffects: Set<UUID>? = nil) {
            if !includesAudio && (object.kind == .audio || object.kind == .soundEffect) { return }
            let a = max(lower, Double(object.startFrame))
            let b = min(upper, Double(object.endFrame))
            guard !object.isHidden, a < b else { return }
            result[object.id] = object
            guard object.supportsDrawing || stageEffects != nil else { return }
            for effect in object.allVideoEffects where effect.isEnabled && stageEffects?.contains(effect.id) != false {
                if let reference = effect.settings.fluentMaterialSource?.reference {
                    switch reference {
                    case .background: break
                    case let .space(id): visit(id, lower: a, upper: b, includesAudio: false)
                    case let .layer(spaceID, layerID):
                        visit(spaceID, lower: a, upper: b, includesAudio: false, selectedLayerID: layerID)
                    }
                }
                let localStart = a - Double(object.startFrame)
                let localEnd = b - Double(object.startFrame)
                for (_, source) in effect.settings.localImageInputs {
                    guard let reference = source.reference else { continue }
                    visitReference(reference, localStart: localStart, localEnd: localEnd)
                }
                if case let .contourMorph(settings) = effect.settings {
                    if settings.targetKind != .shape, (settings.amount != 0 || settings.timeShiftSeconds != 0),
                       let reference = settings.reference {
                        let duration = Double(spaces[spaceIndex(reference.spaceID)].timeline.durationFrame)
                        if duration > 0 {
                            let selectedLayer: UUID? = if case let .layer(_, id) = reference { id } else { nil }
                            let timing = settings.timing(effectID: effect.id)
                            let start = evaluator.referenceSourcePosition(of: object, timing: timing, localFrame: localStart)
                            let end = evaluator.referenceSourcePosition(of: object, timing: timing, localFrame: localEnd)
                            visitInterval(reference.spaceID, start: start, end: end, duration: duration,
                                          loops: settings.followsTargetTime && settings.tailMode == .loop,
                                          includesAudio: false, selectedLayerID: selectedLayer)
                        }
                    }
                }
            }
            for (effectIndex, effect) in object.allVideoEffects.enumerated() {
                guard stageEffects?.contains(effect.id) != false, let storedInput = effect.timedImageInput,
                      case let .space(selected) = storedInput.source, let target = selected else { continue }
                let duration = Double(spaces[spaceIndex(target)].timeline.durationFrame)
                guard duration > 0 else { continue }
                let linked = spaces[spaceIndex(id)].graph.links.contains {
                    $0.destination.owner == object.id && $0.destination.key.hasPrefix(EffectAnimationKey.prefix(effect.id))
                }
                // Linked controls can jump between frames. Visit their actual rendered frames
                // rather than treating the endpoints as one continuous span.
                var local = a
                while local < b {
                    let limit = linked ? min(b, floor(local) + 1) : b
                    let current = linked
                        ? (makeEvaluator?(id, floor(local) / settings.frameRate) ?? SpaceGraphEvaluator(project: self, spaceID: id, time: floor(local) / settings.frameRate)).object(object)
                            .allVideoEffects[effectIndex]
                        : effect
                    if current.isEnabled, let input = current.timedImageInput,
                       current.timedImageCanContribute(in: linked ? nil : object.animationTimeline) {
                        if linked {
                            if let frame = evaluator.timedImageSourceFrame(of: object, input: input,
                                localFrame: Int(local) - object.startFrame, durationFrame: Int(duration)) {
                                visit(target, lower: Double(frame), upper: Double(frame + 1), includesAudio: false)
                            }
                        } else {
                            let start = evaluator.timedImageSourcePosition(of: object, input: input,
                                localFrame: local - Double(object.startFrame))
                            let end = evaluator.timedImageSourcePosition(of: object, input: input,
                                localFrame: limit - Double(object.startFrame))
                            visitInterval(target, start: start, end: end, duration: duration,
                                          loops: input.playback.tailMode == .loop, includesAudio: false)
                        }
                    }
                    local = limit
                }
            }
            if let target = object.spaceID {
                let duration = Double(spaces[spaceIndex(target)].timeline.durationFrame)
                guard duration > 0 else { return }
                let speed = evaluator.speedCurve(of: object)
                let start = object.spaceSourcePosition(localFrame: a - Double(object.startFrame),
                                                     frameRate: settings.frameRate, speed: speed)
                let end = object.spaceSourcePosition(localFrame: b - Double(object.startFrame),
                                                   frameRate: settings.frameRate, speed: speed)
                visitInterval(target, start: start, end: end, duration: duration,
                              loops: object.spacePlayback?.tailMode == .loop, includesAudio: includesAudio)
            }
        }
        visit(rootSpaceID, lower: 0, upper: Double(timeline.durationFrame))
        return result.values.sorted { $0.id.uuidString < $1.id.uuidString }
    }
}
