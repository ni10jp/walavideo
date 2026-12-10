import Foundation

/// The one evaluation of a space's graph at one requested time. Every field is its own value (fixed or
/// keyframes) unless a link arrives, in which case it is the value the link carries.
/// Preview, export and the inspector read field values only through this type.
public final class SpaceGraphEvaluator {
    public var boundaryResolver: ((UUID, Double) throws -> SpatialObjectBoundary?)?
    public private(set) var evaluationError: Error?
    public func recordEvaluationError(_ error: Error) { evaluationError = error }
    public let project: Project
    /// Seconds from the beginning of the containing space, also used by audio sample requests.
    public let time: Double
    public let space: Space

    /// Prepared from a fixed timeline and graph. Dimensions and time are read by each evaluator.
    public final class Index: Sendable {
        private let spaceID: UUID
        private let timeline: Timeline
        private let graph: SpaceGraph
        fileprivate let objects: [UUID: Object]
        fileprivate let incomingLinks: [UUID: [GraphLink]]
        fileprivate let sources: [GraphPort: GraphPort]
        fileprivate let calculations: [UUID: GraphCalculation]

        public let hasLinkedDimensions: Bool

        public init(space: Space) throws {
            let hasLinkedDimensions = Self.hasLinkedDimensions(in: space)
            if hasLinkedDimensions {
                try space.graph.validate(in: space.timeline, spaceID: space.id)
            }
            self.hasLinkedDimensions = hasLinkedDimensions
            spaceID = space.id
            timeline = space.timeline
            graph = space.graph
            objects = Self.objects(in: timeline)
            incomingLinks = Self.incomingLinks(in: graph)
            sources = Self.sources(in: graph)
            calculations = Self.calculations(in: timeline)
        }

        public func matches(_ space: Space) -> Bool {
            spaceID == space.id && timeline == space.timeline && graph == space.graph
        }

        public static func hasLinkedDimensions(in space: Space) -> Bool {
            space.graph.links.contains {
                $0.destination.owner == space.id && SpaceDimension(rawValue: $0.destination.key) != nil
            }
        }

        fileprivate static func objects(in timeline: Timeline) -> [UUID: Object] {
            Dictionary(timeline.layers.lazy.flatMap(\.objects).map { ($0.id, $0) },
                       uniquingKeysWith: { first, _ in first })
        }

        fileprivate static func incomingLinks(in graph: SpaceGraph) -> [UUID: [GraphLink]] {
            Dictionary(grouping: graph.links, by: { $0.destination.owner }).mapValues {
                // A whole colour is applied before the centre or angle linked inside it.
                $0.sorted { $0.destination.key.count < $1.destination.key.count }
            }
        }

        fileprivate static func sources(in graph: SpaceGraph) -> [GraphPort: GraphPort] {
            Dictionary(graph.links.lazy.map { ($0.destination, $0.source) },
                       uniquingKeysWith: { first, _ in first })
        }

        fileprivate static func calculations(in timeline: Timeline) -> [UUID: GraphCalculation] {
            Dictionary(timeline.topLevelObjects.compactMap(\.graphCalculation).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }

    private final class Inputs {
        let space: Space
        let index: Index?
        lazy var objects = index?.objects ?? Index.objects(in: space.timeline)
        lazy var incomingLinks = index?.incomingLinks ?? Dictionary(grouping: space.graph.links, by: { $0.destination.owner })
        lazy var sources = index?.sources ?? Index.sources(in: space.graph)
        lazy var calculations = index?.calculations ?? Index.calculations(in: space.timeline)

        init(space: Space, index: Index? = nil) {
            self.space = space
            self.index = index
        }

        func orderedLinks(to objectID: UUID) -> [GraphLink] {
            let links = incomingLinks[objectID] ?? []
            if index != nil { return links }
            // Apply a whole colour before the centre or angle linked inside it.
            return links.sorted { $0.destination.key.count < $1.destination.key.count }
        }
    }
    private let inputs: Inputs
    private let preparedObject: Object?
    private let preparedTimeline: (() -> Timeline)?
    private var objects: [UUID: Object] { inputs.objects }
    private var ownObjects: [UUID: Object] = [:]
    private var ownFieldValues: [UUID: [String: GraphValue]] = [:]
    private var clampedFieldValues: [UUID: [String: GraphValue]] = [:]
    private var storedFieldValues: [UUID: [String: GraphValue]] = [:]
    private var evaluated: [UUID: Object] = [:]
    private var values: [GraphPort: GraphValue] = [:]
    private var preparedValues: [GraphPort: PreparedGraphValue] = [:]
    private var results: [UUID: GraphValue?] = [:]
    /// Voices being read for a monitoring text. A text whose body is linked into the subtitle it
    /// monitors reads itself; that reading shows nothing instead of recursing.
    private var readingVoices: Set<UUID> = []
    /// Voices whose subtitle is being prepared, the same rule as `readingVoices`: a body linked into the subtitle
    /// it monitors reads nothing there. A value prepared while a read was stopped is not kept for other readers.
    private var preparingVoices: Set<UUID> = []
    private var stoppedVoiceReads = 0

    public convenience init(project: Project, spaceID: UUID, time: Double, index: Index? = nil) {
        let space = project.spaces[project.spaceIndex(spaceID)]
        let matchingIndex = index.flatMap { $0.matches(space) ? $0 : nil }
        self.init(project: project, inputs: Inputs(space: space, index: matchingIndex), time: time)
    }

    private init(project: Project, inputs: Inputs, time: Double,
                 preparedObject: Object? = nil, preparedTimeline: (() -> Timeline)? = nil) {
        self.project = project
        self.time = time
        space = inputs.space
        self.inputs = inputs
        self.preparedObject = preparedObject
        self.preparedTimeline = preparedTimeline
    }

    public func source(of destination: GraphPort) -> GraphPort? {
        inputs.sources[destination]
    }

    /// The object with every field at this frame. A linked field carries no keyframe track,
    /// so evaluating the result's animation again keeps the linked value.
    public func object(_ source: Object) -> Object {
        if let cached = evaluated[source.id] { return cached }
        let object = evaluate(source, keys: nil)
        evaluated[source.id] = object
        return object
    }

    /// Boundary evaluation must not pull unrelated painted values back through its own output.
    public func objectForBoundary(_ source: Object, followedBy stageEffects: [VideoEffect] = []) -> Object {
        guard let links = inputs.incomingLinks[source.id] else { return object(source) }
        return evaluate(source, keys: source.boundaryInputKeys(
            in: links.lazy.map(\.destination.key), followedBy: stageEffects))
    }

    /// The linked effect fields that boundary evaluation needs from the given owners.
    public func boundaryEffectInputKeys(of source: Object, followedBy stageEffects: [VideoEffect] = [],
                                        effectOwners: [UUID]) -> Set<String> {
        source.boundaryEffectInputKeys(in: effectOwners.flatMap { owner in
            inputs.incomingLinks[owner, default: []].lazy.map(\.destination.key)
        }, followedBy: stageEffects)
    }

    /// Resolve only the fields owned by the effects the caller will apply in this stage.
    public func object(_ source: Object, applying effects: [VideoEffect], boundaryInputKeys: Set<String>? = nil) -> Object {
        let effectIDs = Set(effects.lazy.filter(\.isEnabled).map(\.id))
        let keys = inputs.incomingLinks[source.id, default: []].lazy.map(\.destination.key).filter { key in
            (boundaryInputKeys?.contains(key) ?? true)
                && (EffectAnimationKey.referencedEffectID(in: key).map(effectIDs.contains) ?? false)
        }
        return evaluate(source, keys: Set(keys))
    }

    private func evaluate(_ source: Object, keys: Set<String>?) -> Object {
        var object = ownObject(source)
        var linkedKeys: Set<String> = []
        for link in inputs.orderedLinks(to: source.id) {
            if let keys, !keys.contains(link.destination.key) { continue }
            guard let value = value(of: link.source),
                  object.setGraphValue(value, for: link.destination.key) else { continue }
            linkedKeys.insert(link.destination.key)
        }
        object.removeAnimation(of: linkedKeys)
        let frameRate = project.settings.frameRate
        let localTime = max(0, time - Double(object.startFrame) / frameRate)
        if var text = object.text, text.isTimedSubtitle, text.voiceMonitorLayer == nil {
            SubtitleText.displayLine(of: &text, atSourceSeconds: localTime)
            object.text = text
        }
        object.updateVideoEffectValues { effect in
            switch effect.settings {
            case let .randomMove(settings):
                effect.settings = .position(settings.position(id: effect.id, time: localTime, frameRate: frameRate))
            case let .noise(settings):
                effect.settings = .noise(settings.resolved(id: effect.id, localTime: localTime, frameRate: frameRate))
            default: break
            }
        }
        return object
    }

    private func storedSpaceOrLayerNumber(_ port: GraphPort) -> Double? {
        switch port.key {
        case GraphFieldKey.spaceBackgroundOpacity where port.owner == space.id:
            return space.backgroundColor.alpha * 100
        case GraphFieldKey.layerVolume: return space.timeline.findLayer(port.owner)?.volumePercent
        case GraphFieldKey.layerOpacity: return space.timeline.findLayer(port.owner)?.opacityPercent
        default: return nil
        }
    }

    /// The value at an output.
    public func value(of port: GraphPort) -> GraphValue? {
        if let cached = values[port] { return cached }
        if let number = storedSpaceOrLayerNumber(port) { return .number(number) }
        if port.owner == space.id, port.key == GraphFieldKey.spaceSpeakers {
            return .table(space.timeline.layers.speakerTracks.speakingRows(at: time, frameRate: project.settings.frameRate))
        }
        if let component = ObjectBoundaryComponent(rawValue: port.key), let layer = space.timeline.findLayer(port.owner) {
            let frame = TimelineMath.frame(containingTime: time, frameRate: project.settings.frameRate)
            guard let object = layer.objectBoundarySource(atFrame: frame) else { return nil }
            let value = boundaryValue(component, objectID: object.id, at: Double(frame) / project.settings.frameRate)
            values[port] = value
            return value
        }
        if port.owner == space.id, SpaceOutputMeasurement(rawValue: port.key) != nil {
            return preparedValue(of: port)?.value(at: time)
        }
        if port.owner == space.id, let dimension = SpaceDimension(rawValue: port.key) {
            let value: GraphValue
            if let upstream = source(of: port), case let .number(number) = self.value(of: upstream) {
                guard let integer = Int(exactly: number.rounded()) else {
                    evaluationError = CocoaError(.coderInvalidValue)
                    return nil
                }
                value = .number(Double(max(16, integer)))
            } else {
                value = .number(Double(space[keyPath: dimension.keyPath]))
            }
            values[port] = value
            return value
        }
        if let computation = inputs.calculations[port.owner] { return result(of: computation) }
        if let source = objects[port.owner] {
            let fps = project.settings.frameRate
            let clamped = min(Double(source.endFrame) / fps, max(Double(source.startFrame) / fps, time))
            if let component = ObjectBoundaryComponent(rawValue: port.key) {
                let value = boundaryValue(component, objectID: source.id, at: clamped)
                values[port] = value
                return value
            }
            if clamped != time {
                // A field without an incoming link can share the endpoint values of its object.
                // Linked fields still follow their dependency at the clamped time.
                if self.source(of: port) == nil, let cached = clampedFieldValues[source.id] {
                    let value = cached[port.key]
                    values[port] = value
                    return value
                }
                let evaluator = SpaceGraphEvaluator(project: project, inputs: inputs, time: clamped)
                evaluator.boundaryResolver = boundaryResolver
                let value = evaluator.value(of: port)
                if let error = evaluator.evaluationError { evaluationError = error }
                if let fields = evaluator.ownFieldValues[source.id] {
                    clampedFieldValues[source.id] = fields
                }
                values[port] = value
                return value
            }
            // Follow only this field's link. Evaluating every field here would turn valid
            // X -> Y connections within one object into recursive object evaluation.
            let own = ownObject(source)
            let value: GraphValue?
            if let upstream = self.source(of: port), let input = self.value(of: upstream) {
                var object = own
                guard object.setGraphValue(input, for: port.key) else { return object.graphValues[port.key] }
                value = object.graphValues[port.key]
            } else {
                if ownFieldValues[source.id] == nil {
                    ownFieldValues[source.id] = own.graphValues
                }
                value = ownFieldValues[source.id]?[port.key]
            }
            values[port] = value
            return value
        }
        return nil
    }

    private func boundaryValue(_ component: ObjectBoundaryComponent, objectID: UUID, at time: Double) -> GraphValue? {
        do {
            guard let boundary = try boundaryResolver?(objectID, time) else { throw CocoaError(.fileReadCorruptFile) }
            return .number(component.value(in: boundary))
        } catch {
            evaluationError = error
            return nil
        }
    }

    private func ownObject(_ source: Object) -> Object {
        if let cached = ownObjects[source.id] { return cached }
        var object = source.resolvedAnimation(atSpaceTime: time, frameRate: project.settings.frameRate)
        if let number = object.text?.voiceMonitorLayer {
            let gapFill = object.text?.fillsGaps == true ? object.text?.maximumGapFillSeconds : nil
            object.text?.replaceWholeContent(voiceSubtitle(onLayer: number, fillingGapsUpTo: gapFill))
        }
        ownObjects[source.id] = object
        return object
    }

    private func storedValue(of port: GraphPort, in object: Object) -> GraphValue? {
        if storedFieldValues[object.id] == nil { storedFieldValues[object.id] = object.graphValues }
        return storedFieldValues[object.id]?[port.key]
    }

    /// The object whose voice a text's monitored layer plays at this time: the audio or video
    /// object there, unless the layer or the object is hidden.
    public func voiceObject(onLayer number: Int) -> Object? {
        let layers = space.timeline.layers
        guard number > 0, number <= layers.count else { return nil }
        return layers[number - 1].speakingObject(at: time, frameRate: project.settings.frameRate)
    }

    /// The subtitle line of the monitored layer's voice at this time, read at the source's time. Between
    /// objects, a text that fills gaps keeps the last line until the next object.
    func voiceSubtitle(onLayer number: Int, fillingGapsUpTo maximumGap: Double? = nil) -> String {
        let layers = space.timeline.layers
        guard number > 0, number <= layers.count else { return "" }
        return VoiceSubtitle.line(of: layers[number - 1], at: time, frameRate: project.settings.frameRate,
                                  fillingGapsUpTo: maximumGap) { voice in
            guard readingVoices.insert(voice.id).inserted else { return nil }
            defer { readingVoices.remove(voice.id) }
            guard case let .text(text)? = value(of: GraphPort(owner: voice.id, key: GraphFieldKey.subtitle)) else { return nil }
            return VoiceSubtitle.Reading(subtitle: text, speed: speedCurve(of: voice))
        }
    }

    /// A monitoring text's body for prepared evaluation, read through the same line function as ordinary evaluation.
    private func prepareVoiceSubtitle(of object: Object, layerNumber number: Int) -> PreparedGraphValue {
        let layers = (preparedTimeline?() ?? space.timeline).layers
        guard number > 0, number <= layers.count else { return .constant(.text("")) }
        var readings: [UUID: PreparedGraphValue] = [:]
        var speeds: [UUID: SpeedCurve] = [:]
        for voice in layers[number - 1].objects where voice.kind == .audio || voice.kind == .video {
            guard preparingVoices.insert(voice.id).inserted else { stoppedVoiceReads += 1; continue }
            defer { preparingVoices.remove(voice.id) }
            guard let subtitle = preparedValue(of: GraphPort(owner: voice.id, key: GraphFieldKey.subtitle)) else { continue }
            readings[voice.id] = subtitle
            speeds[voice.id] = speedCurve(of: voice)
        }
        let fps = project.settings.frameRate
        let gapFill = object.text?.fillsGaps == true ? object.text?.maximumGapFillSeconds : nil
        let line = PreparedVoiceSubtitle(layer: layers[number - 1], maximumGap: gapFill, frameRate: fps,
                                         readings: readings, speeds: speeds)
        return .timeWindow(.voiceSubtitle(line), lower: Double(object.startFrame) / fps, upper: Double(object.endFrame) / fps)
    }

    /// The calculation's result, or nil while it gives none; a link from it then carries no value.
    private func result(of computation: GraphCalculation) -> GraphValue? {
        if let cached = results[computation.id] { return cached }
        func input(_ key: String) -> GraphValue {
            let port = GraphPort(owner: computation.id, key: key)
            guard let value = source(of: port).flatMap(value(of:)) ?? computation.inputs[key] else {
                preconditionFailure("A validated calculation has every input.")
            }
            return value
        }
        let result = computation.kind.evaluate(id: computation.id, time: time, frameRate: project.settings.frameRate, input: input)
        results[computation.id] = .some(result)
        return result
    }
}

public extension SpaceGraphEvaluator {
    /// Compiles numeric controls once outside the audio callback. Both ordinary
    /// evaluation and this immutable plan execute the same operation and keyframe kernels.
    func preparedValue(of port: GraphPort) -> PreparedGraphValue? {
        if let cached = preparedValues[port] { return cached }
        let stoppedBefore = stoppedVoiceReads
        let result = prepareValue(of: port)
        // Inside a voice's own preparation, a value that came from a stopped read is the empty answer of that
        // re-entry only; the outermost preparation of the voice decides what is kept.
        if preparingVoices.isEmpty || stoppedVoiceReads == stoppedBefore { preparedValues[port] = result }
        return result
    }

    private func prepareValue(of port: GraphPort) -> PreparedGraphValue? {
        if let number = storedSpaceOrLayerNumber(port) { return .constant(.number(number)) }
        if port.owner == space.id, port.key == GraphFieldKey.spaceSpeakers {
            return .speakers((preparedTimeline?() ?? space.timeline).layers.speakerTracks, frameRate: project.settings.frameRate)
        }
        if port.owner == space.id, SpaceOutputMeasurement(rawValue: port.key) != nil {
            guard let output = project.measuredSpaceOutputs[port] else {
                evaluationError = CocoaError(.coderValueNotFound)
                return nil
            }
            return output
        }
        if port.owner == space.id, let dimension = SpaceDimension(rawValue: port.key) {
            let stored = Double(space[keyPath: dimension.keyPath])
            if let upstream = source(of: port), let input = preparedValue(of: upstream) {
                let count = (preparedTimeline?() ?? space.timeline).durationFrame
                var values: [Double] = []
                for frame in 0...count {
                    let time = Double(frame) / project.settings.frameRate
                    guard let input = input.value(at: time) else { values.append(stored); continue }
                    guard case let .number(number) = input, let value = Int(exactly: number.rounded()) else {
                        evaluationError = CocoaError(.coderInvalidValue)
                        return nil
                    }
                    values.append(Double(max(16, value)))
                }
                return .frames(values, startFrame: 0, frameRate: project.settings.frameRate)
            }
            return .constant(.number(stored))
        }
        if let component = ObjectBoundaryComponent(rawValue: port.key),
           let storedLayer = space.timeline.findLayer(port.owner), storedLayer.supportsObjectBoundaryOutput {
            let layer = preparedTimeline?().findLayer(port.owner) ?? storedLayer
            let fps = project.settings.frameRate
            var samples: [Int: Double] = [:]
            for object in layer.objectBoundarySources {
                for frame in object.startFrame..<object.endFrame where samples[frame] == nil {
                    guard case let .number(number) = boundaryValue(component, objectID: object.id, at: Double(frame) / fps)
                    else { return nil }
                    samples[frame] = number
                }
            }
            return .sparseFrames(samples, frameRate: fps)
        }
        let object = inputs.calculations[port.owner] == nil ? (preparedObject.flatMap { $0.id == port.owner ? $0 : nil } ?? objects[port.owner]) : nil
        if let component = ObjectBoundaryComponent(rawValue: port.key), let object {
            var samples: [Double] = []
            for frame in object.startFrame...object.endFrame {
                guard case let .number(number) = boundaryValue(component, objectID: object.id,
                    at: Double(frame) / project.settings.frameRate) else { return nil }
                samples.append(number)
            }
            return .frames(samples, startFrame: object.startFrame, frameRate: project.settings.frameRate)
        }
        if let upstream = source(of: port), let input = preparedValue(of: upstream) {
            let resolved: PreparedGraphValue
            // Where the source gives no value at a time, the field keeps its own, as ordinary evaluation does.
            if input.canBeAbsent, let stored = object.flatMap({ storedValue(of: port, in: $0) })
                ?? inputs.calculations[port.owner]?.inputs[port.key] {
                // The field's own value at a time is a monitoring text's subtitle line, not its stored body.
                let fallback: PreparedGraphValue
                if let object, port.key == GraphFieldKey.textContent, let number = object.text?.voiceMonitorLayer {
                    fallback = prepareVoiceSubtitle(of: object, layerNumber: number)
                } else {
                    fallback = object.map {
                        Self.prepareStoredValue(stored, key: port.key, object: $0, frameRate: project.settings.frameRate)
                    } ?? .constant(stored)
                }
                if case let .sparseFrames(samples, _) = input, samples.isEmpty {
                    resolved = fallback
                } else {
                    resolved = .withFallback(input, fallback)
                }
            } else {
                resolved = input
            }
            if let object, let count = object.graphIntegerValues[port.key] {
                return .timeWindow(.integer(resolved, fallback: count),
                                   lower: Double(object.startFrame) / project.settings.frameRate,
                                   upper: Double(object.endFrame) / project.settings.frameRate)
            }
            if let object {
                return .timeWindow(resolved, lower: Double(object.startFrame) / project.settings.frameRate,
                                   upper: Double(object.endFrame) / project.settings.frameRate)
            }
            return resolved
        }
        // A text that monitors a voice layer shows that voice's subtitle line at each time, not its stored body.
        if let object, port.key == GraphFieldKey.textContent, let number = object.text?.voiceMonitorLayer {
            return prepareVoiceSubtitle(of: object, layerNumber: number)
        }
        if let object, let value = storedValue(of: port, in: object) {
            return Self.prepareStoredValue(value, key: port.key, object: object,
                                           frameRate: project.settings.frameRate)
        }
        if port.key == GraphCalculation.resultKey, let computation = inputs.calculations[port.owner] {
            let inputs = computation.inputs.mapValues(PreparedGraphValue.constant)
            let linkedInputs = Dictionary(uniqueKeysWithValues: computation.kind.inputTypes.keys.compactMap { key in
                preparedValue(of: GraphPort(owner: computation.id, key: key)).map { (key, $0) }
            })
            let resolvedInputs = inputs.merging(linkedInputs) { _, linked in linked }
            let result = PreparedGraphValue.calculation(computation.id, computation.kind,
                resolvedInputs, frameRate: project.settings.frameRate)
            let isRandom: Bool = if case .random = computation.kind { true } else { false }
            if !isRandom, resolvedInputs.values.allSatisfy({ input in
                if case .constant = input { return true }
                return false
            }), let constant = result.value(at: time) {
                return .constant(constant)
            }
            return result
        }
        return nil
    }

    private static func prepareStoredValue(_ value: GraphValue, key: String, object: Object,
                                           frameRate: Double) -> PreparedGraphValue {
        if case .number = value, let timeline = object.animationTimeline, let property = timeline.properties[key] {
            return .animation(timeline.preparedTrack(property), startTime: Double(object.startFrame) / frameRate,
                              frameRate: frameRate)
        }
        // A keyframed colour is resolved by the object's own animation, at the requested time, exactly as
        // ordinary evaluation resolves it. A colour without keyframes keeps its stored value.
        if case .color = value, let timeline = object.animationTimeline,
           timeline.colorModels[key] != nil || timeline.properties.keys.contains(where: { $0 == key || $0.hasPrefix(key + ".") }) {
            return .objectField(object, key: key, frameRate: frameRate)
        }
        return .constant(value)
    }
}

public extension SpaceGraphEvaluator {
    /// The enabled speed effects of an object of this space, prepared from the same evaluation as
    /// every other field.
    func speedCurve(of object: Object) -> SpeedCurve {
        SpeedCurve(entries: object.speedEffects.filter(\.isEnabled).map { effect in
            guard let speed = preparedValue(of: GraphPort(owner: object.id, key: EffectAnimationKey.speed(effect.id))) else {
                preconditionFailure("A speed effect has a speed field.")
            }
            return SpeedCurve.Entry(speed: speed, preservesPitch: effect.preservesPitch)
        }, startTime: Double(object.startFrame) / project.settings.frameRate, frameRate: project.settings.frameRate)
    }

    /// Prepares the object's own speed tracks when none of them receives a link.
    /// The caller can use this before making a project copy for a changed object length.
    static func speedCurveWithoutIncomingLinks(of object: Object, in space: Space, frameRate: Double) -> SpeedCurve? {
        let speeds = object.speedEffects
        let effects = speeds.filter(\.isEnabled)
        let keys = effects.map { EffectAnimationKey.speed($0.id) }
        guard !space.graph.links.contains(where: {
            $0.destination.owner == object.id && keys.contains($0.destination.key)
        }) else { return nil }
        let storedSpeeds = Dictionary((speeds + object.regionEffects.compactMap(\.speed)).lazy.map {
            ($0.id, $0.speedPercent)
        }, uniquingKeysWith: { _, last in last })
        let entries = zip(effects, keys).map { effect, key in
            let value = storedSpeeds[effect.id] ?? effect.speedPercent
            return SpeedCurve.Entry(speed: prepareStoredValue(.number(value), key: key,
                object: object, frameRate: frameRate), preservesPitch: effect.preservesPitch)
        }
        return SpeedCurve(entries: entries, startTime: Double(object.startFrame) / frameRate, frameRate: frameRate)
    }

    /// The speed curve of `object` in the space `spaceID`. The object's own values are those of `object`,
    /// which may be an edited copy of the stored object (for example with another length), or an
    /// object about to be placed in the space, which no link reaches yet.
    static func speedCurve(project: Project, spaceID: UUID, object: Object,
                           makeEvaluator: ((Project, UUID, Double) -> SpaceGraphEvaluator)? = nil) -> SpeedCurve {
        var project = project
        let index = project.spaceIndex(spaceID)
        let space = project.spaces[index]
        if let curve = speedCurveWithoutIncomingLinks(of: object, in: space, frameRate: project.settings.frameRate) {
            return curve
        }
        replaceSpeedCurveObject(object, in: &project, spaceIndex: index)
        return (makeEvaluator?(project, spaceID, 0) ?? SpaceGraphEvaluator(project: project, spaceID: spaceID, time: 0)).speedCurve(of: object)
    }

    /// Prepares successive durations of an object's speed curve. The candidates retain the same
    /// graph ports. Dimensions and boundaries use a project snapshot with the candidate object.
    static func speedCurveEvaluator(project: Project, spaceID: UUID,
        makeBoundaryResolver: @escaping (Project) -> ((UUID, Double) throws -> SpatialObjectBoundary?)? = { _ in nil }
    ) -> (Object) -> SpeedCurve {
        let index = project.spaceIndex(spaceID)
        let space = project.spaces[index]
        let inputs = Inputs(space: space)
        return { object in
            if let curve = speedCurveWithoutIncomingLinks(of: object, in: space, frameRate: project.settings.frameRate) {
                return curve
            }
            var snapshot: Project?
            func candidateProject() -> Project {
                if let snapshot { return snapshot }
                var candidate = project
                replaceSpeedCurveObject(object, in: &candidate, spaceIndex: index)
                snapshot = candidate
                return candidate
            }
            let evaluator = SpaceGraphEvaluator(project: project, inputs: inputs, time: 0, preparedObject: object,
                preparedTimeline: { candidateProject().spaces[index].timeline })
            var resolveBoundary: ((UUID, Double) throws -> SpatialObjectBoundary?)?
            evaluator.boundaryResolver = { id, time in
                if resolveBoundary == nil { resolveBoundary = makeBoundaryResolver(candidateProject()) }
                return try resolveBoundary?(id, time)
            }
            return evaluator.speedCurve(of: object)
        }
    }

    private static func replaceSpeedCurveObject(_ object: Object, in project: inout Project, spaceIndex: Int) {
        if let stored = project.spaces[spaceIndex].timeline.find(object.id) {
            if stored != object { project.spaces[spaceIndex].timeline.update(object.id) { $0 = object } }
        } else {
            project.spaces[spaceIndex].timeline.layers.append(Layer(objects: [object]))
        }
    }
}

extension Object {
    /// The object with its keyframed fields at `time` seconds of its space. Ordinary evaluation and
    /// prepared values of keyframed colours share this one resolution.
    func resolvedAnimation(atSpaceTime time: Double, frameRate: Double) -> Object {
        let fps = max(1, frameRate)
        return resolvedAnimation(localTime: max(0, time - Double(startFrame) / fps),
                                 durationSeconds: Double(max(1, durationFrame)) / fps)
    }

    /// Drops the keyframe tracks behind a field whose value now comes from a link: the field's own
    /// track, or for a colour every track under it.
    mutating func removeAnimation(of keys: Set<String>) {
        guard !keys.isEmpty, var timeline = animationTimeline else { return }
        timeline.properties = timeline.properties.filter { track, _ in
            if keys.contains(track) { return false }
            return !track.indices.contains { index in
                track[index] == "." && keys.contains(String(track[..<index]))
            }
        }
        animationTimeline = timeline
    }
}

/// When a reference to another space or image is read: held at animated seconds, or following the
/// time of the object that owns it. The effect that owns the reference says which, and by which fields.
public struct ReferenceTiming: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        case fixedSeconds(key: String)
        case followsObject(offsetKey: String, speedKey: String, minimumSpeedPercent: Double)
    }
    public let mode: Mode

    public init(_ mode: Mode) { self.mode = mode }
}

public extension SpaceGraphEvaluator {
    /// The position, in frames of the reference, that `object` reads at `localFrame`. The offset is read at
    /// that time and the speed is integrated over local time.
    func referenceSourcePosition(of object: Object, timing: ReferenceTiming, localFrame: Double) -> Double {
        let fps = project.settings.frameRate
        let start = Double(object.startFrame) / fps
        func value(_ key: String) -> PreparedGraphValue {
            guard let result = preparedValue(of: GraphPort(owner: object.id, key: key)) else {
                preconditionFailure("The effect exposes the fields that time its reference.")
            }
            return result
        }
        switch timing.mode {
        case let .fixedSeconds(key):
            return value(key).number(at: start + localFrame / fps) * fps
        case let .followsObject(offsetKey, speedKey, minimumSpeedPercent):
            let speed = value(speedKey)
            let offset = value(offsetKey).number(at: start + localFrame / fps)
            return object.integratedSourceTime(localTime: localFrame / fps,
                durationSeconds: Double(object.durationFrame) / fps,
                offset: offset, isConstant: speed.isConstant) { frame in
                    max(speed.number(at: start + frame / fps), minimumSpeedPercent) / 100
                } * fps
        }
    }

    func timedImageSourcePosition(of object: Object, input: TimedImageInput, localFrame: Double) -> Double {
        referenceSourcePosition(of: object, timing: input.timing, localFrame: localFrame)
    }

    func timedImageSourceFrame(of object: Object, input: TimedImageInput, localFrame: Int, durationFrame: Int) -> Int? {
        guard durationFrame > 0 else { return nil }
        let position = timedImageSourcePosition(of: object, input: input, localFrame: Double(localFrame))
        switch input.playback.tailMode {
        case .loop: return Int(position.truncatingRemainder(dividingBy: Double(durationFrame)).rounded(.down))
        case .holdLastFrame: return Int(min(position.rounded(.down), Double(durationFrame - 1)))
        }
    }
}
