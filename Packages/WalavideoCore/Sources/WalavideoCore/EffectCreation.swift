import CoreGraphics
import Foundation

public extension WalavideoAPI {
    struct EffectCreationField: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case number, staticNumber, boolean, text, space, curve, color, shape, imageInput, layers }
        public struct Condition: Codable, Equatable, Sendable {
            public let key: String
            public let values: [String]
            public init(key: String, value: String) { self.key = key; self.values = [value] }
            public init(key: String, values: [String]) { self.key = key; self.values = values }
        }
        public let key: String
        public let kind: Kind
        public let name: String?
        public let group: String?
        public let guidance: String?
        public let choices: [String]
        public let choiceNames: [String: String]
        public let isConstructionOnly: Bool
        public let requiredWhen: Condition?

        public init(key: String, kind: Kind, name: String? = nil, group: String? = nil, guidance: String? = nil, choices: [String] = [],
                    choiceNames: [String: String] = [:], isConstructionOnly: Bool = false,
                    requiredWhen: Condition? = nil) {
            self.key = key
            self.kind = kind
            self.name = name
            self.group = group
            self.guidance = guidance
            self.choices = choices
            self.choiceNames = choiceNames
            self.isConstructionOnly = isConstructionOnly
            self.requiredWhen = requiredWhen
        }

        /// A choice is compared by its value, a switch by `true` or `false`.
        public func isRequired(in values: [String: EditFieldValue]) -> Bool {
            guard let requiredWhen else { return true }
            switch values[requiredWhen.key] {
            case let .text(value)?: return requiredWhen.values.contains(value)
            case let .boolean(value)?: return requiredWhen.values.contains(String(value))
            default: return false
            }
        }
    }

    struct EffectCreationDefinition {
        /// Whether the effect is on belongs to the effect, not to its fields; every creation supplies it under this key.
        public static let enabledKey = "isEnabled"
        public let fields: [EffectCreationField]
        private let construct: ([String: EditFieldValue]) -> ObjectEffect?

        init(_ fields: [EffectCreationField], construct: @escaping ([String: EditFieldValue]) -> ObjectEffect?) {
            self.fields = fields
            self.construct = construct
        }

        func makeEffect(from values: [String: EditFieldValue]) -> ObjectEffect? {
            guard case .boolean? = values[Self.enabledKey],
                  Set(values.keys).subtracting([Self.enabledKey]).isSubset(of: Set(fields.map(\.key))),
                  fields.allSatisfy({ field in
                      field.isRequired(in: values) == (values[field.key] != nil)
                  }) else { return nil }
            return construct(values)
        }
    }

    /// A structured field whose related values are replaced as one edit.
    struct EffectVariantDefinition {
        public let key: String
        public let fields: [EffectCreationField]
        private let readValue: (ObjectEffect) -> [String: EditFieldValue]?
        private let writeValue: (inout ObjectEffect, [String: EditFieldValue]) -> Bool
        private let selectValue: (ObjectEffect, String, EditFieldValue?) -> [String: EditFieldValue]?

        init(key: String, fields: [EffectCreationField],
             read: @escaping (ObjectEffect) -> [String: EditFieldValue]?,
             write: @escaping (inout ObjectEffect, [String: EditFieldValue]) -> Bool,
             select: @escaping (ObjectEffect, String, EditFieldValue?) -> [String: EditFieldValue]?) {
            self.key = key
            self.fields = fields
            self.readValue = read
            self.writeValue = write
            self.selectValue = select
        }

        public func value(in effect: ObjectEffect) -> [String: EditFieldValue]? { readValue(effect) }
        public func selection(_ choice: String, input: EditFieldValue?, in effect: ObjectEffect) -> [String: EditFieldValue]? {
            guard let values = selectValue(effect, choice, input), let updated = updating(effect, with: values) else { return nil }
            return value(in: updated)
        }
        public func updating(_ effect: ObjectEffect, with values: [String: EditFieldValue]) -> ObjectEffect? {
            guard Set(values.keys).isSubset(of: Set(fields.map(\.key))),
                  fields.allSatisfy({ $0.isRequired(in: values) == (values[$0.key] != nil) }) else { return nil }
            var result = effect
            return writeValue(&result, values) ? result : nil
        }
    }

    static func effectVariantDefinitions(_ typeID: EffectTypeID) -> [EffectVariantDefinition] {
        switch typeID {
        case .fold: [FoldEffectSettings.backDefinition]
        case .adhesion: [AdhesionEffectSettings.contactDefinition]
        default: []
        }
    }

    /// Metadata and construction use the same typed inputs; no default effect is created.
    static func effectCreationDefinition(_ typeID: EffectTypeID) -> EffectCreationDefinition? {
        let enabled = EffectEnabledInput()
        switch typeID {
        case .fold: return FoldEffectSettings.creationDefinition
        case .adhesion: return AdhesionEffectSettings.creationDefinition
        case .speed:
            let speed = EffectInput<Double>.number("speed")
            let pitch = EffectInput<Bool>.boolean("speed.preservesPitch")
            return .init([speed.field, pitch.field]) { values in
                guard let speed = speed.read(values), let enabled = enabled.read(values), let pitch = pitch.read(values) else { return nil }
                return .speed(SpeedEffect(isEnabled: enabled, speedPercent: speed, preservesPitch: pitch))
            }
        case .opacity:
            let opacity = EffectInput<Double>.number("opacity")
            return .init([opacity.field]) { values in
                guard let opacity = opacity.read(values), let enabled = enabled.read(values) else { return nil }
                return .video(.opacity(isEnabled: enabled, settings: .init(opacityPercent: opacity)))
            }
        case .blur:
            let radius = EffectInput<Double>.number("radius")
            let edges = EffectInput<Bool>.boolean("blur.extendsEdges")
            return .init([radius.field, edges.field]) { values in
                guard let radius = radius.read(values), let enabled = enabled.read(values), let edges = edges.read(values) else { return nil }
                return .video(.blur(isEnabled: enabled, settings: .init(radius: radius, extendsEdges: edges)))
            }
        case .clipping:
            let top = EffectInput<Double>.number("clipping.top")
            let bottom = EffectInput<Double>.number("clipping.bottom")
            let left = EffectInput<Double>.number("clipping.left")
            let right = EffectInput<Double>.number("clipping.right")
            let edges = EffectInput<Bool>.boolean("clipping.extendsEdges")
            return .init([top.field, bottom.field, left.field, right.field, edges.field]) { values in
                guard let top = top.read(values), let bottom = bottom.read(values), let left = left.read(values),
                      let right = right.read(values), let enabled = enabled.read(values), let edges = edges.read(values) else { return nil }
                return .video(VideoEffect(isEnabled: enabled, settings: .clipping(.init(top: top, bottom: bottom, left: left, right: right, extendsEdges: edges))))
            }
        case .shapeCutout:
            let width = EffectInput<Double>.number("shapeCutout.width")
            let height = EffectInput<Double>.number("shapeCutout.height")
            return .init([width.field, height.field]) { values in
                guard let width = width.read(values), let height = height.read(values) else { return nil }
                return .video(VideoEffect(settings: .shapeCutout(ShapeCutoutSettings(
                    shape: ShapeSpec(width: width, height: height)))))
            }
        case .contourBoundary:
            let visual = EffectInput<Bool>.boolean("contourBoundary.usesVisualSize")
            return .init([visual.field]) { values in
                guard let enabled = enabled.read(values), let visual = visual.read(values) else { return nil }
                return .video(.init(isEnabled: enabled, settings: .contourBoundary(.init(usesVisualSize: visual))))
            }
        case .enclosure:
            typealias Condition = WalavideoAPI.EffectCreationField.Condition
            func number(_ parameter: EnclosureParameter, when condition: Condition) -> EffectInput<Double> {
                .number("enclosure." + parameter.rawValue, name: parameter.displayName, requiredWhen: condition)
            }
            let shape = EffectInput<EnclosureShape>.choice("enclosure.shape", name: WStrings.enclosureShape,
                                                           choiceName: { $0.displayName })
            let uniform = EffectInput<Bool>.boolean("enclosure.usesUniformPadding", name: WStrings.enclosureUniformPadding)
            let padding = number(.padding, when: Condition(key: uniform.field.key, value: "true"))
            let separate = Condition(key: uniform.field.key, value: "false")
            let paddings = [EnclosureParameter.paddingTopLeft, .paddingTopRight, .paddingBottomLeft, .paddingBottomRight]
                .map { number($0, when: separate) }
            let roundedRectangle = Condition(key: shape.field.key, value: EnclosureShape.roundedRectangle.rawValue)
            let cornerNames = [WStrings.enclosureCornerTopLeft, WStrings.enclosureCornerTopRight,
                               WStrings.enclosureCornerBottomLeft, WStrings.enclosureCornerBottomRight]
            let cornerPaths: [WritableKeyPath<EnclosureEffectSettings, EnclosureCorner>] =
                [\.cornerTopLeft, \.cornerTopRight, \.cornerBottomLeft, \.cornerBottomRight]
            let modes = zip(["cornerTopLeft", "cornerTopRight", "cornerBottomLeft", "cornerBottomRight"], cornerNames).map {
                EffectInput<EnclosureCornerRadiusMode>.choice("enclosure.\($0).mode", name: $1, choiceName: { $0.displayName },
                                                             requiredWhen: roundedRectangle)
            }
            let radii = zip([EnclosureParameter.cornerRadiusTopLeft, .cornerRadiusTopRight,
                             .cornerRadiusBottomLeft, .cornerRadiusBottomRight], modes).map {
                number($0, when: Condition(key: $1.field.key, value: EnclosureCornerRadiusMode.custom.rawValue))
            }
            let layers = EffectInput<[UUID]>.layers(EnclosureEffectSettings.layersKey, name: WStrings.enclosureLayers)
            let manualWidth = EffectInput<Bool>.boolean("enclosure.usesManualWidth", name: WStrings.enclosureManualWidth)
            let width = number(.width, when: Condition(key: manualWidth.field.key, value: "true"))
            let manualHeight = EffectInput<Bool>.boolean("enclosure.usesManualHeight", name: WStrings.enclosureManualHeight)
            let height = number(.height, when: Condition(key: manualHeight.field.key, value: "true"))
            let manualAngle = EffectInput<Bool>.boolean("enclosure.usesManualAngle", name: WStrings.enclosureManualAngle)
            let angle = number(.angle, when: Condition(key: manualAngle.field.key, value: "true"))
            let legacy = EffectInput<Bool>.boolean("enclosure.usesLegacyCorners", name: WStrings.legacyCorners)
            let fields = [shape.field, uniform.field, padding.field] + paddings.map(\.field) + modes.map(\.field)
                + radii.map(\.field) + [layers.field, manualWidth.field, width.field, manualHeight.field, height.field,
                   manualAngle.field, angle.field, legacy.field]
            return .init(fields) { values in
                guard let enabled = enabled.read(values), let layerIDs = layers.read(values), let shapeValue = shape.read(values),
                      let usesUniform = uniform.read(values), let usesManualWidth = manualWidth.read(values),
                      let usesManualHeight = manualHeight.read(values), let usesManualAngle = manualAngle.read(values),
                      let usesLegacy = legacy.read(values) else { return nil }
                // Creation requires exactly the fields whose conditions hold; the others keep their initial values.
                var settings = EnclosureEffectSettings(layerIDs: layerIDs)
                settings.shape = shapeValue
                settings.usesUniformPadding = usesUniform
                settings.usesManualWidth = usesManualWidth
                settings.usesManualHeight = usesManualHeight
                settings.usesManualAngle = usesManualAngle
                settings.usesLegacyCorners = usesLegacy
                for (parameter, input) in zip(EnclosureParameter.allCases, [padding] + paddings + [width, height, angle] + radii) {
                    if let value = input.read(values) { settings[keyPath: parameter.keyPath] = value }
                }
                for (path, mode) in zip(cornerPaths, modes) {
                    if let value = mode.read(values) { settings[keyPath: path].mode = value }
                }
                return .video(VideoEffect(isEnabled: enabled, settings: .enclosure(settings)))
            }
        case .applyScale:
            return .init([]) { values in
                enabled.read(values).map { .video(VideoEffect(isEnabled: $0, settings: .applyScale)) }
            }
        case .flip:
            let x = EffectInput<Double>.number("flip.centerX", isStatic: true,
                guidance: "Center coordinates are normalized to the object boundary: (0, 0) is top left and (1, 1) is bottom right.")
            let y = EffectInput<Double>.number("flip.centerY", isStatic: true)
            let horizontal = EffectInput<Bool>.boolean("flip.horizontal")
            let vertical = EffectInput<Bool>.boolean("flip.vertical")
            return .init([x.field, y.field, horizontal.field, vertical.field]) { values in
                guard let x = x.read(values), let y = y.read(values), let h = horizontal.read(values),
                      let v = vertical.read(values), let enabled = enabled.read(values) else { return nil }
                return .video(VideoEffect(isEnabled: enabled, settings: .flip(.init(flipHorizontal: h, flipVertical: v, center: CGPoint(x: x, y: y)))))
            }
        case .mosaic:
            let size = EffectInput<Double>.number("mosaic.size")
            let ratio = EffectInput<Double>.number("mosaic.ratio")
            let x = EffectInput<Double>.number("mosaic.centerX")
            let y = EffectInput<Double>.number("mosaic.centerY")
            let sizeUnit = EffectInput<MosaicUnit>.choice("mosaic.sizeUnit",
                guidance: "To change a unit while preserving its size or position, use convertEffectUnit with the object, effect and space frame.")
            let basis = EffectInput<MosaicSizeBasis>.choice("mosaic.sizeBasis")
            let shape = EffectInput<MosaicShape>.choice("mosaic.shape")
            let centerUnit = EffectInput<MosaicUnit>.choice("mosaic.centerUnit")
            let fixed = EffectInput<Bool>.boolean("mosaic.fixesDrawingBounds")
            return .init([size.field, ratio.field, x.field, y.field, sizeUnit.field, basis.field, shape.field, centerUnit.field, fixed.field]) { values in
                guard let size = size.read(values), let ratio = ratio.read(values), let x = x.read(values), let y = y.read(values),
                      let sizeUnit = sizeUnit.read(values), let basis = basis.read(values), let shape = shape.read(values),
                      let centerUnit = centerUnit.read(values), let fixed = fixed.read(values), let enabled = enabled.read(values) else { return nil }
                return .video(VideoEffect(isEnabled: enabled, settings: .mosaic(.init(size: size, sizeUnit: sizeUnit, sizeBasis: basis,
                    ratio: ratio, shape: shape, centerX: x, centerY: y, centerUnit: centerUnit, fixesDrawingBounds: fixed))))
            }
        case .colorAdjustment:
            let exposure = EffectInput<Double>.number("exposure")
            let contrast = EffectInput<Double>.number("contrast")
            let saturation = EffectInput<Double>.number("saturation")
            let hue = EffectInput<Double>.number("hue")
            let temperature = EffectInput<Double>.number("temperature")
            return .init([exposure.field, contrast.field, saturation.field, hue.field, temperature.field]) { values in
                guard let exposure = exposure.read(values), let contrast = contrast.read(values), let saturation = saturation.read(values),
                      let hue = hue.read(values), let temperature = temperature.read(values), let enabled = enabled.read(values) else { return nil }
                return .video(.colorAdjustment(isEnabled: enabled, settings: .init(exposureEV: exposure, contrastPercent: contrast,
                    saturationPercent: saturation, hueDegrees: hue, temperatureKelvin: temperature)))
            }
        case .volume:
            let volume = EffectInput<Double>.number("volume")
            return .init([volume.field]) { values in
                guard let volume = volume.read(values), let enabled = enabled.read(values) else { return nil }
                return .audio(AudioEffect(isEnabled: enabled, settings: .volume(.init(volumePercent: volume))))
            }
        case .pitchShift:
            let pitch = EffectInput<Double>.number("pitchShift")
            return .init([pitch.field]) { values in
                guard let pitch = pitch.read(values), let enabled = enabled.read(values) else { return nil }
                return .audio(AudioEffect(isEnabled: enabled, settings: .pitchShift(.init(cents: pitch))))
            }
        case .echo:
            let interval = EffectInput<Double>.number("interval")
            let feedback = EffectInput<Double>.number("feedback")
            let volume = EffectInput<Double>.number("echoVolume")
            return .init([interval.field, feedback.field, volume.field]) { values in
                guard let interval = interval.read(values), let feedback = feedback.read(values),
                      let volume = volume.read(values), let enabled = enabled.read(values) else { return nil }
                return .audio(AudioEffect(isEnabled: enabled, settings: .echo(.init(intervalSeconds: interval, feedbackPercent: feedback, volumePercent: volume))))
            }
        case .vibrato:
            let intensity = EffectInput<Double>.number("vibratoIntensity")
            let width = EffectInput<Double>.number("vibratoWidth")
            let rate = EffectInput<Double>.number("vibratoRate")
            return .init([intensity.field, width.field, rate.field]) { values in
                guard let intensity = intensity.read(values), let width = width.read(values),
                      let rate = rate.read(values), let enabled = enabled.read(values) else { return nil }
                return .audio(AudioEffect(isEnabled: enabled, settings: .vibrato(.init(intensityPercent: intensity, widthMilliseconds: width, rateHz: rate))))
            }
        default:
            guard let kind = FrequencyFilterKind.allCases.first(where: { $0.typeID == typeID }) else { return nil }
            let frequency = EffectInput<Double>.number("frequency")
            let q = EffectInput<Double>.number("q")
            let gain = EffectInput<Double>.number("gain")
            let fields = [frequency.field, q.field] + (kind.hasGain ? [gain.field] : [])
            return .init(fields) { values in
                guard let frequency = frequency.read(values), let q = q.read(values), let enabled = enabled.read(values),
                      !kind.hasGain || gain.read(values) != nil else { return nil }
                return .audio(AudioEffect(isEnabled: enabled, settings: .frequencyFilter(.init(kind: kind, frequency: frequency,
                    q: q, gain: gain.read(values)))))
            }
        }
    }
}

/// Reads whether the new effect is on, which the creation supplies beside the effect's fields.
struct EffectEnabledInput {
    func read(_ values: [String: WalavideoAPI.EditFieldValue]) -> Bool? {
        guard case let .boolean(value)? = values[WalavideoAPI.EffectCreationDefinition.enabledKey] else { return nil }
        return value
    }
}

struct EffectInput<Value> {
    let field: WalavideoAPI.EffectCreationField
    let read: ([String: WalavideoAPI.EditFieldValue]) -> Value?
}

extension EffectInput where Value == Double {
    static func number(_ key: String, isStatic: Bool = false, name: String? = nil, group: String? = nil, guidance: String? = nil,
                       requiredWhen: WalavideoAPI.EffectCreationField.Condition? = nil) -> Self {
        .init(field: .init(key: key, kind: isStatic ? .staticNumber : .number, name: name, group: group, guidance: guidance, requiredWhen: requiredWhen)) { values in
            guard case let .number(value)? = values[key], value.isFinite else { return nil }
            return value
        }
    }
}

extension EffectInput where Value == Bool {
    static func boolean(_ key: String, name: String? = nil, requiredWhen: WalavideoAPI.EffectCreationField.Condition? = nil) -> Self {
        .init(field: .init(key: key, kind: .boolean, name: name, requiredWhen: requiredWhen)) { values in
            guard case let .boolean(value)? = values[key] else { return nil }
            return value
        }
    }
}

extension EffectInput where Value == String {
    static func text(_ key: String, name: String? = nil, guidance: String? = nil, choices: [String] = [],
                     choiceNames: [String: String] = [:], isConstructionOnly: Bool = false,
                     requiredWhen: WalavideoAPI.EffectCreationField.Condition? = nil) -> Self {
        .init(field: .init(key: key, kind: .text, name: name, guidance: guidance, choices: choices, choiceNames: choiceNames,
                           isConstructionOnly: isConstructionOnly, requiredWhen: requiredWhen)) { values in
            guard case let .text(value)? = values[key] else { return nil }
            return value
        }
    }

    static func space(_ key: String, requiredWhen: WalavideoAPI.EffectCreationField.Condition) -> Self {
        .init(field: .init(key: key, kind: .space, name: WStrings.space,
                           guidance: "Existing space UUID.", isConstructionOnly: true, requiredWhen: requiredWhen)) { values in
            guard case let .text(value)? = values[key], UUID(uuidString: value) != nil else { return nil }
            return value
        }
    }
}

extension EffectInput where Value == [UUID] {
    static func layers(_ key: String, name: String? = nil,
                       guidance: String = "Layer UUIDs from a space read, once each, in layerIDs.") -> Self {
        .init(field: .init(key: key, kind: .layers, name: name, guidance: guidance)) { values in
            guard case let .layers(value)? = values[key], Set(value).count == value.count else { return nil }
            return value
        }
    }
}

extension EffectInput where Value == MotionCurve {
    static func curve(_ key: String, name: String? = nil) -> Self {
        .init(field: .init(key: key, kind: .curve, name: name)) { values in
            guard case let .curve(value)? = values[key], MotionCurve(validating: value.points) != nil else { return nil }
            return value
        }
    }
}

extension EffectInput where Value == ColorContent {
    static func color(_ key: String, requiredWhen: WalavideoAPI.EffectCreationField.Condition) -> Self {
        .init(field: .init(key: key, kind: .color, guidance: "Copy an existing color field, or provide mediaColor with an approved file and explicit settings; mediaAttachmentID replaces a copied media color's file.",
                           isConstructionOnly: true, requiredWhen: requiredWhen)) { values in
            guard case let .color(value)? = values[key], value.isValidForEditing else { return nil }
            return value
        }
    }
}

extension EffectInput where Value == ShapeSpec {
    static func shape(_ key: String, requiredWhen: WalavideoAPI.EffectCreationField.Condition) -> Self {
        .init(field: .init(key: key, kind: .shape, guidance: "Use sourceKey shape or effect.<effect UUID>.shape with sourceObjectID.",
                           isConstructionOnly: true, requiredWhen: requiredWhen)) { values in
            guard case let .shape(value)? = values[key] else { return nil }
            return value
        }
    }
}

extension EffectInput where Value == (DisplacementMapSource, DisplacementPlayback) {
    static func imageInput(_ key: String, requiredWhen: WalavideoAPI.EffectCreationField.Condition) -> Self {
        .init(field: .init(key: key, kind: .imageInput, guidance: "Copy sourceKey effect.<effect UUID>.input with sourceObjectID, or provide imageInput with an approved image or video and explicit playback.",
                           isConstructionOnly: true, requiredWhen: requiredWhen)) { values in
            guard case let .imageInput(source, playback)? = values[key], source.isSelected else { return nil }
            return (source, playback)
        }
    }
}

extension EffectInput where Value: RawRepresentable & CaseIterable, Value.RawValue == String {
    static func choice(_ key: String, name: String? = nil, guidance: String? = nil,
                       choiceName: ((Value) -> String)? = nil, isConstructionOnly: Bool = false,
                       requiredWhen: WalavideoAPI.EffectCreationField.Condition? = nil) -> Self {
        let names = choiceName.map { name in Dictionary(uniqueKeysWithValues: Value.allCases.map { ($0.rawValue, name($0)) }) } ?? [:]
        return .init(field: .init(key: key, kind: .text, name: name, guidance: guidance,
                           choices: Value.allCases.map(\.rawValue), choiceNames: names,
                           isConstructionOnly: isConstructionOnly, requiredWhen: requiredWhen)) { values in
            guard case let .text(value)? = values[key] else { return nil }
            return Value(rawValue: value)
        }
    }
}
