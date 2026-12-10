import Foundation

/// スペースのタイムラインに属する1行。
public struct TimelineRow: Equatable, Sendable, Identifiable {
    public var id: UUID { layer.id }
    public let number: Int
    public let layer: Layer

    public init(number: Int, layer: Layer) {
        self.number = number
        self.layer = layer
    }
}

/// 合成時の 1 要素。オブジェクトと所属レイヤーの乗算用パラメータを持つ。
public struct CompositedObject: Identifiable, Sendable, Equatable {
    public var id: UUID { object.id }
    public let object: Object
    public let layerID: UUID
    /// The zero-based position in the full layer list, including hidden and empty layers.
    public let layerIndex: Int
    /// レイヤー不透明度(%)。
    public let layerOpacityPercent: Double
    /// レイヤー実効音量(%)。
    public let layerEffectiveVolumePercent: Double

    public init(object: Object,
                layerID: UUID,
                layerIndex: Int,
                layerOpacityPercent: Double,
                layerEffectiveVolumePercent: Double) {
        self.object = object
        self.layerID = layerID
        self.layerIndex = layerIndex
        self.layerOpacityPercent = layerOpacityPercent
        self.layerEffectiveVolumePercent = layerEffectiveVolumePercent
    }
}

/// The timing of one existing object at its destination row: the only fields a timeline drag changes.
/// `durationFrame` and `sourceOffsetSeconds` stay as they are when nil.
public struct TimelineObjectTiming: Sendable {
    public var id: UUID
    public var layerIndex: Int
    public var startFrame: Int
    public var durationFrame: Int?
    public var sourceOffsetSeconds: Double?

    public init(id: UUID, layerIndex: Int, startFrame: Int, durationFrame: Int? = nil, sourceOffsetSeconds: Double? = nil) {
        self.id = id
        self.layerIndex = layerIndex
        self.startFrame = startFrame
        self.durationFrame = durationFrame
        self.sourceOffsetSeconds = sourceOffsetSeconds
    }

    func applying(to source: Object) -> Object {
        var object = source
        object.startFrame = startFrame
        if let durationFrame { object.setDurationFrame(durationFrame) }
        if let sourceOffsetSeconds { object.mediaParamsValue.sourceOffsetSeconds = sourceOffsetSeconds }
        return object
    }
}

extension Timeline {
    /// Callers have checked that every id is a distinct object of this timeline and every row is non-negative.
    mutating func place(_ timings: [TimelineObjectTiming]) {
        let ids = Set(timings.map(\.id))
        var removed: [UUID: Object] = [:]
        for index in layers.indices {
            layers[index].objects.removeAll { object in
                guard ids.contains(object.id), removed[object.id] == nil else { return false }
                removed[object.id] = object
                return true
            }
        }
        var moving: [(row: Int, object: Object)] = []
        for timing in timings {
            guard let object = removed[timing.id] else { continue }
            moving.append((timing.layerIndex, timing.applying(to: object)))
        }
        guard let lastRow = moving.map(\.row).max() else { return }
        while layers.count <= lastRow { layers.append(Layer()) }
        for (row, group) in Dictionary(grouping: moving, by: \.row) {
            layers[row].objects.append(contentsOf: group.map(\.object))
            layers[row].objects.sort { $0.startFrame < $1.startFrame }
        }
    }
}

/// タイムライン。行の実体は `layers`。
///
public struct Timeline: Codable, Sendable, Equatable {
    /// レイヤー行。配列順が z 順(末尾ほど前面)。前面/背面の向きは `要確認`。
    public var layers: [Layer]

    public init(layers: [Layer] = []) {
        self.layers = layers
    }

    /// このタイムラインへ直接配置したオブジェクト終端の最大。内容側の尺で配置の長さを変えない。
    public var durationFrame: Int {
        layers.lazy.flatMap(\.objects).map(\.endFrame).max() ?? 0
    }

    /// スペース内に直接配置した全オブジェクト。
    public var topLevelObjects: [Object] {
        layers.flatMap(\.objects)
    }

    /// 配置基準の候補。「時間が1フレーム以上重なる」もののみ。
    /// 候補はこのスペースへ直接配置したオブジェクトだけ。
    /// 自身と配置基準の循環を除外。
    public func placementCandidates(for objectID: UUID) -> [Object] {
        guard let subject = find(objectID) else { return [] }
        let objects = topLevelObjects
        let targets = Dictionary(objects.lazy.map { ($0.id, $0.placementTargetIDs) }, uniquingKeysWith: { first, _ in first })
        let includes = placementChainValidator(excluding: objectID) { targets[$0] }
        return objects.filter { candidate in
            candidate.supportsDrawing && candidate.id != objectID && candidate.startFrame < subject.endFrame
                && candidate.endFrame > subject.startFrame
                && includes(candidate.id)
        }
    }

    /// A transform can reference multiple boundaries through its separate effect stages.
    public func hasAcyclicPlacementChain(from objectID: UUID) -> Bool {
        placementChainValidator(excluding: nil) { find($0)?.placementTargetIDs }(objectID)
    }

    private func placementChainValidator(excluding excluded: UUID?, targets: @escaping (UUID) -> Set<UUID>?) -> (UUID) -> Bool {
        var active: Set<UUID> = []
        var finished: [UUID: Bool] = [:]
        func visit(_ id: UUID) -> Bool {
            if let result = finished[id] { return result }
            guard id != excluded, let next = targets(id), active.insert(id).inserted else { return false }
            let result = next.allSatisfy(visit)
            active.remove(id)
            finished[id] = result
            return result
        }
        return visit
    }

    /// タイムライン UI 用の表示行（メインTLは常にトップ `layers` のみ）。
    public func displayRows() -> [TimelineRow] {
        layers.enumerated().map { index, layer in
            TimelineRow(number: index + 1, layer: layer)
        }
    }

    /// 合成順(背面 → 前面)。非表示レイヤーはスキップ。
    public func compositionOrder(atFrame frame: Int) -> [CompositedObject] {
        var out: [CompositedObject] = []
        for (layerIndex, layer) in layers.enumerated() where !layer.isHidden {
            for object in layer.objects where object.isVisible(atFrame: frame) {
                out.append(CompositedObject(
                    object: object,
                    layerID: layer.id,
                    layerIndex: layerIndex,
                    layerOpacityPercent: layer.opacityPercent,
                    layerEffectiveVolumePercent: layer.effectiveVolumePercent
                ))
            }
        }
        return out
    }

    /// The visibility lookup for repeated frame requests against an immutable timeline.
    /// Entries use their storage order for compositing, including overlapping input.
    public struct CompositionIndex: Sendable {
        private struct Interval: Sendable {
            let layerIndex: Int
            let index: Int
            let start: Int
            let end: Int
            var maximumEnd: Int
        }
        private let layers: [Layer]
        private let intervals: [Interval]
        private let hasOverlap: Bool

        public init(_ timeline: Timeline) {
            let layers = timeline.layers
            self.layers = layers
            var intervals: [Interval] = []
            for (layerIndex, layer) in layers.enumerated() where !layer.isHidden {
                let objects = layer.objects
                for index in objects.indices where !objects[index].isHidden {
                    let start = objects[index].startFrame
                    let end = objects[index].endFrame
                    if end > start {
                        intervals.append(Interval(layerIndex: layerIndex, index: index, start: start,
                                                  end: end, maximumEnd: end))
                    }
                }
            }
            intervals.sort { $0.start < $1.start }
            hasOverlap = zip(intervals, intervals.dropFirst()).contains { $0.end > $1.start }

            // Each midpoint stores the latest end in its entire subtree.
            @discardableResult
            func indexEnds(in range: Range<Int>) -> Int {
                let middle = range.lowerBound + range.count / 2
                var end = intervals[middle].maximumEnd
                if range.lowerBound < middle { end = max(end, indexEnds(in: range.lowerBound..<middle)) }
                if middle + 1 < range.upperBound { end = max(end, indexEnds(in: (middle + 1)..<range.upperBound)) }
                intervals[middle].maximumEnd = end
                return end
            }
            if hasOverlap { indexEnds(in: intervals.indices) }
            self.intervals = intervals
        }

        public func compositionOrder(atFrame frame: Int) -> [CompositedObject] {
            func entry(_ interval: Interval) -> CompositedObject {
                let layer = layers[interval.layerIndex]
                return CompositedObject(object: layer.objects[interval.index], layerID: layer.id,
                    layerIndex: interval.layerIndex, layerOpacityPercent: layer.opacityPercent,
                    layerEffectiveVolumePercent: layer.effectiveVolumePercent)
            }
            if !hasOverlap {
                var lower = 0
                var upper = intervals.count
                while lower < upper {
                    let middle = lower + (upper - lower) / 2
                    if intervals[middle].end <= frame { lower = middle + 1 }
                    else { upper = middle }
                }
                guard lower < intervals.count, intervals[lower].start <= frame else { return [] }
                return [entry(intervals[lower])]
            }

            var visible: [Interval] = []
            func collect(in range: Range<Int>) {
                let middle = range.lowerBound + range.count / 2
                let interval = intervals[middle]
                guard interval.maximumEnd > frame, intervals[range.lowerBound].start <= frame else { return }
                if range.lowerBound < middle { collect(in: range.lowerBound..<middle) }
                if interval.start <= frame {
                    if frame < interval.end { visible.append(interval) }
                    if middle + 1 < range.upperBound { collect(in: (middle + 1)..<range.upperBound) }
                }
            }
            collect(in: intervals.indices)
            visible.sort { ($0.layerIndex, $0.index) < ($1.layerIndex, $1.index) }
            return visible.map(entry)
        }
    }

    // MARK: 探索・更新

    /// id 一致のレイヤー（スペース内）を返す。
    public func findLayer(_ id: UUID) -> Layer? { layers.first { $0.id == id } }

    /// The name the layer shows: its own, or its row's default.
    public func displayName(ofLayer id: UUID) -> String? {
        layers.firstIndex { $0.id == id }.map { layers[$0].displayName(number: $0 + 1) }
    }

    /// id 一致のオブジェクト(スペース内)を返す。
    public func find(_ id: UUID) -> Object? { layers.lazy.flatMap(\.objects).first { $0.id == id } }

    /// オブジェクトが属するトップレベルレイヤー id。
    public func layerID(containingObjectID objectID: UUID) -> UUID? {
        directLayer(containingObjectID: objectID)?.id
    }

    /// レイヤーを in-place 更新（スペース内）。
    @discardableResult
    public mutating func updateLayer(_ id: UUID, _ body: (inout Layer) -> Void) -> Bool {
        guard let index = layers.firstIndex(where: { $0.id == id }) else { return false }
        body(&layers[index])
        return true
    }

    /// id 一致のオブジェクト(スペース内)を in-place で更新する。
    public mutating func update(_ id: UUID, _ body: (inout Object) -> Void) {
        for layerIndex in layers.indices {
            guard let index = layers[layerIndex].objects.firstIndex(where: { $0.id == id }) else { continue }
            body(&layers[layerIndex].objects[index])
            return
        }
    }

    /// 選択オブジェクトを含むトップレベル（タイムライン上のバー）を削除する。
    @discardableResult
    public mutating func removeTopLevelContaining(_ id: UUID) -> Bool {
        for layerIndex in layers.indices {
            if let objectIndex = layers[layerIndex].objects.firstIndex(where: { $0.id == id }) {
                layers[layerIndex].objects.remove(at: objectIndex)
                for index in layers.indices {
                    for objectIndex in layers[index].objects.indices {
                        layers[index].objects[objectIndex].mapPlacementTargets { $0 == id ? nil : $0 }
                    }
                }
                return true
            }
        }
        return false
    }

    /// オブジェクトを**直接**含むレイヤー（スペース内）。
    public func directLayer(containingObjectID objectID: UUID) -> Layer? {
        layers.first { $0.objects.contains { $0.id == objectID } }
    }

    /// 末尾に空レイヤーを `count` 個追加。
    public mutating func appendEmptyLayers(count: Int) {
        guard count > 0 else { return }
        let start = layers.count
        for i in 0..<count {
            layers.append(Layer())
        }
    }

    /// 少なくとも `minimum` 個のレイヤーがあるように空レイヤーで埋める。
    public mutating func ensureLayerCount(_ minimum: Int) {
        if layers.count < minimum {
            appendEmptyLayers(count: minimum - layers.count)
        }
    }

    /// オブジェクトを持つ最下位レイヤーまでの行数（1-based）。空なら 0。
    public var usedLayerCount: Int {
        Self.usedLayerCount(in: layers)
    }

    /// 表示行数に合わせて空レイヤーを追加／末尾の余剰空レイヤーを削る。
    public mutating func fitLayerCount(_ target: Int) {
        Self.fitLayerCount(target, layers: &layers)
    }

    /// レイヤー配列上でオブジェクトを持つ最下位までの行数（1-based）。空なら 0。
    public static func usedLayerCount(in layers: [Layer]) -> Int {
        if let idx = layers.lastIndex(where: { !$0.objects.isEmpty || $0.magicParentID != nil }) {
            return idx + 1
        }
        return 0
    }

    /// `layers` を `target` 行に合わせる（不足は空行追加、余剰の末尾空行のみ削除）。
    public static func fitLayerCount(_ target: Int, layers: inout [Layer]) {
        let target = max(1, target)
        if layers.count < target {
            let start = layers.count
            for i in 0..<(target - layers.count) {
                layers.append(Layer())
            }
        }
        while layers.count > target, layers.last?.objects.isEmpty == true, layers.last?.magicParentID == nil {
            layers.removeLast()
        }
    }
}
