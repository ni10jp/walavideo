import Foundation

public extension WalavideoAPI {
    enum EditFieldType: String, Equatable, Sendable {
        case number, text, boolean, curve, color, shape, imageInput, layers
    }

    enum EditFieldValue: Equatable, Sendable {
        case number(Double), text(String), boolean(Bool), curve(MotionCurve), color(ColorContent)
        case shape(ShapeSpec), imageInput(DisplacementMapSource, DisplacementPlayback)
        /// References to layers by identifier, in the order given.
        case layers([UUID])

        public var type: EditFieldType {
            switch self {
            case .number: .number
            case .text: .text
            case .boolean: .boolean
            case .curve: .curve
            case .color: .color
            case .shape: .shape
            case .imageInput: .imageInput
            case .layers: .layers
            }
        }
    }

    /// One selectable value and the fields required when it is first constructed.
    struct EditChoice: Equatable, Sendable {
        public let value: String
        public let name: String
        public let requiredFields: [String]

        public init(value: String, name: String, requiredFields: [String]) {
            self.value = value
            self.name = name
            self.requiredFields = requiredFields
        }
    }

    /// A leaf of a compound value. The value is absent when the leaf has not been created.
    struct EditFieldDefinition: Equatable, Sendable {
        public let key: String
        public let name: String
        public let type: EditFieldType
        public let value: EditFieldValue?
        public let choices: [EditChoice]
        public let minimum: Double?
        public let maximum: Double?
        public let unit: String?
        public let allowsNumericPresentation: Bool
        public let details: String?

        public init(key: String, name: String, type: EditFieldType, value: EditFieldValue?, choices: [EditChoice],
                    minimum: Double?, maximum: Double?, unit: String?, allowsNumericPresentation: Bool = false,
                    details: String? = nil) {
            self.key = key
            self.name = name
            self.type = type
            self.value = value
            self.choices = choices
            self.minimum = minimum
            self.maximum = maximum
            self.unit = unit
            self.allowsNumericPresentation = allowsNumericPresentation
            self.details = details
        }
    }

    /// A compound value is edited as one validated assignment, without intermediate states.
    struct CompoundEditGroup {
        public let ownerKey: String
        public let fields: [EditFieldDefinition]
        private let makeValue: ([String: EditFieldValue]) -> GraphValue?

        public init(ownerKey: String, fields: [EditFieldDefinition],
                    makeValue: @escaping ([String: EditFieldValue]) -> GraphValue?) {
            self.ownerKey = ownerKey
            self.fields = fields
            self.makeValue = makeValue
        }

        public func value(applying values: [String: EditFieldValue]) -> GraphValue? {
            guard !values.isEmpty, Set(values.keys).isSubset(of: Set(fields.map(\.key))) else { return nil }
            for (key, value) in values {
                guard let field = fields.first(where: { $0.key == key }), value.type == field.type else { return nil }
                if case let .number(number) = value {
                    guard number.isFinite, field.minimum.map({ number >= $0 }) ?? true,
                          field.maximum.map({ number <= $0 }) ?? true else { return nil }
                }
                if !field.choices.isEmpty {
                    guard case let .text(text) = value, field.choices.contains(where: { $0.value == text }) else {
                        return nil
                    }
                }
            }
            return makeValue(values)
        }
    }

    static func compoundEditGroups(of object: Object) -> [CompoundEditGroup] {
        fields(of: object).compactMap { key, value in value.compoundEditGroup(ownerKey: key) }
    }

    static func compoundEditGroup(for content: ColorContent, target: AnimatedColorTarget) -> CompoundEditGroup {
        content.editGroup(target: target)
    }

    static func compoundEditGroup(of object: Object, at ownerKey: String) -> CompoundEditGroup? {
        fields(of: object)[ownerKey]?.compoundEditGroup(ownerKey: ownerKey)
    }

    static func compoundEditGroup(of object: Object, containing key: String) -> CompoundEditGroup? {
        for (ownerKey, value) in fields(of: object) where key.hasPrefix(ownerKey + ".") {
            if let group = value.compoundEditGroup(ownerKey: ownerKey),
               group.fields.contains(where: { $0.key == key }) { return group }
        }
        return nil
    }

}

private extension GraphValue {
    func compoundEditGroup(ownerKey: String) -> WalavideoAPI.CompoundEditGroup? {
        guard case let .color(content) = self else { return nil }
        return content.editGroup(target: AnimatedColorTarget(rawValue: ownerKey))
    }
}

private extension ColorContent {
    func editGroup(target: AnimatedColorTarget) -> WalavideoAPI.CompoundEditGroup {
        let paintKey = target.rawValue + ".paint.kind"
        let kindKey = target.rawValue + ".pattern.kind"
        let size = target.patternSize
        let x = target.patternPositionX
        let y = target.patternPositionY
        let angle = target.patternAngle
        let colorCount = ColorPatternKind.allCases.reduce(0) { max($0, $1.colorCount) }
        let colorKeys = (0..<colorCount).map { index in
            let color = target.patternColor(index)
            return AnimatedColorModel.oklch.propertyKeys(for: color) + [color.alphaPropertyKey]
        }
        let requiredBase = [size, x, y, angle]
        let choices = ColorPatternKind.allCases.map { kind in
            WalavideoAPI.EditChoice(value: kind.rawValue, name: kind.displayName,
                                   requiredFields: requiredBase + colorKeys.prefix(kind.colorCount).flatMap { $0 })
        }
        func leaf(_ key: String, _ name: String, _ value: WalavideoAPI.EditFieldValue?, choices: [WalavideoAPI.EditChoice] = [],
                  min: Double? = nil, max: Double? = nil, unit: String? = nil,
                  numericPresentation: Bool = false, details: String? = nil) -> WalavideoAPI.EditFieldDefinition {
            .init(key: key, name: name, type: choices.isEmpty ? .number : .text, value: value,
                  choices: choices, minimum: min, maximum: max, unit: unit,
                  allowsNumericPresentation: numericPresentation, details: details)
        }
        var fields: [WalavideoAPI.EditFieldDefinition] = [
            leaf(paintKey, WStrings.typeLabel, .text(paint.kind.rawValue), choices: ColorPaintKind.allCases.map {
                .init(value: $0.rawValue, name: $0.displayName, requiredFields: $0 == .pattern ? [kindKey] : [])
            }),
            leaf(kindKey, WStrings.colorPattern, pattern.map { .text($0.kind.rawValue) }, choices: choices),
            leaf(size, WStrings.colorPatternSize, pattern.map { .number($0.size) },
                 min: ColorPattern.minimumSize, max: ColorPattern.maximumSize, unit: "px", numericPresentation: true,
                 details: "Pattern size in pixels."),
            leaf(x, WStrings.colorPatternPositionX, pattern.map { .number($0.positionX) }, unit: "px", numericPresentation: true,
                 details: "Horizontal offset from the object's boundary center."),
            leaf(y, WStrings.colorPatternPositionY, pattern.map { .number($0.positionY) }, unit: "px", numericPresentation: true,
                 details: "Vertical offset from the object's boundary center."),
            leaf(angle, WStrings.angle, pattern.map { .number($0.angleDegrees) }, unit: "°", numericPresentation: true,
                 details: "Pattern rotation in degrees."),
        ]
        for index in colorKeys.indices {
            let current = pattern.flatMap { $0.colors.indices.contains(index) ? $0.colors[index] : nil }
            let values = current.map { [$0.lightness, $0.chroma, $0.hue, $0.alpha] }
            let components = ["OKLCH lightness; HDR values may exceed 1", "OKLCH chroma", "OKLCH hue in degrees", "Alpha"]
            for component in colorKeys[index].indices {
                fields.append(leaf(colorKeys[index][component], WStrings.colorPatternColor((index + 1).formatted()),
                    values.map { .number($0[component]) }, min: component == 0 || component == 1 || component == 3 ? 0 : nil,
                    max: component == 3 ? 1 : nil, details: components[component]))
            }
        }
        let original = self
        return .init(ownerKey: target.rawValue, fields: fields) { changes in
            func number(_ key: String, previous: Double?) -> Double? {
                if let value = changes[key] {
                    guard case let .number(number) = value, number.isFinite else { return nil }
                    return number
                }
                guard let previous, previous.isFinite else { return nil }
                return previous
            }
            func text(_ key: String, previous: String?) -> String? {
                if let value = changes[key] {
                    guard case let .text(text) = value else { return nil }
                    return text
                }
                return previous
            }
            guard let rawPaint = text(paintKey, previous: original.paint.kind.rawValue),
                  let paintKind = ColorPaintKind(rawValue: rawPaint) else { return nil }
            let touchesPattern = changes.keys.contains { $0 != paintKey }
            var updated = original
            if touchesPattern || paintKind == .pattern {
                guard let rawKind = text(kindKey, previous: original.pattern?.kind.rawValue),
                      let kind = ColorPatternKind(rawValue: rawKind),
                      let sizeValue = number(size, previous: original.pattern?.size), ColorPattern.acceptsSize(sizeValue),
                      let xValue = number(x, previous: original.pattern?.positionX),
                      let yValue = number(y, previous: original.pattern?.positionY),
                      let angleValue = number(angle, previous: original.pattern?.angleDegrees) else { return nil }
                var colors = original.pattern?.colors ?? []
                for index in colorKeys.indices {
                    let changed = colorKeys[index].contains { changes[$0] != nil }
                    if index >= kind.colorCount {
                        guard !changed else { return nil }
                        continue
                    }
                    let previous = colors.indices.contains(index) ? colors[index] : nil
                    guard let l = number(colorKeys[index][0], previous: previous?.lightness), l >= 0,
                          let c = number(colorKeys[index][1], previous: previous?.chroma), c >= 0,
                          let h = number(colorKeys[index][2], previous: previous?.hue),
                          let a = number(colorKeys[index][3], previous: previous?.alpha), (0...1).contains(a) else { return nil }
                    let color = OKLCHColor(lightness: l, chroma: c, hue: h, alpha: a)
                    if colors.indices.contains(index) { colors[index] = color } else { colors.append(color) }
                }
                updated.pattern = ColorPattern(kind: kind, colors: colors, size: sizeValue,
                                               positionX: xValue, positionY: yValue, angleDegrees: angleValue)
            }
            updated.paint.kind = paintKind
            return .color(updated)
        }
    }
}
