import Foundation

/// A field or output of an object, layer or the space, in the same space.
public struct GraphPort: Hashable, Codable, Sendable {
    public var owner: UUID
    public var key: String

    public init(owner: UUID, key: String) {
        self.owner = owner
        self.key = key
    }
}

/// A link from an output to a field. A field has at most one link.
public struct GraphLink: Hashable, Codable, Sendable {
    public var source: GraphPort
    public var destination: GraphPort

    public init(source: GraphPort, destination: GraphPort) {
        self.source = source
        self.destination = destination
    }
}

/// The selected operation determines its inputs: two, or one. Every computation takes and gives numbers.
public enum GraphOperation: String, Hashable, Codable, Sendable, CaseIterable {
    case add, subtract, multiply, divide, remainder, power, minimum, maximum
    case squareRoot, absolute, round, roundDown, roundUp, sine, cosine

    public static let inputKeys = ["a", "b"]

    public var inputCount: Int {
        switch self {
        case .add, .subtract, .multiply, .divide, .remainder, .power, .minimum, .maximum: 2
        case .squareRoot, .absolute, .round, .roundDown, .roundUp, .sine, .cosine: 1
        }
    }

    public var inputTypes: [String: GraphValueType] {
        Dictionary(uniqueKeysWithValues: Self.inputKeys.prefix(inputCount).map { ($0, .number) })
    }

    public var displayName: String {
        switch self {
        case .add: WStrings.operationAdd
        case .subtract: WStrings.operationSubtract
        case .multiply: WStrings.operationMultiply
        case .divide: WStrings.operationDivide
        case .remainder: WStrings.operationRemainder
        case .power: WStrings.operationPower
        case .minimum: WStrings.operationMinimum
        case .maximum: WStrings.operationMaximum
        case .squareRoot: WStrings.operationSquareRoot
        case .absolute: WStrings.operationAbsolute
        case .round: WStrings.operationRound
        case .roundDown: WStrings.operationRoundDown
        case .roundUp: WStrings.operationRoundUp
        case .sine: WStrings.operationSine
        case .cosine: WStrings.operationCosine
        }
    }
}

/// How a branch compares its two inputs. Equality takes two values of one type: numbers, colours, texts
/// or whole tables. Containment asks whether any cell of a table equals a single text.
public enum GraphComparison: String, Hashable, Codable, Sendable, CaseIterable {
    case equal, contains

    /// The choice's name, read between the two compared inputs.
    public var displayName: String {
        switch self {
        case .equal: WStrings.comparisonEqual
        case .contains: WStrings.comparisonContains
        }
    }

    /// The types the first compared input can have.
    public var comparableTypes: [GraphValueType] {
        switch self {
        case .equal: [.number, .color, .text, .table]
        case .contains: [.table]
        }
    }

    /// The type of the second compared input, given the type of the first.
    public func secondType(after first: GraphValueType) -> GraphValueType {
        switch self {
        case .equal: first
        case .contains: .text
        }
    }

    /// The values have the types the calculation's validation gives its inputs.
    func holds(_ first: GraphValue, _ second: GraphValue) -> Bool {
        switch (self, first, second) {
        case let (.equal, .number(a), .number(b)): return a == b
        case let (.equal, .color(a), .color(b)): return a.isEquivalentForCondition(to: b)
        case let (.equal, .text(a), .text(b)): return a == b
        case let (.equal, .table(a), .table(b)): return a == b
        case let (.contains, .table(rows), .text(text)): return rows.contains { $0.contains(text) }
        default: preconditionFailure("A validated branch compares values of the types its comparison takes.")
        }
    }
}

/// A computation, random operation, branch or table cell stored by a timeline object.
public enum GraphCalculationKind: Hashable, Codable, Sendable {
    case computation(GraphOperation)
    /// The maximum and the minimum apply only while they are used.
    case random(usesMaximum: Bool, usesMinimum: Bool)
    /// Gives the matched input when the comparison holds between the two compared inputs, otherwise the
    /// other input. `compares` is the type of the first compared input, whose comparison decides the
    /// second's; the two results share `gives`, which is independent of the compared types.
    case branch(GraphComparison, compares: GraphValueType, gives: GraphValueType)
    /// The text of a table's cell at a row and a column, each counted from 1. Nothing is given for a cell
    /// the table does not have.
    case tableCell

    public static let randomInputKeys = ["center", "amplitude", "maximum", "minimum", "interval"]
    public static let branchComparedKeys = ["a", "b"]
    public static let branchMatchedKey = "whenMatched"
    public static let branchOtherwiseKey = "otherwise"
    public static let tableCellTableKey = "table"
    public static let tableCellRowKey = "row"
    public static let tableCellColumnKey = "column"
    /// A new branch compares and gives numbers.
    public static let defaultBranch = GraphCalculationKind.branch(.equal, compares: .number, gives: .number)

    /// The name a request gives this kind: an operation's name, "random", "branch" or "tableCell".
    public var catalogName: String {
        switch self {
        case let .computation(operation): operation.rawValue
        case .random: "random"
        case .branch: ObjectKind.branch.rawValue
        case .tableCell: ObjectKind.tableCell.rawValue
        }
    }

    public var objectKind: ObjectKind {
        switch self {
        case .computation: .computation
        case .random: .random
        case .branch: .branch
        case .tableCell: .tableCell
        }
    }

    public var inputTypes: [String: GraphValueType] {
        switch self {
        case let .computation(operation): operation.inputTypes
        case .random: Dictionary(uniqueKeysWithValues: Self.randomInputKeys.map { ($0, .number) })
        case let .branch(comparison, compared, output):
            [Self.branchComparedKeys[0]: compared, Self.branchComparedKeys[1]: comparison.secondType(after: compared),
             Self.branchMatchedKey: output, Self.branchOtherwiseKey: output]
        case .tableCell: [Self.tableCellTableKey: .table, Self.tableCellRowKey: .number, Self.tableCellColumnKey: .number]
        }
    }

    /// The type of the result. Computations give numbers; a branch gives what it is set to give.
    public var resultType: GraphValueType {
        switch self {
        case .computation, .random: .number
        case let .branch(_, _, output): output
        case .tableCell: .text
        }
    }

    /// Whether the result can be absent at a time. That is not a value of its type: an absent result
    /// reaches a field as no value, and the field keeps its own.
    var canBeAbsent: Bool {
        if case .tableCell = self { true } else { false }
    }

    /// Whether the comparison can compare the type of its first input.
    public var isValid: Bool {
        if case let .branch(comparison, compared, _) = self { comparison.comparableTypes.contains(compared) } else { true }
    }

    /// The kind in which `key` has `type`, as a link from or to a value of that type needs. A branch's
    /// compared inputs set what it compares and its result inputs and result set what it gives; other
    /// kinds and other keys keep their types. Nil when the comparison cannot take that type.
    public func adapted(_ key: String, to type: GraphValueType) -> GraphCalculationKind? {
        let current = key == GraphCalculation.resultKey ? resultType : inputTypes[key]
        if current == type { return self }
        guard case let .branch(comparison, compared, output) = self else { return nil }
        switch key {
        case Self.branchComparedKeys[0]:
            let kind = GraphCalculationKind.branch(comparison, compares: type, gives: output)
            return kind.isValid ? kind : nil
        case Self.branchComparedKeys[1]:
            return comparison.comparableTypes.first { comparison.secondType(after: $0) == type }
                .map { .branch(comparison, compares: $0, gives: output) }
        case Self.branchMatchedKey, Self.branchOtherwiseKey, GraphCalculation.resultKey:
            return .branch(comparison, compares: compared, gives: type)
        default:
            return nil
        }
    }

    /// The inputs a new calculation starts with. A random number changes every second until set; a table cell
    /// starts at the first cell, since rows and columns are counted from 1.
    var defaultInputs: [String: GraphValue] {
        var inputs = inputTypes.mapValues(\.startingValue)
        switch self {
        case .random: inputs["interval"] = .number(1)
        case .tableCell: inputs[Self.tableCellRowKey] = .number(1); inputs[Self.tableCellColumnKey] = .number(1)
        case .computation, .branch: break
        }
        return inputs
    }
}

/// A timeline object’s calculation, evaluated at the time of the reader.
/// Its inputs keep their own numbers until a link arrives; its one output is the result.
public struct GraphCalculation: Identifiable, Hashable, Codable, Sendable {
    public static let resultKey = "result"

    public struct Settings: Codable, Hashable, Sendable {
        public var kind: GraphCalculationKind
        public var inputs: [String: GraphValue]
    }

    public var settings: Settings { Settings(kind: kind, inputs: inputs) }

    public func object(startFrame: Int, durationFrame: Int) -> Object {
        var object = Object(id: id, kind: kind.objectKind,
                            startFrame: startFrame, durationFrame: durationFrame)
        object.calculation = settings
        return object
    }

    public let id: UUID
    public var kind: GraphCalculationKind
    /// The field values used where no link arrives.
    public var inputs: [String: GraphValue]

    public init(id: UUID = UUID(), kind: GraphCalculationKind, inputs: [String: GraphValue]) {
        self.id = id
        self.kind = kind
        self.inputs = inputs
    }

    public init(id: UUID = UUID(), operation: GraphOperation, inputs: [String: GraphValue]) {
        self.init(id: id, kind: .computation(operation), inputs: inputs)
    }

    /// A calculation of `kind` with its inputs' starting numbers.
    public init(_ kind: GraphCalculationKind) {
        self.init(kind: kind, inputs: kind.defaultInputs)
    }

    /// A computation of `operation`, every input at zero.
    public init(_ operation: GraphOperation) {
        self.init(.computation(operation))
    }

    /// The computation's operation; nil for other calculations.
    public var operation: GraphOperation? {
        if case let .computation(operation) = kind { operation } else { nil }
    }

    /// Changes the kind; the inputs both kinds have, with the same type, keep their values.
    public mutating func setKind(_ newValue: GraphCalculationKind) {
        let defaults = newValue.defaultInputs
        kind = newValue
        inputs = defaults.reduce(into: [:]) { result, input in
            result[input.key] = inputs[input.key].flatMap { $0.type == input.value.type ? $0 : nil } ?? input.value
        }
    }

    public mutating func setOperation(_ newValue: GraphOperation) { setKind(.computation(newValue)) }
}

/// The links of a space. Objects, effects and layers are the space's timeline itself, which also
/// lays out the link diagram.
public struct SpaceGraph: Hashable, Codable, Sendable {
    public var links: [GraphLink]

    public init(links: [GraphLink] = []) {
        self.links = links
    }

    public func source(of destination: GraphPort) -> GraphPort? {
        links.first { $0.destination == destination }?.source
    }


}

/// Looks up connection points of one space.
struct SpaceGraphPorts {
    let spaceID: UUID?
    private let objects: [UUID: Object]
    private let layers: [UUID: Layer]
    private let calculations: [UUID: GraphCalculation]
    private var types: [UUID: [String: GraphValueType]] = [:]

    init(timeline: Timeline, graph: SpaceGraph, spaceID: UUID? = nil) {
        layers = Dictionary(timeline.layers.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        objects = Dictionary(timeline.layers.lazy.flatMap(\.objects).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        calculations = Dictionary(timeline.topLevelObjects.compactMap(\.graphCalculation).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.spaceID = spaceID
    }

    /// The type of an object's field, a computation's input, or a computation's result.
    mutating func type(_ port: GraphPort) -> GraphValueType? {
        fieldTypes(of: port.owner)[port.key]
    }

    mutating func fieldTypes(of ownerID: UUID) -> [String: GraphValueType] {
        if let cached = types[ownerID] { return cached }
        let found: [String: GraphValueType]
        if ownerID == spaceID {
            let keys = SpaceDimension.allCases.map(\.rawValue) + SpaceOutputMeasurement.allCases.map(\.rawValue) + [GraphFieldKey.spaceBackgroundOpacity]
            found = Dictionary(uniqueKeysWithValues: keys.map { ($0, GraphValueType.number) }
                + [(GraphFieldKey.spaceSpeakers, GraphValueType.table)])
        } else if let layer = layers[ownerID] {
            var layerTypes = [GraphFieldKey.layerVolume: GraphValueType.number, GraphFieldKey.layerOpacity: .number]
            if layer.supportsObjectBoundaryOutput {
                for component in ObjectBoundaryComponent.allCases { layerTypes[component.rawValue] = .number }
            }
            found = layerTypes
        } else if let computation = calculations[ownerID] {
            found = computation.kind.inputTypes.merging([GraphCalculation.resultKey: computation.kind.resultType]) { own, _ in own }
        } else if let object = objects[ownerID] {
            found = object.graphTypes
        } else {
            found = [:]
        }
        types[ownerID] = found
        return found
    }

    /// Whether `port` can give a value: every field does, and of a computation only its result.
    func isOutput(_ port: GraphPort) -> Bool {
        port.key != GraphFieldKey.objectBoundaryCornerRadius
            && (calculations[port.owner] == nil || port.key == GraphCalculation.resultKey)
    }

    /// Whether `port` can receive a link: every field does, and of a computation only its inputs.
    func isInput(_ port: GraphPort) -> Bool {
        if layers[port.owner] != nil { return false }
        if port.owner == spaceID { return SpaceDimension(rawValue: port.key) != nil }
        if ObjectBoundaryComponent(rawValue: port.key) != nil { return false }
        return calculations[port.owner] == nil || port.key != GraphCalculation.resultKey
    }
}

public extension SpaceGraph {
    /// The destination exists with the source's type, the field has no link, and no loop results.
    func canConnect(_ link: GraphLink, in timeline: Timeline, spaceID: UUID? = nil) -> Bool {
        var candidate = self
        candidate.links.append(link)
        return (try? candidate.validate(in: timeline, spaceID: spaceID)) != nil
    }

    /// Rejects data that breaks the graph rules. Loading uses it, so stored loops are refused.
    func validate(in timeline: Timeline, spaceID: UUID? = nil) throws {
        let objectIDs = timeline.topLevelObjects.map(\.id)
        let ownerIDs = objectIDs + (spaceID.map { [$0] } ?? [])
        guard Set(ownerIDs).count == ownerIDs.count else { throw CocoaError(.fileReadCorruptFile) }
        for object in timeline.topLevelObjects {
            switch (object.kind, object.calculation?.kind) {
            case (.computation, .computation?), (.random, .random?), (.branch, .branch?), (.tableCell, .tableCell?): break
            case (.computation, _), (.random, _), (.branch, _), (.tableCell, _), (_, .some): throw CocoaError(.fileReadCorruptFile)
            default: continue
            }
            guard let calculation = object.calculation, calculation.kind.isValid, calculation.inputs.mapValues(\.type) == calculation.kind.inputTypes,
                  calculation.inputs.values.allSatisfy(\.isValid) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        if !links.isEmpty {
            var linkPorts = SpaceGraphPorts(timeline: timeline, graph: self, spaceID: spaceID)
            var destinations: Set<GraphPort> = []
            for link in links {
                guard destinations.insert(link.destination).inserted,
                      linkPorts.isOutput(link.source), linkPorts.isInput(link.destination),
                      let type = linkPorts.type(link.source), linkPorts.type(link.destination) == type else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
        }
        guard !hasLoop(in: timeline, spaceID: spaceID) else { throw CocoaError(.fileReadCorruptFile) }
    }

    /// Removes links whose ends are missing or no longer match.
    mutating func removeDetachedParts(in timeline: Timeline, spaceID: UUID? = nil) {
        guard !links.isEmpty else { return }
        var ports = SpaceGraphPorts(timeline: timeline, graph: self, spaceID: spaceID)
        links.removeAll { link in
            guard let type = ports.type(link.source) else { return true }
            return ports.type(link.destination) != type
        }
    }

    private func dependencies(in timeline: Timeline, spaceID: UUID?,
                              receiving destination: GraphPort? = nil) -> [GraphPort: [GraphPort]] {
        let calculationIDs = Set(timeline.topLevelObjects.compactMap { $0.graphCalculation?.id })
        // Every component of a boundary has the same incoming dependencies.
        func boundary(_ ownerID: UUID) -> GraphPort {
            GraphPort(owner: ownerID, key: ObjectBoundaryComponent.sizeX.rawValue)
        }
        var outgoing: [GraphPort: [GraphPort]] = [:]
        var linkedKeys: [UUID: [String]] = [:]
        for link in links {
            let source = ObjectBoundaryComponent(rawValue: link.source.key) == nil
                ? link.source : boundary(link.source.owner)
            outgoing[source, default: []].append(link.destination)
        }
        var destinations = Set(links.map(\.destination))
        if let destination { destinations.insert(destination) }
        for field in destinations {
            if calculationIDs.contains(field.owner) {
                outgoing[field, default: []].append(GraphPort(owner: field.owner, key: GraphCalculation.resultKey))
            } else {
                linkedKeys[field.owner, default: []].append(field.key)
            }
        }
        let linkedDimensions = spaceID.flatMap { linkedKeys[$0] } ?? []
        if let spaceID, destination != nil || links.contains(where: { $0.source.owner == spaceID && SpaceOutputMeasurement(rawValue: $0.source.key) != nil }) {
            let audio = GraphPort(owner: spaceID, key: SpaceOutputMeasurement.volume.rawValue)
            let picture = GraphPort(owner: spaceID, key: SpaceOutputMeasurement.brightness.rawValue)
            for key in linkedDimensions { outgoing[GraphPort(owner: spaceID, key: key), default: []].append(picture) }
            for object in timeline.topLevelObjects where object.kind != .variable && object.calculation == nil {
                for key in linkedKeys[object.id] ?? [] {
                    let field = GraphPort(owner: object.id, key: key)
                    let effectID = EffectAnimationKey.referencedEffectID(in: key)
                    let effect = effectID.flatMap { id in object.allEffects.first { $0.id == id } }
                    switch effect {
                    case .audio: outgoing[field, default: []].append(audio)
                    case .video: outgoing[field, default: []].append(picture)
                    default:
                        if object.kind.supportsAudioEffects { outgoing[field, default: []].append(audio) }
                        if object.supportsDrawing || object.kind == .camera || object.kind == .parallelLight {
                            outgoing[field, default: []].append(picture)
                        }
                    }
                }
            }
        }
        func addBoundaryDependencies(of object: Object, stages: [CompositedObject]) {
            let output = boundary(object.id)
            let stageEffects = stages.flatMap { $0.object.groupControlTargetEffects }
            let objectKeys = linkedKeys[object.id, default: []]
            let linkedStages = stages.filter { linkedKeys[$0.id] != nil }
            let stageKeys = linkedStages.flatMap { linkedKeys[$0.id, default: []] }
            if !objectKeys.isEmpty || !stageKeys.isEmpty {
                let inputs = object.boundaryInputKeys(in: objectKeys + stageKeys, followedBy: stageEffects)
                for key in objectKeys where inputs.contains(key) {
                    outgoing[GraphPort(owner: object.id, key: key), default: []].append(output)
                }
                for stage in linkedStages {
                    for key in linkedKeys[stage.id, default: []] where inputs.contains(key) {
                        guard let id = EffectAnimationKey.referencedEffectID(in: key),
                              stage.object.groupControlTargetEffects.contains(where: { $0.id == id }) else { continue }
                        outgoing[GraphPort(owner: stage.id, key: key), default: []].append(output)
                    }
                }
            }
            let ownTargets = stages.isEmpty ? object.placementTargetIDs : []
            for target in ownTargets.union(stageEffects.placementTargetIDs) {
                outgoing[boundary(target), default: []].append(output)
            }
            // Any drawing object on an enclosed layer can provide its boundary over time.
            let ownLayers = stages.isEmpty ? object.enclosureLayerIDs : []
            for layerID in ownLayers.union(stageEffects.enclosureLayerIDs) {
                for source in timeline.findLayer(layerID)?.objects ?? [] where source.supportsDrawing {
                    outgoing[boundary(source.id), default: []].append(output)
                }
            }
        }
        for object in timeline.layers.lazy.flatMap(\.objects) where object.supportsDrawing {
            addBoundaryDependencies(of: object, stages: [])
            if let spaceID, object.boundaryDependsOnSpaceSize {
                for key in linkedDimensions {
                    outgoing[GraphPort(owner: spaceID, key: key), default: []].append(boundary(object.id))
                }
            }
        }
        let activeObjects = timeline.layers.lazy.filter { !$0.isHidden }.flatMap(\.objects).filter {
            !$0.isHidden && $0.startFrame < $0.endFrame && ($0.supportsDrawing || $0.groupControl != nil)
        }
        if activeObjects.contains(where: { object in
            let effects = object.groupControlTargetEffects
            return !effects.isEmpty && (!linkedKeys.isEmpty || !effects.placementTargetIDs.isEmpty || !effects.enclosureLayerIDs.isEmpty)
        }) {
            // A member boundary stops at its input to the first containing segment. Use
            // the drawing plan at each transition to avoid assigning outer stages to its
            // former members, or combining chains that only occur at different times.
            let frames = Set(activeObjects.flatMap { [$0.startFrame, $0.endFrame] })
            let index = Timeline.CompositionIndex(timeline)
            var seen: [UUID: Set<[UUID]>] = [:]
            func addStages(in items: [CompositionItem]) {
                for item in items {
                    if let segment = item.segment {
                        addStages(in: segment.members)
                    } else if !item.controls.isEmpty,
                              seen[item.entry.id, default: []].insert(item.controls.map(\.id)).inserted {
                        addBoundaryDependencies(of: item.entry.object, stages: item.controls)
                    }
                }
            }
            for frame in frames {
                let order = index.compositionOrder(atFrame: frame)
                addStages(in: timeline.compositionItems(in: order))
            }
        }
        let linkedBoundaries = Set(links.compactMap { link in
            ObjectBoundaryComponent(rawValue: link.source.key).map { _ in link.source.owner }
        })
        for layer in timeline.layers where layer.supportsObjectBoundaryOutput &&
            (destination != nil || linkedBoundaries.contains(layer.id)) {
            // Any drawing object on the layer can provide its boundary over the life of a connection.
            for object in layer.objects where object.supportsDrawing {
                outgoing[boundary(object.id), default: []].append(boundary(layer.id))
            }
        }
        return outgoing
    }

    /// Outputs downstream of the proposed input cannot supply that input without a cycle.
    func downstream(of destination: GraphPort, in space: Space) -> Set<GraphPort> {
        var existing = self
        existing.links.removeAll { $0.destination == destination }
        let outgoing = existing.dependencies(in: space.timeline, spaceID: space.id, receiving: destination)
        var pending = [destination]
        var found: Set<GraphPort> = []
        while let port = pending.popLast() {
            guard found.insert(port).inserted else { continue }
            pending += outgoing[port] ?? []
        }
        for port in found.filter({ $0.key == ObjectBoundaryComponent.sizeX.rawValue }) {
            found.formUnion(ObjectBoundaryComponent.allCases.map { GraphPort(owner: port.owner, key: $0.rawValue) })
        }
        return found
    }

    /// Order the measured outputs after any other output that contributes to them.
    func orderedMeasurements(in space: Space) throws -> [SpaceOutputMeasurement] {
        let needed = Set(links.compactMap { link in
            link.source.owner == space.id ? SpaceOutputMeasurement(rawValue: link.source.key) : nil
        })
        guard !needed.isEmpty else { return [] }
        try validate(in: space.timeline, spaceID: space.id)
        let outgoing = dependencies(in: space.timeline, spaceID: space.id)
        var visited: Set<GraphPort> = []
        var result: [SpaceOutputMeasurement] = []
        func visit(_ port: GraphPort) {
            guard visited.insert(port).inserted else { return }
            for child in outgoing[port] ?? [] { visit(child) }
            if port.owner == space.id, let value = SpaceOutputMeasurement(rawValue: port.key), needed.contains(value) {
                result.append(value)
            }
        }
        for value in SpaceOutputMeasurement.allCases where needed.contains(value) {
            visit(GraphPort(owner: space.id, key: value.rawValue))
        }
        return result.reversed()
    }

    private func hasLoop(in timeline: Timeline, spaceID: UUID?) -> Bool {
        let outgoing = dependencies(in: timeline, spaceID: spaceID)
        var finished: Set<GraphPort> = []
        var active: Set<GraphPort> = []
        func visit(_ port: GraphPort) -> Bool {
            if finished.contains(port) { return false }
            guard active.insert(port).inserted else { return true }
            for next in outgoing[port] ?? [] where visit(next) { return true }
            active.remove(port)
            finished.insert(port)
            return false
        }
        return outgoing.keys.contains(where: visit)
    }
}

/// New identifiers given to copied objects, their effects and layers.
public struct GraphIdentifierMap: Sendable {
    public private(set) var identifiers: [UUID: UUID] = [:]
    private var effectPrefixes: [UUID: [(old: String, new: String)]] = [:]

    /// Copies keep their effects in the same order, so effects correspond by position.
    public init(originals: [Object], copies: [Object], spaces: [UUID: UUID] = [:], layers: [UUID: UUID] = [:]) {
        identifiers = spaces.merging(layers) { space, _ in space }
        for (original, copy) in zip(originals, copies) {
            identifiers[original.id] = copy.id
            effectPrefixes[original.id] = zip(original.allEffects, copy.allEffects).map {
                (EffectAnimationKey.prefix($0.0.id), EffectAnimationKey.prefix($0.1.id))
            }
            for (old, new) in zip(original.allEffects, copy.allEffects) { identifiers[old.id] = new.id }
        }
    }

    public func port(_ port: GraphPort) -> GraphPort {
        guard let owner = identifiers[port.owner] else { return port }
        let prefix = effectPrefixes[port.owner]?.first { port.key.hasPrefix($0.old) }
        return GraphPort(owner: owner, key: prefix.map { $0.new + port.key.dropFirst($0.old.count) } ?? port.key)
    }

    public func link(_ link: GraphLink) -> GraphLink {
        GraphLink(source: port(link.source), destination: port(link.destination))
    }
}

public extension SpaceGraph {
    /// The links copies receive: a link between copied objects joins the copies, a link arriving
    /// from outside also arrives at the copy, and a link leaving a copied object is not copied,
    /// because its destination keeps its one link. Splitting remaps only destinations instead.
    func links(forCopies map: GraphIdentifierMap) -> [GraphLink] {
        links.filter { map.identifiers[$0.destination.owner] != nil }.map(map.link)
    }

    /// The whole graph of a copied space under the copies' identifiers.
    func copied(_ map: GraphIdentifierMap) -> SpaceGraph {
        SpaceGraph(links: links.map(map.link))
    }
}

public extension Project {
    /// Replaces the link arriving at `destination` in the space `spaceID`. With nil the field uses
    /// its own value again. Returns false, changing nothing, when the link is not allowed.
    @discardableResult
    mutating func setGraphSource(_ source: GraphPort?, of destination: GraphPort, in spaceID: UUID) -> Bool {
        let index = spaceIndex(spaceID)
        var next = spaces[index].graph
        next.links.removeAll { $0.destination == destination }
        if let source {
            let link = GraphLink(source: source, destination: destination)
            guard next.canConnect(link, in: spaces[index].timeline, spaceID: spaceID) else { return false }
            next.links.append(link)
        }
        spaces[index].graph = next
        return true
    }

    /// Links `source` into `destination`. An empty variable at either end first takes the other
    /// end's type and value; two empty variables have no type to share. Otherwise a calculation end whose
    /// type follows its links (a branch) takes the other end's type, the destination first. Nothing
    /// changes when the link is not allowed.
    @discardableResult
    mutating func connectGraph(_ source: GraphPort, to destination: GraphPort, in spaceID: UUID,
                               valueAt: ((GraphPort, Double) -> GraphValue?)? = nil) -> Bool {
        var candidate = self
        let index = spaceIndex(spaceID)
        let space = spaces[index]
        func isEmptyVariable(_ port: GraphPort) -> Bool {
            port.key == GraphFieldKey.variableValue
                && space.timeline.find(port.owner).map { $0.kind == .variable && $0.variableValue == nil } == true
        }
        func take(into variable: GraphPort, from field: GraphPort) -> Bool {
            if let origin = space.timeline.find(field.owner), origin.graphValues[field.key] != nil {
                var taken = false
                candidate.spaces[index].timeline.update(variable.owner) { taken = $0.takeVariableValue(from: origin, field: field.key) }
                return taken
            }
            guard let object = space.timeline.find(variable.owner) else { return false }
            let time = Double(object.startFrame) / settings.frameRate
            let value: GraphValue?
            if let computation = space.timeline.find(field.owner)?.graphCalculation, field.key != GraphCalculation.resultKey {
                value = computation.inputs[field.key]
            } else {
                value = valueAt?(field, time)
                    ?? SpaceGraphEvaluator(project: self, spaceID: spaceID, time: time).value(of: field)
            }
            guard let value else { return false }
            candidate.spaces[index].timeline.update(variable.owner) { $0.variableValue = value }
            return true
        }
        switch (isEmptyVariable(source), isEmptyVariable(destination)) {
        case (true, true): return false
        case (true, false): guard take(into: source, from: destination) else { return false }
        case (false, true): guard take(into: destination, from: source) else { return false }
        case (false, false):
            var ports = SpaceGraphPorts(timeline: space.timeline, graph: space.graph, spaceID: spaceID)
            for (end, other) in [(destination, source), (source, destination)] {
                guard let calculation = space.timeline.find(end.owner)?.graphCalculation, let type = ports.type(other),
                      let kind = calculation.kind.adapted(end.key, to: type) else { continue }
                if kind != calculation.kind {
                    var adapted = calculation
                    adapted.setKind(kind)
                    candidate.spaces[index].timeline.update(calculation.id) { $0.calculation = adapted.settings }
                }
                break
            }
        }
        guard candidate.setGraphSource(source, of: destination, in: spaceID) else { return false }
        self = candidate
        return true
    }
}
