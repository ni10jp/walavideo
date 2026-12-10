import CoreGraphics
import Foundation

/// The type of a connection point: a number, a text, a font, a colour, a colour's image or video,
/// or a table of texts.
public enum GraphValueType: Hashable, Codable, Sendable, CaseIterable {
    case number
    case font
    case color
    case text
    case media
    case table

    /// The name a request gives the type.
    public var catalogName: String { String(describing: self) }

    public init?(catalogName: String) {
        guard let type = Self.allCases.first(where: { $0.catalogName == catalogName }) else { return nil }
        self = type
    }

    /// The value an input of this type holds until it is set.
    var startingValue: GraphValue {
        switch self {
        case .number: .number(0)
        case .font: .font(.system)
        case .color: .color(.solid(.white))
        case .text: .text("")
        case .media: .media(nil)
        case .table: .table([])
        }
    }
}

/// A value a link carries between fields.
public enum GraphValue: Hashable, Codable, Sendable {
    case number(Double)
    case font(TextFontReference)
    case color(ColorContent)
    case text(String)
    /// The image or video of a colour part; nil while none is chosen.
    case media(MediaRef?)
    /// Rows from the top, each listing its cells from the first column. Every cell is a text, so no cell
    /// needs quoting or splitting.
    case table([[String]])

    public var type: GraphValueType {
        switch self {
        case .number: .number
        case .font: .font
        case .color: .color
        case .text: .text
        case .media: .media
        case .table: .table
        }
    }

    /// Whether a field or an input can hold the value: numbers are finite and a colour can be edited.
    var isValid: Bool {
        switch self {
        case let .number(number): number.isFinite
        case let .color(content): content.isValidForEditing
        case .font, .text, .media, .table: true
        }
    }

    var mediaReferences: [MediaRef] {
        switch self {
        case let .color(content): content.mediaReferences
        case let .media(reference): reference.map { [$0] } ?? []
        case .number, .font, .text, .table: []
        }
    }

    mutating func mutateMediaReferences(_ body: (inout MediaRef) throws -> Void) rethrows {
        switch self {
        case var .color(content):
            try content.mutateMediaReferences(body)
            self = .color(content)
        case .media(var reference?):
            try body(&reference)
            self = .media(reference)
        case .number, .font, .text, .table, .media(nil): break
        }
    }
}

/// Connection point names that are not keyframe keys.
public enum GraphFieldKey {
    public static let spaceBackgroundOpacity = "space.backgroundOpacity"
    /// The voice layers speaking at the time of the reader, a table of the space: one row each, its name in
    /// the only column.
    public static let spaceSpeakers = "space.speakers"
    public static let layerVolume = "volumePercent"
    public static let layerOpacity = "opacityPercent"
    /// The whole body of a text object.
    public static let textContent = "text.content"
    /// The subtitle of an audio or video object, as written.
    public static let subtitle = "media.subtitle"
    public static let variableValue = "variable.value"
    public static let objectName = "name"
    public static let objectMemo = "memo"
    public static let objectBoundaryCornerRadius = "object.boundary.input.cornerRadius"

    /// An afterimage's count, a number with no keyframe track.
    public static func afterimageCount(_ effectID: UUID) -> String { EffectAnimationKey.prefix(effectID) + "count" }
    public static func vectorFieldWarpIterations(_ effectID: UUID) -> String {
        EffectAnimationKey.prefix(effectID) + "vectorFieldWarp.iterations"
    }

    public static func textSpanFont(_ spanID: UUID) -> String { TextAnimationKey.prefix(spanID) + "font" }
    public static func textCharacterGroupFont(_ groupID: UUID) -> String {
        "text.characterGroup.\(groupID.uuidString).font"
    }
}

/// Reads every field into `values`, or writes the single field named `key`.
struct GraphFieldAccess {
    private(set) var values: [String: GraphValue] = [:]
    private let writeKey: String?
    private let writeValue: GraphValue?
    private(set) var assigned = false

    static func reading() -> Self { Self(writeKey: nil, writeValue: nil) }
    static func writing(_ value: GraphValue, to key: String) -> Self { Self(writeKey: key, writeValue: value) }

    private init(writeKey: String?, writeValue: GraphValue?) {
        self.writeKey = writeKey
        self.writeValue = writeValue
    }

    @discardableResult
    private mutating func access(_ key: String, current: GraphValue, write: (GraphValue) -> Bool) -> Bool {
        if let writeKey {
            if key == writeKey, let writeValue, writeValue.type == current.type, write(writeValue) {
                assigned = true
                return true
            }
        } else {
            values[key] = current
        }
        return false
    }

    mutating func value(_ value: inout GraphValue, _ key: String) {
        access(key, current: value) { value = $0; return true }
    }

    mutating func font(_ font: inout TextFontReference, _ key: String) {
        access(key, current: .font(font)) { value in
            guard case let .font(newValue) = value else { return false }
            font = newValue
            return true
        }
    }

    mutating func nonnegativeNumber(_ value: inout Double, _ key: String) {
        access(key, current: .number(value)) { field in
            guard case let .number(number) = field else { return false }
            value = max(0, number)
            return true
        }
    }

    mutating func integer<Root>(_ root: inout Root, _ key: String, _ path: WritableKeyPath<Root, Int>) {
        access(key, current: .number(Double(root[keyPath: path]))) { value in
            guard case let .number(number) = value, let integer = Int(exactly: number.rounded()) else { return false }
            root[keyPath: path] = integer
            return true
        }
    }

    mutating func color(_ content: inout ColorContent, _ key: String) {
        access(key, current: .color(content)) { value in
            guard case let .color(newContent) = value else { return false }
            content = newContent
            return true
        }
    }

    @discardableResult
    mutating func media(_ media: inout MediaRef?, _ key: String, allowedKinds: Set<MediaKind>) -> Bool {
        access(key, current: .media(media)) { value in
            guard case let .media(newValue) = value,
                  newValue.map({ allowedKinds.contains($0.kind) }) ?? true else { return false }
            media = newValue
            return true
        }
    }

    mutating func plainText(_ text: inout String, _ key: String) {
        access(key, current: .text(text)) { value in
            guard case let .text(newValue) = value else { return false }
            text = newValue
            return true
        }
    }

    mutating func text(_ text: inout TextSpec, _ key: String) {
        access(key, current: .text(text.content)) { value in
            guard case let .text(content) = value else { return false }
            text.replaceWholeContent(content)
            return true
        }
    }
}

extension TextSpec {
    /// A linked body replaces the whole text; one format, the first range's, covers it.
    public mutating func replaceWholeContent(_ newContent: String) {
        let style = spans.first?.style ?? typingStyle
        content = newContent
        contextualBreakProfile = nil
        spans = [TextSpan(id: spans.first?.id ?? UUID(), range: fullRange, style: style)]
        partCustomizations.removeAll()
    }
}

public extension Object {
    internal var graphIntegerValues: [String: Int] {
        Dictionary(uniqueKeysWithValues: videoEffects.compactMap { effect in
            guard case let .afterimage(settings) = effect.settings else { return nil }
            return (GraphFieldKey.afterimageCount(effect.id), settings.count)
        })
    }

    /// The stored values exposed through the shared edit targets.
    var fieldValues: [String: GraphValue] {
        var copy = self
        var access = GraphFieldAccess.reading()
        copy.visitGraphFields(&access)
        var values = animationFallbackValues.mapValues(GraphValue.number).merging(access.values) { current, _ in current }
        values[GraphFieldKey.objectName] = .text(name)
        values[GraphFieldKey.objectMemo] = .text(memo)
        return values
    }

    /// Fields available to links. Colour parts are connected as a whole, with only these
    /// individual values exposed in addition to the full colour and the media.
    var graphValues: [String: GraphValue] {
        let parts = colorParts.map { $0.target }
        let colorPaths = Set(parts.map { $0.rawValue[...] })
        let ownNumbers = Set(parts.flatMap {
            [$0.alphaPropertyKey, $0.gradientCenterX, $0.gradientCenterY, $0.gradientAngle]
        })
        return fieldValues.filter { key, value in
            guard value.type == .number, !colorPaths.isEmpty, !ownNumbers.contains(key) else { return true }
            var path = key[...]
            while let separator = path.lastIndex(of: ".") {
                path = path[..<separator]
                if colorPaths.contains(path) { return false }
            }
            return true
        }
    }

    /// Value fields with their types. Every field both receives and gives its value.
    var graphTypes: [String: GraphValueType] {
        var types = graphValues.mapValues(\.type)
        if supportsDrawing {
            for component in ObjectBoundaryComponent.allCases { types[component.rawValue] = .number }
        }
        return types
    }

    /// A variable made from one of this object's fields, over the same time, with the field's own value
    /// and its keyframes. Nil when the object has no such value field.
    static func variable(from source: Object, field key: String, name: String) -> Object? {
        var variable = Object(kind: .variable, name: name, startFrame: source.startFrame, durationFrame: source.durationFrame)
        guard variable.takeVariableValue(from: source, field: key) else { return nil }
        return variable
    }

    /// An empty variable takes the type and value of the first field linked to it: the field's own
    /// value and its keyframes, at the same times of the space. Outside the field object's time the
    /// keyframes hold their ends, as every value does. Returns false when there is no such field.
    @discardableResult
    mutating func takeVariableValue(from source: Object, field key: String) -> Bool {
        guard kind == .variable, let value = source.graphValues[key] else { return false }
        variableValue = value
        animationTimeline = nil
        // A field's track is its own key, or for a colour the keys under it.
        let renamed = { (old: String) in GraphFieldKey.variableValue + old.dropFirst(key.count) }
        let owned = { (old: String) in old == key || old.hasPrefix(key + ".") }
        guard let timeline = source.animationTimeline, timeline.properties.keys.contains(where: owned) else { return true }
        let field = ObjectAnimationTimeline(keyframes: timeline.keyframes,
            properties: timeline.properties.filter { owned($0.key) },
            colorModels: timeline.colorModels.filter { owned($0.key) })
            .viewed(from: startFrame - source.startFrame, duration: durationFrame, ownDuration: source.durationFrame)
        animationTimeline = ObjectAnimationTimeline(keyframes: field.keyframes,
            properties: Dictionary(uniqueKeysWithValues: field.properties.map { (renamed($0.key), $0.value) }),
            colorModels: Dictionary(uniqueKeysWithValues: field.colorModels.map { (renamed($0.key), $0.value) }))
        return true
    }

    /// Writes one value field. Returns false when this object has no such field.
    @discardableResult
    mutating func setGraphValue(_ value: GraphValue, for key: String) -> Bool {
        guard value.isValid else { return false }
        if case let .number(number) = value, setAnimationStaticValue(number, for: key) { return true }
        var access = GraphFieldAccess.writing(value, to: key)
        if let id = EffectAnimationKey.referencedEffectID(in: key) {
            updateEffectValues(id: id) { effect in
                guard var video = effect.video else { return }
                video.visitGraphFields(&access)
                effect = .video(video)
            }
        } else {
            visitGraphFields(&access)
        }
        return access.assigned
    }

    @discardableResult
    mutating func setFieldValue(_ value: GraphValue, for key: String) -> Bool {
        switch key {
        case GraphFieldKey.objectName:
            guard case .text(let text) = value else { return false }
            name = text
        case GraphFieldKey.objectMemo:
            guard case .text(let text) = value else { return false }
            memo = text
        default:
            return setGraphValue(value, for: key)
        }
        return true
    }

    /// The fields that have no keyframe track: colours as one value, text, fonts and the
    /// afterimage count.
    private mutating func visitGraphFields(_ access: inout GraphFieldAccess) {
        if supportsDrawing {
            var radius = boundaryCornerRadius ?? 0
            access.nonnegativeNumber(&radius, GraphFieldKey.objectBoundaryCornerRadius)
            if access.assigned { boundaryCornerRadius = radius }
        }
        if var value = variableValue {
            access.value(&value, GraphFieldKey.variableValue)
            variableValue = value
        }
        if case var .color(content) = variableValue {
            access.media(&content.media.media, AnimatedColorTarget(rawValue: GraphFieldKey.variableValue).mediaKey,
                         allowedKinds: [.image, .vectorImage, .video])
            variableValue = .color(content)
        }
        if var settings = mediaParams, kind == .audio || kind == .video {
            access.plainText(&settings.subtitle, GraphFieldKey.subtitle)
            mediaParams = settings
        }
        if var text {
            access.text(&text, GraphFieldKey.textContent)
            for index in text.spans.indices {
                let span = text.spans[index].id
                access.font(&text.spans[index].style.font, GraphFieldKey.textSpanFont(span))
            }
            for index in text.characterGroups.indices {
                let group = text.characterGroups[index].id
                access.font(&text.characterGroups[index].typography.font, GraphFieldKey.textCharacterGroupFont(group))
            }
            self.text = text
        }
        for scope in effectScopes {
            var list = self[effects: scope]
            for index in list.indices {
                guard case var .video(effect) = list[index] else { continue }
                effect.visitGraphFields(&access)
                list[index] = .video(effect)
            }
            self[effects: scope] = list
        }
    }
}

private extension VideoEffect {
    mutating func visitGraphFields(_ access: inout GraphFieldAccess) {
        if var content = settings.colorContent {
            let target = EffectAnimationKey.colorTarget(id)
            access.color(&content, target.rawValue)
            access.media(&content.media.media, target.mediaKey, allowedKinds: [.image, .vectorImage, .video])
            settings.colorContent = content
        }
        if var input = timedImageInput {
            var media: MediaRef?
            if case let .image(value) = input.source { media = value }
            if access.media(&media, EffectAnimationKey.prefix(id) + "input.media", allowedKinds: [.image, .vectorImage, .video]) {
                input.source = .image(media)
                timedImageInput = input
            }
        }
        switch settings {
        case var .afterimage(s):
            access.integer(&s, GraphFieldKey.afterimageCount(id), \.count)
            settings = .afterimage(s)
        case var .vectorFieldWarp(s):
            access.integer(&s, GraphFieldKey.vectorFieldWarpIterations(id), \.iterations)
            settings = .vectorFieldWarp(s)
        case .applyScale, .contourBoundary, .placement, .enclosure, .fill, .outline, .shadow, .shapeCutout, .displacementMap, .fold, .adhesion, .meshWarp, .contourMorph, .blur, .blendWithBackground, .position, .randomMove, .flip, .clipping,
             .lensBlur, .directionalBlur, .radialBlur, .mosaic, .noise, .colorAdjustment, .luminanceKey, .binarize, .chromaKey, .chromaticAberration, .pixelScale, .spillSuppression, .glow, .opacity:
            break
        }
    }
}
