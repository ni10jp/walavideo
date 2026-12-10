import AVFoundation
import CoreText
import FoundationModels
import ImageIO
import UniformTypeIdentifiers
import WalavideoCore

protocol WalavideoAPIFile: Sendable {
    var url: URL { get }
    var objectKind: ObjectKind? { get }
    var folderBookmark: Data? { get }
    var containingFolderBookmark: Data? { get }
    func projectSource() throws -> URL
    func plainText() throws -> String?
}

/// Operations that need the open document or its UndoManager.
@MainActor
extension WalavideoAPI {
    /// Compile the frame-dependent outputs before the synchronous graph and audio readers run.
    /// Only snapshots receive samples. The document keeps its original connections.
    @concurrent
    static func preparingSpaceOutputs(in project: Project, spaceID: UUID,
                                      media: ProjectFrameRenderer.MediaResolver) async throws -> Project {
        guard project.needsSpaceOutputMeasurements else { return project }
        var ordered: [Space] = []
        var visited: Set<UUID> = []
        func collect(_ id: UUID) {
            guard visited.insert(id).inserted, let space = project.spaces.first(where: { $0.id == id }) else { return }
            for object in space.timeline.topLevelObjects {
                for child in object.referencedSpaceIDs { collect(child) }
            }
            ordered.append(space)
        }
        collect(spaceID)
        var snapshot = project
        for space in ordered {
            let index = snapshot.spaceIndex(space.id)
            let needed = try space.graph.orderedMeasurements(in: space).filter {
                snapshot.measuredSpaceOutputs[GraphPort(owner: space.id, key: $0.rawValue)] == nil
            }
            guard !needed.isEmpty else { continue }
            snapshot.spaces[index].graph.links.removeAll { link in
                link.source.owner == space.id && needed.contains { $0.rawValue == link.source.key }
            }
            let fps = project.settings.frameRate
            let frames = 0..<max(1, space.timeline.durationFrame + 1)
            for measurement in needed {
                try Task.checkCancellation()
                let port = GraphPort(owner: space.id, key: measurement.rawValue)
                var input = snapshot
                input.rootSpaceID = space.id
                let values: PreparedGraphValue
                switch measurement {
                case .volume:
                    if let audio = try await ExportCompositionBuilder.projectAudio(project: input,
                        output: input.audioOutput, mediaURL: { media.urlForMedia($0) }, mediaPixelSize: media.pixelSizeForMedia) {
                        values = .frames(try await audio.volumes(in: frames, frameRate: fps), startFrame: 0, frameRate: fps)
                    } else { values = .constant(.number(0)) }
                case .brightness:
                    let renderer = ProjectFrameRenderer(cachesExportReferences: true)
                    var levels: [Double] = []
                    levels.reserveCapacity(frames.count)
                    for frame in frames {
                        try Task.checkCancellation()
                        let image = try await renderer.compositionImage(project: input, frame: frame, media: media)
                        levels.append(try ProjectFrameRenderer.meanBrightness(of: image, range: input.settings.dynamicRange))
                    }
                    values = .frames(levels, startFrame: 0, frameRate: fps)
                }
                snapshot.measuredSpaceOutputs[port] = values
                snapshot.spaces[index].graph.links.append(contentsOf: space.graph.links.filter { $0.source == port })
            }
            snapshot.spaces[index].graph = space.graph
        }
        return snapshot
    }

    /// Measures the immutable document at the requested time, using the same composed
    /// frame and mixed PCM as export. Measurements have no dependency on playhead state.
    @concurrent
    static func measuredValue(_ measurement: SpaceOutputMeasurement, in spaceID: UUID,
                              frame: Int, project: Project,
                              media: ProjectFrameRenderer.MediaResolver) async throws -> Double {
        guard frame >= 0, frame < Int.max, project.spaces.contains(where: { $0.id == spaceID }) else {
            throw CocoaError(.coderInvalidValue)
        }
        let project = try await preparingSpaceOutputs(in: project, spaceID: spaceID, media: media)
        switch measurement {
        case .brightness:
            let image = try await ProjectFrameRenderer().compositionImage(project: project, frame: frame,
                media: media, spaceID: spaceID)
            return try ProjectFrameRenderer.meanBrightness(of: image, range: project.settings.dynamicRange)
        case .volume:
            var snapshot = project
            snapshot.rootSpaceID = spaceID
            guard let audio = try await ExportCompositionBuilder.projectAudio(project: snapshot,
                output: snapshot.audioOutput, mediaURL: { media.urlForMedia($0) },
                mediaPixelSize: media.pixelSizeForMedia) else { return 0 }
            return try await audio.volumes(in: frame..<(frame + 1), frameRate: snapshot.settings.frameRate)[0]
        }
    }

    @Generable
    struct Request: Hashable {
        @Generable enum TimeUnit: String { case seconds, minutes }

        @Generable
        struct CurvePointEdit: Hashable {
            var pointID: String?
            var x: Double
            var y: Double
            var incoming: [Double]?
            var outgoing: [Double]?
            @Guide(description: "independent, smooth, or symmetric")
            var mode: String
        }

        @Generable
        struct FieldEdit: Hashable {
            var objectID: String?
            var spaceID: String?
            var effectID: String?
            var pointID: String?
            var key: String?
            var number: Double?
            var text: String?
            var enabled: Bool?
            @Guide(description: "Complete curve points, including endpoints, in x order.")
            var curvePoints: [CurvePointEdit]?
            @Guide(description: "Object and field to copy as a structured value.")
            var sourceObjectID: String?
            var sourceKey: String?
            @Guide(description: "Media color with an approved attachment and explicit settings.")
            var mediaColor: MediaColorEdit?
            @Guide(description: "Values for a structured effect field, using the fields listed by editTypes.")
            var values: [ValueEdit]?
            @Guide(description: "Layer UUIDs from a space read, once each.")
            var layerIDs: [String]?
            @Guide(description: "The whole value of a table input: rows from the top, each listing its cells from the first column.")
            var table: [[String]]?
            @Guide(description: "UUID of an approved image or video attachment, also listed in attachmentIDs, for a media input.")
            var attachmentID: String?
        }

        @Generable
        struct WarpPointEdit: Hashable {
            @Guide(description: "Existing control point UUID to preserve its identity, or null for a new point.")
            var pointID: String?
            var x: Double
            var y: Double
        }

        @Generable
        struct Keyframe: Hashable {
            @Guide(description: "An object-local frame from zero through the object's duration in frames.")
            var frame: Int
            var number: Double
        }

        @Generable
        struct ImageInputEdit: Hashable {
            @Guide(description: "UUID of an approved image attachment, also listed in attachmentIDs.")
            var attachmentID: String
            var sourceOffsetSeconds: Double
            var speedPercent: Double
            @Guide(description: "Media tail mode.", .anyOf(MediaTailMode.allCases.map(\.rawValue)))
            var tailMode: String
        }

        @Generable
        struct MediaColorEdit: Hashable {
            var attachmentID: String
            @Guide(description: "Six-digit #RRGGBB color.")
            var color: String
            var centerX: Double
            var centerY: Double
            var zoom: Double
            var rotationDegrees: Double
            var quarterTurns: Int
            var flipsHorizontally: Bool
            var flipsVertically: Bool
            var extendsEdges: Bool
            @Guide(description: "Video repetition.", .anyOf(MediaRepetition.allCases.map(\.rawValue)))
            var repetition: String
            var speedPercent: Double
        }

        @Generable
        struct ValueEdit: Hashable {
            @Guide(description: "Field key from WalavideoAPI. Inside an effect use its relative key, without an effect UUID. Use isEnabled for its Boolean state.")
            var key: String
            @Guide(description: "Numeric fields, such as text.fontSize, take an unquoted number here.")
            var number: Double?
        @Guide(description: "Text fields take text here. Solid colors take a six-digit #RRGGBB value.")
            var text: String?
            var enabled: Bool?
            @Guide(description: "Complete curve points, including endpoints, in x order.")
            var curvePoints: [CurvePointEdit]?
            @Guide(description: "Object and field to copy as a structured value.")
            var sourceObjectID: String?
            var sourceKey: String?
            @Guide(description: "Approved media attachment to apply to a copied media color.")
            var mediaAttachmentID: String?
            @Guide(description: "Media color with an approved attachment and explicit settings.")
            var mediaColor: MediaColorEdit?
            @Guide(description: "An approved image or video and its explicit playback values for an image input.")
            var imageInput: ImageInputEdit?
            @Guide(description: "Null for static values. For numeric animation use two or more points.",
                   .minimumCount(2))
            var keyframes: [Keyframe]?
            @Guide(description: "Layer UUIDs from a space read, once each.")
            var layerIDs: [String]?
        }

        @Generable
        struct EffectEdit: Hashable {
            @Guide(description: "Registered effect ID; include the required fields reported by editTypes in values.", .anyOf(WalavideoAPI.effectDefinitions.map(\.typeID.rawValue)))
            var typeID: String
            @Guide(description: "True for the second list of an object that has two: the region of a partial effect, or the interior of a group control, whose effects each target receives before the body list. For addEffect after an existing effect, null uses its list.")
            var region: Bool?
            @Guide(description: "Whether the new effect is on.")
            var enabled: Bool
            var values: [ValueEdit]?
        }

        @Generable
        struct ObjectEdit: Hashable {
            @Guide(description: "Use text for titles or shape for geometric shapes.",
                   .anyOf(WalavideoAPI.objectKinds.map(\.rawValue)))
            var typeID: String
            @Guide(description: "Absolute start in the space, in the request's timeUnit or in frames.")
            var start: Double
            @Guide(description: "Explicit length in the request's timeUnit or in frames.")
            var duration: Double
            @Guide(description: "The exact layer UUID. Null uses normal placement in an available layer.")
            var layerID: String?
            @Guide(description: "Actual authored content, required for text objects.")
            var content: String?
            @Guide(description: "Object fields. For a new text object use text.fontSize, text.font, and other text.* keys from the catalog for its initial span.")
            var values: [ValueEdit]?
            @Guide(description: "The complete ordered effect list to apply. Include a fill with its intended color for a shape.")
            var effects: [EffectEdit]
        }

        @Generable enum Operation: String {
            case read, readMedia, assign, undo, redo
            case addSpace, removeSpace, setRootSpace, assignProject
            case addLayer, removeLayer, moveLayer, assignLayer
            case addObject, removeObject, moveObject, trimStart, trimEnd, splitObject
            case addEffect, moveEffect, removeEffect, convertEffectUnit
            case addPathPoint, removePathPoint, setPathPointKind
            case addVectorFieldPoint, removeVectorFieldPoint, setMeshPoints
            case addPoint, movePoint, removePoint, startAnimation, stopAnimation, addValue, removeValue, setCurve
            case addAudioSource, removeAudioSource, suggestAudioSources, outputSoundEffect
            case assignCalculation, connect, disconnect
            case chooseMedia, importMedia, addMagicLayer, assignMagicFolder, addVoiceLayer, moveVoiceLayer
            case chooseExportFolder, chooseSoundEffectFolder, exportMovie, exportRange, exportStill
        }

        @Guide(description: "The WalavideoAPI operation to execute. For vector-field control points use addVectorFieldPoint or removeVectorFieldPoint, not addPathPoint; for a mesh grid use setMeshPoints.")
        var operation: Operation
        @Guide(description: "The object or layer UUID the operation addresses.")
        var objectID: String?
        @Guide(description: "The exact space UUID. Required for addObject and for frame inspection without objectID.")
        var spaceID: String?
        @Guide(description: "The effect UUID. For addEffect this is the existing effect after which to insert.")
        var effectID: String?
        @Guide(description: "An API type ID. For readMedia use source, frame, state, audio, audioProfile, or audioTiming.")
        var typeID: String?
        @Guide(description: "The exact existing field key. For chooseMedia, use a media field key to replace its file. For editTypes, an object or effect type ID filters the catalog. For convertEffectUnit use mosaic.sizeUnit or mosaic.centerUnit.")
        var key: String?
        @Guide(description: "A keyframe, path anchor, vector-field control point, or audio source UUID for the chosen operation.")
        var pointID: String?
        @Guide(description: "A numeric field value, or the number of mesh columns for setMeshPoints.")
        var number: Double?
        @Guide(description: "A text field value, the required name for addSpace, the source port key for connect, or the destination unit for convertEffectUnit.")
        var text: String?
        @Guide(description: "A Boolean field value.")
        var enabled: Bool?
        @Guide(description: "A frame in the space. Required for state and frame inspection and for convertEffectUnit.")
        var frame: Int?
        @Guide(description: "For addObject, the unit for object starts and durations. Use null for frame counts.")
        var timeUnit: TimeUnit?
        @Guide(description: "Zero-based move index for an effect or layer, inclusive end frame for exportRange, or mesh row count for setMeshPoints.")
        var index: Int?
        @Guide(description: "Set to true to address the region effects of a partial effect.")
        var region: Bool?
        @Guide(description: "A layer UUID for moveObject, or the source object UUID for connect.")
        var targetID: String?
        @Guide(description: "Coordinates for a path or vector-field point in local pixels.")
        var coordinates: [Double]?
        @Guide(description: "For setMeshPoints, all control points in row-major order, with existing UUIDs retained where appropriate.")
        var warpPoints: [WarpPointEdit]?
        @Guide(description: "Field edits for assign, assignProject, assignLayer, and assignCalculation, or targets for a grouped read.")
        var fields: [FieldEdit]?
        @Guide(description: "For addObject, submit all new objects in this space with their values, effects and animations in one operation.")
        var objects: [ObjectEdit]?
        @Guide(description: "For addEffect, submit all new effects on the existing object in one operation.")
        var effects: [EffectEdit]?
        @Guide(description: "Approved attachment UUIDs for importMedia, or one file or folder UUID for a targeted operation.")
        var attachmentIDs: [String]?
    }

    private static func projectContents(_ project: Project) -> String {
        let spaces = project.spaces.map { "Space \($0.id) \($0.name.debugDescription)" }
        let effects = WalavideoAPI.effectDefinitions.map { definition in
            let required = requiredEffectFields(for: definition.typeID).filter { $0.requiredWhen == nil }.map(\.key)
            let group = " (\(definition.groupID.rawValue))"
            return "\(definition.typeID.rawValue) \(definition.displayName)\(group)" +
                (required.isEmpty ? "" : " (required: \(required.joined(separator: ", ")))")
        }
        return (spaces + [objectTypes, "Effect types:"] + effects)
            .joined(separator: "\n")
    }

    private static var objectTypes: String {
        "Object type IDs: " + WalavideoAPI.objectKinds.map(\.rawValue).joined(separator: ", ")
    }

    private static let spaceBackgroundColorKey = "space.backgroundColor"
    private static let spaceBackgroundOpacityKey = GraphFieldKey.spaceBackgroundOpacity
    private static func requiredEffectFields(for typeID: EffectTypeID) -> [WalavideoAPI.EffectCreationField] {
        effectCreationFields(for: typeID) ?? []
    }

    private static func editTypes(_ request: Request) throws -> String {
        let requested = Set([request.key].compactMap { $0 } + (request.fields ?? []).compactMap(\.key))
        func fields(of object: Object, relativeTo prefix: String? = nil) -> [String] {
            let textPrefix = object.text?.spans.first.map { TextAnimationKey.prefix($0.id) }
            let numbers = WalavideoAPI.numberDefinitions(of: object)
            let values = WalavideoAPI.fields(of: object)
            let ordinary: [String] = values.compactMap { key, value in
                guard value.type != .media else { return nil }
                let field: String
                if let prefix {
                    guard key.hasPrefix(prefix) else { return nil }
                    field = String(key.dropFirst(prefix.count))
                } else if let textPrefix, key.hasPrefix(textPrefix) {
                    field = "text." + key.dropFirst(textPrefix.count)
                } else {
                    guard !key.hasPrefix("effect."), !key.hasPrefix("text.characterGroup."),
                          key != GraphFieldKey.textContent else { return nil }
                    field = key
                }
                let bounds: String
                let presentation: String
                if let definition = numbers[key] {
                    bounds = describeBounds(definition)
                    presentation = definition.presentation.map {
                        " (\($0.name)) [number presentation" + ($0.unit.isEmpty ? "" : ", unit=\($0.unit)") + "]"
                    } ?? ""
                } else {
                    bounds = ""
                    presentation = ""
                }
                return "\(field):\(value.type)\(bounds)\(presentation)"
            }
            let compound = WalavideoAPI.compoundEditGroups(of: object).flatMap(\.fields).compactMap { definition -> String? in
                let key: String
                if let prefix {
                    guard definition.key.hasPrefix(prefix) else { return nil }
                    key = String(definition.key.dropFirst(prefix.count))
                } else {
                    guard !definition.key.hasPrefix("effect.") else { return nil }
                    key = definition.key
                }
                guard values[definition.key] == nil else { return nil }
                let choices: String
                if requested.contains(key), !definition.choices.isEmpty {
                    choices = " [" + describeChoices(definition.choices, relativeTo: prefix) + "]"
                } else {
                    choices = ""
                }
                let limits = [definition.minimum.map { "min=\($0)" }, definition.maximum.map { "max=\($0)" },
                              definition.unit.map { "unit=\($0)" }].compactMap { $0 }
                let bounds = limits.isEmpty ? "" : " [\(limits.joined(separator: ", "))]"
                let presentation = definition.allowsNumericPresentation ? " [number presentation]" : ""
                let details = requested.contains(key) ? definition.details.map { " — \($0)" } ?? "" : ""
                return "\(key):\(definition.type) (\(definition.name))\(bounds)\(presentation)\(choices)\(details)"
            }
            return (ordinary + compound).sorted()
        }
        var result: [String] = []
        for kind in objectKinds where requested.isEmpty || requested.contains(kind.rawValue) {
            // The general fields come from an object that holds no settings; the required ones are listed below.
            let object = kind.requiresExplicitValues ? Object(kind: kind) : Object.empty(kind: kind)
            var keys = fields(of: object) + ["isHidden:boolean"]
            if object.canParticipateInGroupControl { keys.append("participatesInGroupControl:boolean") }
            if kind.requiresExplicitValues {
                keys += ["\(groupControlLayerCountKey):number (required; 0 is every layer below)", "groupControl.composites:boolean (required)"]
            }
            if object.shape != nil { keys += ["shape.kind:text", "shape.sizeSpec:text"] }
            result.append("Object \(kind.rawValue): \(keys.joined(separator: ", "))")
        }
        /// What can be set on an effect made by its approved default, as keys with their types.
        func defaultKeys(of effect: ObjectEffect) -> [String] {
            let object = Object(kind: .shape, effects: [effect])
            var keys = fields(of: object, relativeTo: EffectAnimationKey.prefix(effect.id)) + ["isEnabled:boolean"]
            keys += effect.editableFields.keys.sorted().compactMap { key in
                effect.editableFields[key].map { "\(key):\($0.type.rawValue)" }
            }
            if ShapeEditAddress.effect(objectID: object.id, effectID: effect.id).shape(in: object) != nil {
                keys += ["shape.kind:text", "shape.sizeSpec:text"]
            }
            return keys
        }
        for definition in effectDefinitions where requested.isEmpty || requested.contains(definition.typeID.rawValue) {
            let descriptor = EffectDefinitionRegistry.definition(for: definition.typeID)
            let name = definition.displayName
            let required = requiredEffectFields(for: definition.typeID).filter { $0.requiredWhen == nil }.map(\.key)
            let suffix = required.isEmpty ? "" : " Required: \(required.joined(separator: ", "))."
            if effectCreationDefinition(definition.typeID) != nil, let fields = effectCreationFields(for: definition.typeID) {
                let variants = Set(WalavideoAPI.effectVariantDefinitions(definition.typeID).map(\.key))
                let keys = fields.map { field in
                    let kind = field.kind == .staticNumber ? "number (static)" : field.kind.rawValue
                    let options = field.choices.isEmpty ? (descriptor?.editableChoiceOptions[field.key] ?? []) : field.choices
                    let names = options.map { option in field.choiceNames[option].map { "\(option) (\($0))" } ?? option }
                    let choices = names.isEmpty ? "" : " [\(names.joined(separator: ", "))]"
                    let name = field.name.map { " (\($0))" } ?? ""
                    let group = field.group.map { " [group: \($0)]" } ?? ""
                    let condition = field.requiredWhen.map { " [required when \($0.key)=\($0.values.joined(separator: " or "))]" } ?? ""
                    let structured = variants.contains(field.key) ? " [assign together using values]" : ""
                    return "\(field.key):\(kind)\(name)\(group)\(choices)\(condition)\(structured)"
                }
                let guidance = fields.compactMap(\.guidance).joined(separator: " ")
                let details = guidance.isEmpty ? "" : " " + guidance
                // List creation inputs first, followed by fields that can also be edited.
                let requiredKeys = Set(fields.map(\.key))
                let inherited = makeEffect(definition.typeID).map(defaultKeys(of:))?.filter { key in
                    key.split(separator: ":").first.map { !requiredKeys.contains(String($0)) } ?? false
                } ?? []
                result.append("Effect \(definition.typeID.rawValue) \(name): \((keys + inherited).joined(separator: ", ")).\(suffix)\(details)")
                continue
            }
            guard let effect = makeEffect(definition.typeID) else { continue }
            result.append("Effect \(definition.typeID.rawValue) \(name): \(defaultKeys(of: effect).joined(separator: ", ")).\(suffix)")
        }
        // Calculations are listed from the same definitions that validate and evaluate them.
        let branch = GraphCalculationKind.defaultBranch
        if requested.isEmpty || requested.contains(branch.catalogName) {
            let keys = GraphCalculationKind.branchComparedKeys
            let comparisons = GraphComparison.allCases.map { comparison in
                "\(comparison.rawValue) (compares: \(comparison.comparableTypes.map(\.catalogName).joined(separator: ", ")); "
                    + "\(keys[1]) is \(comparison == .equal ? "the same type" : comparison.secondType(after: .table).catalogName))"
            }
            result.append("Object \(branch.catalogName): Set by fields comparison, compares, gives; "
                + "a link to a compared or result input, or from the result, also sets compares or gives to the other end's type. comparison: "
                + comparisons.joined(separator: "; ") + ". gives: " + GraphValueType.allCases.map(\.catalogName).joined(separator: ", ")
                + ". Inputs \(keys[0]) and \(keys[1]) are compared; \(GraphCalculationKind.branchMatchedKey) is the result when the comparison holds, "
                + "\(GraphCalculationKind.branchOtherwiseKey) when it does not, both of the gives type. Result: \(GraphCalculation.resultKey). "
                + "Inputs take number, text, table (rows of cells), color (#RRGGBB in text or mediaColor), font (text) and media (an approved attachment named by the field's attachmentID, also listed in attachmentIDs).")
        }
        let tableCell = GraphCalculationKind.tableCell
        if requested.isEmpty || requested.contains(tableCell.catalogName) {
            result.append("Object \(tableCell.catalogName): Inputs \(GraphCalculationKind.tableCellTableKey):\(GraphValueType.table.catalogName), "
                + "\(GraphCalculationKind.tableCellRowKey):number and \(GraphCalculationKind.tableCellColumnKey):number (whole numbers counted from 1; any other number gives none). "
                + "Result \(GraphCalculation.resultKey):\(tableCell.resultType.catalogName), the text of that cell; "
                + "none when the table has no such cell; a field linked to it then keeps its own value.")
        }
        if result.isEmpty {
            throw EditFailure("No matching object or effect types were found in editTypes.")
        }
        result.append("shape.kind values: " + ShapeKind.allCases.map(\.rawValue).joined(separator: ", "))
        return result.joined(separator: "\n")
    }

    static func documentContext(project: Project, space: Space) -> String {
        """
        Open space ID: \(space.id)
        Export space ID: \(project.rootSpaceID)
        Export destination configured: \(project.exportSettings.outputDirectoryBookmark != nil)
        Open space dimensions: \(space.width) × \(space.height) pixels
        Open space background: \(spaceBackgroundColorKey)=\(describe(space.backgroundColor)), \(spaceBackgroundOpacityKey)=\(space.backgroundColor.alpha * 100)
        Space outputs: \(SpaceOutputMeasurement.allCases.map(\.rawValue).joined(separator: ", ")) (numbers measured from the frame), \(GraphFieldKey.spaceSpeakers) (table of the voice layers speaking at that frame: one row each, its name in the only column)
        Open space timeline length: \(space.timeline.durationFrame) frames
        Project frame rate: \(project.settings.frameRate)
        \(objectTypes)
        """
    }

    struct ObjectInsertion: Hashable {
        let kind: ObjectKind
        let spaceID: UUID
        let start: Int
        let duration: Int
        let layerID: UUID?
        let content: String?
        let values: [Request.ValueEdit]
        let effects: [Request.EffectEdit]
    }

    struct EditFailure: Error {
        let detail: String

        init(_ detail: String) { self.detail = detail }
    }

    private static func editFailure(_ message: String, cause: Error?) -> EditFailure {
        EditFailure(message + (cause.map { " \($0.localizedDescription)" } ?? ""))
    }

    enum AudioText {
        case embeddedLyrics(String), speechTranscript(WalavideoSpeechTranscription.Transcript)

        var evidence: String {
            let label: String
            let text: String
            switch self {
            case .embeddedLyrics(let lyrics): (label, text) = ("Embedded lyrics", lyrics)
            case .speechTranscript(let transcript):
                label = transcript.cues.isEmpty
                    ? "On-device speech transcript (no timing, may misrecognize singing)"
                    : "On-device speech transcript (source time in seconds, may misrecognize singing)"
                text = transcript.cues.isEmpty ? transcript.text : SubtitleText.notation(transcript.cues)
            }
            let excerpt = text.prefix(8192)
            return "\(label): \(excerpt)" + (excerpt.endIndex == text.endIndex ? "" : "\n[Text truncated.]")
        }
    }

    struct AudioProfile {
        let duration: Double
        let pulseBPM: Double?

        var evidence: String {
            let seconds = String(format: "%.3f", duration)
            let pulse = pulseBPM.map { "Estimated pulse: \(String(format: "%.1f", $0)) BPM." }
                ?? "No pulse estimate available."
            return "Source duration: \(seconds) seconds. \(pulse)"
        }
    }

    struct VisualSample {
        let image: CGImage
        let sourceSeconds: Double?
    }

    struct MediaReading {
        enum Source: Equatable {
            case object(UUID, MediaRef), attachment(UUID)
            case frame(spaceID: UUID, objectID: UUID?, frame: Int)
        }
        let source: Source
        var image: CGImage?
        var audioText: AudioText?
        var audioProfile: AudioProfile?
        var details: String? = nil
        var imageContext: String? = nil
        var projectSnapshot: Project? = nil
        var frameReadingPolicy: GenAIReadingPolicy? = nil
        let audioFailure: String?

        mutating func merge(_ reading: Self) {
            if let newImage = reading.image {
                image = newImage
                imageContext = reading.imageContext
            }
            audioText = reading.audioText ?? audioText
            audioProfile = reading.audioProfile ?? audioProfile
            details = reading.details ?? details
        }

        func isCurrent(in project: Project, policy: GenAIReadingPolicy) -> Bool {
            switch source {
            case .attachment: return true
            case .frame: return projectSnapshot == project && frameReadingPolicy == policy
            case let .object(id, media):
                guard let object = project.findObject(id), object.media == media,
                      !project.assertionGraph.refusesAIReading(subject: .media(media.token)) else { return false }
                return ((image == nil && details == nil) || policy.allows(.visual, object: object, in: project))
                    && ((audioText == nil && audioProfile == nil) || policy.allows(.audio, object: object, in: project))
            }
        }

        var label: String {
            switch source {
            case .object(let id, _): "object \(id)"
            case .attachment(let id): "attachment \(id)"
            case let .frame(spaceID, objectID, frame):
                "space \(spaceID) frame \(frame)" + (objectID.map { " (target object \($0))" } ?? "")
            }
        }
    }

    nonisolated static func visualSample(at url: URL, kind: ObjectKind, seconds: Double) async throws -> WalavideoAPI.VisualSample? {
        if kind == .vectorImage {
            return VectorImageLoader.cgImage(url: url).map { .init(image: $0, sourceSeconds: nil) }
        }
        if kind == .image || kind == .character,
           let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 768
            ] as CFDictionary).map { .init(image: $0, sourceSeconds: nil) }
        }
        if kind == .video {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 768, height: 768)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            guard time.isNumeric else { return nil }
            let sample = try await generator.image(at: time)
            return .init(image: sample.image, sourceSeconds: sample.actualTime.seconds)
        }
        return nil
    }

    nonisolated static func audioText(at url: URL, kind: MediaKind, locale: Locale, timed: Bool) async throws -> WalavideoAPI.AudioText {
        let asset = AVURLAsset(url: url)
        if !timed, let lyrics = try await asset.load(.lyrics)?.trimmingCharacters(in: .whitespacesAndNewlines), !lyrics.isEmpty {
            return .embeddedLyrics(lyrics)
        }
        guard !(try await asset.loadTracks(withMediaType: .audio)).isEmpty else {
            throw WalavideoAPI.EditFailure("The supplied file has no audio track.")
        }
        let destination = FileManager.default.temporaryDirectory.appending(path: "walavideo-media-reading-\(UUID()).m4a")
        defer { if kind == .video { try? FileManager.default.removeItem(at: destination) } }
        do {
            guard let transcript = try await WalavideoSpeechTranscription.transcribe(
                locale: locale, prepareAssets: true, includeTiming: timed, sourceURL: {
                if kind == .audio { return url }
                guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                try await export.export(to: destination, as: .m4a)
                return destination
            }) else {
                throw WalavideoAPI.EditFailure("On-device speech recognition returned no text. It is designed for speech and may not recognize singing.")
            }
            return .speechTranscript(transcript)
        } catch is WalavideoSpeechTranscription.Unavailable {
            throw WalavideoAPI.EditFailure("On-device speech recognition is unavailable for \(locale.identifier).")
        }
    }

    static func readMedia(_ request: Request, in model: EditorModel, policy: GenAIReadingPolicy,
                          attachments: [UUID: any WalavideoAPIFile] = [:]) async throws -> MediaReading? {
        if request.typeID == "frame" || request.typeID == "state" {
            return try await inspectFrame(request, in: model, policy: policy)
        }
        let source: MediaReading.Source
        let kind: ObjectKind
        let mediaKind: MediaKind
        let url: URL
        let visual: Bool
        let audio: Bool
        let seconds: Double
        let profileOnly = request.typeID == "audioProfile"
        let timed = request.typeID == "audioTiming"
        let audioOnly = request.typeID == "audio" || profileOnly || timed
        let audioDenied = "Audio reading is disabled for this source by the current settings or its reading refusal."
        if let ids = request.attachmentIDs {
            guard request.objectID == nil, ids.count == 1, let id = UUID(uuidString: ids[0]),
                  let file = attachments[id] else {
                throw EditFailure("Use one approved attachment ID.")
            }
            source = .attachment(id)
            guard let fileKind = file.objectKind else {
                guard request.typeID == "source", policy.enabled,
                      let text = try await Task.detached(operation: { try file.plainText() }).value else {
                    throw EditFailure("No readable text is available for this attachment.")
                }
                try Task.checkCancellation()
                return .init(source: source, image: nil, audioText: nil, audioProfile: nil,
                             details: "Attached text: \(text.debugDescription)", audioFailure: nil)
            }
            kind = fileKind
            mediaKind = MediaKind(rawValue: fileKind.rawValue) ?? .image
            visual = policy.allows(.visual, source: kind)
            audio = policy.allows(.audio, source: kind)
            seconds = request.number ?? 0
            url = file.url
        } else {
            guard let id = request.objectID.flatMap(UUID.init(uuidString:)),
                  let object = object(id).value(in: model.project), let media = object.media else {
                throw EditFailure("The selected object has no source media.")
            }
            source = .object(id, media)
            kind = object.tachie == nil ? (ObjectKind(rawValue: media.kind.rawValue) ?? object.kind) : .character
            mediaKind = media.kind
            visual = policy.allows(.visual, object: object, in: model.project)
            audio = policy.allows(.audio, object: object, in: model.project)
            seconds = request.number ?? object.mediaParamsValue.sourceOffsetSeconds
            guard !audioOnly || audio else {
                throw EditFailure(audioDenied)
            }
            guard visual || audio else { return nil }
            guard !model.project.assertionGraph.refusesAIReading(subject: .media(media.token)) else {
                throw EditFailure("The source refuses AI reading.")
            }
            guard let resolved = model.resolvedURL(for: media) else {
                throw EditFailure("The project's source file could not be opened. Reattach the source or restore its file access.")
            }
            url = resolved
        }
        if audioOnly && !audio { throw EditFailure(audioDenied) }
        let canHaveAudio = mediaKind == .audio || mediaKind == .video
        if audioOnly && !canHaveAudio { throw EditFailure("The selected source is not an audio or video file.") }
        let sample = !audioOnly && visual && mediaKind != .audio && seconds.isFinite && seconds >= 0
            ? try? await visualSample(at: url, kind: kind, seconds: seconds) : nil
        let image = sample?.image
        var details: String?
        if request.typeID == "source", visual, mediaKind != .audio {
            var facts: [String] = []
            if let size = await EditorModel.sourcePixelSize(at: url, kind: mediaKind) {
                facts.append("Source dimensions: \(size.width) × \(size.height) pixels.")
            }
            if mediaKind == .video {
                let asset = MediaDurationResolver.asset(for: url)
                if let duration = await MediaDurationResolver.seconds(for: asset) {
                    facts.append("Source duration: \(duration) seconds.")
                }
                if let track = try? await asset.loadTracks(withMediaType: .video).first,
                   let rate = try? await track.load(.nominalFrameRate), rate > 0, rate.isFinite {
                    facts.append("Nominal source frame rate: \(rate) fps.")
                }
            }
            if !facts.isEmpty { details = facts.joined(separator: " ") }
        }
        try Task.checkCancellation()
        var audioText: AudioText?
        var audioProfile: AudioProfile?
        var audioFailure: String?
        if audio && canHaveAudio && request.typeID != "source" {
            do {
                if profileOnly {
                    let asset = MediaDurationResolver.asset(for: url)
                    guard !(try await asset.loadTracks(withMediaType: .audio)).isEmpty,
                          let duration = await MediaDurationResolver.seconds(for: asset) else {
                        throw EditFailure("The source has no readable audio duration.")
                    }
                    audioProfile = .init(duration: duration, pulseBPM: nil)
                    let pulse = try await AudioWaveformLoader.shared.estimatedBeatsPerMinute(for: url)
                    audioProfile = .init(duration: duration, pulseBPM: pulse)
                } else {
                    let locale = request.text.map(Locale.init(identifier:)) ?? .current
                    audioText = try await Self.audioText(at: url, kind: mediaKind, locale: locale, timed: timed)
                }
            } catch is CancellationError { throw CancellationError() }
            catch let failure as EditFailure { audioFailure = failure.detail }
            catch {
                let error = error as NSError
                audioFailure = "On-device audio reading failed (\(error.domain) \(error.code))."
            }
        } else if canHaveAudio && request.typeID != "source" {
            audioFailure = audioDenied
        }
        try Task.checkCancellation()
        guard image != nil || details != nil || audioText != nil || audioProfile != nil else {
            if let audioFailure { throw EditFailure(audioFailure) }
            return nil
        }
        let imageContext = sample?.sourceSeconds.map { "source time \($0) seconds" }
        return .init(source: source, image: image, audioText: audioText, audioProfile: audioProfile,
                     details: details, imageContext: imageContext, audioFailure: audioFailure)
    }

    static func readStateFields(objectID: UUID, frame: Int, keys: [String], in model: EditorModel,
                                policy: GenAIReadingPolicy) async throws -> MediaReading {
        guard let first = keys.first else { throw CocoaError(.coderInvalidValue) }
        let request = Request(operation: .readMedia, objectID: objectID.uuidString, typeID: "state", key: first, frame: frame)
        return try await inspectFrame(request, in: model, policy: policy, requestedKeys: keys)
    }

    private static func measurementMedia(for refs: Set<MediaRef>, model: EditorModel) -> ProjectFrameRenderer.MediaResolver {
        let urls = Dictionary(refs.compactMap { ref in
            model.resolvedURL(for: ref).map { (ref.token, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let sizes = model.mediaPixelSizes, waveforms = model.audioWaveforms, durations = model.mediaDurations
        return ProjectFrameRenderer.MediaResolver(urlForMedia: { urls[$0.token] },
            pixelSizeForMedia: { sizes[$0.token] }, waveformForMedia: { waveforms[$0.token] },
            durationForMedia: { durations[$0.token] })
    }

    private static func measurementSources(for measurement: SpaceOutputMeasurement?, in space: Space,
                                           project: Project, policy: GenAIReadingPolicy) throws -> Set<MediaRef> {
        guard measurement != nil || project.needsSpaceOutputMeasurements else { return [] }
        let scopes = inspectionScopes(for: space, target: nil, frame: nil, in: project)
        let objects = scopes.flatMap(\.objects)
        let refs = Set(objects.flatMap(\.mediaReferences) + scopes.flatMap { $0.space.mediaReferences })
        var kinds: Set<AIReadingKind> = []
        if let measurement { kinds.insert(measurement == .volume ? .audio : .visual) }
        for scope in scopes {
            for link in scope.space.graph.links where link.source.owner == scope.space.id {
                switch SpaceOutputMeasurement(rawValue: link.source.key) {
                case .volume: kinds.insert(.audio)
                case .brightness: kinds.insert(.visual)
                case nil: break
                }
            }
        }
        if kinds.contains(.visual), objects.contains(where: { $0.tachie?.monitorLayer != nil }) { kinds.insert(.audio) }
        guard !kinds.isEmpty else { return [] }
        // A measurement that depends on the speakers output reads which voices play: those voices, and only
        // those, need audio reading too, as `readableMedia` requires of them.
        let voiceIDs = Set(scopes.flatMap(\.speakerVoices))
        if !voiceIDs.isEmpty {
            guard policy.reads(.audio), objects.filter({ voiceIDs.contains($0.id) })
                .allSatisfy({ policy.allows(.audio, object: $0, in: project) }) else {
                throw EditFailure("Reading this space output is disabled by the current settings or a reading refusal.")
            }
        }
        guard kinds.allSatisfy({ kind in policy.reads(kind) && objects.allSatisfy { policy.allows(kind, object: $0, in: project) } }),
              refs.allSatisfy({ !project.assertionGraph.refusesAIReading(subject: .media($0.token)) }) else {
            throw EditFailure("Reading this space output is disabled by the current settings or a reading refusal.")
        }
        return refs
    }

    private static func inspectFrame(_ request: Request, in model: EditorModel,
                                     policy: GenAIReadingPolicy, requestedKeys: [String]? = nil) async throws -> MediaReading {
        let project = model.project
        let target: Object?
        let space: Space
        guard request.attachmentIDs == nil else { throw EditFailure("Use source to inspect an attachment.") }
        if let id = request.objectID {
            guard let uuid = UUID(uuidString: id), let index = model.spaceIndex(containingObjectID: uuid),
                  let object = project.spaces[index].timeline.find(uuid),
                  request.spaceID == nil || request.spaceID.flatMap(UUID.init(uuidString:)) == project.spaces[index].id
            else { throw EditFailure("Use an object UUID and its owning space.") }
            space = project.spaces[index]
            target = object
        } else {
            guard let spaceID = request.spaceID.flatMap(UUID.init(uuidString:)),
                  let requested = project.spaces.first(where: { $0.id == spaceID }) else {
                throw EditFailure("Use the UUID of an existing space.")
            }
            space = requested
            target = nil
        }
        let isFrame = request.typeID == "frame"
        let lastFrame = max(0, space.timeline.durationFrame - 1)
        guard let frame = request.frame, (0...lastFrame).contains(frame) else {
            throw EditFailure("Use a frame within the owning space.")
        }
        let frameSource = MediaReading.Source.frame(spaceID: space.id, objectID: target?.id, frame: frame)
        let time = Double(frame) / project.settings.frameRate
        // The speakers come from layer intervals alone: no measuring, decoding or rendering. What may be read
        // is decided below, with every other reading, from the voices speaking at this frame.
        let readsSpeakers = !isFrame && target == nil && request.key == GraphFieldKey.spaceSpeakers
        let measurement = !isFrame && target == nil ? request.key.flatMap(SpaceOutputMeasurement.init(rawValue:)) : nil
        let measurementRefs = try readsSpeakers ? Set<MediaRef>() : measurementSources(for: measurement, in: space, project: project, policy: policy)
        if let measurement {
            let media = measurementMedia(for: measurementRefs, model: model)
            let value = try await measuredValue(measurement, in: space.id, frame: frame, project: project, media: media)
            return .init(source: .frame(spaceID: space.id, objectID: nil, frame: frame),
                         details: "\(measurement.rawValue) = \(value)", projectSnapshot: project, frameReadingPolicy: policy, audioFailure: nil)
        }
        guard target != nil || isFrame || readsSpeakers else { throw EditFailure("Use an object UUID to inspect its state.") }
        let scopes = readsSpeakers
            ? [speakersScope(in: space, at: time, project: project)]
            : inspectionScopes(for: space, target: target, frame: isFrame ? frame : nil, in: project, voiceFrame: frame)
        guard let scopeRefs = readableMedia(in: scopes, target: target, isFrame: isFrame, policy: policy, project: project) else {
            throw EditFailure("Reading this frame or its input is disabled by the current settings or a reading refusal.")
        }
        let refs = scopeRefs.union(measurementRefs)
        guard refs.allSatisfy({ !project.assertionGraph.refusesAIReading(subject: .media($0.token)) }) else {
            throw EditFailure("A source used by this inspection refuses AI reading.")
        }
        if readsSpeakers {
            let rows = WalavideoAPI.speakingRows(in: space.id, at: time, project: project) ?? []
            return .init(source: frameSource, details: "\(GraphFieldKey.spaceSpeakers) = \(describeTable(rows))",
                         projectSnapshot: project, frameReadingPolicy: policy, audioFailure: nil)
        }
        var urls: [UUID: URL] = [:]
        var sizes = model.mediaPixelSizes
        for ref in refs {
            guard let url = model.resolvedURL(for: ref) else { continue }
            urls[ref.token] = url
            if sizes[ref.token] == nil, ref.kind != .audio {
                sizes[ref.token] = await EditorModel.sourcePixelSize(at: url, kind: ref.kind)
            }
            try Task.checkCancellation()
        }
        let source = MediaReading.Source.frame(spaceID: space.id, objectID: target?.id, frame: frame)
        let pixelSizes = sizes
        let resolvedURLs = urls, waveforms = model.audioWaveforms, durations = model.mediaDurations
        let media = ProjectFrameRenderer.MediaResolver(urlForMedia: { resolvedURLs[$0.token] },
            pixelSizeForMedia: { pixelSizes[$0.token] }, waveformForMedia: { waveforms[$0.token] },
            durationForMedia: { durations[$0.token] })
        let prepared = try await preparingSpaceOutputs(in: project, spaceID: space.id, media: media)
        let snapshot = try AppObjectPlacementResolver.resolvingSpaceDimensions(
            in: prepared, spaceID: space.id, frame: frame, mediaPixelSize: { pixelSizes[$0.token] })
        let details: String?
        if let target {
            let resolver = AppObjectPlacementResolver(project: snapshot, frame: frame, mediaPixelSize: { pixelSizes[$0.token] })
            let evaluated = resolver.evaluated(target)
            guard let layer = space.timeline.directLayer(containingObjectID: target.id) else {
                throw EditFailure("The object no longer has an owning layer.")
            }
            let visible = target.isVisible(atFrame: frame) && !layer.isHidden
            var lines = [
                "\(target.tachie == nil ? target.kind.rawValue : ObjectKind.character.rawValue), layer \(layer.id), frames \(target.startFrame)..<\(target.endFrame).",
                "Evaluation at space frame \(frame), \(Double(frame) / project.settings.frameRate) seconds. Active on an unhidden layer: \(visible).",
            ]
            if target.supportsDrawing && visible, request.key == nil {
                let boundary = try resolver.resolve(target).spatialBoundary
                let center = boundary.point(at: SIMD3(repeating: 0.5))
                lines.append("Boundary center (space XYZ pixels): \(center.x), \(center.y), \(center.z). Boundary axis lengths: \(boundary.axisLengths.x), \(boundary.axisLengths.y), \(boundary.axisLengths.z).")
            }
            if request.key == nil, visible, let ref = target.media, let url = urls[ref.token],
               ref.kind == .audio || ref.kind == .video,
               let duration = await MediaDurationResolver.seconds(for: url) {
                let local = Double(frame - target.startFrame) / project.settings.frameRate
                let seconds = target.mediaSourceTime(localTime: local,
                    durationSeconds: Double(target.durationFrame) / project.settings.frameRate,
                    sourceDurationSeconds: duration, speed: resolver.graph.speedCurve(of: target))
                lines.append("Source time: \(seconds) seconds of \(duration).")
            }
            if request.key == nil, visible, let id = target.spaceID,
               let child = project.spaces.first(where: { $0.id == id }),
               let childFrame = target.spaceSourceFrame(localFrame: frame - target.startFrame,
                    frameRate: project.settings.frameRate, durationFrame: child.timeline.durationFrame,
                    speed: resolver.graph.speedCurve(of: target)) {
                lines.append("Referenced space \(id), source frame \(childFrame).")
            }
            // A calculation's result is the value every link from it carries here; none where it gives none.
            let calculationResult = target.graphCalculation == nil ? nil
                : resolver.graph.value(of: GraphPort(owner: target.id, key: GraphCalculation.resultKey)).map { describe($0) } ?? "none"
            if let error = resolver.graph.evaluationError { throw error }
            if !isFrame {
                var values = WalavideoAPI.fields(of: evaluated).mapValues { describe($0) }
                    .merging(objectProperties(evaluated)) { _, property in property }
                if let calculationResult { values[GraphCalculation.resultKey] = "\(calculationResult)" }
                let keys = requestedKeys ?? request.key.map { [$0] } ?? values.keys.sorted()
                let fields = keys.compactMap { key in values[key].map { "\(key) = \($0)" } }
                if request.key != nil && fields.count != keys.count {
                    throw EditFailure("The requested field is unavailable on this object.")
                }
                lines.append(contentsOf: fields)
                for scope in request.key == nil ? evaluated.effectScopes : [] {
                    let effects = evaluated[effects: scope]
                    guard !effects.isEmpty else { continue }
                    lines.append("Effects (\(scope), in evaluation order): " + effects.map {
                        "\($0.id) \($0.typeID.rawValue) isEnabled=\($0.isEnabled)"
                    }.joined(separator: ", "))
                }
            }
            details = lines.joined(separator: "\n")
        } else {
            details = "Composed space dimensions: \(snapshot.rootSpace.width) × \(snapshot.rootSpace.height) pixels."
        }
        let image: CGImage?
        if isFrame {
            image = try await ProjectFrameRenderer.inspectionImage(project: snapshot, frame: frame, media: media)
        } else {
            image = nil
        }
        try Task.checkCancellation()
        return .init(source: source, image: image, audioText: nil, audioProfile: nil, details: details,
                     imageContext: isFrame ? "composed space, including surrounding objects" : nil,
                     projectSnapshot: project, frameReadingPolicy: policy, audioFailure: nil)
    }

    private struct InspectionScope {
        let space: Space
        let objects: [Object]
        let linkedSources: Set<UUID>
        /// The voices a link from the speakers output depends on: they are read as audio, whatever their kind.
        var speakerVoices: Set<UUID> = []
        /// The voices reached only as what the speakers output depends on, not also as a picture or an input of
        /// one: their audio is read, their picture is not.
        var voiceOnly: Set<UUID> = []
    }

    /// An object read at a time, or at no known time; `asVoice` when reached only as a speaking voice.
    private struct TimedID: Hashable {
        let id: UUID
        let time: Double?
        var asVoice = false
    }

    /// Every voice object that plays at `time` on a shown voice layer. Names come one per layer, but each of a
    /// layer's playing objects is a dependency, not only the first of overlapping ones.
    private static func speakingVoices(in space: Space, at time: Double, frameRate: Double) -> [Object] {
        space.timeline.layers.filter { $0.voice != nil && !$0.isHidden }
            .flatMap { $0.objects.filter { $0.isSpeaking(at: time, frameRate: frameRate) } }
    }

    /// The dependency of reading the speakers output directly at `time`.
    private static func speakersScope(in space: Space, at time: Double, project: Project) -> InspectionScope {
        let voices = speakingVoices(in: space, at: time, frameRate: project.settings.frameRate)
        return InspectionScope(space: space, objects: voices, linkedSources: Set(voices.map(\.id)),
                               speakerVoices: Set(voices.map(\.id)), voiceOnly: Set(voices.map(\.id)))
    }

    /// The media a read depends on through its scopes, or nil where reading them is disabled by the policy or a
    /// refusal. Speakers' voices need audio reading; a calculation holds no media, so it needs no media reading,
    /// only that it is readable; its own media (a colour's or a file input) is checked as the media it is.
    private static func readableMedia(in scopes: [InspectionScope], target: Object?, isFrame: Bool,
                                      policy: GenAIReadingPolicy, project: Project) -> Set<MediaRef>? {
        let objects = scopes.flatMap(\.objects)
        let objectIDs = Set(objects.map(\.id))
        let monitorsAudio = isFrame && objects.contains { $0.tachie?.monitorLayer != nil }
        let linkedSources = Set(scopes.flatMap(\.linkedSources))
        let voices = Set(scopes.flatMap(\.speakerVoices))
        let voiceOnly = Set(scopes.flatMap(\.voiceOnly))
        let inputs = monitorsAudio ? project.allObjects : objects
        guard policy.enabled, (!isFrame || policy.reads(.visual)),
              target.map({ project.allowsAIReading(objectID: $0.id) }) != false,
              inputs.allSatisfy({ object in
                  let audioOnly = object.kind == .audio || object.kind == .soundEffect
                  let needsAudio = audioOnly && (!isFrame || target?.id == object.id || linkedSources.contains(object.id)) ||
                      monitorsAudio && object.kind.supportsAudioEffects || voices.contains(object.id)
                  let needsVisual = !audioOnly && object.calculation == nil && objectIDs.contains(object.id)
                      && !voiceOnly.contains(object.id)
                  return (!objectIDs.contains(object.id) || project.allowsAIReading(objectID: object.id))
                      && (!needsAudio || policy.allows(.audio, object: object, in: project))
                      && (!needsVisual || policy.allows(.visual, object: object, in: project))
              }) else { return nil }
        func references(_ object: Object) -> [MediaRef] {
            if !monitorsAudio, isFrame, !linkedSources.contains(object.id), target?.id != object.id,
               object.kind == .audio || object.kind == .soundEffect { return [] }
            return object.mediaReferences
        }
        let spaceRefs = scopes.flatMap { $0.space.mediaReferences }
        // A voice read only for the speakers brings no media to load, only its interval is read; but the refusal
        // of its media is still respected. Each object is chosen once, so media another object uses stays.
        guard (inputs.flatMap(references) + spaceRefs)
            .allSatisfy({ !project.assertionGraph.refusesAIReading(subject: .media($0.token)) }) else { return nil }
        return Set(inputs.filter { !voiceOnly.contains($0.id) }.flatMap(references) + spaceRefs)
    }

    /// `voiceFrame` is the frame a state read evaluates in the read space. Every dependency is followed at the
    /// time its value is read: an object source is read at the reader's time held within the object's own interval,
    /// as `SpaceGraphEvaluator.value(of:)` reads it, and a calculation or the space at the reader's time. A link from the
    /// speakers output depends on the voices playing at that time; where the time is not known (another space, or
    /// no frame) it depends on every voice of that space.
    private static func inspectionScopes(for space: Space, target: Object?, frame: Int?, in project: Project,
                                         voiceFrame: Int? = nil) -> [InspectionScope] {
        var expanded = Set<UUID>()
        var scopes: [UUID: InspectionScope] = [:]
        let fps = project.settings.frameRate
        func visit(_ space: Space, target: Object?, frame: Int?, time: Double?) {
            if target == nil, frame == nil {
                guard expanded.insert(space.id).inserted else { return }
            }
            let links = Dictionary(grouping: space.graph.links, by: { $0.destination.owner })
            var seen = Set<TimedID>()
            var reached = Set<UUID>()
            var voiceReached = Set<UUID>()
            var linkedSources = Set<UUID>()
            var speakerVoices = Set<UUID>()
            let activeIDs = frame.map { space.timeline.compositionOrder(atFrame: $0).map(\.id) }
            var remaining: [TimedID] = []
            func push(_ id: UUID, _ time: Double?) { remaining.append(TimedID(id: id, time: time)) }
            func sourceTime(of id: UUID, from time: Double?) -> Double? {
                guard let time, let object = space.timeline.find(id), object.graphCalculation == nil else { return time }
                return min(Double(object.endFrame) / fps, max(Double(object.startFrame) / fps, time))
            }
            push(space.id, time)
            if let target { push(target.id, time) }
            for id in activeIDs ?? (target == nil ? space.timeline.topLevelObjects.map(\.id) : []) { push(id, time) }
            while let entry = remaining.popLast() {
                guard seen.insert(entry).inserted else { continue }
                // The speakers output depends only on a voice's interval, so nothing it reads is followed.
                if entry.asVoice { voiceReached.insert(entry.id); continue }
                reached.insert(entry.id)
                for link in links[entry.id] ?? [] {
                    linkedSources.insert(link.source.owner)
                    push(link.source.owner, sourceTime(of: link.source.owner, from: entry.time))
                    if link.source.owner == space.id, link.source.key == GraphFieldKey.spaceSpeakers {
                        let voices = entry.time.map { speakingVoices(in: space, at: $0, frameRate: fps) }
                            ?? space.timeline.layers.filter { $0.voice != nil }.flatMap(\.objects)
                        speakerVoices.formUnion(voices.map(\.id))
                        linkedSources.formUnion(voices.map(\.id))
                        for voice in voices { remaining.append(TimedID(id: voice.id, time: entry.time, asVoice: true)) }
                    }
                    if ObjectBoundaryComponent(rawValue: link.source.key) != nil,
                       let layer = space.timeline.findLayer(link.source.owner) {
                        let sources = layer.objectBoundarySources.map(\.id)
                        linkedSources.formUnion(sources)
                        for id in sources { push(id, entry.time) }
                    }
                }
                guard let object = space.timeline.find(entry.id) else { continue }
                for id in object.placementTargetIDs { push(id, entry.time) }
                if let layer = object.text?.voiceMonitorLayer, layer > 0, space.timeline.layers.indices.contains(layer - 1) {
                    let voices = space.timeline.layers[layer - 1].objects.map(\.id)
                    linkedSources.formUnion(voices)
                    for id in voices { push(id, entry.time) }
                }
                if frame != nil, let camera = object.camera {
                    for layerID in [camera.targetLayerID, camera.focusLayerID].compactMap({ $0 }) {
                        for id in space.timeline.findLayer(layerID)?.objects.map(\.id) ?? [] { push(id, entry.time) }
                    }
                }
            }
            let objects = space.timeline.topLevelObjects.filter { reached.contains($0.id) || voiceReached.contains($0.id) }
            scopes[space.id] = .init(space: space, objects: objects, linkedSources: linkedSources, speakerVoices: speakerVoices,
                                     voiceOnly: voiceReached.subtracting(reached))
            // A render input can read another time in the same space or in a referenced space.
            for id in Set(objects.flatMap(\.referencedSpaceIDs)) {
                if let child = project.spaces.first(where: { $0.id == id }) { visit(child, target: nil, frame: nil, time: nil) }
            }
        }
        visit(space, target: target, frame: frame, time: voiceFrame.map { Double($0) / fps })
        return Array(scopes.values)
    }

    /// An untyped variable takes the value of what it is first connected to, read at its own start. A link or
    /// a calculation's result is evaluated for that; reading it needs the permission any read of it needs. A field's
    /// own stored value is taken as it is, not evaluated.
    private static func connectionReadsAllowed(source: GraphPort, destination: GraphPort, in space: Space,
                                               project: Project, policy: GenAIReadingPolicy) -> Bool {
        func emptyVariable(_ port: GraphPort) -> Object? {
            guard port.key == GraphFieldKey.variableValue, let object = space.timeline.find(port.owner),
                  object.kind == .variable, object.variableValue == nil else { return nil }
            return object
        }
        let read: GraphPort
        let variable: Object
        if let found = emptyVariable(destination) {
            variable = found
            read = source
        } else if let found = emptyVariable(source) {
            variable = found
            read = destination
        } else {
            return true
        }
        let time = Double(variable.startFrame) / project.settings.frameRate
        let scopes: [InspectionScope]
        let target: Object?
        if read.owner == space.id, read.key == GraphFieldKey.spaceSpeakers {
            scopes = [speakersScope(in: space, at: time, project: project)]
            target = nil
        } else if let calculationObject = space.timeline.find(read.owner), calculationObject.graphCalculation != nil, read.key == GraphCalculation.resultKey {
            // Only a calculation's result is evaluated; its input field's own stored value is copied, as
            // `connectGraph` does, and no other input of the calculation is evaluated for it.
            scopes = inspectionScopes(for: space, target: calculationObject, frame: nil, in: project, voiceFrame: variable.startFrame)
            target = calculationObject
        } else {
            return true
        }
        return readableMedia(in: scopes, target: target, isFrame: false, policy: policy, project: project) != nil
    }

    static func objectInsertions(_ request: Request, in project: Project) throws -> [ObjectInsertion] {
        guard let spaceID = request.spaceID.flatMap(UUID.init(uuidString:)),
              let space = WalavideoAPI.space(spaceID).value(in: project) else {
            throw EditFailure("Use the UUID of an existing space.")
        }
        guard let objects = request.objects, !objects.isEmpty else {
            throw EditFailure("Supply a nonempty objects list with each object's start, duration and effects.")
        }
        func frames(_ value: Double) -> Int? {
            switch request.timeUnit {
            case .seconds: Int(exactly: (value * project.settings.frameRate).rounded())
            case .minutes: Int(exactly: (value * 60 * project.settings.frameRate).rounded())
            case nil: Int(exactly: value)
            }
        }
        return try objects.enumerated().map { index, object in
            guard let kind = ObjectKind(rawValue: object.typeID), kind.canInsertEmpty else {
                throw EditFailure("Object \(index + 1): use a registered object type.")
            }
            let label = "Object \(index + 1) (\(kind.rawValue))"
            guard object.start >= 0, let start = frames(object.start), let duration = frames(object.duration),
                  allowsTimelineEnd(start: start, duration: duration, in: project) else {
                throw EditFailure("\(label): supply a nonnegative start and positive duration in the declared time unit.")
            }
            let layerID = object.layerID.flatMap(UUID.init(uuidString:))
            if object.layerID != nil, !space.timeline.layers.contains(where: { $0.id == layerID }) {
                throw EditFailure("\(label): use an existing layer UUID in this space or omit it.")
            }
            if kind == .text, object.content == nil {
                throw EditFailure("\(label): supply the actual text in content.")
            }
            if kind != .text, object.content != nil {
                throw EditFailure("\(label): content is only for the text type.")
            }
            return ObjectInsertion(kind: kind, spaceID: spaceID, start: start, duration: duration,
                layerID: layerID, content: object.content, values: object.values ?? [], effects: object.effects)
        }
    }

    static func insertObjects(_ insertions: [ObjectInsertion], in model: EditorModel,
                              media: [UUID: MediaRef] = [:]) -> Result<String, EditFailure> {
        batchEdit(actionName: WStrings.addObject, in: model) { batch in
            try insertions.enumerated().map { index, insertion in
                do {
                    guard let space = WalavideoAPI.space(insertion.spaceID).value(in: batch.project) else {
                        throw EditFailure("Space does not exist.")
                    }
                    let text = insertion.content.map {
                        TextSpec.defaultValue(projectSize: space.pixelSize,
                            font: TextFontCatalog.defaultFont(showing: $0), content: $0)
                    }
                    let values = insertion.values
                    let groupControl: GroupControlSettings?
                    if insertion.kind.requiresExplicitValues {
                        let count = values.first { $0.key == groupControlLayerCountKey }?.number.flatMap { UInt(exactly: $0) }
                        let composites = values.first { $0.key == "groupControl.composites" }?.enabled
                        guard let count, let composites else {
                            throw EditFailure("Supply a whole \(groupControlLayerCountKey) of 0 or more and groupControl.composites.")
                        }
                        groupControl = GroupControlSettings(layerCount: count, compositesTargets: composites)
                    } else {
                        groupControl = nil
                    }
                    guard var object = WalavideoAPI.makeObject(kind: insertion.kind, startFrame: insertion.start,
                        durationFrame: insertion.duration, projectSize: space.pixelSize, text: text,
                        groupControl: groupControl) else { throw EditFailure("Could not create the object.") }
                    object.effects = []
                    guard batch.insert(object, in: insertion.spaceID, layerID: insertion.layerID) else { throw EditFailure("Could not place the object.") }
                    try setValues(values, objectID: object.id, in: &batch)
                    let effects = try insertEffects(insertion.effects, objectID: object.id, after: nil, scope: .image,
                        media: media, batch: &batch)
                    let seconds = batch.project.settings.seconds(frames: object.durationFrame)
                    let layer = WalavideoAPI.space(insertion.spaceID).value(in: batch.project)?
                        .timeline.directLayer(containingObjectID: object.id)?.id
                    return "Added object \(object.id). \(object.kind.rawValue) frames \(object.startFrame)..<\(object.endFrame), " +
                        "durationFrames=\(object.durationFrame), durationSeconds=\(seconds), layer=\(layer?.uuidString ?? "none"). " + effects
                } catch let failure as EditFailure {
                    throw EditFailure("Object \(index + 1) (\(insertion.kind.rawValue)): \(failure.detail)")
                }
            }.joined(separator: "\n")
        }
    }

    private static func batchEdit(actionName: String, in model: EditorModel,
                                  _ change: (inout InsertionBatch) throws -> String) -> Result<String, EditFailure> {
        guard !model.hasActiveEditGesture else { return .failure(.init("An edit gesture is active.")) }
        var batch = InsertionBatch(in: model.project)
        let edit: Edit
        let detail: String
        do {
            detail = try change(&batch)
            edit = try batch.finish()
        } catch {
            return .failure((error as? EditFailure) ?? .init("The edit could not be validated: \(error)."))
        }
        return model.edit(edit, actionName: actionName) ? .success(detail) : .failure(.init("The edit was not applied."))
    }

    static func addEffects(_ request: Request, in model: EditorModel,
                           media: [UUID: MediaRef] = [:]) -> Result<String, EditFailure> {
        guard let id = request.objectID.flatMap(UUID.init(uuidString:)), model.project.allowsAIReading(objectID: id),
              let object = WalavideoAPI.object(id).value(in: model.project) else {
            return .failure(.init("Use the UUID of an editable object."))
        }
        let after = request.effectID.flatMap(UUID.init(uuidString:))
        let scope = after.flatMap { object.effectScope(containing: $0) }
        if request.effectID != nil, scope == nil {
            return .failure(.init("The insertion anchor must be an effect already on this object."))
        }
        guard let effects = request.effects, !effects.isEmpty else {
            return .failure(.init("Supply a nonempty ordered effects list."))
        }
        return batchEdit(actionName: WStrings.addEffect, in: model) { batch in
            try insertEffects(effects, objectID: id, after: after, scope: scope ?? .image, media: media, batch: &batch)
        }
    }

    private static func resolvedEffectInputs(_ values: [Request.ValueEdit], fields: [WalavideoAPI.EffectCreationField],
                                             label: String, project: Project, media: [UUID: MediaRef]) throws(EditFailure) -> [String: WalavideoAPI.EditFieldValue] {
        let suppliedKeys = values.map(\.key)
        guard Set(suppliedKeys).count == suppliedKeys.count else {
            throw EditFailure("\(label): specify each field only once.")
        }
        var inputs: [String: WalavideoAPI.EditFieldValue] = [:]
        for field in fields {
            if !field.isRequired(in: inputs) {
                guard values.contains(where: { $0.key == field.key }) == false else {
                    throw EditFailure("\(label): \(field.key) is not applicable.")
                }
                continue
            }
            guard let supplied = values.first(where: { $0.key == field.key }) else {
                throw EditFailure("\(label): supply \(field.key).")
            }
            guard field.kind == .imageInput || supplied.imageInput == nil else {
                throw EditFailure("\(label): an image input is not applicable to \(field.key).")
            }
            guard field.kind == .layers || supplied.layerIDs == nil else {
                throw EditFailure("\(label): layer UUIDs are not applicable to \(field.key).")
            }
            guard field.kind == .color || (supplied.mediaAttachmentID == nil && supplied.mediaColor == nil) else {
                throw EditFailure("\(label): a media attachment is not applicable to \(field.key).")
            }
            func sourceAddress() throws(EditFailure) -> (UUID, String) {
                guard supplied.number == nil, supplied.text == nil, supplied.enabled == nil,
                      supplied.keyframes == nil, supplied.curvePoints == nil,
                      let (sourceID, sourceKey) = accessibleSource(supplied.sourceObjectID, supplied.sourceKey, in: project) else {
                    throw EditFailure("\(label): supply an accessible source for \(field.key).")
                }
                return (sourceID, sourceKey)
            }
            switch field.kind {
            case .number, .staticNumber:
                guard supplied.text == nil, supplied.enabled == nil, supplied.curvePoints == nil,
                      supplied.sourceObjectID == nil, supplied.sourceKey == nil,
                      !(supplied.number != nil && supplied.keyframes != nil),
                      field.kind != .staticNumber || supplied.keyframes == nil,
                      let value = supplied.keyframes?.min(by: { $0.frame < $1.frame })?.number ?? supplied.number else {
                    throw EditFailure("\(label): supply \(field.key).")
                }
                inputs[field.key] = .number(value)
            case .boolean:
                guard supplied.number == nil, supplied.text == nil, supplied.keyframes == nil, supplied.curvePoints == nil,
                      supplied.sourceObjectID == nil, supplied.sourceKey == nil,
                      let value = supplied.enabled else { throw EditFailure("\(label): supply \(field.key).") }
                inputs[field.key] = .boolean(value)
            case .text, .space:
                guard supplied.number == nil, supplied.enabled == nil, supplied.keyframes == nil, supplied.curvePoints == nil,
                      supplied.sourceObjectID == nil, supplied.sourceKey == nil,
                      let value = supplied.text else { throw EditFailure("\(label): supply \(field.key).") }
                inputs[field.key] = .text(value)
            case .curve:
                guard supplied.number == nil, supplied.text == nil, supplied.enabled == nil,
                      supplied.keyframes == nil, supplied.sourceObjectID == nil, supplied.sourceKey == nil,
                      let points = supplied.curvePoints else {
                    throw EditFailure("\(label): supply \(field.key).")
                }
                inputs[field.key] = .curve(try validatedCurve(points, current: nil))
            case .color:
                if let suppliedColor = supplied.mediaColor {
                    guard supplied.number == nil, supplied.text == nil, supplied.enabled == nil,
                          supplied.keyframes == nil, supplied.curvePoints == nil, supplied.imageInput == nil,
                          supplied.sourceObjectID == nil, supplied.sourceKey == nil, supplied.mediaAttachmentID == nil else {
                        throw EditFailure("\(label): supply an approved file and valid media color settings for \(field.key).")
                    }
                    inputs[field.key] = .color(try mediaColor(suppliedColor, media: media, label: "\(label) \(field.key)"))
                    continue
                }
                let (sourceID, sourceKey) = try sourceAddress()
                guard var content = accessibleColor(sourceID, sourceKey, in: project) else {
                    throw EditFailure("\(label): supply an accessible color field for \(field.key).")
                }
                if let rawID = supplied.mediaAttachmentID {
                    guard content.kind == .media, let id = UUID(uuidString: rawID), let ref = media[id],
                          [.image, .vectorImage, .video].contains(ref.kind) else {
                        throw EditFailure("\(label): supply an approved image or video and a media color for \(field.key).")
                    }
                    content.media.media = ref
                }
                inputs[field.key] = .color(content)
            case .shape:
                let (sourceID, sourceKey) = try sourceAddress()
                guard let shape = accessibleShape(sourceID, sourceKey, in: project) else {
                    throw EditFailure("\(label): supply an accessible shape for \(field.key).")
                }
                inputs[field.key] = .shape(shape)
            case .layers:
                guard supplied.number == nil, supplied.text == nil, supplied.enabled == nil, supplied.keyframes == nil,
                      supplied.curvePoints == nil, supplied.sourceObjectID == nil, supplied.sourceKey == nil,
                      let rawIDs = supplied.layerIDs else { throw EditFailure("\(label): supply \(field.key).") }
                let ids = rawIDs.compactMap(UUID.init(uuidString:))
                guard ids.count == rawIDs.count else {
                    throw EditFailure("\(label): use existing layer UUIDs for \(field.key).")
                }
                inputs[field.key] = .layers(ids)
            case .imageInput:
                if let suppliedInput = supplied.imageInput {
                    guard supplied.number == nil, supplied.text == nil, supplied.enabled == nil,
                          supplied.keyframes == nil, supplied.curvePoints == nil,
                          supplied.sourceObjectID == nil, supplied.sourceKey == nil,
                          let id = UUID(uuidString: suppliedInput.attachmentID), let ref = media[id], [.image, .vectorImage, .video].contains(ref.kind),
                          suppliedInput.sourceOffsetSeconds.isFinite, suppliedInput.speedPercent.isFinite,
                          let tail = MediaTailMode(rawValue: suppliedInput.tailMode) else {
                        throw EditFailure("\(label): supply an approved image or video and valid playback for \(field.key).")
                    }
                    inputs[field.key] = .imageInput(.image(ref), .init(sourceOffsetSeconds: suppliedInput.sourceOffsetSeconds,
                        speedPercent: suppliedInput.speedPercent, tailMode: tail))
                    continue
                }
                let (sourceID, sourceKey) = try sourceAddress()
                guard let effectID = EffectAnimationKey.effectID(in: sourceKey),
                      sourceKey == EffectAnimationKey.prefix(effectID) + "input",
                      let input = WalavideoAPI.timedImageInput(effectID: effectID, objectID: sourceID).value(in: project) else {
                    throw EditFailure("\(label): supply an existing image input for \(field.key).")
                }
                if case let .image(ref?) = input.source,
                   project.assertionGraph.refusesAIReading(subject: .media(ref.token)) {
                    throw EditFailure("\(label): the image input cannot be read.")
                }
                inputs[field.key] = .imageInput(input.source, input.playback)
            }
        }
        return inputs
    }

    private static func insertEffects(_ edits: [Request.EffectEdit], objectID: UUID, after: UUID?, scope: EffectScope,
                                      media: [UUID: MediaRef], batch: inout InsertionBatch) throws -> String {
        var anchor = after
        var results: [String] = []
        for (index, edit) in edits.enumerated() {
            let typeID = EffectTypeID(rawValue: edit.typeID)
            let label = "Effect \(index + 1) (\(typeID.rawValue))"
            let fields = requiredEffectFields(for: typeID)
            let required = fields.filter { $0.kind == .number || $0.kind == .staticNumber }.map(\.key)
            var inputs = try resolvedEffectInputs(edit.values ?? [], fields: fields, label: label, project: batch.project, media: media)
            inputs[WalavideoAPI.EffectCreationDefinition.enabledKey] = .boolean(edit.enabled)
            guard effectCreationFields(for: typeID) != nil else {
                throw EditFailure("Effect \(index + 1): use the full registered effect ID from an editTypes read.")
            }
            guard let effect = makeEffect(typeID, from: inputs) else {
                throw EditFailure("\(label): supply the listed settings and valid choices.")
            }
            let destination = edit.region.map { $0 ? batch.project.findObject(objectID)?.secondaryEffectScope ?? .region : .image } ?? scope
            let ids = batch.insert(.init(effects: [effect], animationTimeline: nil), into: objectID,
                after: destination == scope ? anchor : nil, scope: destination)
            guard let id = ids.first else {
                throw EditFailure("\(label): this object or effect list does not support the effect.")
            }
            if destination == scope { anchor = id }
            do {
                let animatedSeeds: [Request.ValueEdit] = required.compactMap { key in
                    guard let value = edit.values?.first(where: { $0.key == key }),
                          let first = value.keyframes?.min(by: { $0.frame < $1.frame }) else { return nil }
                    return .init(key: key, number: first.number)
                }
                if !animatedSeeds.isEmpty {
                    try setValues(animatedSeeds, objectID: objectID, effectID: id, in: &batch)
                }
                let constructionOnly = Set(fields.filter(\.isConstructionOnly).map(\.key))
                try setValues((edit.values ?? []).filter { !constructionOnly.contains($0.key) },
                              objectID: objectID, effectID: id, in: &batch)
            } catch {
                throw EditFailure("\(label): \(error.detail)")
            }
            results.append("\(edit.typeID) \(id)")
        }
        return results.isEmpty ? "" : "Added effects: " + results.joined(separator: ", ") + "."
    }

    private static func setValues(_ values: [Request.ValueEdit], objectID: UUID, effectID: UUID? = nil,
                                  in batch: inout InsertionBatch) throws(EditFailure) {
        guard let object = WalavideoAPI.object(objectID).value(in: batch.project) else {
            throw EditFailure("Object does not exist.")
        }
        let textPrefix = object.text?.spans.first.map { TextAnimationKey.prefix($0.id) }
        func fieldKey(_ key: String) -> String {
            if let effectID {
                if key == "isEnabled" || key == "shape.kind" || key == "shape.sizeSpec" { return key }
                return EffectAnimationKey.prefix(effectID) + key
            }
            if let textPrefix, key.hasPrefix("text."), key != GraphFieldKey.textContent {
                return textPrefix + key.dropFirst("text.".count)
            }
            return key
        }
        var fieldEdits: [Request.FieldEdit] = []
        var fieldLabels: [String] = []
        var animations: [(key: String, label: String, points: [Request.Keyframe])] = []
        var keys: Set<String> = []
        for value in values {
            guard value.sourceObjectID == nil, value.sourceKey == nil,
                  value.mediaAttachmentID == nil, value.mediaColor == nil, value.imageInput == nil else {
                throw EditFailure("A structured source is only accepted for a required creation field.")
            }
            let key = fieldKey(value.key)
            guard keys.insert(key).inserted else {
                throw EditFailure("Specify \(value.key) only once.")
            }
            if let points = value.keyframes {
                guard value.number == nil, value.text == nil, value.enabled == nil, value.curvePoints == nil else {
                    throw EditFailure("Supply exactly one value for \(value.key).")
                }
                animations.append((key, value.key, points))
                continue
            }
            let field = Request.FieldEdit(objectID: objectID.uuidString, effectID: effectID?.uuidString,
                key: effectID != nil && key == "isEnabled" ? nil : key,
                number: value.number, text: value.text, enabled: value.enabled, curvePoints: value.curvePoints,
                layerIDs: value.layerIDs)
            fieldEdits.append(field)
            fieldLabels.append(value.key)
        }
        let assignments = try assignments(for: fieldEdits, in: batch.project, labels: fieldLabels).0
        guard batch.assign(assignments) else {
            throw EditFailure("The specified values cannot be applied together: \(values.map(\.key).joined(separator: ", ")).")
        }
        for animation in animations {
            try setKeyframes(animation.points, for: animation.key, label: animation.label,
                objectID: objectID, in: &batch)
        }
    }

    private static func setKeyframes(_ points: [Request.Keyframe], for key: String, label: String, objectID: UUID,
                                     in batch: inout InsertionBatch) throws(EditFailure) {
        let target = WalavideoAPI.object(objectID)
        guard let object = target.value(in: batch.project), object.animationFallbackValues[key] != nil,
              object.animationTimeline?.properties[key] == nil,
              graphSource(of: .init(owner: objectID, key: key), in: batch.project) == nil else {
            throw EditFailure("Field \(label) cannot be animated here.")
        }
        guard points.count >= 2, Set(points.map(\.frame)).count == points.count,
              points.allSatisfy({ (0...object.durationFrame).contains($0.frame) && $0.number.isFinite }) else {
            throw EditFailure("For \(label) supply at least two distinct, in-range object-local frames with finite values.")
        }
        var timeline = object.animationTimeline ?? ObjectAnimationTimeline(durationFrame: object.durationFrame)
        var values: [ObjectKeyframeValue] = []
        for point in points.sorted(by: { $0.frame < $1.frame }) {
            guard let id = timeline.keyframes.first(where: { $0.frame == point.frame })?.id
                    ?? timeline.addKeyframe(frame: point.frame, durationFrame: object.durationFrame) else {
                throw EditFailure("Could not add frame \(point.frame) for \(label).")
            }
            values.append(.init(keyframeID: id, value: point.number, mode: .manual))
        }
        timeline.properties[key] = ObjectPropertyAnimation(values: values, intervals: values.dropLast().map {
            ObjectAnimationInterval(fromKeyframeID: $0.keyframeID)
        })
        guard batch.assign([.init(WalavideoAPI.objectAnimation(objectID), value: timeline)]) else {
            throw EditFailure("Could not apply the keyframes for \(label).")
        }
    }

    static func perform(_ request: Request, in model: EditorModel,
                        attachments: [UUID: any WalavideoAPIFile] = [:],
                        warningResponse: (@MainActor (String) async -> Bool)? = nil,
                        replacementResponse: (@MainActor (URL) async -> Bool)? = nil,
                        isCurrent: @escaping @MainActor () -> Bool) async throws -> String? {
        var accessedFolders: [URL] = []
        defer { for folder in accessedFolders { folder.stopAccessingSecurityScopedResource() } }
        func approvedURLs() async throws -> [URL] {
            guard let ids = request.attachmentIDs, !ids.isEmpty else {
                throw EditFailure("Use files already attached or approved by the user.")
            }
            let files = try ids.map { raw in
                guard let id = UUID(uuidString: raw), let file = attachments[id] else {
                    throw CocoaError(.fileReadNoPermission)
                }
                return file
            }
            for data in Set(files.compactMap(\.containingFolderBookmark)) {
                let folder = try ProjectFolder(bookmark: data)
                if folder.url.startAccessingSecurityScopedResource() { accessedFolders.append(folder.url) }
                try folder.checkDirectory()
            }
            return try await Task.detached { try files.map { try $0.projectSource() } }.value
        }
        func approvedFolder(bookmark: Data? = nil) throws -> ProjectFolder {
            if let ids = request.attachmentIDs {
                guard ids.count == 1, let id = UUID(uuidString: ids[0]), let data = attachments[id]?.folderBookmark else {
                    throw EditFailure("Use one folder already attached or approved by the user.")
                }
                return try ProjectFolder(bookmark: data)
            }
            guard let bookmark else { throw EditFailure("No folder is authorized for this operation. Ask the user to supply one.") }
            return try ProjectFolder(bookmark: bookmark)
        }
        // An untyped variable takes the source's value at its start when first connected.
        // Render that one sample before committing the shared synchronous graph edit.
        if request.operation == .connect, request.key == GraphFieldKey.variableValue,
           let id = request.objectID.flatMap(UUID.init(uuidString:)), let rawSpace = request.spaceID,
           let spaceID = UUID(uuidString: rawSpace), request.targetID.flatMap(UUID.init(uuidString:)) == spaceID,
           let measurement = request.text.flatMap(SpaceOutputMeasurement.init(rawValue:)),
           let space = WalavideoAPI.space(spaceID).value(in: model.project),
           let variable = space.timeline.find(id), variable.kind == .variable, variable.variableValue == nil {
            let project = model.project
            let policy = GenAIReadingPolicy.current()
            let refs = try measurementSources(for: measurement, in: space, project: project, policy: policy)
            let value = try await measuredValue(measurement, in: spaceID, frame: variable.startFrame,
                project: project, media: measurementMedia(for: refs, model: model))
            try Task.checkCancellation()
            guard isCurrent(), !model.hasActiveEditGesture, project == model.project,
                  policy == GenAIReadingPolicy.current() else { return nil }
            return try editGraph(request, operation: .connect, space: space, in: model, initialSourceValue: .number(value))
        }
        switch request.operation {
        case .chooseMedia:
            guard !model.hasActiveEditGesture else { throw EditFailure("An edit gesture is active.") }
            guard let id = request.objectID.flatMap(UUID.init(uuidString:)),
                  let object = WalavideoAPI.object(id).value(in: model.project),
                  model.project.allowsAIReading(objectID: id) else {
                throw EditFailure("Use the UUID of an editable object.")
            }
            if let key = request.key {
                guard case .media? = object.fieldValues[key] else {
                    throw EditFailure("Use an existing media field key.")
                }
                let urls = try await approvedURLs()
                guard urls.count == 1, let url = urls.first else {
                    throw EditFailure("Use one approved file.")
                }
                try Task.checkCancellation()
                guard isCurrent(), !model.hasActiveEditGesture,
                      WalavideoAPI.object(id).value(in: model.project) == object,
                      model.project.allowsAIReading(objectID: id) else { return nil }
                let target = WalavideoAPI.objectField(key, in: id)
                let media = try model.registerMedia(url: url)
                var validationError: Error?
                guard model.edit([target], onFailure: { validationError = $0 }, { $0 = .media(media) }) else {
                    throw editFailure("Could not replace the field's media.", cause: validationError)
                }
                return "Replaced the field's media."
            }
            guard let kind = MediaKind(rawValue: object.kind.rawValue) else {
                throw EditFailure("This object kind does not accept source media.")
            }
            let urls = try await approvedURLs()
            guard urls.count == 1, let url = urls.first, EditorModel.mediaKind(for: url) == kind else {
                throw EditFailure("Use one approved file matching the object's media kind.")
            }
            try Task.checkCancellation()
            guard isCurrent(), !model.hasActiveEditGesture,
                  WalavideoAPI.object(id).value(in: model.project) == object,
                  model.project.allowsAIReading(objectID: id) else { return nil }
            var validationError: Error?
            guard let task = try model.setMedia(objectID: id, url: url, showsProgress: false,
                                                onFailure: { validationError = $0 },
                                                isCurrent: { isCurrent() && !model.hasActiveEditGesture }) else {
                throw EditFailure("Could not start replacing the object's media.")
            }
            let changed = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            if !changed, isCurrent() { throw editFailure("Could not replace the object's media.", cause: validationError) }
            return changed ? "Replaced the object's media." : nil
        case .addMagicLayer, .assignMagicFolder:
            guard !model.hasActiveEditGesture else { throw EditFailure("An edit gesture is active.") }
            guard let id = request.spaceID.flatMap(UUID.init(uuidString:)),
                  WalavideoAPI.space(id).value(in: model.project) != nil else {
                throw EditFailure("Use the UUID of an existing space.")
            }
            let layerID = request.operation == .assignMagicFolder ? request.objectID.flatMap(UUID.init(uuidString:)) : nil
            if request.operation == .assignMagicFolder, layerID == nil {
                throw EditFailure("Use the UUID of an existing magic layer in objectID.")
            }
            try Task.checkCancellation()
            guard isCurrent() else { return nil }
            let color = request.operation == .addMagicLayer ? try requiredColor(request) : nil
            let folder = try approvedFolder()
            var validationError: Error?
            guard let updated = try folder.withAccess({
                applyMagicFolder(folder, in: id, replacing: layerID, color: color, model: model,
                                 onFailure: { validationError = $0 })
            }) else {
                throw editFailure("Could not apply the approved folder to the requested space or magic layer.", cause: validationError)
            }
            return request.operation == .addMagicLayer
                ? "Added magic layer \(updated)."
                : "Changed the folder of magic layer \(updated)."
        case .chooseExportFolder, .chooseSoundEffectFolder:
            guard !model.hasActiveEditGesture else { throw EditFailure("An edit gesture is active.") }
            try Task.checkCancellation()
            guard isCurrent() else { return nil }
            let project = model.project
            let soundEffect = request.operation == .chooseSoundEffectFolder
            let currentBookmark = soundEffect ? project.soundEffectDirectoryBookmark : project.exportSettings.outputDirectoryBookmark
            let folder = try approvedFolder(bookmark: currentBookmark)
            return try folder.withAccess {
                if folder.bookmark == currentBookmark { return "The destination is already configured." }
                var export = project.exportSettings
                if !soundEffect {
                    export.outputDirectoryBookmark = folder.bookmark
                    export.outputDirectoryDisplayPath = folder.url.path
                }
                var validationError: Error?
                guard model.applyProjectSettings(project.settings, audioOutput: project.audioOutput,
                    exportSettings: export, rootSpaceID: project.rootSpaceID,
                    soundEffectDirectoryBookmark: soundEffect ? folder.bookmark : nil,
                    onFailure: { validationError = $0 }) else {
                    throw editFailure("Could not update the destination settings.", cause: validationError)
                }
                return "Updated the destination."
            }
        case .importMedia:
            guard !model.hasActiveEditGesture else { throw EditFailure("An edit gesture is active.") }
            guard let id = request.spaceID.flatMap(UUID.init(uuidString:)),
                  let space = WalavideoAPI.space(id).value(in: model.project) else {
                throw EditFailure("Use the UUID of an existing space.")
            }
            guard let frame = request.frame, frame >= 0 else {
                throw EditFailure("Supply a nonnegative start frame.")
            }
            let layerID = request.targetID.flatMap(UUID.init(uuidString:))
            if request.targetID != nil, !space.timeline.layers.contains(where: { $0.id == layerID }) {
                throw EditFailure("Use an existing layer UUID in this space in targetID, or omit it.")
            }
            let urls = try await approvedURLs()
            try Task.checkCancellation()
            guard isCurrent() else { return nil }
            var failures: [URL] = []
            var validationError: Error?
            var confirmation: EditorModel.MagicDragConfirmation?
            var pendingIDs: [UUID] = []
            var inserted = await model.insertMedia(urls: urls, in: id, at: frame, layerID: layerID,
                reportFailures: { failures = $0 }, onConfirmation: { confirmation = $0; pendingIDs = $1 },
                onFailure: { validationError = $0 }, isCurrent: isCurrent)
            try Task.checkCancellation()
            if let confirmation {
                guard try await confirmMagicDrag(confirmation, response: replacementResponse,
                    isCurrent: { isCurrent() && !model.hasActiveEditGesture }) else { return nil }
                inserted = pendingIDs.filter { WalavideoAPI.object($0).value(in: model.project) != nil }
            }
            if inserted.isEmpty, isCurrent() {
                throw editFailure("Could not import the approved media at frame \(frame).", cause: validationError)
            }
            guard !inserted.isEmpty else { return nil }
            let result = "Imported \(inserted.map(\.uuidString).joined(separator: ", "))."
            return failures.isEmpty ? result : "\(result) Could not read \(failures.count) file(s)."
        case .suggestAudioSources:
            guard let id = request.objectID.flatMap(UUID.init(uuidString:)),
                  model.project.allowsAIReading(objectID: id) else {
                throw EditFailure("Use the UUID of a readable object.")
            }
            guard let effectID = request.effectID.flatMap(UUID.init(uuidString:)),
                  audioSourceSeparation(objectID: id, effectID: effectID).value(in: model.project) != nil else {
                throw EditFailure("Use an existing audio source separation effect UUID.")
            }
            let sources = try await model.proposeAudioSources(objectID: id, effectID: effectID)
            try Task.checkCancellation()
            guard isCurrent() else { return nil }
            return "Suggested audio sources: " + sources.map(\.description).joined(separator: ", ")
        case .outputSoundEffect:
            let defaults = UserDefaults.standard
            let defaultModel = defaults.string(forKey: WalavideoPreferenceKey.soundEffectModel) ?? SoundEffectModel.small.rawValue
            guard GenAIAvailability.isEnabled, defaults.object(forKey: WalavideoPreferenceKey.usesSoundEffects) as? Bool != false else {
                throw EditFailure("Sound effect output is disabled in settings.")
            }
            guard let id = request.objectID.flatMap(UUID.init(uuidString:)),
                  model.project.allowsAIReading(objectID: id),
                  let object = WalavideoAPI.object(id).value(in: model.project), let settings = object.soundEffect else {
                throw EditFailure("Use the UUID of an editable sound effect object.")
            }
            guard let selected = SoundEffectModel(rawValue: request.typeID ?? defaultModel), selected.isDownloaded else {
                throw EditFailure("The requested sound effect model is not downloaded or recognized.")
            }
            let prompt = (request.text ?? settings.prompt).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else {
                throw EditFailure("Supply a nonempty sound effect prompt.")
            }
            let english = try await AudioModelLanguage.englishPrompt(prompt)
            try Task.checkCancellation()
            guard isCurrent(), WalavideoAPI.object(id).value(in: model.project) == object else { return nil }
            guard let output = try await model.outputSoundEffect(objectID: id, model: selected, prompt: prompt,
                                                                 englishPrompt: english, isCurrent: isCurrent) else {
                try Task.checkCancellation()
                if isCurrent() { throw EditFailure("Could not output the sound effect.") }
                return nil
            }
            return "Wrote sound effect \(output.lastPathComponent.debugDescription)."
        case .exportMovie, .exportRange, .exportStill:
            let job: EditorModel.ExportJob
            switch request.operation {
            case .exportRange:
                let duration = max(1, model.project.rootSpace.timeline.durationFrame)
                guard let start = request.frame, let end = request.index, start >= 0, start <= end, end < duration else {
                    throw EditFailure("Supply start frame (frame) and inclusive end frame (index) within 0..<\(duration).")
                }
                job = .movie(start..<end + 1)
            case .exportStill:
                let duration = max(1, model.project.rootSpace.timeline.durationFrame)
                guard let frame = request.frame, (0..<duration).contains(frame),
                      let format = request.typeID.flatMap(StillImageFormat.init(rawValue:)) else {
                    throw EditFailure("Supply frame within 0..<\(duration) and typeID in png, tiff, heic, or jpeg.")
                }
                job = .still(frame: frame, format: format)
            default: job = .movie(nil)
            }
            let folder = try approvedFolder(bookmark: model.project.exportSettings.outputDirectoryBookmark)
            return try await model.export(job, in: folder, warningResponse: warningResponse,
                                          isCurrent: isCurrent).map { "Exported to \($0.path.debugDescription)." }
        default:
            var media: [UUID: MediaRef] = [:]
            var referencedFiles: [String] = []
            if request.operation == .addEffect || request.operation == .addObject {
                let effects = (request.effects ?? []) + (request.objects ?? []).flatMap(\.effects)
                referencedFiles = effects.flatMap { $0.values ?? [] }.flatMap {
                    [$0.imageInput?.attachmentID, $0.mediaAttachmentID, $0.mediaColor?.attachmentID].compactMap { $0 }
                }
            } else if request.operation == .assignCalculation {
                referencedFiles = (request.fields ?? []).flatMap { [$0.mediaColor?.attachmentID, $0.attachmentID].compactMap { $0 } }
            } else if request.operation == .assign {
                referencedFiles = (request.fields ?? []).flatMap { field in
                    [field.mediaColor?.attachmentID].compactMap { $0 } + (field.values ?? []).flatMap {
                        [$0.imageInput?.attachmentID, $0.mediaAttachmentID, $0.mediaColor?.attachmentID].compactMap { $0 }
                    }
                }
            }
            if !referencedFiles.isEmpty {
                let requested = try Set(referencedFiles.map { raw -> UUID in
                    guard let id = UUID(uuidString: raw) else {
                        throw EditFailure("Use an approved attachment UUID for the media input.")
                    }
                    return id
                })
                let project = model.project
                let urls = try await approvedURLs()
                try Task.checkCancellation()
                guard isCurrent(), !model.hasActiveEditGesture, model.project == project else { return nil }
                let ids = try (request.attachmentIDs ?? []).map { raw -> UUID in
                    guard let id = UUID(uuidString: raw) else { throw CocoaError(.fileReadNoPermission) }
                    return id
                }
                guard requested.isSubset(of: Set(ids)) else { throw CocoaError(.fileReadNoPermission) }
                for (id, url) in zip(ids, urls) where requested.contains(id) {
                    media[id] = try model.registerMedia(url: url)
                }
            }
            var confirmation: EditorModel.MagicDragConfirmation?
            let result = try performValidated(request, in: model, media: media, onConfirmation: { confirmation = $0 })
            guard let confirmation else { return result }
            guard try await confirmMagicDrag(confirmation, response: replacementResponse,
                    isCurrent: { isCurrent() && !model.hasActiveEditGesture }) else { return nil }
            guard let id = request.objectID.flatMap(UUID.init(uuidString:)),
                  let index = model.spaceIndex(containingObjectID: id),
                  let object = WalavideoAPI.object(id).value(in: model.project),
                  let layer = model.project.spaces[index].timeline.directLayer(containingObjectID: id) else {
                throw EditFailure("Could not read the updated object placement.")
            }
            return "Object \(id) starts at \(object.startFrame), ends before \(object.endFrame), layer \(layer.id)."
        }
    }

    private static func confirmMagicDrag(_ confirmation: EditorModel.MagicDragConfirmation,
                                         response: (@MainActor (URL) async -> Bool)?,
                                         isCurrent: @MainActor () -> Bool) async throws -> Bool {
        guard let response else { throw EditFailure("File replacement requires a response from the caller.") }
        for url in confirmation.replacements {
            guard await response(url) else { return false }
            try Task.checkCancellation()
            guard isCurrent() else { return false }
        }
        do { try confirmation.apply() }
        catch is EditorModel.MagicDragError { throw EditFailure("The timeline changed while awaiting file replacement.") }
        return true
    }

    struct ProjectFolder: Sendable {
        let url: URL
        let bookmark: Data

        init(selectedURL: URL) throws {
            url = selectedURL
            bookmark = try selectedURL.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        }

        init(bookmark: Data) throws {
            var stale = false
            let resolved = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                                   relativeTo: nil, bookmarkDataIsStale: &stale)
            url = resolved
            if stale {
                let scoped = resolved.startAccessingSecurityScopedResource()
                defer { if scoped { resolved.stopAccessingSecurityScopedResource() } }
                self.bookmark = try Self(selectedURL: resolved).bookmark
            } else {
                self.bookmark = bookmark
            }
        }

        func withAccess<Value>(_ operation: () throws -> Value) throws -> Value {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try checkDirectory()
            return try operation()
        }

        func checkDirectory() throws {
            guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: url])
            }
        }
    }

    static func projectFolderBookmarks(in project: Project) -> [Data] {
        [project.exportSettings.outputDirectoryBookmark, project.soundEffectDirectoryBookmark].compactMap { $0 } +
            project.spaces.flatMap { $0.timeline.layers.compactMap { $0.magic?.folderBookmark } }
    }

    /// `color` is the color of a new magic layer; replacing a folder keeps the layer's color.
    static func applyMagicFolder(_ folder: ProjectFolder, in spaceID: UUID, replacing layerID: UUID?,
                                 color: OKLCHColor?, model: EditorModel, onFailure: ((Error) -> Void)? = nil) -> UUID? {
        guard space(spaceID).value(in: model.project) != nil else { return nil }
        if let layerID {
            guard layer(layerID, in: spaceID).value(in: model.project)?.magic != nil else { return nil }
            return model.assignMagicFolder(layerID, name: folder.url.lastPathComponent,
                bookmark: folder.bookmark, in: spaceID, onFailure: onFailure) ? layerID : nil
        }
        guard let color else { return nil }
        return model.addMagicLayer(name: folder.url.lastPathComponent, bookmark: folder.bookmark, color: color,
                                   in: spaceID, onFailure: onFailure)
    }

    static func perform(_ request: Request, in model: EditorModel) -> String? {
        try? performValidated(request, in: model)
    }

    static func performValidated(_ request: Request, in model: EditorModel, media: [UUID: MediaRef] = [:],
                                 readingPolicy: GenAIReadingPolicy? = nil,
                                 onConfirmation: ((EditorModel.MagicDragConfirmation) -> Void)? = nil) throws -> String? {
        let project = model.project
        let operation = request.operation
        if operation == .read, request.typeID == "editTypes" { return try editTypes(request) }
        if operation == .read, let fields = request.fields {
            guard !fields.isEmpty else { throw EditFailure("Supply a nonempty fields list to read.") }
            var results: [String] = []
            for field in fields {
                guard let id = field.objectID ?? field.spaceID else {
                    throw EditFailure("Supply objectID or spaceID for each entry in fields.")
                }
                guard let result = try performValidated(.init(operation: .read, objectID: field.objectID, spaceID: field.spaceID,
                                                              key: field.key, pointID: field.pointID), in: model) else {
                    throw EditFailure("No readable field or target was found for \(id).")
                }
                results.append("\(id)\n\(result)")
            }
            return results.joined(separator: "\n\n")
        }
        if operation == .read, request.objectID == nil {
            if request.typeID == "projectSettings" {
                let settings = project.settings
                let export = project.exportSettings
                return """
                frameRate=\(settings.frameRate) defaultObjectDurationSeconds=\(settings.defaultObjectDurationSeconds)
                dynamicRange=\(settings.dynamicRange.rawValue) audioOutput=\(project.audioOutput.rawValue)
                rootSpaceID=\(project.rootSpaceID)
                fileFormat=\(export.fileFormat.rawValue) videoCodec=\(export.videoCodec.rawValue)
                videoBitRateMbps=\(export.videoBitRateMbps.map { String($0) } ?? "automatic")
                colorGamut=\(export.colorGamut.rawValue) preservesAlpha=\(export.preservesAlpha)
                audioCodec=\(export.audioCodec.rawValue) audioBitRateKbps=\(export.audioBitRateKbps)
                audioSampleRate=\(export.audioSampleRate)
                """
            }
            if let id = request.spaceID {
                guard let uuid = UUID(uuidString: id), let space = WalavideoAPI.space(uuid).value(in: project) else {
                    throw EditFailure("Use the UUID of an existing space in spaceID.")
                }
                if let key = request.key {
                    switch key {
                    case "name": return space.name.debugDescription
                    case "memo": return space.memo.debugDescription
                    case spaceBackgroundColorKey: return describe(space.backgroundColor)
                    case spaceBackgroundOpacityKey: return String(space.backgroundColor.alpha * 100)
                    default:
                        guard let dimension = SpaceDimension(rawValue: key) else {
                            throw EditFailure("Unknown space field \(key).")
                        }
                        return String(space[keyPath: dimension.keyPath])
                    }
                }
                return readSpace(space, in: project)
            }
            return projectContents(project) + "\nExport space: \(project.rootSpaceID)."
        }
        if operation != .read, model.hasActiveEditGesture {
            throw EditFailure("An edit gesture is active.")
        }
        if operation == .addSpace {
            guard let name = request.text else { throw EditFailure("Supply a name for the new space in text.") }
            var validationError: Error?
            guard let id = model.createSpace(name: name, onFailure: { validationError = $0 }) else {
                throw editFailure("Could not add a new space.", cause: validationError)
            }
            return "Added space \(id)."
        }
        if operation == .assign {
            guard let fields = request.fields else {
                throw EditFailure("Supply a nonempty fields list for assign.")
            }
            return try assignValidated(fields, in: model, media: media)
        }
        if operation == .assignProject { return try assignProject(request, in: model) }
        if operation == .undo || operation == .redo {
            guard let undo = model.undoManager else {
                throw EditFailure("No undo manager is available.")
            }
            if operation == .undo, undo.canUndo {
                var failure: Error?
                model.performUndo(false, onFailure: { failure = $0 })
                if let failure { throw editFailure("Could not undo the latest project edit.", cause: failure) }
                return "Undid the latest project edit."
            }
            if operation == .redo, undo.canRedo {
                var failure: Error?
                model.performUndo(true, onFailure: { failure = $0 })
                if let failure { throw editFailure("Could not redo the latest project edit.", cause: failure) }
                return "Redid the latest project edit."
            }
            throw EditFailure("Nothing is available to \(operation.rawValue).")
        }
        if operation == .addObject {
            let insertions = try objectInsertions(request, in: project)
            return try insertObjects(insertions, in: model, media: media).get()
        }

        switch operation {
        case .removeSpace, .setRootSpace,
             .addLayer, .removeLayer, .moveLayer, .assignLayer, .addVoiceLayer, .moveVoiceLayer,
             .assignCalculation, .connect, .disconnect:
            guard let raw = request.spaceID, let id = UUID(uuidString: raw),
                  let space = WalavideoAPI.space(id).value(in: project) else {
                throw EditFailure("Use the UUID of an existing space in spaceID.")
            }
            switch operation {
            case .removeSpace:
                guard space.timeline.topLevelObjects.allSatisfy({ project.allowsAIReading(objectID: $0.id) }) else {
                    throw EditFailure("This space contains an object that refuses AI reading.")
                }
                var validationError: Error?
                guard model.deleteSpace(id, onFailure: { validationError = $0 }) else {
                    throw editFailure("Could not remove space \(id).", cause: validationError)
                }
                return "Removed space \(id)."
            case .setRootSpace:
                if project.rootSpaceID == id { return "The export space is already \(id)." }
                var validationError: Error?
                guard model.setRootSpace(id, onFailure: { validationError = $0 }) else {
                    throw editFailure("Could not set the export space to \(id).", cause: validationError)
                }
                return "Set the export space to \(id)."
            case .addLayer, .removeLayer, .moveLayer, .assignLayer, .addVoiceLayer, .moveVoiceLayer:
                return try editLayer(request, operation: operation, space: space, in: model)
            case .assignCalculation, .connect, .disconnect:
                return try editGraph(request, operation: operation, space: space, in: model, media: media,
                                     policy: readingPolicy ?? GenAIReadingPolicy.current())
            default:
                break
            }
        default:
            break
        }
        if operation == .addEffect { return try addEffects(request, in: model, media: media).get() }
        guard let id = request.objectID.flatMap(UUID.init(uuidString:)), project.allowsAIReading(objectID: id),
              let object = WalavideoAPI.object(id).value(in: project) else {
            throw EditFailure("Use the UUID of an editable object in objectID.")
        }
        let effectID = request.effectID.flatMap(UUID.init(uuidString:))
        if request.effectID != nil, effectID == nil {
            throw EditFailure("Supply a valid effect UUID in effectID.")
        }
        switch operation {
        case .convertEffectUnit:
            guard let effectID, let key = request.key, let raw = request.text,
                  let unit = MosaicUnit(rawValue: raw), let frame = request.frame,
                  WalavideoAPI.mosaic(effectID: effectID, objectID: id).value(in: project) != nil else {
                throw EditFailure("Supply a mosaic effectID, unit field key, destination unit and space frame.")
            }
            var validationError: Error?
            let converted: Bool
            switch key {
            case "mosaic.sizeUnit":
                converted = model.convertMosaicSizeUnit(objectID: id, effectID: effectID, to: unit, atFrame: frame,
                                                        onFailure: { validationError = $0 })
            case "mosaic.centerUnit":
                converted = model.convertMosaicCenterUnit(objectID: id, effectID: effectID, to: unit, atFrame: frame,
                                                          onFailure: { validationError = $0 })
            default:
                throw EditFailure("Supply a convertible unit field key.")
            }
            guard converted else { throw editFailure("Could not convert \(key).", cause: validationError) }
            return "Converted \(key) to \(unit.rawValue) at frame \(frame)."
        case .moveEffect:
            guard let effectID, let scope = object.effectScope(containing: effectID), let index = request.index else {
                throw EditFailure("Supply an existing effectID on object \(id) and a target index.")
            }
            var validationError: Error?
            guard model.moveEffects([effectID], in: id, to: index, scope: scope,
                                    onFailure: { validationError = $0 }) else {
                throw editFailure("Could not move effect \(effectID) to index \(index).", cause: validationError)
            }
            return "Moved effect \(effectID)."
        case .removeEffect:
            guard let effectID else {
                throw EditFailure("Supply an existing effectID on object \(id).")
            }
            var validationError: Error?
            guard model.removeEffects([effectID], from: id, onFailure: { validationError = $0 }) else {
                throw editFailure("Could not remove effect \(effectID) from object \(id).", cause: validationError)
            }
            return "Removed effect \(effectID)."
        case .removeObject:
            var validationError: Error?
            guard model.deleteObjects([id], onFailure: { validationError = $0 }) else {
                throw editFailure("Could not remove object \(id).", cause: validationError)
            }
            return "Removed object \(id)."
        case .moveObject, .trimStart, .trimEnd, .splitObject:
            guard let index = model.spaceIndex(containingObjectID: id) else {
                throw EditFailure("Object \(id) does not belong to a space.")
            }
            guard let frame = request.frame else {
                throw EditFailure("Supply a frame for \(operation.rawValue).")
            }
            let spaceID = project.spaces[index].id
            if let specified = request.spaceID, UUID(uuidString: specified) != spaceID {
                throw EditFailure("Object \(id) belongs to space \(spaceID), not \(specified).")
            }
            if operation == .splitObject {
                var validationError: Error?
                guard let right = model.splitTimelineObject(id, in: spaceID, at: frame, onFailure: { validationError = $0 }) else {
                    throw editFailure("Could not split object \(id) at frame \(frame). Supply a frame inside \(object.startFrame + 1)..<\(object.endFrame).",
                                      cause: validationError)
                }
                return "Split \(id) at \(frame). Right object: \(right)."
            }
            let resizeStart = operation == .moveObject ? nil : operation == .trimStart
            let target = request.targetID.flatMap(UUID.init(uuidString:))
            if request.targetID != nil, target == nil {
                throw EditFailure("Supply a valid layer UUID in targetID.")
            }
            let projectedStart: Int
            let projectedDuration: Int
            switch operation {
            case .moveObject:
                projectedStart = frame
                projectedDuration = object.durationFrame
            case .trimStart:
                guard frame < object.endFrame else {
                    throw EditFailure("Frame \(frame) must be before object end \(object.endFrame).")
                }
                projectedStart = frame
                projectedDuration = object.endFrame - frame
            case .trimEnd:
                guard frame > object.startFrame else {
                    throw EditFailure("Frame \(frame) must be after object start \(object.startFrame).")
                }
                projectedStart = object.startFrame
                projectedDuration = frame - object.startFrame
            default:
                projectedStart = frame
                projectedDuration = object.durationFrame
            }
            guard allowsTimelineEnd(start: projectedStart, duration: projectedDuration, in: project) else {
                throw EditFailure("Frame \(frame) exceeds valid timeline bounds.")
            }
            var confirmation: EditorModel.MagicDragConfirmation?
            var validationError: Error?
            let changed = model.placeTimelineObject(id, in: spaceID, frame: frame, layerID: target, resizeStart: resizeStart,
                onConfirmation: { confirmation = $0 }, onFailure: { validationError = $0 })
            if let confirmation {
                guard let onConfirmation else { throw EditFailure("File replacement requires a response from the caller.") }
                onConfirmation(confirmation)
                return nil
            }
            guard let changed,
                  let layerID = model.project.spaces[index].timeline.directLayer(containingObjectID: id)?.id else {
                throw editFailure("Could not update placement of object \(id) at frame \(frame).", cause: validationError)
            }
            return "Object \(id) starts at \(changed.startFrame), ends before \(changed.endFrame), layer \(layerID)."
        case .addPathPoint, .removePathPoint, .setPathPointKind:
            return try editPath(request, operation: operation, object: object, effectID: effectID, in: model)
        case .addVectorFieldPoint, .removeVectorFieldPoint, .setMeshPoints:
            return try editWarpPoints(request, operation: operation, object: object, effectID: effectID, in: model)
        case .addPoint, .movePoint, .removePoint, .startAnimation, .stopAnimation, .addValue, .removeValue, .setCurve:
            return try editAnimation(request, operation: operation, object: object, in: model)
        case .addAudioSource, .removeAudioSource:
            guard let effectID, let separation = audioSourceSeparation(objectID: id, effectID: effectID).value(in: project) else {
                throw EditFailure("Use an existing audio source separation effect UUID in effectID.")
            }
            if operation == .addAudioSource {
                guard let text = request.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw EditFailure("Supply a nonempty audio source description in text.")
                }
                var validationError: Error?
                let added = try model.addAudioSources(objectID: id, effectID: effectID, sources: [.init(description: text)],
                                                      onFailure: { validationError = $0 })
                guard let source = added.first else {
                    throw editFailure("Could not add the audio source.", cause: validationError)
                }
                return "Added audio source \(source)."
            }
            guard let source = request.pointID.flatMap(UUID.init(uuidString:)),
                  separation.sources.contains(where: { $0.id == source }) else {
                throw EditFailure("Supply an existing audio source UUID in pointID.")
            }
            var validationError: Error?
            guard model.removeAudioSources(objectID: id, effectID: effectID, sourceIDs: [source],
                                           onFailure: { validationError = $0 }) else {
                throw editFailure("Could not remove the audio source.", cause: validationError)
            }
            return "Removed audio source \(source)."
        case .read:
            return try read(request, object: object, effectID: effectID, in: model)
        case .readMedia, .assign, .addSpace, .removeSpace, .setRootSpace, .assignProject, .addObject, .addEffect,
             .undo, .redo,
             .addLayer, .removeLayer, .moveLayer, .assignLayer, .assignCalculation,
             .connect, .disconnect, .chooseMedia, .importMedia, .addMagicLayer, .assignMagicFolder, .addVoiceLayer,
             .moveVoiceLayer, .suggestAudioSources, .outputSoundEffect,
             .chooseExportFolder, .chooseSoundEffectFolder, .exportMovie, .exportRange, .exportStill:
            throw EditFailure("Unsupported parameters for operation \(operation.rawValue).")
        }
    }

    private static func editWarpPoints(_ request: Request, operation: Request.Operation,
                                       object: Object, effectID: UUID?, in model: EditorModel) throws -> String {
        guard let effectID else { throw EditFailure("Supply an existing effectID.") }
        var validationError: Error?
        if operation == .setMeshPoints {
            let target = WalavideoAPI.meshWarp(effectID: effectID, objectID: object.id)
            guard let current = target.value(in: model.project),
                  let columns = request.number.flatMap(Int.init(exactly:)), let rows = request.index,
                  let points = request.warpPoints else {
                throw EditFailure("Supply the mesh effect, column count in number, row count in index, and all warpPoints.")
            }
            let mesh = try meshWarpReplacement(current, columns: columns, rows: rows, points: points)
            guard model.edit([.init(target, value: mesh)], onFailure: { validationError = $0 }) else {
                throw editFailure("Could not update the mesh points.", cause: validationError)
            }
            return "Updated \(points.count) mesh control points."
        }
        let target = WalavideoAPI.vectorFieldWarp(effectID: effectID, objectID: object.id)
        guard var settings = target.value(in: model.project) else { throw EditFailure("Supply a vector field effectID.") }
        if operation == .addVectorFieldPoint {
            guard let coordinates = request.coordinates, coordinates.count == 2, coordinates.allSatisfy(\.isFinite) else {
                throw EditFailure("Supply finite [x, y] coordinates.")
            }
            let point = VectorFieldWarpPoint(x: coordinates[0], y: coordinates[1])
            settings.points.append(point)
            guard model.edit([.init(target, value: settings)], onFailure: { validationError = $0 }) else {
                throw editFailure("Could not add the control point.", cause: validationError)
            }
            return "Added vector field control point \(point.id)."
        }
        guard let pointID = request.pointID.flatMap(UUID.init(uuidString:)),
              let index = settings.points.firstIndex(where: { $0.id == pointID }) else {
            throw EditFailure("Supply an existing control point UUID.")
        }
        settings.points.remove(at: index)
        guard model.edit([.init(target, value: settings)], onFailure: { validationError = $0 }) else {
            throw editFailure("Could not remove the control point.", cause: validationError)
        }
        return "Removed vector field control point \(pointID)."
    }

    static func meshWarpReplacement(_ current: MeshWarpSettings, columns: Int, rows: Int,
                                    points: [Request.WarpPointEdit]) throws -> MeshWarpSettings {
        let (count, overflow) = columns.multipliedReportingOverflow(by: rows)
        guard columns >= 2, rows >= 2, !overflow, count == points.count,
              points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            throw EditFailure("The mesh dimensions and finite control point coordinates must match.")
        }
        let existing = Set(current.points.map(\.id))
        var seen = Set<UUID>()
        var replacement: [MeshWarpPoint] = []
        for point in points {
            let identifier: UUID
            if let raw = point.pointID {
                guard let id = UUID(uuidString: raw), existing.contains(id), seen.insert(id).inserted else {
                    throw EditFailure("Each retained point must have a unique existing UUID.")
                }
                identifier = id
            } else { identifier = UUID() }
            replacement.append(MeshWarpPoint(id: identifier, x: point.x, y: point.y))
        }
        var mesh = current
        mesh.columns = columns; mesh.rows = rows; mesh.points = replacement
        return mesh
    }

    private static func allowsTimelineEnd(start: Int, duration: Int, in project: Project) -> Bool {
        guard start >= 0, duration > 0 else { return false }
        let (end, overflow) = start.addingReportingOverflow(duration)
        let padding = project.settings.frames(seconds: TimelineLayout.trailingPaddingSeconds)
        return !overflow && end <= Int.max - padding
    }

    /// The settings a branch is configured by, in the names a request uses; empty for other kinds.
    private static func describeConfiguration(of kind: GraphCalculationKind) -> String {
        guard case let .branch(comparison, compared, output) = kind else { return "" }
        return " comparison=\(comparison.rawValue) compares=\(compared.catalogName) gives=\(output.catalogName)"
    }

    private static func readSpace(_ space: Space, in project: Project) -> String {
        let layers = space.timeline.layers.enumerated().map { index, layer in
            let objects = layer.objects.filter { project.allowsAIReading(objectID: $0.id) }.map {
                "  \($0.id) \($0.name.debugDescription) \($0.kind.rawValue) frames \($0.startFrame)..<\($0.endFrame)"
            }
            var properties = "Layer \(layer.id) \(layer.displayName(number: index + 1).debugDescription) isHidden=\(layer.isHidden) isMuted=\(layer.isMuted) opacityPercent=\(layer.opacityPercent) volumePercent=\(layer.volumePercent)"
            if let magic = layer.magic {
                properties += " kind=magic color=\(describe(magic.color)) sort=\(magic.sort.rawValue) defaultGapSeconds=\(Double(magic.defaultGap) / project.settings.frameRate)"
            }
            if let voice = layer.voice {
                properties += " kind=voice color=\(describe(voice.color)) parentID=\(voice.parentID) matchesVoiceLayerName=\(voice.filenameIdentifier == nil) filenameIdentifier=\((voice.filenameIdentifier ?? layer.name).debugDescription) defaultGapSeconds=\(Double(voice.defaultGap) / project.settings.frameRate)"
            }
            return ([properties] + objects).joined(separator: "\n")
        }
        let calculations = space.timeline.topLevelObjects.filter { project.allowsAIReading(objectID: $0.id) }.compactMap(\.graphCalculation).map { calculation in
            let inputs = calculation.inputs.keys.sorted().compactMap { key in
                calculation.inputs[key].map { "\(key)=\(describe($0))" }
            }.joined(separator: " ")
            return "Object \(calculation.id) \(calculation.kind.catalogName)\(describeConfiguration(of: calculation.kind)) \(inputs) output=\(GraphCalculation.resultKey):\(calculation.kind.resultType.catalogName)"
        }
        var details = ["Space \(space.id) \(space.name.debugDescription), \(SpaceDimension.width.rawValue)=\(space.width), " +
                       "\(SpaceDimension.height.rawValue)=\(space.height), " +
                       "\(spaceBackgroundColorKey)=\(describe(space.backgroundColor)), \(spaceBackgroundOpacityKey)=\(space.backgroundColor.alpha * 100), " +
                       "memo=\(String(space.memo.prefix(600)).debugDescription), " +
                       "frameRate=\(project.settings.frameRate), duration=\(space.timeline.durationFrame)"]
        if space.timeline.layers.contains(where: \.supportsObjectBoundaryOutput) {
            details.append("Numeric boundary outputs for each ordinary layer: \(ObjectBoundaryComponent.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        return (details + layers + calculations).joined(separator: "\n")
    }

    private static func editLayer(_ request: Request,
                           operation: Request.Operation,
                           space: Space, in model: EditorModel) throws -> String {
        var validationError: Error?
        if operation == .addLayer {
            var layer = Layer()
            if let name = request.text { layer.name = name }
            guard model.edit(mutations: [WalavideoAPI.insertLayer(layer, in: space.id)], onFailure: { validationError = $0 }) else {
                throw editFailure("Could not add layer to space \(space.id).", cause: validationError)
            }
            return "Added layer \(layer.id)."
        }
        if operation == .addVoiceLayer {
            guard let parent = request.objectID.flatMap(UUID.init(uuidString:)),
                  let id = model.addVoiceLayer(parentID: parent, name: request.text ?? "",
                                               color: try requiredColor(request), in: space.id,
                                               onFailure: { validationError = $0 }) else {
                throw editFailure("Could not add a voice layer for the requested magic layer.", cause: validationError)
            }
            return "Added voice layer \(id)."
        }
        guard let id = request.objectID.flatMap(UUID.init(uuidString:)),
              let layer = WalavideoAPI.layer(id, in: space.id).value(in: model.project) else {
            throw EditFailure("Use the UUID of an existing layer in space \(space.id) in objectID.")
        }
        switch operation {
        case .moveVoiceLayer:
            guard let parent = layer.voice?.parentID else {
                throw EditFailure("Layer \(id) is not a voice layer.")
            }
            guard let index = request.index else {
                throw EditFailure("Supply a target zero-based index.")
            }
            let siblings = space.timeline.layers.filter { $0.voice?.parentID == parent }
            guard let from = siblings.firstIndex(where: { $0.id == id }), siblings.indices.contains(index), from != index else {
                throw EditFailure("Supply a valid different index in 0..<\(siblings.count).")
            }
            guard model.moveVoiceLayers(parentID: parent, from: IndexSet(integer: from),
                to: index > from ? index + 1 : index, in: space.id, onFailure: { validationError = $0 }) else {
                throw editFailure("Could not move voice layer \(id).", cause: validationError)
            }
            return "Moved voice layer \(id)."
        case .moveLayer:
            guard let index = request.index, space.timeline.layers.indices.contains(index) else {
                throw EditFailure("Supply a target layer index in 0..<\(space.timeline.layers.count).")
            }
            guard model.moveLayer(id, in: space.id, toNumber: index + 1, onFailure: { validationError = $0 }) else {
                throw editFailure("Could not move layer \(id).", cause: validationError)
            }
            return "Moved layer \(id)."
        case .removeLayer:
            let affected = space.timeline.layers.filter { $0.id == id || $0.voice?.parentID == id }
            guard affected.flatMap(\.objects).allSatisfy({ model.project.allowsAIReading(objectID: $0.id) }) else {
                throw EditFailure("Layer \(id) contains an object that refuses AI reading.")
            }
            guard model.deleteLayer(id, in: space.id, onFailure: { validationError = $0 }) else {
                throw editFailure("Could not remove layer \(id).", cause: validationError)
            }
            return "Removed layer \(id)."
        case .assignLayer:
            var changes: [LayerChange] = []
            guard let fields = request.fields, !fields.isEmpty else {
                throw EditFailure("Supply a nonempty fields list for assignLayer.")
            }
            for field in fields {
                switch (field.key, field.text, field.number, field.enabled) {
                case ("name", let value?, _, _): changes.append(.name(value))
                case ("isHidden", _, _, let value?): changes.append(.hidden(value))
                case ("isMuted", _, _, let value?): changes.append(.muted(value))
                case ("opacityPercent", _, let value?, _) where (0...100).contains(value): changes.append(.opacity(value))
                case ("volumePercent", _, let value?, _) where (0...100).contains(value): changes.append(.volume(value))
                case ("sort", let value?, _, _) where layer.magic != nil:
                    guard let sort = MagicLayer.Sort(rawValue: value) else {
                        throw EditFailure("Unknown sort mode \(value) for magic layer.")
                    }
                    changes.append(.sort(sort))
                case ("defaultGapSeconds", _, let value?, _) where layer.magicParentID != nil:
                    guard let frames = Int(exactly: (value * model.project.settings.frameRate).rounded()),
                          frames.magnitude <= UInt(Int32.max) else {
                        throw EditFailure("defaultGapSeconds is out of range.")
                    }
                    changes.append(.gap(frames))
                case ("color", let value?, _, _) where layer.magicParentID != nil:
                    guard let color = solidColor(value) else { throw EditFailure("color takes a six-digit #RRGGBB value.") }
                    changes.append(.color(color))
                case ("filenameIdentifier", let value?, _, _) where layer.voice != nil:
                    changes.append(.filenameIdentifier(value))
                case ("matchesVoiceLayerName", _, _, let value?) where layer.voice != nil:
                    changes.append(.matchVoiceLayerName(value))
                default:
                    throw EditFailure("Invalid field or value for layer field \(field.key ?? "<missing>").")
                }
            }
            guard model.updateLayer(id, in: space.id, changes: changes, onFailure: { validationError = $0 }) else {
                throw editFailure("Could not update layer \(id).", cause: validationError)
            }
            return "Updated \(fields.count) fields on layer \(id)."
        default:
            throw EditFailure("Unsupported layer operation \(operation.rawValue).")
        }
    }

    private static func assignProject(_ request: Request, in model: EditorModel) throws -> String {
        let project = model.project
        var video = project.settings
        var audio = project.audioOutput
        var export = project.exportSettings
        var rootSpaceID = project.rootSpaceID
        guard let fields = request.fields, !fields.isEmpty else {
            throw EditFailure("Supply a nonempty fields list for assignProject.")
        }
        let frameRate = fields.last { $0.key == "frameRate" }?.number ?? video.frameRate
        let longestTimeline = project.spaces.map { $0.timeline.durationFrame }.max() ?? 0
        for field in fields {
            let value = field.text ?? ""
            switch field.key {
            case "frameRate":
                guard let number = field.number, [24, 30, 60, 120].contains(number),
                      Int(exactly: (Double(longestTimeline)
                        / max(1, project.settings.frameRate) * number).rounded()) != nil else {
                    throw EditFailure("frameRate must be 24, 30, 60, or 120 and fit existing timeline durations.")
                }
                video.frameRate = number
            case "defaultObjectDurationSeconds":
                guard let number = field.number, number >= 0.01,
                      Int(exactly: (number * frameRate).rounded()) != nil else {
                    throw EditFailure("defaultObjectDurationSeconds must be at least 0.01 seconds.")
                }
                video.defaultObjectDurationSeconds = number
            case "dynamicRange":
                guard let range = ProjectDynamicRange(rawValue: value) else {
                    throw EditFailure("Invalid dynamicRange value \(value.debugDescription).")
                }
                video.dynamicRange = range
            case "audioOutput":
                guard let output = ProjectAudioOutput(rawValue: value) else {
                    throw EditFailure("Invalid audioOutput value \(value.debugDescription).")
                }
                audio = output
            case "rootSpaceID":
                guard let id = UUID(uuidString: value), space(id).value(in: project) != nil else {
                    throw EditFailure("rootSpaceID must be the UUID of an existing space.")
                }
                rootSpaceID = id
            case "fileFormat":
                guard let format = ExportFileFormat(rawValue: value) else {
                    throw EditFailure("Invalid fileFormat value \(value.debugDescription).")
                }
                export.fileFormat = format
            case "videoCodec":
                guard let codec = ExportVideoCodec(rawValue: value),
                      export.supportedVideoCodecs(dynamicRange: video.dynamicRange).contains(codec) else {
                    throw EditFailure("videoCodec \(value.debugDescription) is unsupported for the selected format and dynamic range.")
                }
                export.videoCodec = codec
            case "videoBitRateMbps":
                guard export.videoCodec.hasBitRate else {
                    throw EditFailure("Selected videoCodec does not support a configurable bit rate.")
                }
                if value == "automatic" { export.videoBitRateMbps = nil }
                else {
                    guard let number = field.number, [5, 10, 20, 40, 80].contains(number) else {
                        throw EditFailure("videoBitRateMbps must be 5, 10, 20, 40, 80, or \"automatic\".")
                    }
                    export.videoBitRateMbps = number
                }
            case "colorGamut":
                guard let gamut = ExportColorGamut(rawValue: value), video.dynamicRange != .hdrHLG else {
                    throw EditFailure("Invalid colorGamut or unsupported with hdrHLG.")
                }
                export.colorGamut = gamut
            case "preservesAlpha":
                guard let enabled = field.enabled,
                      !enabled || export.canPreserveAlpha(dynamicRange: video.dynamicRange) else {
                    throw EditFailure("preservesAlpha is unavailable for the selected codec and dynamic range.")
                }
                export.preservesAlpha = enabled
            case "audioCodec":
                guard let codec = ExportAudioCodec(rawValue: value), export.supportedAudioCodecs.contains(codec) else {
                    throw EditFailure("Unsupported audioCodec \(value.debugDescription).")
                }
                export.audioCodec = codec
            case "audioBitRateKbps":
                guard let number = field.number.flatMap(Int.init(exactly:)), export.audioCodec.hasBitRate,
                      ExportSettings.audioBitRatesKbps.contains(number) else {
                    throw EditFailure("audioBitRateKbps must be a supported bit rate for the selected audioCodec.")
                }
                export.audioBitRateKbps = number
            case "audioSampleRate":
                guard let number = field.number.flatMap(Int.init(exactly:)),
                      ExportSettings.audioSampleRates.contains(number) else {
                    throw EditFailure("Unsupported audioSampleRate.")
                }
                export.audioSampleRate = number
            default:
                throw EditFailure("Unknown project setting key \(field.key ?? "<missing>").")
            }
        }
        var validationError: Error?
        guard model.applyProjectSettings(video, audioOutput: audio, exportSettings: export, rootSpaceID: rootSpaceID,
                                         onFailure: { validationError = $0 }) else {
            throw editFailure("Could not apply the requested project settings together.", cause: validationError)
        }
        return "Updated the project settings."
    }

    private static func editPath(_ request: Request, operation: Request.Operation,
                                 object: Object, effectID: UUID?, in model: EditorModel) throws -> String {
        let target = effectID.map { ShapeEditAddress.effect(objectID: object.id, effectID: $0) } ?? .object(object.id)
        guard let shape = target.target.value(in: model.project), shape.kind == .path else {
            throw EditFailure("Target shape is not a path.")
        }
        var subpaths = shape.subpaths
        var validationError: Error?
        if operation == .addPathPoint {
            guard let coordinates = request.coordinates, coordinates.count == 2,
                  coordinates.allSatisfy(\.isFinite) else {
                throw EditFailure("Supply finite [x, y] coordinates for addPathPoint.")
            }
            let address = subpaths.appendAnchor(PathAnchor(x: coordinates[0], y: coordinates[1]))
            guard let anchor = subpaths.anchor(at: address),
                  model.editPathSubpaths(target: target, onFailure: { validationError = $0 }, { $0 = subpaths }) else {
                throw editFailure("Could not add the path point.", cause: validationError)
            }
            return "Added path point \(anchor.id)."
        }
        guard let pointID = request.pointID.flatMap(UUID.init(uuidString:)),
              let address = subpaths.addresses.first(where: { subpaths.anchor(at: $0)?.id == pointID }) else {
            throw EditFailure("Use an existing path point UUID in pointID.")
        }
        if operation == .removePathPoint {
            guard subpaths.removeAnchor(at: address) else {
                throw EditFailure("Could not remove path point \(pointID).")
            }
        } else {
            let kind: PathPointKind
            switch request.typeID {
            case "line": kind = .line
            case "mirrored": kind = .mirrored
            case "aligned": kind = .aligned
            case "independent": kind = .independent
            default:
                throw EditFailure("Use typeID in line, mirrored, aligned, or independent for setPathPointKind.")
            }
            guard subpaths.convert(at: address, to: kind) else {
                throw EditFailure("Could not convert path point \(pointID) to \(kind).")
            }
        }
        guard model.editPathSubpaths(target: target, onFailure: { validationError = $0 }, { $0 = subpaths }) else {
            throw editFailure("Could not update the path.", cause: validationError)
        }
        return "Updated the path."
    }

    private static func editAnimation(_ request: Request,
                               operation: Request.Operation,
                               object: Object, in model: EditorModel) throws -> String {
        let id = object.id
        let pointID = request.pointID.flatMap(UUID.init(uuidString:))
        let previous = object.animationTimeline
        var validationError: Error?
        switch operation {
        case .addPoint:
            guard let frame = request.frame, (0..<object.durationFrame).contains(frame) else {
                throw EditFailure("Supply object-local frame within 0..<\(object.durationFrame) for addPoint.")
            }
            model.addIntermediatePoint(objectID: id, localFrame: frame, onFailure: { validationError = $0 })
        case .movePoint, .removePoint:
            guard let pointID, let point = previous?.keyframes.dropFirst().dropLast().first(where: { $0.id == pointID }) else {
                throw EditFailure("Supply an intermediate keyframe UUID in pointID.")
            }
            if operation == .movePoint {
                guard let frame = request.frame, (0..<object.durationFrame).contains(frame) else {
                    throw EditFailure("Supply object-local frame within 0..<\(object.durationFrame) for movePoint.")
                }
                model.moveIntermediatePoint(objectID: id, pointID: pointID, localFrame: frame,
                                            onFailure: { validationError = $0 })
            } else {
                model.deleteNearestIntermediatePoint(objectID: id, localFrame: point.frame,
                                                     onFailure: { validationError = $0 })
            }
        case .addValue, .removeValue, .setCurve:
            guard let key = request.key, let pointID else {
                throw EditFailure("Supply key and keyframe pointID for \(operation.rawValue).")
            }
            guard model.graphSource(of: GraphPort(owner: id, key: key)) == nil else {
                throw EditFailure("Field \(key) is driven by a graph connection.")
            }
            if operation == .setCurve {
                let preset = try curve(request)
                let field = animationInterval(in: id, propertyKey: key, from: pointID)
                guard model.selectAnimationCurve(preset, at: [field], onFailure: { validationError = $0 }) else {
                    throw editFailure("Could not set curve for \(key) from keyframe \(pointID).", cause: validationError)
                }
            } else {
                let change: AnimationChange = operation == .addValue ? .addValue(pointID: pointID) : .removeValue(pointID: pointID)
                guard model.edit(mutations: [changeAnimation(change, key: key, in: id)],
                                 onFailure: { validationError = $0 }) else {
                    throw editFailure("Could not update animation value for \(key) at keyframe \(pointID).", cause: validationError)
                }
            }
        case .startAnimation, .stopAnimation:
            guard let key = request.key else {
                throw EditFailure("Supply property key for \(operation.rawValue).")
            }
            guard let fallback = object.animationFallbackValues[key] else {
                throw EditFailure("Field \(key) is not animatable on object \(id).")
            }
            guard model.graphSource(of: GraphPort(owner: id, key: key)) == nil else {
                throw EditFailure("Field \(key) is driven by a graph connection.")
            }
            if operation == .startAnimation {
                guard model.edit(mutations: [changeAnimation(.start(fallback: fallback), key: key, in: id)],
                                 onFailure: { validationError = $0 }) else {
                    throw editFailure("Could not start animation for \(key).", cause: validationError)
                }
            } else {
                guard let frame = request.frame, (0...object.durationFrame).contains(frame),
                      model.edit(mutations: [changeAnimation(.stop(localFrame: Double(frame)), key: key, in: id)],
                                 onFailure: { validationError = $0 }) else {
                    throw editFailure("Supply object-local frame within 0...\(object.durationFrame) to stop animation.", cause: validationError)
                }
            }
        default:
            throw EditFailure("Unsupported animation operation \(operation.rawValue).")
        }
        if let validationError { throw editFailure("Could not update animation.", cause: validationError) }
        guard let current = WalavideoAPI.object(id).value(in: model.project), current.animationTimeline != previous else {
            throw EditFailure("The animation timeline did not change; verify the requested frame, key, or keyframe.")
        }
        let points = current.animationTimeline?.keyframes.map { "\($0.id) frame=\($0.frame)" } ?? []
        return "Updated animation of \(id). " + points.joined(separator: "; ")
    }

    private static func curve(_ request: Request) throws(EditFailure) -> ObjectAnimationCurvePreset {
        switch request.typeID {
        case "hold": return ObjectAnimationCurvePreset.none
        case "linear": return .linear
        case "custom": return .custom
        default:
            guard let strength = request.number.flatMap(Int.init(exactly:)), (1...10).contains(strength) else {
                throw EditFailure("Supply an integer curve strength in 1...10 for number.")
            }
            switch request.typeID {
            case "accelerate": return .accelerate(strength)
            case "decelerate": return .decelerate(strength)
            case "accelerateDecelerate": return .accelerateDecelerate(strength)
            case "decelerateAccelerate": return .decelerateAccelerate(strength)
            default:
                throw EditFailure("Unsupported curve typeID \(request.typeID ?? "<missing>").")
            }
        }
    }

    private static func editGraph(_ request: Request,
                           operation: Request.Operation,
                           space: Space, in model: EditorModel, initialSourceValue: GraphValue? = nil,
                           media: [UUID: MediaRef] = [:], policy: GenAIReadingPolicy = .current()) throws -> String {
        var validationError: Error?
        guard let id = request.objectID.flatMap(UUID.init(uuidString:)) else {
            throw EditFailure("Supply the object or destination UUID in objectID.")
        }
        if operation == .assignCalculation {
            guard model.project.allowsAIReading(objectID: id), var calculation = space.timeline.find(id)?.graphCalculation else {
                throw EditFailure("Calculation object \(id) does not exist in space \(space.id).")
            }
            if let type = request.typeID {
                guard let kind = GraphOperation(rawValue: type) else {
                    throw EditFailure("Unknown graph operation \(type.debugDescription).")
                }
                calculation.setOperation(kind)
            }
            guard request.typeID != nil || request.fields?.isEmpty == false else {
                throw EditFailure("Supply typeID or nonempty fields for assignCalculation.")
            }
            try applyCalculationFields(request.fields ?? [], to: &calculation, in: space, media: media)
            guard model.updateGraphCalculation(calculation, in: space.id, onFailure: { validationError = $0 }) else {
                throw editFailure("Could not update object \(id).", cause: validationError)
            }
            return "Changed object \(id)."
        }
        let project = model.project
        func name(of id: UUID) throws -> String {
            if space.timeline.findLayer(id) != nil || id == space.id { return space.walavideoLinkOwnerName(id) }
            guard project.allowsAIReading(objectID: id) else {
                throw EditFailure("Object \(id) refuses AI reading.")
            }
            guard let object = space.timeline.find(id) else {
                throw EditFailure("Graph endpoint \(id) does not exist in space \(space.id).")
            }
            return WalavideoObjectDisplayName.displayName(for: object)
        }
        guard let key = request.key else {
            throw EditFailure("Supply the destination port key.")
        }
        let destinationName = try name(of: id)
        let destination = GraphPort(owner: id, key: key)
        let source: GraphPort?
        let sourceName: String
        if operation == .connect {
            guard let sourceID = request.targetID.flatMap(UUID.init(uuidString:)), let sourceKey = request.text else {
                throw EditFailure("Supply source object UUID in targetID and source port in text.")
            }
            sourceName = try name(of: sourceID)
            if key == GraphFieldKey.variableValue, let variable = space.timeline.find(id),
               variable.kind == .variable, variable.variableValue == nil,
               ObjectBoundaryComponent(rawValue: sourceKey) != nil,
               let object = space.timeline.findLayer(sourceID)?.objectBoundarySource(atFrame: variable.startFrame) {
                // The boundary is read at the variable's start; where it follows the speakers, those voices are
                // read as audio, as every other read of them does.
                let scopes = inspectionScopes(for: space, target: object, frame: nil, in: project, voiceFrame: variable.startFrame)
                let voices = Set(scopes.flatMap(\.speakerVoices))
                let voiceOnly = Set(scopes.flatMap(\.voiceOnly))
                guard scopes.flatMap(\.objects).filter({ !voiceOnly.contains($0.id) })
                        .allSatisfy({ policy.allows(.visual, object: $0, in: project) }),
                      scopes.flatMap(\.objects).filter({ voices.contains($0.id) })
                        .allSatisfy({ policy.allows(.audio, object: $0, in: project) }),
                      scopes.flatMap({ $0.objects.flatMap(\.mediaReferences) + $0.space.mediaReferences })
                        .allSatisfy({ !project.assertionGraph.refusesAIReading(subject: .media($0.token)) })
                else { throw EditFailure("Reading this frame or its input is disabled by the current settings or a reading refusal.") }
            }
            source = GraphPort(owner: sourceID, key: sourceKey)
            guard connectionReadsAllowed(source: GraphPort(owner: sourceID, key: sourceKey), destination: destination, in: space,
                                         project: project, policy: policy) else {
                throw EditFailure("Reading this link's value is disabled by the current settings or a reading refusal.")
            }
        } else {
            guard let existing = space.graph.source(of: destination) else {
                throw EditFailure("Port \(key) on \(id) is not connected.")
            }
            sourceName = try name(of: existing.owner)
            source = nil
        }
        guard model.setGraphSource(source, of: destination, in: space.id,
                                   sourceName: sourceName, destinationName: destinationName, initialSourceValue: initialSourceValue,
                                   onFailure: { validationError = $0 }) else {
            throw editFailure("Could not change the connection of \(id) \(key).", cause: validationError)
        }
        return "Changed the connection of \(id) \(key)."
    }

    private static func assignValidated(_ fields: [Request.FieldEdit], in model: EditorModel,
                                        media: [UUID: MediaRef]) throws -> String {
        guard !fields.isEmpty else { throw EditFailure("Supply a nonempty fields list for assign.") }
        let (assignments, results) = try assignments(for: fields, in: model.project, media: media)
        var validationError: Error?
        guard model.edit(assignments, onFailure: { validationError = $0 }) else {
            throw editFailure("The requested assignments could not be applied together.", cause: validationError)
        }
        return results.joined(separator: "\n")
    }

    private struct PendingCompoundEdit {
        let objectID: UUID
        let group: WalavideoAPI.CompoundEditGroup
        var values: [String: WalavideoAPI.EditFieldValue] = [:]
    }

    private static func assignments(for fields: [Request.FieldEdit], in project: Project, labels: [String]? = nil,
                                    media: [UUID: MediaRef] = [:])
        throws(EditFailure) -> ([WalavideoAPI.Assignment], [String]) {
        var assignments: [WalavideoAPI.Assignment] = []
        var results: [String] = []
        var compound: [String: PendingCompoundEdit] = [:]
        var compoundGroups: [UUID: [WalavideoAPI.CompoundEditGroup]] = [:]
        func compoundGroup(objectID: UUID, key: String) -> WalavideoAPI.CompoundEditGroup? {
            let groups: [WalavideoAPI.CompoundEditGroup]
            if let cached = compoundGroups[objectID] {
                groups = cached
            } else {
                guard let object = WalavideoAPI.object(objectID).value(in: project) else { return nil }
                groups = WalavideoAPI.compoundEditGroups(of: object)
                compoundGroups[objectID] = groups
            }
            return groups.first { group in group.fields.contains { $0.key == key } }
        }
        for (index, field) in fields.enumerated() {
            if field.pointID == nil, let id = field.objectID.flatMap(UUID.init(uuidString:)), let key = field.key,
               let group = compoundGroup(objectID: id, key: key) {
                guard project.allowsAIReading(objectID: id),
                      [field.number != nil, field.text != nil, field.enabled != nil, field.curvePoints != nil,
                       field.sourceObjectID != nil || field.sourceKey != nil, field.mediaColor != nil,
                       field.layerIDs != nil].filter({ $0 }).count == 1 else {
                    throw EditFailure("Invalid value or target for \(key).")
                }
                if let rawEffectID = field.effectID {
                    guard let effectID = UUID(uuidString: rawEffectID),
                          EffectAnimationKey.effectID(in: key) == effectID,
                          WalavideoAPI.effect(effectID, in: id).value(in: project) != nil else {
                        throw EditFailure("The field does not belong to the requested effect.")
                    }
                }
                guard graphSource(of: GraphPort(owner: id, key: key), in: project) == nil else {
                    throw EditFailure("Field \(key) is driven by a graph connection.")
                }
                let value: WalavideoAPI.EditFieldValue
                if let number = field.number { value = .number(number) }
                else if let text = field.text { value = .text(text) }
                else if let enabled = field.enabled { value = .boolean(enabled) }
                else { throw EditFailure("Invalid value for \(key).") }
                let groupID = id.uuidString + ":" + group.ownerKey
                var pending = compound[groupID] ?? PendingCompoundEdit(objectID: id, group: group)
                guard pending.values.updateValue(value, forKey: key) == nil else {
                    throw EditFailure("Specify \(key) only once.")
                }
                compound[groupID] = pending
                results.append("\(id) \(key) = \(describe(value))")
                continue
            }
            let (assignment, description) = try assignment(for: field, in: project, displayKey: labels?[index], media: media)
            assignments.append(assignment)
            results.append(description)
        }
        var candidate = project
        guard apply(assignments, to: &candidate) else {
            throw EditFailure("The requested assignments could not be applied together.")
        }
        for groupID in compound.keys.sorted() {
            guard let pending = compound[groupID],
                  let object = WalavideoAPI.object(pending.objectID).value(in: candidate),
                  let group = WalavideoAPI.compoundEditGroups(of: object).first(where: {
                      $0.ownerKey == pending.group.ownerKey
                  }), let value = group.value(applying: pending.values),
                  WalavideoAPI.objectField(group.ownerKey, in: pending.objectID).value(in: candidate) != nil else {
                throw EditFailure("The supplied compound fields are incomplete or invalid.")
            }
            let assignment = WalavideoAPI.Assignment(WalavideoAPI.objectField(group.ownerKey, in: pending.objectID),
                                                     value: value)
            guard apply([assignment], to: &candidate) else {
                throw EditFailure("The requested assignments could not be applied together.")
            }
            assignments.append(assignment)
        }
        return (assignments, results)
    }

    private static func accessibleSource(_ objectID: String?, _ key: String?, in project: Project) -> (UUID, String)? {
        guard let id = objectID.flatMap(UUID.init(uuidString:)), let key, project.allowsAIReading(objectID: id) else { return nil }
        return (id, key)
    }

    private static func accessibleColor(_ objectID: UUID, _ key: String, in project: Project) -> ColorContent? {
        guard case let .color(content)? = WalavideoAPI.objectField(key, in: objectID).value(in: project),
              content.mediaReferences.allSatisfy({ !project.assertionGraph.refusesAIReading(subject: .media($0.token)) }) else { return nil }
        return content
    }

    private static func shapeAddress(_ objectID: UUID, _ key: String) -> ShapeEditAddress? {
        if key == "shape" { return .object(objectID) }
        guard let effectID = EffectAnimationKey.effectID(in: key),
              key == EffectAnimationKey.prefix(effectID) + "shape" else { return nil }
        return .effect(objectID: objectID, effectID: effectID)
    }

    private static func accessibleShape(_ objectID: UUID, _ key: String, in project: Project) -> ShapeSpec? {
        guard let shape = shapeAddress(objectID, key)?.target.value(in: project),
              shape.svgFile.map({ !project.assertionGraph.refusesAIReading(subject: .media($0.token)) }) ?? true else { return nil }
        return shape
    }

    private static func validatedCurve(_ points: [Request.CurvePointEdit], current: MotionCurve?) throws(EditFailure) -> MotionCurve {
        func coordinate(_ values: [Double]?) throws(EditFailure) -> MotionCoordinate? {
            guard let values else { return nil }
            guard values.count == 2 else { throw EditFailure("A curve handle requires two coordinates.") }
            return MotionCoordinate(x: values[0], y: values[1])
        }
        var result: [MotionCurvePoint] = []
        for point in points {
            guard let mode = MotionHandleMode(rawValue: point.mode) else { throw EditFailure("Invalid curve point.") }
            let pointID: UUID
            if let rawID = point.pointID {
                guard let id = UUID(uuidString: rawID), current?.points.contains(where: { $0.id == id }) == true else {
                    throw EditFailure("Use an existing curve point ID or omit it.")
                }
                pointID = id
            } else {
                pointID = UUID()
            }
            result.append(MotionCurvePoint(id: pointID, anchor: .init(x: point.x, y: point.y),
                incomingHandle: try coordinate(point.incoming), outgoingHandle: try coordinate(point.outgoing),
                handleMode: mode))
        }
        guard let curve = MotionCurve(validating: result) else {
            throw EditFailure("Invalid curve endpoints or point order.")
        }
        return curve
    }

    private static func assignment(for field: Request.FieldEdit, in project: Project, displayKey: String? = nil,
                                   media: [UUID: MediaRef] = [:])
        throws(EditFailure) -> (WalavideoAPI.Assignment, String) {
        let label = displayKey ?? field.key ?? "isEnabled"
        let targetID = field.objectID ?? field.spaceID
        let suppliedCount = [field.number != nil, field.text != nil, field.enabled != nil, field.curvePoints != nil,
                             field.sourceObjectID != nil || field.sourceKey != nil, field.mediaColor != nil, field.values != nil,
                             field.layerIDs != nil]
            .filter { $0 }.count
        guard suppliedCount == 1 else { throw EditFailure("Supply exactly one value for \(label).") }
        func setting<Value: Equatable>(_ target: WalavideoAPI.Field<Value>, _ value: Value, _ shown: String)
            -> (WalavideoAPI.Assignment, String) {
            (.init(target, value: value), "\(targetID ?? "") \(label) = \(shown)")
        }

        guard let targetID, let id = UUID(uuidString: targetID) else {
            throw EditFailure("Supply a valid objectID or spaceID UUID for field \(label).")
        }
        if field.objectID == nil {
            guard WalavideoAPI.space(id).value(in: project) != nil else {
                throw EditFailure("Space \(targetID) does not exist.")
            }
            switch field.key {
            case "name":
                guard let value = field.text else { throw EditFailure("Supply text for space name.") }
                return setting(WalavideoAPI.spaceName(id), value, value.debugDescription)
            case "memo":
                guard let value = field.text else { throw EditFailure("Supply text for space memo.") }
                return setting(WalavideoAPI.spaceMemo(id), value, value.debugDescription)
            case spaceBackgroundColorKey:
                guard let value = field.text.flatMap(solidColor) else {
                    throw EditFailure("Supply #RRGGBB in text for \(label).")
                }
                let color = spaceBackground(id).field(get: { color in
                    OKLCHColor(lightness: color.lightness, chroma: color.chroma, hue: color.hue)
                }, set: { color, value in
                    color = OKLCHColor(lightness: value.lightness, chroma: value.chroma, hue: value.hue, alpha: color.alpha)
                })
                return setting(color, value, describe(value))
            case spaceBackgroundOpacityKey:
                guard let value = field.number, (0...100).contains(value) else {
                    throw EditFailure("Supply a number in 0...100 for \(label).")
                }
                return setting(spaceBackground(id).member(\.alpha), value / 100, String(value))
            case let key?:
                guard let dimension = SpaceDimension(rawValue: key) else {
                    throw EditFailure("Unknown space field \(label).")
                }
                guard graphSource(of: GraphPort(owner: id, key: key), in: project) == nil else {
                    throw EditFailure("Field \(label) is driven by a graph connection.")
                }
                guard let number = field.number, let pixels = Int(exactly: number), pixels >= 16 else {
                    throw EditFailure("Supply an integer >= 16 for \(label).")
                }
                return setting(WalavideoAPI.spaceDimension(dimension, in: id), pixels, String(pixels))
            default:
                throw EditFailure("Supply a space field key for \(targetID).")
            }
        }

        let owner = project.spaces.first { $0.timeline.find(id) != nil }
        let objectTarget = WalavideoAPI.object(id)
        guard project.allowsAIReading(objectID: id), let object = objectTarget.value(in: project) else {
            throw EditFailure("Object \(targetID) does not exist or refuses AI reading.")
        }
        let effectID = field.effectID.flatMap(UUID.init(uuidString:))
        if field.effectID != nil, effectID == nil {
            throw EditFailure("Supply a valid effectID UUID for \(label).")
        }
        if let effectID, WalavideoAPI.effect(effectID, in: id).value(in: project) == nil {
            throw EditFailure("Effect \(effectID) does not exist on object \(id).")
        }
        if let effectID, field.key == nil {
            guard let enabled = field.enabled else {
                throw EditFailure("Supply enabled for effect \(effectID).")
            }
            return setting(WalavideoAPI.effectEnabled(effectID, in: id), enabled, String(enabled))
        }
        guard let key = field.key else {
            throw EditFailure("Supply a field key for object \(id).")
        }
        if let effectID, key != "shape.kind", key != "shape.sizeSpec",
           EffectAnimationKey.effectID(in: key) != effectID {
            throw EditFailure("The field does not belong to the requested effect.")
        }
        if let values = field.values, let effectID, field.pointID == nil,
           let effect = WalavideoAPI.effect(effectID, in: id).value(in: project) {
            let relative = String(key.dropFirst(EffectAnimationKey.prefix(effectID).count))
            guard let definition = WalavideoAPI.effectVariantDefinitions(effect.typeID).first(where: { $0.key == relative }),
                  values.allSatisfy({ $0.keyframes == nil }),
                  Set(values.map(\.key)).isSubset(of: Set(definition.fields.map(\.key))) else {
                throw EditFailure("Supply the listed structured values for \(label).")
            }
            let input = try resolvedEffectInputs(values, fields: definition.fields, label: label, project: project, media: media)
            guard let updated = definition.updating(effect, with: input), let normalized = definition.value(in: updated) else {
                throw EditFailure("Invalid structured values for \(label).")
            }
            if let current = definition.value(in: effect) {
                let prefix = EffectAnimationKey.prefix(effectID)
                for item in definition.fields {
                    guard let old = current[item.key], let new = normalized[item.key], old != new else { continue }
                    var addresses = [prefix + item.key]
                    if case let .imageInput(oldSource, oldPlayback) = old,
                       case let .imageInput(newSource, newPlayback) = new,
                       let timed = effect.video?.timedImageInput {
                        addresses = []
                        if oldSource != newSource { addresses.append(prefix + "input.media") }
                        if oldPlayback.sourceOffsetSeconds != newPlayback.sourceOffsetSeconds { addresses.append(timed.offsetKey) }
                        if oldPlayback.speedPercent != newPlayback.speedPercent { addresses.append(timed.speedKey) }
                    }
                    for address in addresses {
                        guard object.animationTimeline?.properties[address] == nil,
                              !WalavideoAPI.fieldIsDriven(address, in: id, project: project) else {
                            throw EditFailure("Field \(item.key) is animated or driven by a graph connection.")
                        }
                    }
                }
            }
            return setting(WalavideoAPI.effectVariant(relative, effectID: effectID, objectID: id), normalized, "structured value")
        }
        if let suppliedColor = field.mediaColor {
            guard field.pointID == nil, !WalavideoAPI.fieldIsDriven(key, in: id, project: project) else {
                throw EditFailure("Field \(label) cannot accept a media color.")
            }
            let content = try mediaColor(suppliedColor, media: media, label: label)
            if let effectID, let effect = WalavideoAPI.effect(effectID, in: id).value(in: project) {
                let relative = String(key.dropFirst(EffectAnimationKey.prefix(effectID).count))
                if let value = effect.normalizedEditableField(.color(content), for: relative) {
                    return setting(WalavideoAPI.effectField(relative, effectID: effectID, objectID: id), value, "media color")
                }
            }
            let target = WalavideoAPI.objectField(key, in: id)
            guard case .color? = target.value(in: project) else {
                throw EditFailure("Field \(label) cannot accept a media color.")
            }
            return setting(target, .color(content), "media color")
        }
        if let effectID, key == EffectAnimationKey.prefix(effectID) + "input", field.pointID == nil,
           field.sourceObjectID == nil, field.sourceKey == nil {
            let target = WalavideoAPI.timedImageInput(effectID: effectID, objectID: id)
            guard target.value(in: project) != nil, let spaceID = field.text.flatMap(UUID.init(uuidString:)),
                  let owner, object.kind == .groupControl
                    ? WalavideoAPI.canReferenceRenderSource(.space(spaceID), fromObject: id, in: project)
                    : project.canReferenceSpace(spaceID, from: owner.id) else {
                throw EditFailure("Use an existing, non-cyclic space UUID for the image input.")
            }
            guard !WalavideoAPI.fieldIsDriven(key + ".media", in: id, project: project) else {
                throw EditFailure("Field \(label) is driven by a graph connection.")
            }
            return setting(target.member(\.source), .space(spaceID), spaceID.uuidString)
        }
        if field.sourceObjectID != nil || field.sourceKey != nil {
            guard field.pointID == nil,
                  let (sourceID, sourceKey) = accessibleSource(field.sourceObjectID, field.sourceKey, in: project) else {
                throw EditFailure("Supply an accessible structured value for \(label).")
            }
            if let address = shapeAddress(id, key) {
                guard address.target.value(in: project) != nil,
                      let shape = accessibleShape(sourceID, sourceKey, in: project) else {
                    throw EditFailure("Supply an accessible shape for \(label).")
                }
                return setting(address.target, shape, "shape")
            }
            guard let effectID else { throw EditFailure("Supply an accessible structured value for \(label).") }
            if key == EffectAnimationKey.prefix(effectID) + "input" {
                let target = WalavideoAPI.timedImageInput(effectID: effectID, objectID: id)
                guard var value = target.value(in: project),
                      let sourceEffectID = EffectAnimationKey.effectID(in: sourceKey),
                      sourceKey == EffectAnimationKey.prefix(sourceEffectID) + "input",
                      let source = WalavideoAPI.timedImageInput(effectID: sourceEffectID, objectID: sourceID).value(in: project) else {
                    throw EditFailure("Supply an accessible image input for \(label).")
                }
                if case let .image(ref?) = source.source,
                   project.assertionGraph.refusesAIReading(subject: .media(ref.token)) {
                    throw EditFailure("The image input cannot be read.")
                }
                guard !WalavideoAPI.fieldIsDriven(key + ".media", in: id, project: project) else {
                    throw EditFailure("Field \(label) is driven by a graph connection.")
                }
                value.source = source.source
                value.playback = source.playback
                return setting(target, value, "image input")
            }
            guard let content = accessibleColor(sourceID, sourceKey, in: project) else {
                throw EditFailure("Supply an accessible structured value for \(label).")
            }
            let relative = String(key.dropFirst(EffectAnimationKey.prefix(effectID).count))
            let target = WalavideoAPI.effectField(relative, effectID: effectID, objectID: id)
            guard target.value(in: project) != nil else { throw EditFailure("Invalid field for \(label).") }
            return setting(target, .color(content), "color")
        }
        if let points = field.curvePoints, let effectID, field.pointID == nil {
            let relative = String(key.dropFirst(EffectAnimationKey.prefix(effectID).count))
            let target = WalavideoAPI.effectCurve(relative, effectID: effectID, objectID: id)
            guard let current = target.value(in: project) else {
                throw EditFailure("Supply an existing curve.")
            }
            return setting(target, try validatedCurve(points, current: current), "curve")
        }
        if let effectID, field.pointID == nil,
           let effect = WalavideoAPI.effect(effectID, in: id).value(in: project) {
            let relativeKey = String(key.dropFirst(EffectAnimationKey.prefix(effectID).count))
            if effect.editableFields[relativeKey] != nil {
                let value: WalavideoAPI.EditFieldValue
                if let rawIDs = field.layerIDs {
                    let ids = rawIDs.compactMap(UUID.init(uuidString:))
                    guard ids.count == rawIDs.count else { throw EditFailure("Use existing layer UUIDs for \(label).") }
                    value = .layers(ids)
                }
                else if let enabled = field.enabled { value = .boolean(enabled) }
                else if let number = field.number, number.isFinite { value = .number(number) }
                else if let text = field.text { value = .text(text) }
                else { throw EditFailure("Supply a valid value for \(label).") }
                guard let normalized = effect.normalizedEditableField(value, for: relativeKey) else {
                    throw EditFailure("Supply a valid value for \(label).")
                }
                let target = WalavideoAPI.effectField(relativeKey, effectID: effectID, objectID: id)
                return setting(target, normalized, describeEffectField(normalized))
            }
        }
        guard graphSource(of: GraphPort(owner: id, key: key), in: project) == nil else {
            throw EditFailure("Field \(label) is driven by a graph connection.")
        }
        if let point = field.pointID {
            guard let pointID = UUID(uuidString: point),
                  let number = field.number, number.isFinite else {
                throw EditFailure("Supply a valid keyframe UUID in pointID and a finite number for \(label).")
            }
            let target = WalavideoAPI.keyframeValue(pointID, propertyKey: key, in: id)
            guard target.value(in: project) != nil else {
                throw EditFailure("Keyframe \(pointID) or animated field \(label) does not exist on object \(id).")
            }
            return setting(target, number, String(number))
        }
        guard object.animationTimeline?.properties[key] == nil else {
            throw EditFailure("Field \(label) is animated; pass pointID or use stopAnimation.")
        }
        if key == GraphFieldKey.subtitle, let value = field.text {
            guard object.kind == .audio || object.kind == .video else {
                throw EditFailure("Only audio and video objects support subtitle.")
            }
            return setting(WalavideoAPI.subtitle(in: id), value, String(value.prefix(600)).debugDescription)
        }
        if key == GraphFieldKey.textContent, let value = field.text, object.text != nil {
            let target = WalavideoAPI.objectTextContent(id) { profile, oldContent, newContent, range, replacement in
                TextContextualBreakAnalyzer.updating(profile, oldContent: oldContent, newContent: newContent,
                                                    replacing: range, with: replacement)
            }
            return setting(target, value, String(value.prefix(600)).debugDescription)
        }

        switch (key, field.text, field.enabled) {
        case ("soundEffect.prompt", let value?, _):
            guard object.soundEffect != nil else { throw EditFailure("Object \(id) does not have soundEffect settings.") }
            let target = WalavideoAPI.objectSoundEffectPrompt(id)
            return setting(target, value, String(value.prefix(600)).debugDescription)
        case ("blendMode", let name?, _):
            guard object.hasSourceBlendMode, let value = BlendMode(rawValue: name) else {
                throw EditFailure("Invalid field or value for \(label).")
            }
            return setting(WalavideoAPI.objectBlendMode(id), value, name)
        case ("shape.kind", let name?, _):
            guard let kind = ShapeKind(rawValue: name), let owner else {
                throw EditFailure("Invalid field or value for \(label).")
            }
            let address = effectID.map { ShapeEditAddress.effect(objectID: id, effectID: $0) } ?? .object(id)
            guard address.target.value(in: project) != nil else {
                throw EditFailure("Target shape does not exist for \(label).")
            }
            let size = owner.pixelSize
            let target = address.target.field(get: { $0.kind }, set: { $0.setKind($1, canvasSize: size) })
            return setting(target, kind, name)
        case ("shape.sizeSpec", let name?, _):
            guard let value = SizeSpec(rawValue: name) else {
                throw EditFailure("Invalid field or value for \(label).")
            }
            let address = effectID.map { ShapeEditAddress.effect(objectID: id, effectID: $0) } ?? .object(id)
            guard let shape = address.target.value(in: project), shape.kind.hasEditableSize else {
                throw EditFailure("Invalid field or value for \(label).")
            }
            let target = address.target.field(get: { $0.kind.hasEditableSize ? $0.sizeSpec : nil }, set: { $0.sizeSpec = $1 })
            return setting(target, value, name)
        case ("tailMode", let name?, _):
            guard let mode = MediaTailMode(rawValue: name),
                  [.audio, .video, .spaceReference].contains(object.kind) else {
                throw EditFailure("Invalid field or value for \(label).")
            }
            let target = object.kind == .spaceReference
                ? WalavideoAPI.objectSpaceTailMode(id) : WalavideoAPI.objectMediaTailMode(id)
            return setting(target, mode, name)
        case ("isMuted", _, let value?):
            guard object.kind == .audio || object.kind == .video else {
                throw EditFailure("Only audio and video objects support isMuted.")
            }
            return setting(WalavideoAPI.objectMediaMuted(id), value, String(value))
        case ("screenCopy.preservesAlpha", _, let value?):
            guard object.screenCopy != nil else { throw EditFailure("Object \(id) does not have screenCopy settings.") }
            let target = WalavideoAPI.objectScreenCopy(id).field(get: { $0?.preservesAlpha }, set: { $0?.preservesAlpha = $1 })
            return setting(target, value, String(value))
        case ("screenCopy.clearsSource", _, let value?):
            guard object.screenCopy != nil else { throw EditFailure("Object \(id) does not have screenCopy settings.") }
            let target = WalavideoAPI.objectScreenCopy(id).field(get: { $0?.clearsSource }, set: { $0?.clearsSource = $1 })
            return setting(target, value, String(value))
        case ("participatesInGroupControl", _, let value?):
            return setting(WalavideoAPI.objectGroupControlParticipation(id), value, String(value))
        case ("groupControl.composites", _, let value?):
            guard object.groupControl != nil else { throw EditFailure("Object \(id) does not have groupControl settings.") }
            return setting(WalavideoAPI.groupControlComposites(id), value, String(value))
        case (groupControlLayerCountKey, _, _):
            guard object.groupControl != nil, let number = field.number, let count = UInt(exactly: number) else {
                throw EditFailure("Supply a whole number of 0 or more for \(label); 0 is every layer below.")
            }
            return setting(WalavideoAPI.groupControlLayerCount(id), count, String(count))
        case ("referencedSpaceID", let value?, _):
            guard let spaceID = UUID(uuidString: value), object.kind == .spaceReference,
                  let owner, project.canReferenceSpace(spaceID, from: owner.id) else {
                throw EditFailure("Use a valid non-cyclic referencedSpaceID UUID for a spaceReference object.")
            }
            return setting(WalavideoAPI.objectSpaceID(id), spaceID, value)
        case ("isHidden", _, let value?):
            return setting(WalavideoAPI.objectHidden(id), value, String(value))
        default:
            break
        }

        let target = WalavideoAPI.objectField(key, in: id)
        guard let previous = target.value(in: project) else {
            if let type = object.fieldValues[key]?.type {
                let expected = type == .color ? "#RRGGBB in text" : String(describing: type)
                throw EditFailure("Invalid field or value for \(label). Expected \(expected).")
            }
            throw EditFailure("Invalid field or value for \(label).")
        }
        let value: GraphValue?
        switch previous {
        case .number:
            value = field.number.flatMap { $0.isFinite ? .number($0) : nil }
        case .text:
            value = field.text.map(GraphValue.text)
        case .font:
            value = field.text.flatMap(fontReference(named:)).map(GraphValue.font)
        case .color(let content):
            value = field.text.flatMap(solidColor).map { color in
                var changed = content
                changed.kind = .solid
                changed.color = color
                return .color(changed)
            }
        case .media:
            throw EditFailure("Field \(label) is media; use chooseMedia.")
        case .table:
            throw EditFailure("Field \(label) is a table; link it from an output.")
        }
        guard let value else {
            let expected: String
            switch previous {
            case .color: expected = "#RRGGBB in text"
            case .number: expected = "finite number"
            case .text: expected = "text"
            case .font: expected = "\"system\" or installed PostScript font name in text"
            case .media: expected = "media"
            case .table: expected = "a link"
            }
            throw EditFailure("Invalid field or value for \(label). Expected \(expected).")
        }
        return setting(target, value, describe(value))
    }

    private static func objectProperties(_ object: Object) -> [String: String] {
        var general = ["isHidden": String(object.isHidden), "startFrame": String(object.startFrame),
                       "durationFrame": String(object.durationFrame)]
        if object.canParticipateInGroupControl {
            general["participatesInGroupControl"] = String(object.participatesInGroupControl)
        }
        if let media = object.media {
            general["sourceKind"] = media.kind.rawValue
        }
        if object.kind == .audio || object.kind == .video {
            general[GraphFieldKey.subtitle] = String(object.mediaParamsValue.subtitle.prefix(600)).debugDescription
        }
        if let spaceID = object.spaceID { general["referencedSpaceID"] = spaceID.uuidString }
        if let settings = object.soundEffect {
            general["soundEffect.prompt"] = String(settings.prompt.prefix(600)).debugDescription
        }
        if object.hasSourceBlendMode { general["blendMode"] = object.blendMode.rawValue }
        if let shape = object.shape {
            general["shape.kind"] = shape.kind.rawValue
            if shape.kind.hasEditableSize { general["shape.sizeSpec"] = shape.sizeSpec.rawValue }
        }
        if let settings = object.screenCopy {
            general["screenCopy.preservesAlpha"] = String(settings.preservesAlpha)
            general["screenCopy.clearsSource"] = String(settings.clearsSource)
        }
        if let settings = object.groupControl {
            general[groupControlLayerCountKey] = String(settings.layerCount)
            general["groupControl.composites"] = String(settings.compositesTargets)
        }
        switch object.kind {
        case .audio, .video, .soundEffect:
            general["sourceOffsetSeconds"] = String(object.mediaParamsValue.sourceOffsetSeconds)
            general["tailMode"] = object.mediaParamsValue.tailMode.rawValue
            general["isMuted"] = String(object.mediaParamsValue.isMuted)
        case .spaceReference:
            general["sourceOffsetSeconds"] = String(object.spacePlayback?.sourceOffsetSeconds ?? 0)
            general["tailMode"] = (object.spacePlayback?.tailMode ?? .holdLastFrame).rawValue
        default:
            break
        }
        return general
    }

    private static func read(_ request: Request, object: Object, effectID: UUID?, in model: EditorModel) throws -> String {
        if let point = request.pointID, UUID(uuidString: point) == nil {
            throw EditFailure("Supply a valid keyframe UUID in pointID.")
        }
        let scopedEffects = object.effectScopes.compactMap { scope -> (scope: EffectScope, effects: [ObjectEffect])? in
            let effects = object[effects: scope]
            let selected = effectID.map { id in effects.filter { $0.id == id } } ?? effects
            return selected.isEmpty ? nil : (scope, selected)
        }
        guard effectID == nil || !scopedEffects.isEmpty else {
            throw EditFailure("Supply an existing effectID on object \(object.id).")
        }
        let selectedEffects = scopedEffects.flatMap(\.effects)
        let objectValues = WalavideoAPI.fields(of: object)
        let numericDefinitions = WalavideoAPI.numberDefinitions(of: object)
        let values = effectID.map { id in
            objectValues.filter { $0.key.hasPrefix(EffectAnimationKey.prefix(id)) }
        } ?? objectValues
        let editableValues = Dictionary(uniqueKeysWithValues: selectedEffects.flatMap { effect in
            effect.editableFields.map { (EffectAnimationKey.prefix(effect.id) + $0.key, $0.value) }
        })
        let imageInputs = Dictionary(uniqueKeysWithValues: selectedEffects.compactMap { effect in
            effect.video?.timedImageInput.map { (EffectAnimationKey.prefix(effect.id) + "input", $0) }
        })
        let variantValues = Dictionary(uniqueKeysWithValues: selectedEffects.flatMap { effect in
            WalavideoAPI.effectVariantDefinitions(effect.typeID).compactMap { definition in
                definition.value(in: effect).map { (EffectAnimationKey.prefix(effect.id) + definition.key, $0) }
            }
        })
        let compoundGroups = WalavideoAPI.compoundEditGroups(of: object)
            .filter { group in effectID.map { group.ownerKey.hasPrefix(EffectAnimationKey.prefix($0)) } ?? true }
        let compoundFields = Dictionary(uniqueKeysWithValues: compoundGroups.flatMap(\.fields).map { ($0.key, $0) })
        func describeEffect(_ effect: ObjectEffect) -> String {
            let sources = audioSourceSeparation(objectID: object.id, effectID: effect.id).value(in: model.project)?
                .sources.map { "\($0.id) \($0.description.debugDescription)" }.joined(separator: ", ") ?? ""
            let shape = ShapeEditAddress.effect(objectID: object.id, effectID: effect.id).shape(in: object)
            let editable = effect.editableFields
            let definitions = effectCreationDefinition(effect.typeID)?.fields ?? []
            let editableDetails = editable.keys.sorted().compactMap { key in
                editable[key].map { value in
                    let definition = definitions.first { $0.key == key }
                    let choices = effect.editableChoiceOptions[key].map { options in
                        " [" + options.map { option in definition?.choiceNames[option].map { "\(option) (\($0))" } ?? option }.joined(separator: ", ") + "]"
                    } ?? ""
                    let name = definition?.name.map { " (\($0))" } ?? ""
                    return "\n\(key)\(name)=\(describeEffectField(value))\(choices)"
                }
            }.joined()
            let effectDetails: String
            if case let .vectorFieldWarp(settings)? = effect.video?.settings {
                effectDetails = settings.points.enumerated().map { index, point in
                    "\nVector point \(index + 1) \(point.id) x=\(point.x) y=\(point.y) radius=\(point.radius) rotation=\(point.rotation) radial=\(point.radial)"
                }.joined()
            } else if case let .meshWarp(settings)? = effect.video?.settings {
                effectDetails = "\nMesh columns=\(settings.columns) rows=\(settings.rows)" + settings.points.enumerated().map {
                    "\nMesh point \($0.offset + 1) existingIndex=\($0.offset) \($0.element.id) x=\($0.element.x) y=\($0.element.y)"
                }.joined()
            } else { effectDetails = "" }
            return "\(effect.id) \(effect.typeID.rawValue) \(effect.displayName) isEnabled=\(effect.isEnabled) \(sources)" +
                pathPoints(shape) + editableDetails + effectDetails
        }
        let general = effectID == nil ? objectProperties(object) : [:]
        let visibleCompoundKeys = compoundFields.values.filter { $0.value != nil || !$0.choices.isEmpty }.map(\.key)
        let keys = request.key.map { [$0] } ?? Set(general.keys).union(values.keys).union(editableValues.keys).union(imageInputs.keys)
            .union(variantValues.keys).union(visibleCompoundKeys).sorted()
        let fields = keys.compactMap { key -> String? in
            if request.pointID == nil, let value = general[key] { return "\(key) = \(value)" }
            if request.pointID == nil, let value = editableValues[key] { return "\(key) = \(describeEffectField(value))" }
            if request.pointID == nil, let input = imageInputs[key] {
                return "\(key) = \(describe(.imageInput(input.source, input.playback)))"
            }
            if request.pointID == nil, let variant = variantValues[key] {
                let fields = variant.keys.sorted().compactMap { key in variant[key].map { "\(key)=\(describe($0))" } }
                return "\(key) = {\(fields.joined(separator: ", "))}"
            }
            if request.pointID == nil, let definition = compoundFields[key] {
                let points = object.animationTimeline?.properties[key]?.values.map { "\($0.keyframeID)=\($0.value)" } ?? []
                let animation = points.isEmpty ? "" : " (keyframes: \(points.joined(separator: ", ")))"
                let connected = WalavideoAPI.fieldIsDriven(key, in: object.id, project: model.project)
                return describe(definition, includingChoices: request.key != nil) + animation + (connected ? " (connected)" : "")
            }
            guard let value = values[key] else { return nil }
            let track = object.animationTimeline?.properties[key]
            if let point = request.pointID {
                guard let id = UUID(uuidString: point), let stored = track?.storedValue(for: id) else { return nil }
                return "\(key) [\(id)] = \(stored.value)"
            }
            let points = track?.values.map { "\($0.keyframeID)=\($0.value)" } ?? []
            let connected = WalavideoAPI.fieldIsDriven(key, in: object.id, project: model.project)
            let animation = points.isEmpty ? "" : " (keyframes: \(points.joined(separator: ", ")))"
            let presentation = numericDefinitions[key]?.presentation.map {
                " (\($0.name)) [number presentation" + ($0.unit.isEmpty ? "" : ", unit=\($0.unit)") + "]"
            } ?? ""
            let bounds = numericDefinitions[key].map(describeBounds) ?? ""
            return "\(key) = \(describe(value))\(animation)\(bounds)\(presentation)\(connected ? " (connected)" : "")"
        }
        if request.key != nil {
            guard let value = fields.first else {
                throw EditFailure("Field \(request.key ?? "") was not found on object \(object.id).")
            }
            return value
        }
        let effects = scopedEffects.flatMap { scope, effects in
            ["Effects (\(scope), in evaluation order):"] + effects.map(describeEffect)
        }
        let points = object.animationTimeline?.keyframes.map { "Point \($0.id) local frame=\($0.frame)" } ?? []
        let catalog = effectID == nil
            ? ["Applicable effect types: " + effectDefinitions.filter { $0.groupID.supports(object, in: .image) }
                .map(\.typeID.rawValue).joined(separator: ", ") + pathPoints(object.shape)] : []
        return (effects + catalog + points + fields).joined(separator: "\n")
    }

    private static func pathPoints(_ shape: ShapeSpec?) -> String {
        guard let shape, shape.kind == .path else { return "" }
        return shape.subpaths.flatMap(\.anchors).map { "\nPath point \($0.id) x=\($0.x) y=\($0.y)" }.joined()
    }

    /// Adding a magic layer or a voice layer needs a color; nothing fills it in for Insight.
    private static func requiredColor(_ request: Request) throws -> OKLCHColor {
        guard let text = request.fields?.last(where: { $0.key == "color" })?.text, let color = solidColor(text) else {
            throw EditFailure("Supply the field color as a six-digit #RRGGBB value.")
        }
        return color
    }

    private static func mediaColor(_ input: Request.MediaColorEdit, media: [UUID: MediaRef], label: String)
        throws(EditFailure) -> ColorContent {
        guard let id = UUID(uuidString: input.attachmentID), let ref = media[id],
              [.image, .vectorImage, .video].contains(ref.kind), let color = solidColor(input.color),
              input.centerX.isFinite, input.centerY.isFinite, input.zoom.isFinite, input.zoom > 0,
              input.rotationDegrees.isFinite, (-45...45).contains(input.rotationDegrees),
              (0...3).contains(input.quarterTurns), input.speedPercent.isFinite,
              let repetition = MediaRepetition(rawValue: input.repetition) else {
            throw EditFailure("\(label): supply an approved file and valid media color settings.")
        }
        let crop = MediaCrop(centerX: input.centerX, centerY: input.centerY, zoom: input.zoom,
            rotationDegrees: input.rotationDegrees, quarterTurns: input.quarterTurns,
            flipsHorizontally: input.flipsHorizontally, flipsVertically: input.flipsVertically,
            extensionMethod: input.extendsEdges ? .edges : nil)
        return ColorContent(kind: .media, color: color,
            media: .init(media: ref, crop: crop, repetition: repetition, speedPercent: input.speedPercent))
    }

    /// "system" or an installed PostScript font name.
    private static func fontReference(named name: String) -> TextFontReference? {
        if name == "system" { return .system }
        let font = CTFontCreateWithName(name as CFString, 0, nil)
        guard CTFontCopyPostScriptName(font) as String == name else { return nil }
        return .postScriptName(name)
    }

    /// The value a request field gives a calculation input of `type`. Colours, fonts and files go through the
    /// parsing and the approved files that every other field edit uses. Nil when the field does not fit.
    private static func calculationInputValue(_ field: Request.FieldEdit, type: GraphValueType, current: GraphValue?,
                                       media: [UUID: MediaRef]) throws -> GraphValue? {
        switch type {
        case .number: return field.number.flatMap { $0.isFinite ? .number($0) : nil }
        case .text: return field.text.map(GraphValue.text)
        case .table: return field.table.map(GraphValue.table)
        case .font: return field.text.flatMap(fontReference(named:)).map(GraphValue.font)
        case .color:
            if let supplied = field.mediaColor {
                return .color(try mediaColor(supplied, media: media, label: field.key ?? "color"))
            }
            guard let color = field.text.flatMap(solidColor) else { return nil }
            var content = ColorContent.solid(color)
            if case let .color(existing)? = current { content = existing }
            content.kind = .solid
            content.color = color
            return .color(content)
        case .media:
            // The file is the one the field names, among the approved ones; none is chosen for the caller.
            guard let id = field.attachmentID.flatMap(UUID.init(uuidString:)), let ref = media[id],
                  [.image, .vectorImage, .video].contains(ref.kind) else { return nil }
            return .media(ref)
        }
    }

    /// Sets a calculation's configuration by name, then its inputs that no link feeds. A branch is set by comparison,
    /// compares (the type of the first compared input) and gives (the type of its two results).
    private static func applyCalculationFields(_ fields: [Request.FieldEdit], to calculation: inout GraphCalculation, in space: Space,
                                        media: [UUID: MediaRef]) throws {
        var comparison: GraphComparison?, compared: GraphValueType?, output: GraphValueType?
        var inputs: [Request.FieldEdit] = []
        for field in fields {
            switch field.key {
            case "comparison":
                guard let value = field.text.flatMap(GraphComparison.init(rawValue:)) else {
                    throw EditFailure("Choose comparison from \(GraphComparison.allCases.map(\.rawValue).joined(separator: ", ")).")
                }
                comparison = value
            case "compares", "gives":
                guard let value = field.text.flatMap(GraphValueType.init(catalogName:)) else {
                    throw EditFailure("Choose \(field.key ?? "") from \(GraphValueType.allCases.map(\.catalogName).joined(separator: ", ")).")
                }
                if field.key == "compares" { compared = value } else { output = value }
            default: inputs.append(field)
            }
        }
        if comparison != nil || compared != nil || output != nil {
            guard case let .branch(oldComparison, oldCompared, oldOutput) = calculation.kind else {
                throw EditFailure("Only a branch object has comparison, compares and gives.")
            }
            let kind = GraphCalculationKind.branch(comparison ?? oldComparison, compares: compared ?? oldCompared, gives: output ?? oldOutput)
            guard kind.isValid else {
                throw EditFailure("That comparison cannot take that type of first input. " + GraphComparison.allCases.map {
                    "\($0.rawValue): \($0.comparableTypes.map(\.catalogName).joined(separator: ", "))"
                }.joined(separator: "; ") + ".")
            }
            calculation.setKind(kind)
        }
        for field in inputs {
            guard let key = field.key, let type = calculation.kind.inputTypes[key],
                  space.graph.source(of: .init(owner: calculation.id, key: key)) == nil,
                  let value = try calculationInputValue(field, type: type, current: calculation.inputs[key], media: media) else {
                throw EditFailure("Invalid, connected, or unsupported calculation input field \(field.key ?? "<missing>").")
            }
            calculation.inputs[key] = value
        }
    }

    private static func solidColor(_ value: String) -> OKLCHColor? {
        guard value.first == "#", value.count == 7, let rgb = UInt32(value.dropFirst(), radix: 16) else { return nil }
        return OKLCHConversion.oklch(fromDisplayRGB: DisplayRGB(
            red: Double((rgb >> 16) & 255) / 255,
            green: Double((rgb >> 8) & 255) / 255,
            blue: Double(rgb & 255) / 255
        ))
    }

    private static func describe(_ value: GraphValue) -> String {
        switch value {
        case .number(let number): String(number)
        case .text(let text): String(text.prefix(600)).debugDescription
        case .font(let font): font.storedName ?? "system"
        case .color(let color):
            describe(color)
        case .media: "media"
        case .table(let rows): describeTable(rows)
        }
    }

    /// A table as a JSON array of rows, each an array of its cells, in order and untruncated: every comma,
    /// quote and escape inside a cell belongs to the cell, as `JSONEncoder` writes it.
    private static func describeTable(_ rows: [[String]]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        do { return String(decoding: try encoder.encode(rows), as: UTF8.self) }
        catch { preconditionFailure("Rows of texts are always encodable: \(error)") }
    }

    private static func describe(_ field: WalavideoAPI.EditFieldDefinition, includingChoices: Bool) -> String {
        let value = field.value.map { describe($0) } ?? "<unset>"
        let bounds = [field.minimum.map { "min=\($0)" }, field.maximum.map { "max=\($0)" },
                      field.unit.map { "unit=\($0)" }].compactMap { $0 }
        let suffix = bounds.isEmpty ? "" : " [\(bounds.joined(separator: ", "))]"
        let choices: String
        if includingChoices && !field.choices.isEmpty {
            choices = " choices=[" + describeChoices(field.choices) + "]"
        } else {
            choices = ""
        }
        let presentation = field.allowsNumericPresentation ? " [number presentation]" : ""
        let details = includingChoices ? field.details.map { " — \($0)" } ?? "" : ""
        return "\(field.key) (\(field.name)): \(field.type) = \(value)\(suffix)\(presentation)\(choices)\(details)"
    }

    private static func describeChoices(_ choices: [WalavideoAPI.EditChoice], relativeTo prefix: String? = nil) -> String {
        Dictionary(grouping: choices, by: \.requiredFields).map { required, options in
            let names = options.map { "\($0.value) (\($0.name))" }.sorted().joined(separator: ", ")
            let keys = required.map { item in
                prefix.flatMap { item.hasPrefix($0) ? String(item.dropFirst($0.count)) : nil } ?? item
            }
            return names + (keys.isEmpty ? "" : " requires if absent: " + keys.joined(separator: ", "))
        }.sorted().joined(separator: "; ")
    }

    private static func describeBounds(_ definition: AnimatedNumberDefinition) -> String {
        let storage = [definition.storageMinimum.map { "min=\($0)" },
                       definition.storageMaximum.map { "max=\($0)" }].compactMap { $0 }
        let evaluation = [definition.evaluationMinimum.map { "evaluatedMin=\($0)" },
                          definition.evaluationMaximum.map { "evaluatedMax=\($0)" }].compactMap { $0 }
        let unit = definition.presentation == nil ? definition.unit.map { "unit=\($0)" } : nil
        let limits = storage + evaluation + [unit].compactMap { $0 }
        return limits.isEmpty ? "" : " [\(limits.joined(separator: ", "))]"
    }

    private static func describe(_ value: WalavideoAPI.EditFieldValue) -> String {
        switch value {
        case .number(let number): String(number)
        case .text(let text): text.debugDescription
        case .boolean(let value): String(value)
        case .curve(let curve):
            "[" + curve.points.map { point in
                func handle(_ coordinate: MotionCoordinate?) -> String {
                    coordinate.map { "[\($0.x),\($0.y)]" } ?? "null"
                }
                return "{id:\(point.id),x:\(point.anchor.x),y:\(point.anchor.y),incoming:\(handle(point.incomingHandle)),outgoing:\(handle(point.outgoingHandle)),mode:\(point.handleMode.rawValue)}"
            }.joined(separator: ", ") + "]"
        case .color(let content): describe(content)
        case .shape(let shape): "shape \(shape.kind.rawValue)"
        case .layers(let ids): "[" + ids.map(\.uuidString).joined(separator: ", ") + "]"
        case .imageInput(let source, _):
            switch source {
            case .image: "image input (image)"
            case let .space(id): "image input (space: \(id?.uuidString ?? "none"))"
            }
        }
    }

    private static func describeEffectField(_ value: WalavideoAPI.EditFieldValue) -> String {
        if case let .text(value) = value { return value }
        return describe(value)
    }

    private static func describe(_ content: ColorContent) -> String {
        var values = ["\(content.kind) \(describe(content.color))"]
        if content.kind == .material {
            let material = content.material
            values.append("material=\(material.preset.rawValue)")
            let numbers = material.preset.parameters.map { "\($0.rawValue)=\($0.value(in: material))" }
            values.append(contentsOf: numbers)
            values.append("paint=\(content.paint.kind.rawValue)")
        }
        if content.paint.kind == .gradient {
            let gradient = content.gradient
            values.append("gradient.shape=\(gradient.shape.rawValue)")
            values.append("gradient.centerX=\(gradient.centerX) centerY=\(gradient.centerY) angle=\(gradient.angleDegrees)")
            values.append("gradient.width=\(gradient.width) height=\(gradient.height) unit=\(gradient.unit.rawValue)")
            values.append("gradient.repetition=\(gradient.repetition.rawValue) colorSpace=\(gradient.colorSpace.rawValue) curve=\(gradient.colorCurve.kind.rawValue)")
            values.append("gradient.stops=[" + gradient.stops.map {
                "\($0.id) position=\($0.positionPercent) color=\(describe($0.color))"
            }.joined(separator: "; ") + "]")
        }
        return values.joined(separator: " ")
    }

    private static func describe(_ color: OKLCHColor) -> String {
        "OKLCH(\(color.lightness), \(color.chroma), \(color.hue), \(color.alpha))"
    }

}
