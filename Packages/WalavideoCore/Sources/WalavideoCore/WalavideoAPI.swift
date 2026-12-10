import Foundation

/// Typed project editing shared by every editor and by Walavi Insight.
public enum WalavideoAPI {
    /// The kinds an object can be created as. A kind with no display name written yet is not offered.
    public static var objectKinds: [ObjectKind] { ObjectKind.allCases.filter { $0.canInsertEmpty && !$0.displayName.isEmpty } }
    /// The registered effect types that the creation contract can create. Being registered is not enough.
    public static var effectDefinitions: [EffectDefinitionDescriptor] {
        EffectDefinitionRegistry.all.filter { effectCreationFields(for: $0.typeID) != nil }
    }

    public static func fields(of object: Object) -> [String: GraphValue] { object.fieldValues }

    /// Outputs offered by the selected owner, with effect fields addressed through their object. They have
    /// the type of `destination` or one it takes from its link; without one they are numbers.
    public static func linkSources(of ownerID: UUID, in space: Space, for destination: GraphPort? = nil) -> [GraphPort] {
        let object = space.timeline.topLevelObjects.first { $0.allEffects.contains { $0.id == ownerID } }
        let portOwnerID = object?.id ?? ownerID
        var ports = SpaceGraphPorts(timeline: space.timeline, graph: space.graph, spaceID: space.id)
        var accepts: (GraphValueType) -> Bool = { $0 == .number }
        if let destination {
            guard receivesLink(destination, in: space) else { return [] }
            if let type = ports.type(destination) {
                // A destination whose type follows its links accepts the types it can take.
                let kind = space.timeline.find(destination.owner)?.graphCalculation?.kind
                accepts = { $0 == type || kind?.adapted(destination.key, to: $0) != nil }
            } else {
                // An empty variable takes the type of its first link.
                accepts = { _ in true }
            }
        }
        let downstream = destination.map { space.graph.downstream(of: $0, in: space) } ?? []
        return ports.fieldTypes(of: portOwnerID).compactMap { key, type in
            let port = GraphPort(owner: portOwnerID, key: key)
            guard accepts(type), ports.isOutput(port), !downstream.contains(port),
                  EffectAnimationKey.referencedEffectID(in: key) == (object == nil ? nil : ownerID) else { return nil }
            return port
        }.sorted { $0.key < $1.key }
    }

    /// Whether a link can arrive at `port`: a field that receives (not an output only, such as an object
    /// boundary), including an empty variable, which takes its first link's type and value.
    public static func receivesLink(_ port: GraphPort, in space: Space) -> Bool {
        var ports = SpaceGraphPorts(timeline: space.timeline, graph: space.graph, spaceID: space.id)
        guard ports.isInput(port) else { return false }
        if ports.type(port) != nil { return true }
        return port.key == GraphFieldKey.variableValue
            && space.timeline.find(port.owner).map { $0.kind == .variable && $0.variableValue == nil } == true
    }

    public static func graphSource(of port: GraphPort, in project: Project) -> GraphPort? {
        space(containingGraphOwner: port.owner, in: project)?.graph.source(of: port)
    }

    /// The voice layers speaking in the space at `time` seconds as table rows, one row each with its name,
    /// in layer order; no rows while none speaks. Nil when the space does not exist. A link from the
    /// space's speakers output is evaluated by the same reading of the layers.
    public static func speakingRows(in spaceID: UUID, at time: Double, project: Project) -> [[String]]? {
        space(spaceID).value(in: project)?.timeline.layers.speakerTracks.speakingRows(at: time, frameRate: project.settings.frameRate)
    }

    public static func fieldIsDriven(_ key: String, in objectID: UUID, project: Project) -> Bool {
        if graphSource(of: GraphPort(owner: objectID, key: key), in: project) != nil { return true }
        var parent = key[...]
        while let separator = parent.lastIndex(of: ".") {
            parent = parent[..<separator]
            let ownerKey = String(parent)
            if graphSource(of: GraphPort(owner: objectID, key: ownerKey), in: project) != nil,
               let object = Self.objectFieldAddress(objectID).value(in: project),
               compoundEditGroup(of: object, at: ownerKey) != nil {
                return true
            }
        }
        return false
    }

    public static func numberDefinitions(of object: Object) -> [String: AnimatedNumberDefinition] {
        object.animationNumberDefinitions
    }

    /// What creating an effect of the type takes: the typed creation definition's fields, else the
    /// registered ones of a type with an approved default. Nil when the type cannot be created.
    public static func effectCreationFields(for typeID: EffectTypeID) -> [EffectCreationField]? {
        guard let descriptor = EffectDefinitionRegistry.definition(for: typeID) else { return nil }
        if let definition = effectCreationDefinition(typeID) { return definition.fields }
        let hasDefault = descriptor.defaultVideoSettings != nil || descriptor.defaultAudioSettings != nil
            || descriptor.defaultSpeedEffect != nil
        return hasDefault ? [] : nil
    }

    /// The one creation of an effect, whoever asks. Without `values` the approved default creates it. With
    /// `values`, even none, the typed definition validates them; a type without one keeps its default.
    public static func makeEffect(_ typeID: EffectTypeID, from values: [String: EditFieldValue]? = nil) -> ObjectEffect? {
        guard let descriptor = EffectDefinitionRegistry.definition(for: typeID) else { return nil }
        if let values, let definition = effectCreationDefinition(typeID) {
            return definition.makeEffect(from: values)
        }
        return descriptor.makeEffect()
    }

    /// Only a Core editing operation can authorize an update of its input project.
    public struct Edit: Sendable {
        private let original: Project
        fileprivate let project: Project

        fileprivate init(original: Project, candidate: Project) throws {
            self.original = original
            self.project = try WalavideoAPI.validatedProject(candidate)
        }

        public var hasChanges: Bool { project != original }

        public func result(for current: Project) -> Project? {
            original == current ? project : nil
        }
    }

    private static func prepareEdit(_ project: Project, _ change: (inout Project) throws -> Bool) throws -> Edit? {
        var candidate = project
        guard try change(&candidate) else { return nil }
        return try Edit(original: project, candidate: candidate)
    }

    public static func validatedProject(_ candidate: Project) throws -> Project {
        try candidate.validateSpaceReferences()
        return candidate
    }

    /// The validated outcome of splitting explicit objects. Only `splitObjects` creates one.
    public struct ObjectSplitResult {
        public let leftIDs: [UUID]
        public let rightIDs: [UUID]
        public let edit: Edit
        public var project: Project { edit.project }

        fileprivate init(leftIDs: [UUID], rightIDs: [UUID], edit: Edit) {
            self.leftIDs = leftIDs
            self.rightIDs = rightIDs
            self.edit = edit
        }
    }

    /// Splits explicit objects of one space at an absolute frame. `speed` is read-only and resolves the
    /// speed curve of an object from the unedited project. Returns nil without a target or a space.
    public static func splitObjects(_ ids: [UUID], in spaceID: UUID, at frame: Int, project: Project,
                                    speed: (Object) -> SpeedCurve) throws -> ObjectSplitResult? {
        guard !ids.isEmpty, var timeline = space(spaceID).value(in: project)?.timeline else { return nil }
        var layers = timeline.layers
        var leftIDs: [UUID] = []
        var rightIDs: [UUID] = []
        var splitIDRemap: [UUID: UUID] = [:]
        var splitOriginals: [Object] = []

        for id in ids {
            guard let object = timeline.find(id) else { continue }
            let start = object.startFrame
            let end = start + object.durationFrame
            if frame > start && frame < end,
               let rightID = splitObject(object, in: &layers, absoluteFrame: frame,
                                         frameRate: project.settings.frameRate, speed: speed) {
                leftIDs.append(id)
                rightIDs.append(rightID)
                splitIDRemap[id] = rightID
                splitOriginals.append(object)
            } else if end <= frame {
                leftIDs.append(id)
            } else if start >= frame {
                rightIDs.append(id)
            }
        }
        timeline.layers = layers
        // A folder's file split inside Walavi gains a piece right after the left one, with no gap between.
        var splitParents = Set<UUID>()
        for (left, right) in splitIDRemap {
            guard let parent = timeline.layers.firstIndex(where: { $0.magic?.files.contains { $0.objectID == left } == true }),
                  var magic = timeline.layers[parent].magic,
                  let entry = magic.files.firstIndex(where: { $0.objectID == left }) else { continue }
            var piece = magic.files[entry]
            piece.objectID = right
            // The right piece starts where the left one ends, whatever its row's default gap.
            let row = timeline.layers.first { $0.objects.contains { $0.id == left } }
            magic.insertPiece(piece, at: entry + 1, gap: -(row?.voice?.defaultGap ?? magic.defaultGap))
            timeline.layers[parent].magic = magic
            splitParents.insert(timeline.layers[parent].id)
        }
        for parent in splitParents { timeline.layoutMagicLayer(parent) }
        // Links into a split object reach both parts; readers keep reading the left part.
        let rightParts = splitOriginals.compactMap { splitIDRemap[$0.id].flatMap(timeline.find) }
        let splitMap = GraphIdentifierMap(originals: splitOriginals, copies: rightParts)

        var candidate = project
        guard let index = candidate.spaces.firstIndex(where: { $0.id == spaceID }) else { return nil }
        candidate.spaces[index].timeline = timeline
        let incoming = candidate.spaces[index].graph.links.filter { splitIDRemap[$0.destination.owner] != nil }
        candidate.spaces[index].graph.links += incoming.map {
            GraphLink(source: $0.source, destination: splitMap.port($0.destination))
        }
        if !splitIDRemap.isEmpty {
            candidate.reconcileAssertionGraph()
            let sourceMetadata = candidate.assertionGraph
            candidate.assertionGraph.importMetadata(
                sourceMetadata.reachableMetadata(from: Set(splitIDRemap.keys.map { .object($0) })),
                remappingObjectIdentifiers: splitIDRemap
            )
            candidate.reconcileAssertionGraph()
        }
        return ObjectSplitResult(leftIDs: leftIDs, rightIDs: rightIDs,
                                 edit: try Edit(original: project, candidate: candidate))
    }

    private static func splitObject(_ object: Object, in layers: inout [Layer], absoluteFrame: Int,
                                    frameRate: Double, speed: (Object) -> SpeedCurve) -> UUID? {
        for layerIndex in layers.indices {
            guard let objectIndex = layers[layerIndex].objects.firstIndex(where: { $0.id == object.id }) else { continue }
            let current = layers[layerIndex].objects[objectIndex]
            guard let portions = current.split(atLocalFrame: absoluteFrame - current.startFrame,
                                               frameRate: frameRate, speed: speed(current)) else { return nil }
            layers[layerIndex].objects[objectIndex] = portions.left
            layers[layerIndex].objects.insert(portions.right, at: objectIndex + 1)
            return portions.right.id
        }
        return nil
    }

    public static func prepareEdit<Value>(_ project: Project, fields: [Field<Value>],
                                          _ change: (inout Value) -> Void) throws -> Edit? {
        try prepareEdit(project) { candidate in
            fields.allSatisfy { $0.update(in: &candidate, change) }
        }
    }

    public static func prepareEdit(_ project: Project, assignments: [Assignment]) throws -> Edit? {
        try prepareEdit(project) { apply(assignments, to: &$0) }
    }

    public static func prepareEdit(_ project: Project, mutations: [Mutation]) throws -> Edit? {
        try prepareEdit(project) { candidate in
            mutations.allSatisfy { $0.apply(&candidate) }
        }
    }

    public static func editedProject<Value>(_ project: Project, fields: [Field<Value>],
                                            _ change: (inout Value) -> Void) throws -> Project? {
        try prepareEdit(project, fields: fields, change)?.project
    }

    public static func editedProject(_ project: Project, assignments: [Assignment]) throws -> Project? {
        try prepareEdit(project, assignments: assignments)?.project
    }

    public static func editedProject(_ project: Project, mutations: [Mutation]) throws -> Project? {
        try prepareEdit(project, mutations: mutations)?.project
    }

    /// An operation that can update multiple fields without exposing the project to the caller.
    public struct Mutation {
        let apply: (inout Project) -> Bool
    }

    /// Applies assignments to the candidate of an ongoing edit.
    public static func apply(_ assignments: [Assignment], to candidate: inout Project) -> Bool {
        assignments.allSatisfy { $0.apply(&candidate) } &&
            assignments.allSatisfy { $0.isApplied(candidate) }
    }

    public struct InsertionBatch {
        private let original: Project
        public private(set) var project: Project

        public init(in project: Project) {
            original = project
            self.project = project
        }

        public mutating func insert(_ object: Object, in spaceID: UUID, layerID: UUID?) -> Bool {
            WalavideoAPI.insertObject(object, in: spaceID, layerID: layerID, project: &project)
        }

        public mutating func insert(_ transfer: EffectTransfer, into objectID: UUID, after anchor: UUID?,
                                    scope: EffectScope) -> [UUID] {
            guard let target = WalavideoAPI.object(objectID).value(in: project),
                  let index = WalavideoAPI.effectInsertionIndex(in: target, after: anchor, scope: scope) else { return [] }
            return WalavideoAPI.insertEffectTransfer(transfer, at: index, into: objectID, scope: scope, project: &project)
        }

        public mutating func assign(_ assignments: [Assignment]) -> Bool {
            var candidate = project
            guard WalavideoAPI.apply(assignments, to: &candidate) else { return false }
            project = candidate
            return true
        }

        public func finish() throws -> Edit {
            try Edit(original: original, candidate: project)
        }
    }

    /// An assignment whose value must be readable from the completed edit.
    public struct Assignment {
        fileprivate let apply: (inout Project) -> Bool
        fileprivate let isApplied: (Project) -> Bool

        public init<Value: Equatable>(_ field: Field<Value>, value: Value) {
            apply = { project in field.update(in: &project) { $0 = value } }
            isApplied = { project in field.value(in: project) == .some(value) }
        }
    }

    /// An address in the live project. Reading and editing resolve the same target without UI state.
    public struct Field<Value> {
        private let read: (Project) -> Value?
        private let edit: (inout Project, (inout Value) -> Void) -> Bool

        fileprivate init(read: @escaping (Project) -> Value?,
                         edit: @escaping (inout Project, (inout Value) -> Void) -> Bool) {
            self.read = read
            self.edit = edit
        }

        public func value(in project: Project) -> Value? { read(project) }

        /// Reports whether the addressed update ran and its enclosing target accepted it.
        @discardableResult
        public func update(in project: inout Project, _ body: (inout Value) -> Void) -> Bool {
            edit(&project, body)
        }

        public func member<Member>(_ keyPath: WritableKeyPath<Value, Member>) -> Field<Member> {
            Field<Member>(read: { read($0)?[keyPath: keyPath] }, edit: { project, body in
                edit(&project) { body(&$0[keyPath: keyPath]) }
            })
        }

        /// Selects a field of a value whose domain setter does more than assigning a stored member.
        public func field<Member>(get: @escaping (Value) -> Member?,
                                 set: @escaping (inout Value, Member) -> Void,
                                 validating: @escaping (Member) -> Bool = { _ in true }) -> Field<Member> {
            Field<Member>(read: { read($0).flatMap(get) }, edit: { project, body in
                var found = false
                let accepted = edit(&project) { value in
                    guard var field = get(value) else { return }
                    found = true
                    body(&field)
                    guard validating(field) else { found = false; return }
                    set(&value, field)
                }
                return accepted && found
            })
        }
    }

    private static func projectField<Value>(_ keyPath: WritableKeyPath<Project, Value>) -> Field<Value> {
        Field<Value>(read: { $0[keyPath: keyPath] }, edit: { project, body in
            body(&project[keyPath: keyPath])
            return true
        })
    }

    public static var rootSpaceID: Field<UUID> { projectField(\.rootSpaceID) }
    static var assertionGraph: Field<ProjectAssertionGraph> { projectField(\.assertionGraph) }

    public static func recordRightsText(_ text: String, key: String, for objectID: UUID) -> Mutation {
        Mutation { project in
            guard project.findObject(objectID) != nil, project.rightsText(for: objectID, key: key) != text else { return false }
            project.assertionGraph.recordText(text, for: key, subject: .object(objectID))
            return true
        }
    }

    public static func recordPossibleAIOutput(for objectID: UUID) -> Mutation {
        Mutation { project in
            guard project.findObject(objectID) != nil, !project.hasPossibleAIOutput(for: objectID) else { return false }
            project.assertionGraph.recordPossibleAIOutput(for: .object(objectID))
            return true
        }
    }

    public static func recordImpulseResponseProvenance(mediaID: UUID, createdAt: Date,
                                                       evidence: AssertionEvidence) -> Mutation {
        Mutation { project in
            project.assertionGraph.assertions.append(ProjectAssertion(
                subject: .media(mediaID), key: "walavideo.provenance.impulse-response-generation", value: .bool(true),
                source: "walavideo.source.impulse-response-generation",
                recorder: "walavideo.recorder.impulse-response-generation", confidence: 1,
                recordedAt: createdAt, evidence: [evidence]))
            return true
        }
    }
    public static var exportSettings: Field<ExportSettings> { projectField(\.exportSettings) }
    public static var soundEffectDirectoryBookmark: Field<Data?> { projectField(\.soundEffectDirectoryBookmark) }

    public enum AnimationChange {
        case start(fallback: Double)
        case stop(localFrame: Double)
        case addValue(pointID: UUID)
        case removeValue(pointID: UUID)
        case addValueNearest(localFrame: Int)
        case removeValueAt(localFrame: Int)
        case replaceReference(fromLocalFrame: Int, toLocalFrame: Int, removesSourceIfUsed: Bool)
    }

    public static func changeAnimation(_ change: AnimationChange, key: String, in objectID: UUID) -> Mutation {
        Mutation { project in
            objectFieldAddress(objectID).update(in: &project) { object in
                switch change {
                case let .start(fallback):
                    object.ensureAnimationProperty(key, fallback: fallback)
                case let .stop(frame):
                    _ = object.stopAnimation(for: key, atLocalFrame: frame)
                case let .addValue(pointID):
                    object.animationTimeline?.addValue(for: key, keyframeID: pointID)
                case let .removeValue(pointID):
                    object.animationTimeline?.removeValue(for: key, keyframeID: pointID)
                case let .addValueNearest(frame):
                    guard var timeline = object.animationTimeline,
                          let point = timeline.keyframes.filter({
                              timeline.properties[key]?.storedValue(for: $0.id) == nil
                          }).min(by: { abs($0.frame - frame) < abs($1.frame - frame) })
                    else { return }
                    _ = timeline.addValue(for: key, keyframeID: point.id)
                    object.animationTimeline = timeline
                case let .removeValueAt(frame):
                    guard let point = object.animationTimeline?.keyframes.first(where: { $0.frame == frame }) else { return }
                    object.animationTimeline?.removeValue(for: key, keyframeID: point.id)
                case let .replaceReference(sourceFrame, destinationFrame, removesSourceIfUsed):
                    guard var timeline = object.animationTimeline,
                          let source = timeline.keyframes.first(where: { $0.frame == sourceFrame }),
                          let destination = timeline.keyframes.first(where: { $0.frame == destinationFrame }) else { return }
                    if removesSourceIfUsed, timeline.properties[key]?.storedValue(for: destination.id) != nil {
                        _ = timeline.removeValue(for: key, keyframeID: source.id)
                    } else {
                        _ = timeline.replaceReference(for: key, from: source.id, to: destination.id)
                    }
                    object.animationTimeline = timeline
                }
            }
        }
    }

    public static func setAnimatedColor(_ color: OKLCHColor, target: AnimatedColorTarget, in objectID: UUID) -> Mutation {
        Mutation { project in
            objectFieldAddress(objectID).update(in: &project) { object in
                guard object.baseColor(for: target) != nil, var timeline = object.animationTimeline else { return }
                let model = timeline.colorModels[target.rawValue] ?? .oklch
                let keys = model.propertyKeys(for: target) + [target.alphaPropertyKey]
                let values = Object.animationComponents(for: color, model: model) + [color.alpha]
                for (key, value) in zip(keys, values) {
                    guard var track = timeline.properties[key] else { continue }
                    for index in track.values.indices where track.values[index].mode == .manual {
                        track.values[index].value = value
                    }
                    timeline.properties[key] = track
                }
                object.animationTimeline = timeline
            }
        }
    }

    public enum EqualizerBoundaryChange {
        case insert(frequency: Double)
        case remove(UUID)
        case changeFrequency(UUID, Double)
    }

    public static func changeEqualizerBoundary(_ change: EqualizerBoundaryChange, effectID: UUID,
                                               in objectID: UUID) -> Mutation {
        Mutation { project in
            switch change {
            case let .insert(frequency):
                _ = project.insertEqualizerBoundary(objectID: objectID, effectID: effectID, frequency: frequency)
            case let .remove(id):
                project.removeEqualizerBoundary(objectID: objectID, effectID: effectID, boundaryID: id)
            case let .changeFrequency(id, frequency):
                project.setEqualizerBoundaryFrequency(objectID: objectID, effectID: effectID, boundaryID: id, frequency: frequency)
            }
            return true
        }
    }

    /// An address used for presentation and reads of an aggregate.
    public struct ReadTarget<Value> {
        fileprivate let read: (Project) -> Value?

        public func value(in project: Project) -> Value? { read(project) }
    }

    public static func space(_ id: UUID) -> ReadTarget<Space> {
        ReadTarget(read: spaceField(id).value)
    }

    public static func layer(_ id: UUID, in spaceID: UUID) -> ReadTarget<Layer> {
        ReadTarget(read: layerField(id, in: spaceID).value)
    }

    public static func object(_ id: UUID) -> ReadTarget<Object> {
        ReadTarget(read: objectFieldAddress(id).value)
    }

    public static func effect(_ id: UUID, in objectID: UUID) -> ReadTarget<ObjectEffect> {
        ReadTarget(read: effectAddress(id, in: objectID).value)
    }

    static var spaceCollection: Field<[Space]> { projectField(\.spaces) }

    public static func insertSpace(_ space: Space) -> Mutation {
        Mutation { project in spaceCollection.update(in: &project) { $0.append(space) } }
    }

    public static func removeSpace(_ id: UUID) -> Mutation {
        Mutation { project in
            guard id != project.rootSpaceID,
                  let index = project.spaces.firstIndex(where: { $0.id == id }) else { return false }
            return spaceCollection.update(in: &project) { $0.remove(at: index) }
        }
    }

    public static func spaceName(_ id: UUID) -> Field<String> { spaceField(id).member(\.name) }
    public static func spaceMemo(_ id: UUID) -> Field<String> { spaceField(id).member(\.memo) }
    public static func spaceDimension(_ dimension: SpaceDimension, in id: UUID) -> Field<Int> {
        spaceField(id).member(dimension.keyPath)
    }
    public static func spaceRightsWatermark(_ id: UUID) -> Field<RightsWatermark?> { spaceField(id).member(\.rightsWatermark) }
    public static func spaceAIWatermark(_ id: UUID) -> Field<WatermarkPlacement> { spaceField(id).member(\.aiWatermarkPlacement) }

    public static func effectEnabled(_ id: UUID, in objectID: UUID) -> Field<Bool> {
        effectAddress(id, in: objectID).member(\.isEnabled)
    }

    public static func objectName(_ id: UUID) -> Field<String> { objectFieldAddress(id).member(\.name) }
    public static func objectMemo(_ id: UUID) -> Field<String> { objectFieldAddress(id).member(\.memo) }
    public static func objectColor(_ id: UUID) -> Field<OKLCHColor> { objectFieldAddress(id).member(\.color) }
    public static func objectStartFrame(_ id: UUID) -> Field<Int> { objectFieldAddress(id).member(\.startFrame) }
    public static func objectBlendMode(_ id: UUID) -> Field<BlendMode> { objectFieldAddress(id).member(\.blendMode) }
    public static func objectShape(_ id: UUID) -> Field<ShapeSpec?> { objectFieldAddress(id).member(\.shape) }
    public static func objectSpaceID(_ id: UUID) -> Field<UUID?> { objectFieldAddress(id).member(\.spaceID) }
    public static func objectSpacePlayback(_ id: UUID) -> Field<SpacePlayback?> { objectFieldAddress(id).member(\.spacePlayback) }
    public static func objectMediaTailMode(_ id: UUID) -> Field<MediaTailMode> { objectFieldAddress(id).member(\.mediaParamsValue.tailMode) }
    public static func objectTachie(_ id: UUID) -> Field<TachiePlayback?> { objectFieldAddress(id).member(\.tachie) }
    public static func objectMedia(_ id: UUID) -> Field<MediaRef?> { objectFieldAddress(id).member(\.media) }
    public static func objectPartialEffect(_ id: UUID) -> Field<PartialEffectSettings?> { objectFieldAddress(id).member(\.partialEffect) }
    public static func objectGroupControlParticipation(_ id: UUID) -> Field<Bool> {
        objectFieldAddress(id).field(
            get: { $0.canParticipateInGroupControl ? $0.participatesInGroupControl : nil },
            set: { $0.participatesInGroupControl = $1 }
        )
    }
    /// Not public: the settings are edited only through the typed fields below, never replaced whole.
    private static func objectGroupControl(_ id: UUID) -> Field<GroupControlSettings?> { objectFieldAddress(id).member(\.groupControl) }
    public static func groupControlLayerCount(_ id: UUID) -> Field<UInt> {
        objectGroupControl(id).field(get: { $0?.layerCount }, set: { $0?.layerCount = $1 })
    }
    public static func groupControlComposites(_ id: UUID) -> Field<Bool> {
        objectGroupControl(id).field(get: { $0?.compositesTargets }, set: { $0?.compositesTargets = $1 })
    }
    /// Shared creation for both direct editing and Insight, with explicit settings where required.
    public static func makeObject(kind: ObjectKind, startFrame: Int, durationFrame: Int,
                                  projectSize: CGSize, text: TextSpec? = nil, tachie: TachiePlayback? = nil,
                                  groupControl: GroupControlSettings? = nil) -> Object? {
        guard kind.canInsertEmpty, durationFrame > 0, startFrame <= Int.max - durationFrame else { return nil }
        if kind == .groupControl {
            guard let groupControl, startFrame >= 0 else { return nil }
            return Object.groupControl(groupControl, startFrame: startFrame, durationFrame: durationFrame)
        }
        guard groupControl == nil else { return nil }
        var object = Object.empty(kind: kind, startFrame: startFrame, durationFrame: durationFrame,
                                  projectSize: projectSize, text: text)
        object.tachie = tachie
        return object
    }

    /// Both settings are supplied by the creator.
    public static func makeGroupControl(layerCount: UInt, compositesTargets: Bool,
                                        startFrame: Int, durationFrame: Int) -> Object? {
        makeObject(kind: .groupControl, startFrame: startFrame, durationFrame: durationFrame, projectSize: .zero,
                   groupControl: GroupControlSettings(layerCount: layerCount, compositesTargets: compositesTargets))
    }
    public static func objectScreenCopy(_ id: UUID) -> Field<ScreenCopySettings?> { objectFieldAddress(id).member(\.screenCopy) }

    public static func resizeObject(_ id: UUID, duration: Int) -> Mutation {
        changeObject(id) { $0.setDurationFrame(duration) }
    }

    /// A center or size unit change of one effect; the caller supplies the resolved boundary size.
    public enum EffectUnitConversion {
        case chromaticCenter(ChromaticCenterUnit)
        case blurOrigin(RadialBlurCenterUnit)
        case radialBlurCenter(RadialBlurCenterUnit)
        case mosaicSize(MosaicUnit)
        case mosaicCenter(MosaicUnit)
        case noiseCenter(NoiseCenterUnit)
    }

    public static func convertEffectUnit(_ conversion: EffectUnitConversion, effectID: UUID, in objectID: UUID,
                                         boundarySize: CGSize) -> Mutation {
        Mutation { project in
            var converted = true
            let updated = objectFieldAddress(objectID).update(in: &project) { object in
                switch conversion {
                case let .chromaticCenter(unit):
                    object.convertChromaticCenterUnit(unit, effectID: effectID, boundarySize: boundarySize)
                case let .blurOrigin(unit):
                    object.convertBlurOriginUnit(unit, effectID: effectID, boundarySize: boundarySize)
                case let .radialBlurCenter(unit):
                    object.convertRadialBlurCenterUnit(unit, effectID: effectID, boundarySize: boundarySize)
                case let .mosaicSize(unit):
                    converted = object.convertMosaicSizeUnit(unit, effectID: effectID, boundarySize: boundarySize)
                case let .mosaicCenter(unit):
                    converted = object.convertMosaicCenterUnit(unit, effectID: effectID, boundarySize: boundarySize)
                case let .noiseCenter(unit):
                    object.convertNoiseCenterUnit(unit, effectID: effectID, boundarySize: boundarySize)
                }
            }
            return updated && converted
        }
    }

    public static func addIntermediatePoint(objectID: UUID, localFrame: Int) -> Mutation {
        changeObject(objectID) { object in
            var timeline = object.animationTimeline ?? ObjectAnimationTimeline(durationFrame: object.durationFrame)
            guard timeline.addIntermediatePoint(frame: localFrame, durationFrame: object.durationFrame) != nil else { return }
            object.animationTimeline = timeline
        }
    }

    /// Removes the intermediate point at `localFrame`, or adds it when `isPresent` is false. Adding starts the
    /// timeline of an object without one, and the timeline stays when the point already exists.
    public static func toggleIntermediatePoint(objectID: UUID, localFrame: Int, isPresent: Bool) -> Mutation {
        Mutation { project in
            project.updateObject(objectID) { object in
                if isPresent {
                    object.animationTimeline?.removeKeyframe(frame: localFrame, durationFrame: object.durationFrame)
                } else {
                    if object.animationTimeline == nil {
                        object.animationTimeline = ObjectAnimationTimeline(durationFrame: object.durationFrame)
                    }
                    object.animationTimeline?.addIntermediatePoint(frame: localFrame, durationFrame: object.durationFrame)
                }
            }
        }
    }

    public static func moveIntermediatePoint(objectID: UUID, pointID: UUID, localFrame: Int) -> Mutation {
        changeObject(objectID) { object in
            object.animationTimeline?.moveKeyframe(id: pointID, to: localFrame, durationFrame: object.durationFrame)
        }
    }

    public static func deleteNearestIntermediatePoint(objectID: UUID, localFrame: Int) -> Mutation {
        changeObject(objectID) { object in
            guard let point = object.animationTimeline?.keyframes.dropFirst().dropLast().min(by: {
                abs($0.frame - localFrame) < abs($1.frame - localFrame)
            }) else { return }
            object.animationTimeline?.removeKeyframe(frame: point.frame, durationFrame: object.durationFrame)
        }
    }

    public static func removeTextPart(_ customizationID: UUID, in objectID: UUID) -> Mutation {
        changeObject(objectID) { $0.removeTextPartCustomization(customizationID) }
    }

    public static func spaceResolution(_ id: UUID, width: Int, height: Int) -> Mutation {
        Mutation { project in
            spaceField(id).update(in: &project) {
                $0.width = width
                $0.height = height
            }
        }
    }

    private static func changeObject(_ id: UUID, _ change: @escaping (inout Object) -> Void) -> Mutation {
        Mutation { project in objectFieldAddress(id).update(in: &project, change) }
    }

    public static func objectAnimation(_ id: UUID) -> Field<ObjectAnimationTimeline?> {
        objectFieldAddress(id).member(\.animationTimeline)
    }

    public static func graphCalculationSettings(_ id: UUID) -> Field<GraphCalculation.Settings?> {
        objectFieldAddress(id).member(\.calculation)
    }

    public static func spatialAudioResponse(effectID: UUID, in objectID: UUID) -> Field<ImpulseResponseRef?> {
        effectAddress(effectID, in: objectID).field(get: {
            guard case let .audio(effect) = $0, case let .spatial(settings) = effect.settings else { return nil }
            return .some(settings.response)
        }, set: { target, response in
            guard case var .audio(effect) = target, case var .spatial(settings) = effect.settings else { return }
            settings.response = response
            effect.settings = .spatial(settings)
            target = .audio(effect)
        })
    }

    public static func objectSoundEffectPrompt(_ id: UUID) -> Field<String> {
        objectFieldAddress(id).field(get: { $0.soundEffect?.prompt }, set: { $0.soundEffect?.prompt = $1 })
    }

    public static func objectMediaMuted(_ id: UUID) -> Field<Bool> { objectFieldAddress(id).member(\.mediaParamsValue.isMuted) }
    public static func objectHidden(_ id: UUID) -> Field<Bool> { objectFieldAddress(id).member(\.isHidden) }
    public static func objectSpaceTailMode(_ id: UUID) -> Field<MediaTailMode> {
        objectFieldAddress(id).field(get: { $0.spacePlayback?.tailMode ?? .holdLastFrame }, set: {
            var playback = $0.spacePlayback ?? SpacePlayback()
            playback.tailMode = $1
            $0.spacePlayback = playback
        })
    }

    public typealias TextBreakUpdate =
        (TextContextualBreakProfile?, String, String, TextUTF16Range, String) -> TextContextualBreakProfile?

    public static func objectTextContent(_ id: UUID, updatingBreaks: @escaping TextBreakUpdate) -> Field<String> {
        objectFieldAddress(id).field(get: { $0.text?.content }, set: { object, content in
            guard let range = object.text?.fullRange else { return }
            replaceText(in: &object, range: range, with: content, updatingBreaks: updatingBreaks)
        })
    }

    /// Replaces `range` (normalized to the text's characters) in each text whose content is `matchingContent`;
    /// other texts of `ids` are skipped. Fails, changing nothing, unless every id is an object. The source
    /// file of `primaryID` follows the replacement when given.
    public static func replaceTextCharacters(
        _ ids: [UUID], primaryID: UUID, range: TextUTF16Range, replacement: String, matchingContent: String,
        sourceFile: (bookmark: Data, isTimed: Bool)? = nil, updatingBreaks: @escaping TextBreakUpdate
    ) -> Mutation {
        Mutation { project in
            ids.allSatisfy { id in
                objectFieldAddress(id).update(in: &project) { object in
                    guard object.kind == .text, let text = object.text, text.content == matchingContent else { return }
                    replaceText(in: &object, range: text.normalizedSelection(range), with: replacement,
                                updatingBreaks: updatingBreaks)
                    if id == primaryID, let sourceFile {
                        object.text?.sourceFileBookmark = sourceFile.bookmark
                        object.text?.isTimedSubtitle = sourceFile.isTimed
                    }
                }
            }
        }
    }

    /// The character edit of typing, then the contextual break profile of the new content.
    private static func replaceText(in object: inout Object, range: TextUTF16Range, with replacement: String,
                                    updatingBreaks: TextBreakUpdate) {
        guard let original = object.text else { return }
        object.replaceTextCharacters(in: range, with: replacement)
        guard var text = object.text else { return }
        text.contextualBreakProfile = text.spans.contains(where: { $0.style.usesContextualWrapping })
            ? updatingBreaks(original.contextualBreakProfile, original.content, text.content, range, replacement) : nil
        object.text = text
    }

    /// Makes the ends of `range` span boundaries, without changing any style, in each text of `ids` whose
    /// content is `matchingContent`; an empty range covers the whole text. Other ids are skipped.
    public static func splitTextStyleSpans(_ ids: [UUID], range: TextUTF16Range, matchingContent: String) -> Mutation {
        Mutation { project in
            ids.allSatisfy { id in
                guard let current = Self.text(in: id).value(in: project), current.content == matchingContent else { return true }
                let selected = range.length == 0 ? current.fullRange : current.normalizedSelection(range)
                return project.updateObject(id) { $0.updateTextStyles(in: selected, mergeAdjacent: false) { _ in } }
            }
        }
    }

    /// Stores the contextual break profile of each text object in `profiles`. Fails unless every id is an object.
    public static func setTextContextualBreakProfiles(_ profiles: [UUID: TextContextualBreakProfile]) -> Mutation {
        Mutation { project in
            profiles.allSatisfy { id, profile in
                project.updateObject(id) { $0.text?.contextualBreakProfile = profile }
            }
        }
    }

    public static func editTextStyle(_ id: UUID, range: TextUTF16Range, matchingContent: String? = nil,
        breakProfile: ((TextSpec) -> TextContextualBreakProfile?)? = nil,
        _ change: @escaping (inout TextSpanStyle) -> Void
    ) -> Mutation {
        changeObject(id) { object in
            guard let text = object.text else { return }
            let selected: TextUTF16Range
            if let matchingContent {
                guard text.content == matchingContent else { return }
                selected = range.length == 0 ? text.fullRange : text.normalizedSelection(range)
            } else {
                selected = range
            }
            object.updateTextStyles(in: selected, change)
            if let breakProfile, var text = object.text {
                text.contextualBreakProfile = breakProfile(text)
                object.text = text
            }
        }
    }

    /// Switches line height between automatic and manual. Turning automatic off keeps the current
    /// look: `resolvedText` supplies the resolved metrics the manual value is taken from.
    public static func setTextAutomaticLineHeight(_ enabled: Bool, range: TextUTF16Range, resolvedText: TextSpec,
                                                  in id: UUID) -> Mutation {
        changeObject(id) { $0.setTextAutomaticLineHeight(enabled, range: range, resolvedText: resolvedText) }
    }

    /// Sets the wrap mode. Extents that become manual start from `automaticInline` and `automaticBlock`,
    /// the current laid-out dimensions; `breakProfile` renews the contextual break profile afterwards.
    public static func setTextWrapMode(_ mode: TextWrapMode, range: TextUTF16Range,
                                       automaticInline: Double, automaticBlock: Double,
                                       breakProfile: @escaping (TextSpec) -> TextContextualBreakProfile?,
                                       in id: UUID) -> Mutation {
        changeObject(id) { object in
            object.setTextWrapMode(mode, range: range, automaticInline: automaticInline, automaticBlock: automaticBlock)
            if var text = object.text {
                text.contextualBreakProfile = breakProfile(text)
                object.text = text
            }
        }
    }

    /// Applies an installed font preset to `range`. `axisBounds` is the read-only range of each numeric
    /// axis of the font; axes missing from it are dropped and the others clamped.
    public static func applyTextFontPreset(_ reference: TextFontReference, axisValues: [UInt32: Double],
                                           axisBounds: [UInt32: ClosedRange<Double>], range: TextUTF16Range,
                                           updatesAnimation: Bool, in id: UUID) -> Mutation {
        changeObject(id) {
            $0.applyTextFontPreset(reference, axisValues: axisValues, axisBounds: axisBounds,
                                   range: range, updatesAnimation: updatesAnimation)
        }
    }

    /// Replaces the font of one span, with its axis values when given.
    public static func replaceTextSpanFont(_ spanID: UUID, with reference: TextFontReference,
                                           variationAxes: [UInt32: Double]?,
                                           axisBounds: [UInt32: ClosedRange<Double>], in id: UUID) -> Mutation {
        changeObject(id) { object in
            guard let span = object.text?.spans.first(where: { $0.id == spanID }) else { return }
            object.replaceTextFont(range: span.range, with: reference, axisBounds: axisBounds)
            if let variationAxes {
                object.updateTextStyles(in: span.range) { $0.variationAxes = variationAxes }
            }
        }
    }

    public static func convertPositionCenter(_ unit: RadialBlurCenterUnit, effectID: UUID,
                                             objectID: UUID, size: CGSize) -> Mutation {
        changeObject(objectID) { $0.convertPositionCenterUnit(unit, effectID: effectID, boundarySize: size) }
    }

    public static func convertPlacementAnchor(_ unit: RadialBlurCenterUnit, effectID: UUID,
                                               objectID: UUID, boundary: SpatialObjectBoundary) -> Mutation {
        changeObject(objectID) { $0.convertPlacementAnchorUnit(unit, effectID: effectID, boundary: boundary) }
    }

    public static func convertGradientUnit(_ unit: FillGradientUnit, target: AnimatedColorTarget,
                                           objectID: UUID, bounds: CGSize) -> Mutation {
        changeObject(objectID) { $0.convertGradientUnit(unit, target: target, objectBounds: bounds) }
    }

    public static func removeGradientStop(_ stopID: UUID, target: AnimatedColorTarget, objectID: UUID) -> Mutation {
        changeObject(objectID) { $0.removeGradientStop(target: target, stopID: stopID) }
    }

    public static func selectAnimatedColorModel(_ model: AnimatedColorModel, target: AnimatedColorTarget,
                                                 in objectID: UUID) -> Mutation {
        changeObject(objectID) { object in
            guard object.baseColor(for: target) != nil else { return }
            object.selectAnimatedColorModel(model, for: target)
        }
    }

    public static func insertEffectTransfer(_ transfer: EffectTransfer, at index: Int, into objectID: UUID,
                                            scope: EffectScope, project: inout Project) -> [UUID] {
        var inserted: [UUID] = []
        guard objectFieldAddress(objectID).update(in: &project, {
            inserted = $0.insertEffectTransfer(transfer, at: index, scope: scope)
        }) else { return [] }
        return inserted
    }

    /// Where an insertion after `insertionAfterEffectID` lands in `scope`; the end without one.
    /// Nil when that effect is not in the scope.
    public static func effectInsertionIndex(in object: Object, after insertionAfterEffectID: UUID?,
                                            scope: EffectScope) -> Int? {
        let effects = object[effects: scope]
        if let insertionAfterEffectID {
            return effects.firstIndex(where: { $0.id == insertionAfterEffectID }).map { $0 + 1 }
        }
        return effects.count
    }

    /// The validated outcome of inserting an effect transfer. Only `insertEffects` creates one.
    public struct EffectInsertionResult {
        /// The freshly allocated effect IDs, keyed by the object that received them.
        public let insertedIDs: [UUID: [UUID]]
        public let edit: Edit
        public var project: Project { edit.project }

        fileprivate init(insertedIDs: [UUID: [UUID]], edit: Edit) {
            self.insertedIDs = insertedIDs
            self.edit = edit
        }
    }

    /// Inserts the transfer into each target of `scope`. Where the primary inserts after an effect,
    /// the others insert after the effect at its position. `prepare` reads the target as it stands
    /// and the resolved index, and returns the transfer to insert or nil to skip that target.
    /// Returns nil when nothing was inserted.
    public static func insertEffects(_ transfer: EffectTransfer, targetObjectIDs: [UUID], primaryObjectID: UUID?,
                                     insertionAfterEffectID: UUID?, scope: EffectScope, in project: Project,
                                     prepare: (Object, Int, EffectTransfer) throws -> EffectTransfer?
    ) throws -> EffectInsertionResult? {
        let insertionAfter = primaryObjectID.flatMap { primary in
            insertionAfterEffectID.flatMap {
                correspondingEffects(of: [$0], in: primary, among: targetObjectIDs, in: project)
            }
        }
        var candidate = project
        var insertedByObject: [UUID: [UUID]] = [:]
        for targetID in targetObjectIDs {
            let after = insertionAfter?[targetID]?.first
                ?? (targetID == primaryObjectID ? insertionAfterEffectID : nil)
            guard let target = object(targetID).value(in: candidate),
                  let index = effectInsertionIndex(in: target, after: after, scope: scope),
                  let prepared = try prepare(target, index, transfer) else { continue }
            let inserted = insertEffectTransfer(prepared, at: index, into: targetID, scope: scope, project: &candidate)
            if !inserted.isEmpty { insertedByObject[targetID] = inserted }
        }
        guard !insertedByObject.isEmpty else { return nil }
        return EffectInsertionResult(insertedIDs: insertedByObject, edit: try Edit(original: project, candidate: candidate))
    }

    /// Removes the top-level objects with these IDs. Fails unless every ID names an object.
    public static func removeObjects(_ ids: [UUID]) -> Mutation {
        Mutation { removeObjects(ids, from: &$0) }
    }

    /// Adds the object to the row its start time and `layerID` or `layerNumber` select.
    public static func insertObject(_ object: Object, in spaceID: UUID, layerID: UUID?,
                                    layerNumber: Int? = nil) -> Mutation {
        Mutation { insertObject(object, in: spaceID, layerID: layerID, layerNumber: layerNumber, project: &$0) }
    }

    public enum LayerChange {
        case name(String), opacity(Double), volume(Double)
        case hidden(Bool), muted(Bool), toggleVisibility, toggleMute
        case sort(MagicLayer.Sort), color(OKLCHColor), gap(Int)
        case filenameIdentifier(String?), matchVoiceLayerName(Bool)
        case assignMagicFolder(name: String, bookmark: Data)

        fileprivate func apply(to layer: inout Layer) {
            switch self {
            case let .name(value): layer.name = value
            case let .opacity(value): layer.opacityPercent = value
            case let .volume(value): layer.volumePercent = value
            case let .hidden(value): layer.isHidden = value
            case let .muted(value): layer.isMuted = value
            case .toggleVisibility: layer.isHidden.toggle()
            case .toggleMute: layer.isMuted.toggle()
            case let .sort(value): layer.magic?.sort = value
            case let .color(value):
                if layer.voice != nil { layer.voice?.color = value } else { layer.magic?.color = value }
            case let .gap(value):
                if layer.voice != nil { layer.voice?.defaultGap = value } else { layer.magic?.defaultGap = value }
            case let .filenameIdentifier(value): layer.voice?.filenameIdentifier = value
            case let .matchVoiceLayerName(matches): layer.voice?.filenameIdentifier = matches ? nil : layer.name
            case let .assignMagicFolder(name, bookmark):
                layer.name = name
                if let color = layer.magic?.color { layer.magic = MagicLayer(folderBookmark: bookmark, color: color) }
            }
        }
    }

    public static func editLayer(_ id: UUID, in spaceID: UUID, changes: [LayerChange]) -> Mutation {
        let target = layerField(id, in: spaceID)
        let timeline = spaceField(spaceID).member(\.timeline)
        return Mutation { project in
            guard let before = target.value(in: project),
                  target.update(in: &project, { layer in changes.forEach { $0.apply(to: &layer) } }),
                  let after = target.value(in: project) else { return false }
            if let parent = after.magicParentID,
               before.magic?.defaultGap != after.magic?.defaultGap || before.voice?.defaultGap != after.voice?.defaultGap
                || before.magic?.color != after.magic?.color || before.voice?.color != after.voice?.color {
                return timeline.update(in: &project) { $0.layoutMagicLayer(parent) }
            }
            return true
        }
    }

    public static func editLayer(number: Int, in spaceID: UUID, changes: [LayerChange]) -> Mutation {
        Mutation { project in
            guard number > 0 else { return false }
            return spaceField(spaceID).member(\.timeline.layers).update(in: &project) { layers in
                while layers.count < number { layers.append(Layer()) }
                changes.forEach { $0.apply(to: &layers[number - 1]) }
            }
        }
    }

    public static func insertLayer(_ layer: Layer, in spaceID: UUID) -> Mutation {
        Mutation { project in
            spaceField(spaceID).member(\.timeline.layers).update(in: &project) { $0.append(layer) }
        }
    }

    public static func moveLayer(_ id: UUID, in spaceID: UUID, toNumber number: Int) -> Mutation {
        Mutation { project in
            let field = spaceField(spaceID).member(\.timeline.layers)
            guard let from = field.value(in: project)?.firstIndex(where: { $0.id == id }) else { return false }
            return field.update(in: &project) { layers in
                let target = max(1, number) - 1
                while layers.count <= target { layers.append(Layer()) }
                let layer = layers.remove(at: from)
                layers.insert(layer, at: min(target, layers.count))
            }
        }
    }

    public static func removeLayer(_ id: UUID, in spaceID: UUID) -> Mutation {
        Mutation { project in
            guard layerField(id, in: spaceID).value(in: project) != nil else { return false }
            return spaceField(spaceID).member(\.timeline.layers).update(in: &project) { layers in
                let removed = Set(layers.filter { $0.id == id || $0.voice?.parentID == id }.map(\.id))
                layers.removeAll { removed.contains($0.id) }
                for layer in layers.indices {
                    for object in layers[layer].objects.indices {
                        layers[layer].objects[object].mapEnclosureLayers { removed.contains($0) ? nil : $0 }
                    }
                }
            }
        }
    }

    /// Reads the value a port has at a time, from the caller's live evaluation. A failure ends the edit.
    public typealias GraphValueResolver = (GraphPort, Double) throws -> GraphValue?

    /// The validated project with the link arriving at `destination` replaced, or without it for a nil
    /// `source`. An empty variable at either end takes its value through `valueAt`. Nil when nothing
    /// changes or the link is not allowed; an error of `valueAt` is thrown.
    public static func setGraphSource(_ source: GraphPort?, of destination: GraphPort, in spaceID: UUID,
                                      project: Project, valueAt: @escaping GraphValueResolver) throws -> Project? {
        try prepareGraphSource(source, of: destination, in: spaceID, project: project, valueAt: valueAt)?.project
    }

    public static func prepareGraphSource(_ source: GraphPort?, of destination: GraphPort, in spaceID: UUID,
                                          project: Project, valueAt: @escaping GraphValueResolver) throws -> Edit? {
        var failure: Error?
        let edited = try prepareEdit(project) { candidate in
            guard spaceField(spaceID).value(in: candidate) != nil else { return false }
            let accepted: Bool
            if let source {
                accepted = candidate.connectGraph(source, to: destination, in: spaceID, valueAt: { port, time in
                    do { return try valueAt(port, time) } catch { failure = failure ?? error; return nil }
                })
            } else {
                accepted = candidate.setGraphSource(nil, of: destination, in: spaceID)
            }
            return accepted && failure == nil && candidate != project
        }
        if let failure { throw failure }
        return edited
    }

    /// The validated outcome of making a variable. Only `makeVariable` creates one.
    public struct VariableResult {
        public let edit: Edit
        public var project: Project { edit.project }
        public let variableID: UUID

        fileprivate init(edit: Edit, variableID: UUID) {
            self.edit = edit
            self.variableID = variableID
        }
    }

    /// Makes a variable from an object's field in the space: the variable has the field's value and
    /// keyframes over the object's time, is placed like a new object, and the field reads it by a link.
    /// Nil, changing nothing, when the space or the field's object is missing, the field has no value, or it
    /// is already linked (a variable of its own value would change what it shows).
    public static func makeVariable(from field: GraphPort, in spaceID: UUID, name: String,
                                    project: Project) throws -> VariableResult? {
        guard let space = spaceField(spaceID).value(in: project),
              space.graph.source(of: field) == nil,
              let source = space.timeline.find(field.owner),
              let variable = Object.variable(from: source, field: field.key, name: name) else { return nil }
        // The common insertion of an object, then the link, as one edit.
        guard let edited = try prepareEdit(project, { candidate in
            insertObject(variable, in: spaceID, layerID: nil, project: &candidate)
                && candidate.setGraphSource(GraphPort(owner: variable.id, key: GraphFieldKey.variableValue),
                                            of: field, in: spaceID)
        }) else { return nil }
        return VariableResult(edit: edited, variableID: variable.id)
    }

    /// Existence, port types, one input link and cycles have one validation point.
    private static func editGraph(in spaceID: UUID, _ body: @escaping (inout SpaceGraph) -> Void) -> Mutation {
        Mutation { project in
            guard let space = spaceField(spaceID).value(in: project) else { return false }
            var graph = space.graph
            body(&graph)
            do { try graph.validate(in: space.timeline, spaceID: spaceID) } catch { return false }
            guard graph != space.graph else { return false }
            return spaceField(spaceID).member(\.graph).update(in: &project) { $0 = graph }
        }
    }

    public static func removeTimelineGap(_ gap: Range<Int>, in spaceID: UUID) -> Mutation {
        Mutation { project in spaceField(spaceID).member(\.timeline).update(in: &project) { $0.removeGap(gap) } }
    }

    /// Assigns media to one object: the media, the tachie options of a PSD/PSB file, the initial media
    /// parameters of audio and video when absent, and a shortened length when given.
    public static func assignMedia(_ media: MediaRef, to id: UUID, isTachie: Bool, shortenedDuration: Int?) -> Mutation {
        changeObject(id) { object in
            object.media = media
            object.tachie = isTachie ? TachiePlayback() : nil
            if (media.kind == .video || media.kind == .audio) && object.mediaParams == nil {
                object.mediaParams = MediaParams()
            }
            if let shortenedDuration { object.setDurationFrame(shortenedDuration) }
        }
    }

    /// Moves existing objects of the space to their rows and timing. Fails, changing nothing, unless every id
    /// is a distinct object of the space, every row is a representable row (rows beyond the last are added),
    /// and every time is one an object can have: it starts at frame 0 or later, lasts a frame or more,
    /// and ends within `Int`.
    public static func placeObjects(_ timings: [TimelineObjectTiming], in spaceID: UUID) -> Mutation {
        Mutation { project in
            let field = spaceField(spaceID).member(\.timeline)
            guard let timeline = field.value(in: project), validObjectTimings(timings, in: timeline) else { return false }
            return field.update(in: &project) { $0.place(timings) }
        }
    }

    static func validObjectTimings(_ timings: [TimelineObjectTiming], in timeline: Timeline) -> Bool {
        guard !timings.isEmpty else { return false }
        var durations: [UUID: Int] = [:]
        for layer in timeline.layers {
            for object in layer.objects where durations[object.id] == nil { durations[object.id] = object.durationFrame }
        }
        var seen: Set<UUID> = []
        return timings.allSatisfy { timing in
            guard seen.insert(timing.id).inserted,
                  timing.layerIndex >= 0, timing.layerIndex < Int.max, timing.startFrame >= 0,
                  timing.durationFrame.map({ $0 >= 1 }) ?? true,
                  timing.sourceOffsetSeconds?.isFinite ?? true,
                  let existing = durations[timing.id] else { return false }
            return !timing.startFrame.addingReportingOverflow(timing.durationFrame ?? existing).overflow
        }
    }

    /// The length of objects placed one after another from `frame`, or nil when a length is below a frame
    /// or their end does not fit in `Int`.
    public static func sequentialDuration(of objects: [Object], from frame: Int) -> Int? {
        var duration = 0
        for object in objects {
            guard object.durationFrame >= 1 else { return nil }
            let (total, overflow) = duration.addingReportingOverflow(object.durationFrame)
            guard !overflow else { return nil }
            duration = total
        }
        return frame <= Int.max - duration ? duration : nil
    }

    /// Places objects one after another at the first row that holds them, from `frame` or the row's free time.
    public static func insertObjects(_ objects: [Object], in spaceID: UUID, from frame: Int, layerID: UUID?) -> Mutation {
        Mutation { project in
            guard !objects.isEmpty, frame >= 0, Set(objects.map(\.id)).count == objects.count,
                  objects.allSatisfy({ project.findObject($0.id) == nil }),
                  let duration = sequentialDuration(of: objects, from: frame),
                  let layers = spaceField(spaceID).member(\.timeline.layers).value(in: project),
                  layerID.map({ id in layers.contains { $0.id == id } }) ?? true else { return false }
            return spaceField(spaceID).member(\.timeline).update(in: &project) { timeline in
                let placement = placementForNewObject(in: &timeline.layers, duration: duration,
                                                      preferredStart: frame, requestedLayerID: layerID)
                var cursor = placement.startFrame
                var placed = objects
                for index in placed.indices {
                    placed[index].startFrame = cursor
                    cursor = placed[index].endFrame
                }
                timeline.layers[placement.layerIndex].objects.append(contentsOf: placed)
            }
        }
    }

    /// A drag of one effect's manipulation values; only existing points and fields change.
    public static func editManipulation(objectID: UUID, effectID: UUID, keyframeID: UUID?,
                                        values: [WalavideoManipulationComponent: Double]) -> Mutation {
        changeObject(objectID) { $0.editManipulation(effectID: effectID, keyframeID: keyframeID, values: values) }
    }

    /// Sets only the length of the object. Its animation points keep their frames.
    public static func trimObject(_ id: UUID, duration: Int) -> Mutation {
        changeObject(id) { $0.durationFrame = max(1, duration) }
    }

    /// Moves one direct object of the space to a row and start. A collision at the row moves the start to the
    /// nearest free time. Fails, changing nothing, when the object, the row or a change is missing, or when the
    /// source or target row belongs to a folder (a folder row or a voice row).
    public static func moveDirectObject(_ id: UUID, in spaceID: UUID, startFrame: Int, targetLayerIndex: Int) -> Mutation {
        Mutation { project in
            guard let layers = spaceField(spaceID).value(in: project)?.timeline.layers,
                  let sourceIndex = layers.firstIndex(where: { $0.objects.contains { $0.id == id } }),
                  layers.indices.contains(targetLayerIndex),
                  layers[sourceIndex].magicParentID == nil,
                  layers[targetLayerIndex].magicParentID == nil else { return false }
            var changed = false
            return spaceField(spaceID).update(in: &project) { space in
                let before = space.timeline.layers
                moveDirectObject(id: id, startFrame: startFrame, sourceIndex: sourceIndex,
                                 targetIndex: targetLayerIndex, layers: &space.timeline.layers)
                changed = space.timeline.layers != before
            } && changed
        }
    }

    private static func moveDirectObject(id: UUID, startFrame: Int, sourceIndex: Int, targetIndex: Int,
                                         layers: inout [Layer]) {
        guard layers.indices.contains(sourceIndex), layers.indices.contains(targetIndex),
              let objectIndex = layers[sourceIndex].objects.firstIndex(where: { $0.id == id })
        else { return }

        var object = layers[sourceIndex].objects[objectIndex]
        let duration = max(1, object.durationFrame)
        let preferred = TimelineMath.snapFrame(startFrame)
        let resolved = layers[targetIndex].dragResolvedStart(
            preferredStart: preferred,
            duration: duration,
            excluding: sourceIndex == targetIndex ? id : nil
        )
        object.startFrame = resolved
        object.durationFrame = duration

        if sourceIndex == targetIndex {
            layers[sourceIndex].objects[objectIndex] = object
        } else {
            layers[sourceIndex].objects.remove(at: objectIndex)
            layers[targetIndex].objects.append(object)
            layers[targetIndex].objects.sort { $0.startFrame < $1.startFrame }
        }
    }

    /// Uses the media as the sound of the object and records it as possible AI output. The length does not change.
    public static func selectSoundEffectTake(_ media: MediaRef, for objectID: UUID) -> Mutation {
        Mutation { project in
            guard project.findObject(objectID)?.kind == .soundEffect, media.kind == .audio,
                  objectMedia(objectID).update(in: &project, { $0 = media }) else { return false }
            project.assertionGraph.recordPossibleAIOutput(for: .media(media.token))
            return true
        }
    }

    public static func exportOutputDirectory(bookmark: Data, displayPath: String) -> Mutation {
        Mutation { project in
            exportSettings.update(in: &project) {
                $0.outputDirectoryBookmark = bookmark
                $0.outputDirectoryDisplayPath = displayPath
            }
        }
    }

    public static func soundEffectDirectory(bookmark: Data) -> Mutation {
        Mutation { project in soundEffectDirectoryBookmark.update(in: &project) { $0 = bookmark } }
    }

    /// Replaces the project settings. A new frame rate keeps the seconds of every object and animation point.
    public static func projectSettings(_ settings: VideoSettings, audioOutput: ProjectAudioOutput,
                                       exportSettings: ExportSettings, rootSpaceID: UUID,
                                       soundEffectDirectoryBookmark: Data?) -> Mutation {
        Mutation { project in
            guard settings.frameRate.isFinite else { return false }
            let oldRate = max(1, project.settings.frameRate)
            let newRate = max(1, settings.frameRate)
            if oldRate != newRate {
                func rescale(_ object: inout Object) {
                    object.startFrame = Int((Double(object.startFrame) / oldRate * newRate).rounded())
                    object.durationFrame = max(1, Int((Double(object.durationFrame) / oldRate * newRate).rounded()))
                    if var timeline = object.animationTimeline {
                        for index in timeline.keyframes.indices {
                            timeline.keyframes[index].frame = Int(
                                (Double(timeline.keyframes[index].frame) / oldRate * newRate).rounded()
                            )
                        }
                        timeline.normalize(
                            durationFrame: object.durationFrame
                        )
                        // 通常のフレームレート変更では、順序を保ちながら最低1フレーム間隔へ解決する。
                        if timeline.keyframes.count <= object.durationFrame + 1 {
                            for index in 1..<(timeline.keyframes.count - 1) {
                                timeline.keyframes[index].frame = max(
                                    timeline.keyframes[index].frame,
                                    timeline.keyframes[index - 1].frame + 1
                                )
                            }
                            if timeline.keyframes.count > 2 {
                                for index in stride(from: timeline.keyframes.count - 2, through: 1, by: -1) {
                                    timeline.keyframes[index].frame = min(
                                        timeline.keyframes[index].frame,
                                        timeline.keyframes[index + 1].frame - 1
                                    )
                                }
                            }
                        }
                        object.animationTimeline = timeline
                    }

                }
                for spaceIndex in project.spaces.indices {
                    for layerIndex in project.spaces[spaceIndex].timeline.layers.indices {
                        for objectIndex in project.spaces[spaceIndex].timeline.layers[layerIndex].objects.indices {
                            rescale(&project.spaces[spaceIndex].timeline.layers[layerIndex].objects[objectIndex])
                        }
                    }
                }
            }
            project.settings = settings
            project.audioOutput = audioOutput
            project.exportSettings = exportSettings.normalized(dynamicRange: settings.dynamicRange)
            project.rootSpaceID = rootSpaceID
            if let soundEffectDirectoryBookmark { project.soundEffectDirectoryBookmark = soundEffectDirectoryBookmark }
            return true
        }
    }

    public static func insertVoiceLayer(_ layer: Layer, parentID: UUID, in spaceID: UUID) -> Mutation {
        Mutation { project in
            let timeline = spaceField(spaceID).member(\.timeline)
            guard let layers = timeline.value(in: project)?.layers,
                  layers.contains(where: { $0.id == parentID && $0.magic != nil }),
                  let insertion = layers.lastIndex(where: { $0.magicParentID == parentID }) else { return false }
            return timeline.update(in: &project) {
                $0.layers.insert(layer, at: insertion + 1)
                $0.layoutMagicLayer(parentID)
            }
        }
    }

    public static func removeVoiceLayers(_ ids: Set<UUID>, in spaceID: UUID) -> Mutation {
        Mutation { project in
            let field = spaceField(spaceID).member(\.timeline)
            guard field.value(in: project)?.canRemoveVoiceLayers(ids) == true else { return false }
            return field.update(in: &project) { timeline in
                let removed = timeline.layers.filter { ids.contains($0.id) }
                let parents = Set(removed.compactMap(\.voice?.parentID))
                timeline.layers.removeAll { ids.contains($0.id) }
                for layer in timeline.layers.indices {
                    for object in timeline.layers[layer].objects.indices {
                        timeline.layers[layer].objects[object].mapEnclosureLayers { ids.contains($0) ? nil : $0 }
                    }
                }
                for parent in parents {
                    if let row = timeline.layers.firstIndex(where: { $0.id == parent }) {
                        timeline.layers[row].objects += removed.filter { $0.voice?.parentID == parent }.flatMap(\.objects)
                    }
                    timeline.layoutMagicLayer(parent)
                }
            }
        }
    }

    public static func moveVoiceLayers(parentID: UUID, from: IndexSet, to: Int, in spaceID: UUID) -> Mutation {
        Mutation { project in
            let field = spaceField(spaceID).member(\.timeline.layers)
            guard let layers = field.value(in: project) else { return false }
            let indices = layers.indices.filter { layers[$0].voice?.parentID == parentID }
            guard from.allSatisfy(indices.indices.contains), (0...indices.count).contains(to) else { return false }
            let existing = indices.map { layers[$0] }
            let moved = from.map { existing[$0] }
            var kept = existing.indices.filter { !from.contains($0) }.map { existing[$0] }
            kept.insert(contentsOf: moved, at: to - from.count(in: 0..<to))
            return field.update(in: &project) { layers in
                for (index, voice) in zip(indices, kept) { layers[index] = voice }
            }
        }
    }

    static func spaceField(_ id: UUID) -> Field<Space> {
        Field<Space>(read: { $0.spaces.first { $0.id == id } }, edit: { project, body in
            guard let index = project.spaces.firstIndex(where: { $0.id == id }) else { return false }
            body(&project.spaces[index])
            return true
        })
    }

    public static func space(containingObject id: UUID, in project: Project) -> Space? {
        project.spaces.first { $0.timeline.find(id) != nil }
    }

    public static func space(containingGraphOwner id: UUID, in project: Project) -> Space? {
        project.spaces.first { $0.id == id || $0.timeline.find(id) != nil }
    }

    public static func canReferenceRenderSource(_ reference: RenderSourceReference, fromObject id: UUID,
                                                in project: Project) -> Bool {
        guard let space = space(containingObject: id, in: project),
              let object = space.timeline.find(id),
              let layerID = space.timeline.layerID(containingObjectID: id) else { return false }
        // A control's edited stages are checked on the resulting composition by validatedProject.
        if object.kind == .groupControl { return project.renderSourceExists(reference) }
        return project.canReferenceRenderSource(reference, from: .layer(spaceID: space.id, layerID: layerID))
    }

    static func layerField(_ id: UUID, in spaceID: UUID) -> Field<Layer> {
        let timeline = Self.spaceField(spaceID).member(\.timeline)
        return Field<Layer>(read: { timeline.value(in: $0)?.findLayer(id) }, edit: { project, body in
            var found = false
            let accepted = timeline.update(in: &project) { found = $0.updateLayer(id, body) }
            return accepted && found
        })
    }

    public static func spaceBackground(_ id: UUID) -> Field<OKLCHColor> {
        spaceField(id).member(\.backgroundColor)
    }

    static func objectFieldAddress(_ id: UUID) -> Field<Object> {
        Field<Object>(read: { $0.findObject(id) }, edit: { project, body in
            guard let space = Self.space(containingObject: id, in: project) else { return false }
            return project.updateObject(id) { object in
                let oldBox = object.shape?.geometryBox ?? .null
                body(&object)
                object.keepLineInPlace(from: oldBox, projectSize: space.pixelSize)
            }
        })
    }

    public static func object(_ id: UUID, in spaceID: UUID, project: Project) -> Object? {
        spaceField(spaceID).value(in: project)?.timeline.find(id)
    }
}

public struct ObjectClipboardEntry: Codable {
    public var object: Object
    public var sourceLayerIndex: Int
    public var sourceLayerID: UUID

    public init(object: Object, sourceLayerIndex: Int, sourceLayerID: UUID) {
        self.object = object
        self.sourceLayerIndex = sourceLayerIndex
        self.sourceLayerID = sourceLayerID
    }
}

public struct ObjectClipboardPayload: Codable {
    public var sourceProjectID: UUID
    public var sourceSpaceID: UUID
    public var spaces: [Space]
    public var entries: [ObjectClipboardEntry]
    /// Links arriving at the copied objects. Pasting follows the copy rules of the graph.
    public var links: [GraphLink]
    /// コピーした対象に到達する来歴記録。
    public var assertionGraph: ProjectAssertionGraph?

    public init(sourceProjectID: UUID, sourceSpaceID: UUID, spaces: [Space], entries: [ObjectClipboardEntry],
                links: [GraphLink], assertionGraph: ProjectAssertionGraph?) {
        self.sourceProjectID = sourceProjectID
        self.sourceSpaceID = sourceSpaceID
        self.spaces = spaces
        self.entries = entries
        self.links = links
        self.assertionGraph = assertionGraph
    }
}

/// The validated outcome of pasting copied objects. Only `pasteObjects` creates one.
public struct ObjectPasteResult {
    public let edit: WalavideoAPI.Edit
    public var project: Project { edit.project }
    public let insertedIDs: [UUID]
    /// The copies of the dependency spaces' objects, whose media the caller may load.
    public let importedObjects: [Object]

    fileprivate init(edit: WalavideoAPI.Edit, insertedIDs: [UUID], importedObjects: [Object]) {
        self.edit = edit
        self.insertedIDs = insertedIDs
        self.importedObjects = importedObjects
    }
}

public extension WalavideoAPI {
    /// Pastes copied objects into one space from `frame`. Dependency spaces of another project are
    /// imported under new identifiers; objects keep references to placement targets only among the
    /// pasted objects when they come from another project or space. Nil, changing nothing, when the
    /// payload is empty or repeats an identifier.
    static func pasteObjects(_ payload: ObjectClipboardPayload, into spaceID: UUID, from frame: Int,
                             project: Project) throws -> ObjectPasteResult? {
        guard !payload.entries.isEmpty else { return nil }
        let imported = payload.sourceProjectID == project.id ? [] : payload.spaces
        let selected = payload.entries.map(\.object)
        let originals = imported.flatMap { $0.timeline.topLevelObjects }
        let originalLayers = imported.flatMap { $0.timeline.layers }
        // Selected objects and their dependency spaces are separate copy contexts. A layer
        // dependency can legitimately include the original selected object in its owning space.
        guard Set(imported.map(\.id)).count == imported.count,
              Set(originals.map(\.id)).count == originals.count,
              Set(selected.map(\.id)).count == selected.count,
              Set(originalLayers.map(\.id)).count == originalLayers.count else { return nil }
        let spaceIDs = Dictionary(uniqueKeysWithValues: imported.map { ($0.id, UUID()) })
        let layerIDs = Dictionary(uniqueKeysWithValues: originalLayers.map { ($0.id, UUID()) })
        func remap(_ original: Object) -> Object {
            var copy = original
            copy.remapSpaceReferences(spaceIDs, layerMapping: layerIDs)
            return copy
        }
        let copies = Object.duplicatedWithNewIdentifiers(originals).map(remap)
        let byID = Dictionary(uniqueKeysWithValues: zip(originals, copies).map { ($0.0.id, $0.1) })
        let duplicated = Object.duplicatedWithNewIdentifiers(selected).map(remap)
        var entries = zip(payload.entries, duplicated).map { source, object in
            ObjectClipboardEntry(object: object, sourceLayerIndex: source.sourceLayerIndex, sourceLayerID: source.sourceLayerID)
        }
        if payload.sourceProjectID != project.id || payload.sourceSpaceID != spaceID {
            let objectIDs = Set(entries.map { $0.object.id })
            let destinationLayerIDs = Set(spaceField(spaceID).value(in: project)?.timeline.layers.map(\.id) ?? [])
            for index in entries.indices {
                entries[index].object.mapPlacementTargets { objectIDs.contains($0) ? $0 : nil }
                entries[index].object.mapEnclosureLayers { destinationLayerIDs.contains($0) ? $0 : nil }
            }
        }
        let copiedSpaces = imported.map { space in
            let layers = space.timeline.layers.map { layer in
                guard let layerID = layerIDs[layer.id] else { preconditionFailure("Every copied layer has an ID mapping.") }
                return Layer(id: layerID, name: layer.name, isHidden: layer.isHidden, opacityPercent: layer.opacityPercent,
                      volumePercent: layer.volumePercent, isMuted: layer.isMuted,
                      objects: layer.objects.map {
                          guard let copy = byID[$0.id] else { preconditionFailure("Copied object must have an ID mapping.") }
                          return copy
                      })
            }
            let objects = space.timeline.topLevelObjects
            let map = GraphIdentifierMap(originals: objects, copies: objects.compactMap { byID[$0.id] }, spaces: spaceIDs, layers: layerIDs)
            guard let id = spaceIDs[space.id] else { preconditionFailure("Copied space must have an ID mapping.") }
            return Space(id: id, name: space.name, width: space.width, height: space.height,
                         backgroundColor: space.backgroundColor, memo: space.memo,
                         rightsWatermark: space.rightsWatermark,
                         aiWatermarkPlacement: space.aiWatermarkPlacement,
                         timeline: Timeline(layers: layers),
                         graph: space.graph.copied(map))
        }
        let copyMap = GraphIdentifierMap(originals: selected, copies: duplicated)
        var insertedIDs: [UUID] = []
        let edited = try prepareEdit(project) { candidate in
            candidate.spaces.append(contentsOf: copiedSpaces)
            guard spaceField(spaceID).update(in: &candidate, { space in
                insertedIDs = insertClipboardEntries(entries, preferredStart: frame, into: &space.timeline.layers)
                // Links from objects that are not in this space have no source here and are removed.
                space.graph.links += SpaceGraph(links: payload.links).links(forCopies: copyMap)
                space.graph.removeDetachedParts(in: space.timeline, spaceID: spaceID)
            }), !insertedIDs.isEmpty else { return false }

            if let assertionGraph = payload.assertionGraph {
                let objectIDRemap = Dictionary(uniqueKeysWithValues: zip(originals, copies).map { ($0.0.id, $0.1.id) })
                let selectedIDRemap = Dictionary(uniqueKeysWithValues: zip(selected, duplicated).map { ($0.0.id, $0.1.id) })
                candidate.assertionGraph.importMetadata(assertionGraph, remappingObjectIdentifiers: objectIDRemap)
                candidate.assertionGraph.importMetadata(assertionGraph, remappingObjectIdentifiers: selectedIDRemap)
                candidate.reconcileAssertionGraph()
            }
            return true
        }
        guard let edited else { return nil }
        return ObjectPasteResult(edit: edited, insertedIDs: insertedIDs, importedObjects: copies)
    }

    private static func insertClipboardEntries(_ entries: [ObjectClipboardEntry], preferredStart: Int,
                                               into layers: inout [Layer]) -> [UUID] {
        guard let earliestStart = entries.map(\.object.startFrame).min(),
              let minimumLayer = entries.map(\.sourceLayerIndex).min(),
              let maximumLayer = entries.map(\.sourceLayerIndex).max()
        else { return [] }
        // A decoded payload may hold any Int; every sum below must be representable.
        let (spanMinusOne, spanOverflow) = maximumLayer.subtractingReportingOverflow(minimumLayer)
        let (layerSpan, spanPlusOneOverflow) = spanMinusOne.addingReportingOverflow(1)
        guard !spanOverflow, !spanPlusOneOverflow else { return [] }
        var normalized: [ObjectClipboardEntry] = []
        for var entry in entries {
            let (offset, offsetOverflow) = entry.object.startFrame.subtractingReportingOverflow(earliestStart)
            let (start, startOverflow) = preferredStart.addingReportingOverflow(offset)
            guard !offsetOverflow, !startOverflow else { return [] }
            entry.object.startFrame = max(0, start)
            guard !entry.object.startFrame.addingReportingOverflow(max(1, entry.object.durationFrame)).overflow,
                  !entry.object.startFrame.addingReportingOverflow(entry.object.durationFrame).overflow else { return [] }
            entry.sourceLayerIndex -= minimumLayer
            normalized.append(entry)
        }

        func fits(at baseLayer: Int) -> Bool {
            guard baseLayer >= 0 else { return false }
            for entry in normalized {
                let (target, overflow) = baseLayer.addingReportingOverflow(entry.sourceLayerIndex)
                guard !overflow else { return false }
                // A folder's rows hold only its files, so pasted objects go elsewhere.
                guard target >= layers.count
                        || layers[target].magicParentID == nil && !layers[target].hasTimeOverlap(
                            start: entry.object.startFrame,
                            duration: entry.object.durationFrame
                        ) else { return false }
            }
            return true
        }

        let preferredBase = max(0, minimumLayer)
        var candidates = [preferredBase]
        candidates.append(contentsOf: (0...layers.count).filter { $0 != preferredBase })
        let baseLayer = candidates.first(where: fits(at:)) ?? layers.count
        let (requiredCount, countOverflow) = baseLayer.addingReportingOverflow(layerSpan)
        guard !countOverflow else { return [] }
        while layers.count < requiredCount {
            layers.append(Layer())
        }

        var insertedIDs: [UUID] = []
        for entry in normalized {
            let target = baseLayer + entry.sourceLayerIndex
            let object = entry.object
            layers[target].objects.append(object)
            layers[target].objects.sort {
                if $0.startFrame != $1.startFrame { return $0.startFrame < $1.startFrame }
                return $0.id.uuidString < $1.id.uuidString
            }
            insertedIDs.append(object.id)
        }
        return insertedIDs
    }

    /// Removes objects through the timeline so references to placement targets are cleared.
    static func removeObjects(_ ids: [UUID], from project: inout Project) -> Bool {
        guard !ids.isEmpty, ids.allSatisfy({ project.findObject($0) != nil }) else { return false }
        let spaces = project.spaces.filter { space in ids.contains { space.timeline.find($0) != nil } }
        for space in spaces {
            Self.spaceField(space.id).member(\.timeline).update(in: &project) { timeline in
                for id in ids { timeline.removeTopLevelContaining(id) }
            }
        }
        return true
    }

    static func removeEffects(_ ids: Set<UUID>, from objectID: UUID, in project: inout Project) -> Bool {
        let object = Self.objectFieldAddress(objectID)
        guard let value = object.value(in: project), !ids.isEmpty,
              ids.isSubset(of: Set(value.allEffects.map(\.id))) else { return false }
        return object.update(in: &project) { $0.removeEffects(ids: ids) }
    }

    /// Removes the effects at the primary's positions from the primary and the objects shown with it.
    static func removeEffects(_ ids: Set<UUID>, from objectID: UUID, alongside targetIDs: [UUID]) -> Mutation {
        Mutation { project in
            guard let byObject = correspondingEffects(of: ids, in: objectID, among: targetIDs, in: project) else { return false }
            return byObject.allSatisfy { removeEffects($0.value, from: $0.key, in: &project) }
        }
    }

    /// Moves the effects at the primary's positions in the primary and the objects shown with it.
    static func moveEffects(_ ids: Set<UUID>, in objectID: UUID, alongside targetIDs: [UUID],
                            to index: Int, scope: EffectScope) -> Mutation {
        Mutation { project in
            guard let byObject = correspondingEffects(of: ids, in: objectID, among: targetIDs, in: project) else { return false }
            return byObject.allSatisfy { moveEffects($0.value, in: $0.key, to: index, scope: scope, project: &project) }
        }
    }

    static func moveEffects(_ ids: Set<UUID>, in objectID: UUID, to index: Int,
                            scope: EffectScope, project: inout Project) -> Bool {
        let object = Self.objectFieldAddress(objectID)
        guard let effects = object.value(in: project)?[effects: scope], !ids.isEmpty,
              (0...effects.count).contains(index), ids.isSubset(of: Set(effects.map(\.id))) else { return false }
        return object.update(in: &project) { $0.moveEffects(ids: ids, to: index, scope: scope) }
    }

    /// Whether every target lists the same effect types in the same order as the primary in
    /// `scope`. Only then do their effects correspond by position.
    static func effectListsCorrespond(primary primaryID: UUID, among targetIDs: [UUID],
                                      scope: EffectScope = .image, in project: Project) -> Bool {
        guard let primary = project.findObject(primaryID) else { return false }
        let types = primary[effects: scope].map(\.typeID)
        return targetIDs.allSatisfy { project.findObject($0)?[effects: scope].map(\.typeID) == types }
    }

    /// The effects of every target that stand where the primary's `effectIDs` stand: the same
    /// positions in the same scope, keyed by object. Lists that do not correspond give nil.
    static func correspondingEffects(of effectIDs: Set<UUID>, in primaryID: UUID, among targetIDs: [UUID],
                                     in project: Project) -> [UUID: Set<UUID>]? {
        guard let primary = project.findObject(primaryID), let first = effectIDs.first,
              let scope = primary.effectScope(containing: first),
              effectListsCorrespond(primary: primaryID, among: targetIDs, scope: scope, in: project) else { return nil }
        let primaryEffects = primary[effects: scope]
        let positions = primaryEffects.indices.filter { effectIDs.contains(primaryEffects[$0].id) }
        guard positions.count == effectIDs.count else { return nil }
        var corresponding: [UUID: Set<UUID>] = [:]
        for id in Set(targetIDs).union([primaryID]) {
            guard let effects = project.findObject(id)?[effects: scope] else { return nil }
            corresponding[id] = Set(positions.map { effects[$0].id })
        }
        return corresponding
    }

    /// The effect standing where the primary's `effectID` stands on each target, keyed by object.
    static func correspondingEffect(of effectID: UUID, in primaryID: UUID, among targetIDs: [UUID],
                                    in project: Project) -> [UUID: UUID]? {
        correspondingEffects(of: [effectID], in: primaryID, among: targetIDs, in: project)?
            .compactMapValues(\.first)
    }

    /// Resolve an effect field on another object, including ordered control points with distinct IDs.
    static func correspondingEffectFieldKey(_ key: String, in primaryID: UUID, on targetID: UUID,
                                            in project: Project) -> String? {
        guard let sourceID = EffectAnimationKey.effectID(in: key),
              let targetIDForEffect = correspondingEffect(of: sourceID, in: primaryID, among: [targetID],
                                                          in: project)?[targetID] else { return nil }
        let ordinary = EffectAnimationKey.key(key, of: sourceID, movedTo: targetIDForEffect)
        guard let source = project.findObject(primaryID)?.allEffects.first(where: { $0.id == sourceID })?.video,
              let sourcePoints = source.settings.declaration.controlPoints,
              key.hasPrefix(EffectAnimationKey.prefix(sourceID) + sourcePoints.name + ".point.") else { return ordinary }
        guard let target = project.findObject(targetID)?.allEffects.first(where: { $0.id == targetIDForEffect })?.video,
              let targetPoints = target.settings.declaration.controlPoints, targetPoints.name == sourcePoints.name
        else { return nil }
        let (sourceIDs, targetIDs, name) = (sourcePoints.ids, targetPoints.ids, sourcePoints.name)
        let prefix = EffectAnimationKey.prefix(sourceID) + name + ".point."
        let suffix = key.dropFirst(prefix.count).split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard suffix.count == 2, let point = UUID(uuidString: String(suffix[0])),
              let index = sourceIDs.firstIndex(of: point), targetIDs.indices.contains(index) else { return nil }
        return EffectAnimationKey.prefix(targetIDForEffect) + name + ".point." + targetIDs[index].uuidString + "." + suffix[1]
    }

    static func insertObject(_ object: Object, in spaceID: UUID, layerID: UUID?, layerNumber: Int? = nil,
                             project: inout Project) -> Bool {
        let target = spaceField(spaceID).member(\.timeline.layers)
        guard target.update(in: &project, { layers in
            if let layerNumber {
                while layers.count < layerNumber { layers.append(Layer()) }
            }
            let requestedLayerID = layerNumber.flatMap { number in
                layers.indices.contains(number - 1) ? layers[number - 1].id : nil
            } ?? layerID
            let placement = placementForNewObject(in: &layers, duration: object.durationFrame,
                preferredStart: object.startFrame, requestedLayerID: requestedLayerID)
            var placed = object
            placed.startFrame = placement.startFrame
            layers[placement.layerIndex].objects.append(placed)
        }) else { return false }
        if object.kind == .soundEffect { project.assertionGraph.recordPossibleAIOutput(for: .object(object.id)) }
        return true
    }

    static func placementForNewObject(
        in layers: inout [Layer],
        duration: Int,
        preferredStart: Int,
        requestedLayerID: UUID?
    ) -> (layerIndex: Int, startFrame: Int) {
        let duration = max(1, duration)
        let preferred = TimelineMath.snapFrame(preferredStart)
        // A folder's rows hold only its files, so a new object never lands on them.
        if let requestedLayerID,
           let index = layers.firstIndex(where: { $0.id == requestedLayerID }),
           layers[index].magicParentID == nil,
           !layers[index].hasTimeOverlap(start: preferred, duration: duration) {
            return (index, preferred)
        }
        if let index = layers.firstIndex(where: { $0.magicParentID == nil && $0.objects.isEmpty }) {
            return (index, preferred)
        }
        if let index = layers.firstIndex(where: {
            $0.magicParentID == nil && !$0.hasTimeOverlap(start: preferred, duration: duration)
        }) {
            return (index, preferred)
        }
        layers.append(Layer())
        return (layers.count - 1, preferred)
    }

    /// Uses the same static property keys and accessors as animation and link evaluation.
    static func objectNumber(_ key: String, in objectID: UUID) -> Field<Double> {
        let object = Self.objectFieldAddress(objectID)
        return Field<Double>(read: { object.value(in: $0)?.animationFallbackValues[key] }, edit: { project, body in
            guard !Self.fieldIsDriven(key, in: objectID, project: project) else { return false }
            guard let stored = object.value(in: project),
                  var number = stored.animationFallbackValues[key] else { return false }
            body(&number)
            guard number.isFinite else { return false }
            if let group = Self.compoundEditGroup(of: stored, containing: key) {
                guard let value = group.value(applying: [key: .number(number)]) else { return false }
                return Self.objectField(group.ownerKey, in: objectID).update(in: &project) { $0 = value }
            }
            return object.update(in: &project) { $0.setAnimationStaticValue(number, for: key) }
        })
    }

    static func keyframeValue(_ pointID: UUID, propertyKey: String, in objectID: UUID) -> Field<Double> {
        let object = Self.objectFieldAddress(objectID)
        let field = object.field(get: {
            $0.animationTimeline?.properties[propertyKey]?.storedValue(for: pointID)?.value
        }, set: { object, value in
            object.animationTimeline?.setValue(value, for: propertyKey, keyframeID: pointID)
        })
        return Field(read: { field.value(in: $0) }, edit: { project, body in
            guard !Self.fieldIsDriven(propertyKey, in: objectID, project: project) else { return false }
            return field.update(in: &project, body)
        })
    }

    static func objectField(_ key: String, in objectID: UUID) -> Field<GraphValue> {
        let object = Self.objectFieldAddress(objectID)
        return Field<GraphValue>(read: { object.value(in: $0)?.fieldValues[key] }, edit: { project, body in
            guard !Self.fieldIsDriven(key, in: objectID, project: project) else { return false }
            guard var value = object.value(in: project)?.fieldValues[key] else { return false }
            let type = value.type
            body(&value)
            guard type == value.type else { return false }
            var assigned = false
            let accepted = object.update(in: &project) { assigned = $0.setFieldValue(value, for: key) }
            return accepted && assigned
        })
    }

    static func animationInterval(in objectID: UUID, propertyKey: String, from pointID: UUID)
        -> Field<ObjectAnimationInterval> {
        Self.objectFieldAddress(objectID).field(get: {
            $0.animationTimeline?.properties[propertyKey]?.interval(from: pointID)
        }, set: { object, value in
            guard var track = object.animationTimeline?.properties[propertyKey],
                  let index = track.intervals.firstIndex(where: { $0.fromKeyframeID == pointID }) else { return }
            track.intervals[index] = value
            object.animationTimeline?.properties[propertyKey] = track
        })
    }

    static func animationKind(in objectID: UUID, propertyKey: String, atLocalFrame frame: Double,
                              frameRate: Double) -> Field<ObjectAnimationKind> {
        let field = Self.objectFieldAddress(objectID).field(
            get: { $0.animationTimeline?.properties[propertyKey]?.kind },
            set: { object, kind in
                guard var timeline = object.animationTimeline else { return }
                let value = timeline.value(for: propertyKey, at: frame, fallback: 0)
                timeline.setKind(kind, for: propertyKey, current: value, frameRate: frameRate)
                object.animationTimeline = timeline
            })
        return Field(read: { field.value(in: $0) }, edit: { project, body in
            guard !Self.fieldIsDriven(propertyKey, in: objectID, project: project) else { return false }
            return field.update(in: &project, body)
        })
    }

    static func animationMethod(in objectID: UUID, propertyKey: String) -> Field<ObjectAnimationMethod> {
        let field = Self.objectFieldAddress(objectID).field(
            get: { $0.animationTimeline?.properties[propertyKey]?.method },
            set: { object, method in
                object.animationTimeline?.setMethod(method, for: propertyKey)
            },
            validating: \.isValid)
        return Field(read: { field.value(in: $0) }, edit: { project, body in
            guard !Self.fieldIsDriven(propertyKey, in: objectID, project: project) else { return false }
            return field.update(in: &project, body)
        })
    }

    static func animationPeriod(in objectID: UUID, propertyKey: String) -> Field<AnimationTime> {
        animationMethod(in: objectID, propertyKey: propertyKey).field(get: { method in
            guard case let .cycle(period) = method else { return nil }
            return period
        }, set: { $0 = .cycle(period: $1) })
    }

    static func animationStage(in objectID: UUID, propertyKey: String, entering: Bool) -> Field<AnimationStageTiming> {
        animationMethod(in: objectID, propertyKey: propertyKey).field(get: { method in
            guard case let .stage(entrance, exit) = method else { return nil }
            return entering ? entrance : exit
        }, set: { method, timing in
            guard case let .stage(entrance, exit) = method else { return }
            method = .stage(entrance: entering ? timing : entrance, exit: entering ? exit : timing)
        })
    }

    static func motionCurve(in objectID: UUID, propertyKey: String, from pointID: UUID) -> Field<MotionCurve> {
        Self.objectFieldAddress(objectID).field(get: { object in
            guard let interval = object.animationTimeline?.properties[propertyKey]?.interval(from: pointID),
                  interval.preset == .custom else { return nil }
            return interval.customCurve ?? .linear
        }, set: { object, value in
            guard var track = object.animationTimeline?.properties[propertyKey],
                  let index = track.intervals.firstIndex(where: { $0.fromKeyframeID == pointID }) else { return }
            track.intervals[index].customCurve = value
            object.animationTimeline?.properties[propertyKey] = track
        })
    }

    static func text(in objectID: UUID) -> Field<TextSpec> {
        Self.objectFieldAddress(objectID).field(get: { $0.text }, set: { $0.text = $1 })
    }

    static func textTypography(group groupID: UUID, in objectID: UUID) -> Field<TextTypography> {
        Self.text(in: objectID).field(
            get: { $0.characterGroups.first { $0.id == groupID }?.typography },
            set: { text, typography in
                guard let index = text.characterGroups.firstIndex(where: { $0.id == groupID }) else { return }
                text.characterGroups[index].typography = typography
            }
        )
    }

    static func textTypography(customization customizationID: UUID, in objectID: UUID) -> Field<TextTypography> {
        Self.text(in: objectID).field(
            get: { text in
                guard let customization = text.partCustomizations.first(where: { $0.id == customizationID }) else {
                    return nil
                }
                return customization.typography ?? text.shapingSpans.first {
                    $0.range.intersects(customization.range)
                }?.style.typography
            },
            set: { text, typography in
                guard let index = text.partCustomizations.firstIndex(where: { $0.id == customizationID }) else { return }
                text.partCustomizations[index].typography = typography
            }
        )
    }

    static func textPartCustomization(_ id: UUID, in objectID: UUID) -> Field<TextPartCustomization> {
        Self.text(in: objectID).member(\.partCustomizations).element(id)
    }

    internal static func effectAddress(_ id: UUID, in objectID: UUID) -> Field<ObjectEffect> {
        Self.objectFieldAddress(objectID).field(
            get: { $0.allEffects.first { $0.id == id } },
            set: { object, effect in
                for scope in object.effectScopes {
                    if let index = object[effects: scope].firstIndex(where: { $0.id == id }) {
                        let previous = (object[effects:scope][index].video?.ownedPointAnimationKeys ?? [])
                            .union(object[effects:scope][index].audio.map { Set($0.settings.numericValues(effectID: id).keys) } ?? [])
                        object[effects: scope][index] = effect
                        let current = (effect.video?.ownedPointAnimationKeys ?? [])
                            .union(effect.audio.map { Set($0.settings.numericValues(effectID: id).keys) } ?? [])
                        let removed=previous.subtracting(current)
                        if !removed.isEmpty,var timeline=object.animationTimeline {
                            timeline.properties=timeline.properties.filter {!removed.contains($0.key)}
                            object.animationTimeline=timeline
                        }
                        return
                    }
                }
            }
        )
    }

    static func speed(effectID: UUID, objectID: UUID) -> Field<SpeedEffect> {
        Self.effectAddress(effectID, in: objectID).field(get: { effect in
            guard case let .speed(settings) = effect else { return nil }
            return settings
        }, set: { effect, settings in
            guard case .speed = effect else { return }
            effect = .speed(settings)
        })
    }

    static func effectField(_ key: String, effectID: UUID, objectID: UUID) -> Field<EditFieldValue> {
        let target = Self.effectAddress(effectID, in: objectID)
        return Field<EditFieldValue>(read: { target.value(in: $0)?.editableFields[key] }, edit: { project, body in
            guard var value = target.value(in: project)?.editableFields[key] else { return false }
            body(&value)
            var assigned = false
            let accepted = target.update(in: &project) { assigned = $0.setEditableField(value, for: key) }
            return accepted && assigned
        })
    }

    static func effectVariant(_ key: String, effectID: UUID, objectID: UUID) -> Field<[String: EditFieldValue]> {
        objectFieldAddress(objectID).field(get: { object in
            guard let effect = object.allEffects.first(where: { $0.id == effectID }) else { return nil }
            return effectVariantDefinitions(effect.typeID).first { $0.key == key }?.value(in: effect)
        }, set: { object, value in
            let prefix = EffectAnimationKey.prefix(effectID)
            let previous = Set(object.animationFallbackValues.keys.filter { $0.hasPrefix(prefix) })
            let previousPoints = object.allVideoEffects.first { $0.id == effectID }?.ownedPointAnimationKeys ?? []
            object.updateEffectValues(id: effectID) { effect in
                if let definition = effectVariantDefinitions(effect.typeID).first(where: { $0.key == key }),
                   let updated = definition.updating(effect, with: value) {
                    effect = updated
                }
            }
            let current = Set(object.animationFallbackValues.keys.filter { $0.hasPrefix(prefix) })
            let currentPoints = object.allVideoEffects.first { $0.id == effectID }?.ownedPointAnimationKeys ?? []
            let removed = previous.union(previousPoints).subtracting(current.union(currentPoints))
            if !removed.isEmpty, var timeline = object.animationTimeline {
                timeline.properties = timeline.properties.filter { !removed.contains($0.key) }
                object.animationTimeline = timeline
            }
        })
    }

    static func timedImageInput(effectID: UUID, objectID: UUID) -> Field<TimedImageInput> {
        effectAddress(effectID, in: objectID).field(get: { $0.video?.timedImageInput }, set: { entry, input in
            guard case var .video(video) = entry else { return }
            video.timedImageInput = input
            entry = .video(video)
        })
    }

    static func effectCurve(_ key: String, effectID: UUID, objectID: UUID) -> Field<MotionCurve> {
        effectField(key, effectID: effectID, objectID: objectID).field(
            get: { if case let .curve(curve) = $0 { curve } else { nil } },
            set: { $0 = .curve($1) })
    }

    static func blur(effectID: UUID, objectID: UUID) -> Field<BlurEffectSettings> {
        Self.effectAddress(effectID, in: objectID).field(get: { effect in
            guard case let .video(video) = effect, case let .blur(settings) = video.settings else { return nil }
            return settings
        }, set: { effect, settings in
            guard case var .video(video) = effect, case .blur = video.settings else { return }
            video.settings = .blur(settings)
            effect = .video(video)
        })
    }

    static func clipping(effectID: UUID, objectID: UUID) -> Field<ClippingSettings> {
        Self.effectAddress(effectID, in: objectID).field(get: { effect in
            guard case let .video(video) = effect, case let .clipping(settings) = video.settings else { return nil }
            return settings
        }, set: { effect, settings in
            guard case var .video(video) = effect, case .clipping = video.settings else { return }
            video.settings = .clipping(settings)
            effect = .video(video)
        })
    }

    static func flip(effectID: UUID, objectID: UUID) -> Field<FlipEffectSettings> {
        Self.effectAddress(effectID, in: objectID).field(get: { effect in
            guard case let .video(video) = effect, case let .flip(settings) = video.settings else { return nil }
            return settings
        }, set: { effect, settings in
            guard case var .video(video) = effect, case .flip = video.settings else { return }
            video.settings = .flip(settings)
            effect = .video(video)
        })
    }

    static func mosaic(effectID: UUID, objectID: UUID) -> Field<MosaicSettings> {
        Self.effectAddress(effectID, in: objectID).field(get: { effect in
            guard case let .video(video) = effect, case let .mosaic(settings) = video.settings else { return nil }
            return settings
        }, set: { effect, settings in
            guard case var .video(video) = effect, case .mosaic = video.settings else { return }
            video.settings = .mosaic(settings)
            effect = .video(video)
        })
    }

    static func placement(effectID: UUID, objectID: UUID) -> Field<PlacementEffectSettings> {
        Self.videoSettings(effectID: effectID, objectID: objectID).field(get: { settings in
            guard case let .placement(value) = settings else { return nil }
            return value
        }, set: { settings, value in
            settings = .placement(value)
        })
    }

    static func enclosure(effectID: UUID, objectID: UUID) -> Field<EnclosureEffectSettings> {
        Self.videoSettings(effectID: effectID, objectID: objectID).field(get: { settings in
            guard case let .enclosure(value) = settings else { return nil }
            return value
        }, set: { settings, value in
            settings = .enclosure(value)
        })
    }

    static func displacement(effectID: UUID, objectID: UUID) -> Field<DisplacementMapSettings> {
        Self.effectAddress(effectID, in: objectID).field(get: { effect in
            guard case let .video(video) = effect, case let .displacementMap(settings) = video.settings else { return nil }
            return settings
        }, set: { effect, settings in
            guard case var .video(video) = effect, case .displacementMap = video.settings else { return }
            video.settings = .displacementMap(settings)
            effect = .video(video)
        })
    }

    static func vectorFieldWarp(effectID: UUID, objectID: UUID) -> Field<VectorFieldWarpSettings> {
        Self.effectAddress(effectID, in: objectID).field(get: { effect in
            guard case let .video(video) = effect, case let .vectorFieldWarp(settings) = video.settings else { return nil }
            return settings
        }, set: { effect, settings in
            guard case var .video(video) = effect, case .vectorFieldWarp = video.settings else { return }
            video.settings = .vectorFieldWarp(settings)
            effect = .video(video)
        }, validating: { $0.hasValidPointIDs })
    }

    static func meshWarp(effectID: UUID, objectID: UUID) -> Field<MeshWarpSettings> {
        Self.effectAddress(effectID, in: objectID).field(get: { effect in
            guard case let .video(video) = effect, case let .meshWarp(settings) = video.settings else { return nil }
            return settings
        }, set: { effect, settings in
            guard case var .video(video) = effect, case .meshWarp = video.settings else { return }
            video.settings = .meshWarp(settings)
            effect = .video(video)
        }, validating: { $0.hasValidDimensions && $0.hasValidPointIDs })
    }

    static func subtitle(in objectID: UUID) -> Field<String> {
        Self.objectFieldAddress(objectID).member(\.mediaParamsValue).member(\.subtitle)
    }

    static func color(_ target: AnimatedColorTarget, in objectID: UUID) -> Field<ColorContent> {
        let object = Self.objectFieldAddress(objectID)
        return Field(read: { object.value(in: $0)?.colorContent(for: target) }, edit: { project, change in
            guard Self.graphSource(of: GraphPort(owner: objectID, key: target.rawValue), in: project) == nil else { return false }
            guard var content = object.value(in: project)?.colorContent(for: target) else { return false }
            change(&content)
            var assigned = false
            let accepted = object.update(in: &project) {
                assigned = $0.setGraphValue(.color(content), for: target.rawValue)
            }
            return accepted && assigned
        })
    }

    static func gradientStopPosition(_ stopID: UUID, of target: AnimatedColorTarget, in objectID: UUID) -> Field<Double> {
        let color = Self.color(target, in: objectID)
        let key = target.gradientStopPosition(stopID)
        func readPosition(in project: Project) -> Double? {
            color.value(in: project)?.gradient.stops.first(where: { $0.id == stopID })?.positionPercent
        }
        return Field(read: readPosition, edit: { project, change in
            guard var value = readPosition(in: project) else { return false }
            change(&value)
            guard value.isFinite else { return false }
            let position = min(max(value, 0), 100)
            guard color.update(in: &project, { content in
                if let index = content.gradient.stops.firstIndex(where: { $0.id == stopID }) {
                    content.gradient.stops[index].positionPercent = position
                }
            }) else { return false }
            return Self.objectFieldAddress(objectID).update(in: &project) { object in
                guard var track = object.animationTimeline?.properties[key] else { return }
                for index in track.values.indices where track.values[index].mode == .manual {
                    track.values[index].value = position
                }
                object.animationTimeline?.properties[key] = track
            }
        })
    }
}

public extension WalavideoAPI.Field where Value == ColorContent {
    func materialParameter(_ parameter: ColorMaterialParameter) -> WalavideoAPI.Field<Double> {
        field(get: { content in
            guard content.kind == .material, content.material.preset.parameters.contains(parameter) else { return nil }
            return parameter.value(in: content.material)
        }, set: { content, value in parameter.setValue(value, in: &content.material) })
    }

    var plasticIsTransparent: WalavideoAPI.Field<Bool> {
        field(get: { $0.kind == .material && $0.material.preset == .plastic ? $0.material.plastic.isTransparent : nil },
              set: { $0.material.plastic.isTransparent = $1 })
    }

    var plasticDiamondCut: WalavideoAPI.Field<Bool> {
        field(get: { $0.kind == .material && $0.material.preset == .plastic ? $0.material.plastic.diamondCut : nil },
              set: { $0.material.plastic.diamondCut = $1 })
    }

    var plasticAdjustsContrast: WalavideoAPI.Field<Bool> {
        field(get: { $0.kind == .material && $0.material.preset == .plastic ? $0.material.plastic.adjustsContrast : nil },
              set: { $0.material.plastic.adjustsContrast = $1 })
    }

    var plasticContentLayer: WalavideoAPI.Field<Int?> {
        field(get: { content -> Int?? in
            guard content.kind == .material, content.material.preset == .plastic else { return nil }
            return .some(content.material.plastic.contentLayer)
        }, set: { $0.material.plastic.contentLayer = $1 })
    }

    var materialPreset: WalavideoAPI.Field<ColorMaterialPreset> {
        field(get: { $0.kind == .material ? $0.material.preset : nil },
              set: { $0.material.preset = $1 })
    }
}

public extension WalavideoAPI.Field {
    /// An existing array element addressed by identity, independently of presentation and ordering.
    func element<Element: Identifiable>(_ id: Element.ID) -> WalavideoAPI.Field<Element> where Value == [Element] {
        field(get: { $0.first { $0.id == id } }, set: { values, element in
            guard let index = values.firstIndex(where: { $0.id == id }) else { return }
            values[index] = element
        })
    }
}

public extension WalavideoAPI {
    static func camera(in objectID: UUID) -> Field<CameraSettings> {
        Self.objectFieldAddress(objectID).field(get: { $0.camera }, set: { $0.camera = $1 })
    }

    static func parallelLight(in objectID: UUID) -> Field<ParallelLightSettings> {
        Self.objectFieldAddress(objectID).field(get: { $0.parallelLight }, set: { $0.parallelLight = $1 })
    }

    static func aiReadingRefusal(objectID: UUID) -> Field<Bool> {
        Field(read: { project in
            project.findObject(objectID).map { _ in project.assertionGraph.refusesAIReading(subject: .object(objectID)) }
        }, edit: { project, change in
            guard project.findObject(objectID) != nil else { return false }
            var value = project.assertionGraph.refusesAIReading(subject: .object(objectID))
            change(&value)
            project.assertionGraph.recordAIReadingRefusal(value, subject: .object(objectID))
            return true
        })
    }
}
