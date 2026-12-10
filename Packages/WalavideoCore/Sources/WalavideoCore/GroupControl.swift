import Foundation

/// The settings of a group control. It stores neither the targets nor their order: the targets are
/// the layers below the layer that holds the control, resolved from the timeline at each frame.
public struct GroupControlSettings: Codable, Sendable, Equatable {
    /// How many layers below the control's layer are controlled. Zero is every layer below.
    /// An unsigned count: a negative one cannot be stored, decoded or passed, so no check repeats it.
    public var layerCount: UInt
    /// Whether the targets are composited into one image after the interior effects and before the
    /// body effects. It never moves an effect between the two lists or changes their order.
    public var compositesTargets: Bool

    public init(layerCount: UInt, compositesTargets: Bool) {
        self.layerCount = layerCount
        self.compositesTargets = compositesTargets
    }

    /// The layer indices a control on `layerIndex` acts on, among `layerCount` layers in total.
    func targetLayerIndices(from layerIndex: Int, layerCount total: Int) -> Range<Int> {
        let first = layerIndex + 1
        guard first < total else { return total..<total }
        let below = total - first
        let count = layerCount == 0 ? below : Int(min(layerCount, UInt(below)))
        return first..<(first + count)
    }
}

public extension Object {
    /// A group control carries a drawing only through its targets. Backdrop operations take no part:
    /// they process what lies behind them instead of drawing an image.
    var canParticipateInGroupControl: Bool { supportsDrawing && !drawsFromBackdrop }

    var isGroupControlTarget: Bool { canParticipateInGroupControl && participatesInGroupControl }

    /// The lists applied to each target, in order. With compositing, the body list
    /// runs on the composite after the targets have been evaluated.
    var groupControlTargetEffects: [VideoEffect] {
        guard let settings = groupControl else { return [] }
        let interior = self[effects: .groupInterior].compactMap(\.video)
        return settings.compositesTargets ? interior : interior + imageVideoEffects
    }

    /// The list that `region`-style requests address: the second list of an object that has two.
    var secondaryEffectScope: EffectScope? {
        switch kind {
        case .partialEffect: .region
        case .groupControl: .groupInterior
        default: nil
        }
    }
}

public extension Timeline {
    /// The original drawing objects in the control's range at `frame`, from back to front.
    /// Composition resolves its effective inputs from the items present at that stage.
    /// Empty when the control is not visible at `frame`.
    func groupControlTargets(of control: Object, atFrame frame: Int) -> [CompositedObject] {
        guard let settings = control.groupControl, control.isVisible(atFrame: frame),
              let controlLayer = layers.firstIndex(where: { $0.objects.contains { $0.id == control.id } }),
              !layers[controlLayer].isHidden
        else { return [] }
        let range = settings.targetLayerIndices(from: controlLayer, layerCount: layers.count)
        return compositionOrder(atFrame: frame).filter { range.contains($0.layerIndex) && $0.object.isGroupControlTarget }
    }

    /// The controls whose layer ranges cover the original target, nearest first.
    func groupControls(covering target: Object, atFrame frame: Int) -> [Object] {
        guard target.isGroupControlTarget,
              let targetLayer = layers.firstIndex(where: { $0.objects.contains { $0.id == target.id } })
        else { return [] }
        var result: [Object] = []
        for index in layers[..<targetLayer].indices.reversed() where !layers[index].isHidden {
            for object in layers[index].objects {
                guard let settings = object.groupControl, object.isVisible(atFrame: frame),
                      settings.targetLayerIndices(from: index, layerCount: layers.count).contains(targetLayer)
                else { continue }
                result.append(object)
            }
        }
        return result
    }

    /// Resolve the active frame in composition order. Lower controls consume their current
    /// targets first. The resulting item occupies the first target's position and is the
    /// only item the higher controls can act on there.
    func compositionItems(in order: [CompositedObject]) -> [CompositionItem] {
        var items = order.filter { $0.object.kind != .groupControl }.map { CompositionItem(entry: $0) }
        let controls = Dictionary(grouping: order.filter { $0.object.groupControl != nil }, by: \.layerIndex)
        for layer in controls.keys.sorted(by: >) {
            for control in controls[layer, default: []] {
                guard let settings = control.object.groupControl else { continue }
                let range = settings.targetLayerIndices(from: layer, layerCount: layers.count)
                let targets = items.indices.filter { index in
                    let item = items[index]
                    return range.contains(item.anchorLayerIndex)
                        && (item.segment != nil || item.entry.object.isGroupControlTarget)
                }
                guard let first = targets.first, let last = targets.last else { continue }
                if settings.compositesTargets {
                    // Objects without video do not separate targets. Drawing between them
                    // would change order if the targets were replaced with one item.
                    let otherEntries = items[first...last].filter { !$0.draws }
                    guard last - first + 1 == targets.count + otherEntries.count else { continue }
                    let members = targets.map { index in
                        var item = items[index]
                        item.controls.append(control)
                        return item
                    }
                    let segment = GroupControlSegment(members: members)
                    items.replaceSubrange(first...last, with: [CompositionItem(entry: control, segment: segment)] + otherEntries)
                } else {
                    for index in targets { items[index].controls.append(control) }
                }
            }
        }
        return items
    }

    /// The external sources used by the control stages of a space or one of its layer slices.
    func stageRenderSourceReferences(in spaceID: UUID, layerID: UUID?) -> Set<RenderSourceReference> {
        let address = layerID.map { RenderSourceReference.layer(spaceID: spaceID, layerID: $0) } ?? .space(spaceID)
        let changes = renderSourceStageDependencies(in: spaceID, for: layerID.map { [$0] } ?? [])
        return Set(changes.lazy.flatMap { $0.changes[address, default: []] }.map(\.reference))
    }

    /// Report the stages read by the space and each requested layer slice at visibility boundaries.
    internal func renderSourceStageDependencies(in spaceID: UUID, for layerIDs: Set<UUID>)
        -> [(frame: Int, changes: [RenderSourceReference: Set<RenderSourceDependency>])] {
        let frames = renderSourceStageBoundaryFrames()
        guard !frames.isEmpty else { return [] }
        let index = CompositionIndex(self)
        var previous: [RenderSourceReference: Set<RenderSourceDependency>] = [:]
        return frames.compactMap { frame in
            let entries = index.compositionOrder(atFrame: frame)
            let items = compositionItems(in: entries)
            var dependencies: [RenderSourceReference: Set<RenderSourceDependency>] = [:]
            let spaceEdges = Set(items.flatMap(\.stageRenderSourceDependencies))
            if !spaceEdges.isEmpty { dependencies[.space(spaceID)] = spaceEdges }
            for layerID in layerIDs.intersection(entries.lazy.map(\.layerID)) {
                let selected = CompositionItem.selecting(layerID: layerID, from: items, in: entries)
                let edges = Set(selected.flatMap(\.stageRenderSourceDependencies))
                if !edges.isEmpty { dependencies[.layer(spaceID: spaceID, layerID: layerID)] = edges }
            }
            var changes = dependencies.filter { previous[$0.key] != $0.value }
            for address in previous.keys where dependencies[address] == nil { changes[address] = [] }
            previous = dependencies
            return changes.isEmpty ? nil : (frame, changes)
        }
    }

    internal func renderSourceStageBoundaryFrames() -> [Int] {
        let active = layers.lazy.filter { !$0.isHidden }.flatMap(\.objects).filter {
            !$0.isHidden && $0.startFrame < $0.endFrame && ($0.supportsDrawing || $0.groupControl != nil)
        }
        guard active.contains(where: { $0.groupControl != nil && !$0.drawingRenderSourceDependencies.isEmpty })
        else { return [] }
        return Set(active.flatMap { [$0.startFrame, $0.endFrame] }).sorted()
    }
}

/// An item in the current composition, including the stages it receives after its own effects.
public struct CompositionItem: Sendable, Equatable {
    public let entry: CompositedObject
    public let anchorLayerIndex: Int
    public fileprivate(set) var controls: [CompositedObject] = []
    public let segment: GroupControlSegment?
    private let anchorID: UUID

    public init(entry: CompositedObject) {
        self.init(entry: entry, segment: nil)
    }

    fileprivate init(entry: CompositedObject, segment: GroupControlSegment?) {
        self.entry = entry
        self.segment = segment
        anchorID = segment?.members.first?.anchorID ?? entry.id
        anchorLayerIndex = segment?.members.first?.anchorLayerIndex ?? entry.layerIndex
    }

    var draws: Bool { segment != nil || entry.object.supportsDrawing }

    var stageRenderSourceDependencies: [RenderSourceDependency] {
        var dependencies: [RenderSourceDependency] = []
        forEachControlStage { _, _, effects in
            dependencies.append(contentsOf: effects.flatMap(\.drawingRenderSourceDependencies))
        }
        return dependencies
    }

    /// The drawing entry, the settings owner, and the ordered effects used by each stage of this item.
    func forEachControlStage(_ visit: (CompositedObject, Object, [VideoEffect]) -> Void) {
        if let segment {
            for member in segment.members { member.forEachControlStage(visit) }
            visit(entry, entry.object, entry.object.imageVideoEffects)
        }
        for control in controls {
            visit(entry, control.object, control.object.groupControlTargetEffects)
        }
    }

    public static func selecting(layerID: UUID, from items: [CompositionItem], in entries: [CompositedObject])
        -> [CompositionItem] {
        selecting(from: items, in: entries.filter { $0.layerID == layerID })
    }

    /// Project a frame plan onto a subset of its original drawings. A complete segment
    /// remains one item. An incomplete segment exposes its selected inputs at their own
    /// positions, with the stages they received before entering the segment.
    public static func selecting(
        from items: [CompositionItem], in entries: [CompositedObject],
        includingControl: (Object) -> Bool = { _ in true }
    ) -> [CompositionItem] {
        let positions = Dictionary(entries.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        func selected(_ item: CompositionItem) -> [CompositionItem] {
            var item = item
            item.controls.removeAll { !includingControl($0.object) }
            guard let segment = item.segment else {
                return positions[item.entry.id] == nil ? [] : [item]
            }
            let members = segment.members.flatMap(selected)
            if includingControl(item.entry.object), members.map(\.entry.id) == segment.members.map(\.entry.id) {
                var result = CompositionItem(entry: item.entry, segment: GroupControlSegment(members: members))
                result.controls = item.controls
                return [result]
            }
            return members
        }
        return items.flatMap(selected).sorted {
            positions[$0.anchorID, default: 0] < positions[$1.anchorID, default: 0]
        }
    }
}

/// The inputs of one compositing control, in drawing order.
public struct GroupControlSegment: Sendable, Equatable {
    public let members: [CompositionItem]
}
