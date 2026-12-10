import Foundation

public extension WalavideoAPI {
    static let groupControlLayerCountKey = "groupControl.layerCount"

    /// An object's presented number and its typed address in the project.
    struct ObjectNumberPresentation {
        public enum Value {
            case animated(NumericPresentation, Field<Double>)
            case unsignedInteger(name: String, field: Field<UInt>)
        }

        public let key: String
        public let value: Value
    }

    static func objectNumberPresentation(of object: Object, key: String) -> ObjectNumberPresentation? {
        if key == groupControlLayerCountKey, object.groupControl != nil {
            return .init(key: key, value: .unsignedInteger(
                name: WStrings.groupControlLayerCount, field: groupControlLayerCount(object.id)
            ))
        }
        guard let presentation = numericPresentation(of: object, key: key) else { return nil }
        return .init(key: key, value: .animated(presentation, objectNumber(key, in: object.id)))
    }

    /// A shared, already named numeric control definition for an existing field.
    struct NumericPresentation: Equatable, Sendable {
        public let name: String
        public let unit: String
        public let sliderRange: ClosedRange<Double>?
        public let integer: Bool
        public let sliderTracksValue: Bool
        public let requiresPositive: Bool
        /// The values the field accepts, where it accepts fewer than any number.
        public let inputRange: ClosedRange<Double>?

        public init(name: String, unit: String, sliderRange: ClosedRange<Double>?, integer: Bool,
                    sliderTracksValue: Bool, requiresPositive: Bool, inputRange: ClosedRange<Double>? = nil) {
            self.name = name
            self.unit = unit
            self.sliderRange = sliderRange
            self.integer = integer
            self.sliderTracksValue = sliderTracksValue
            self.requiresPositive = requiresPositive
            self.inputRange = inputRange
        }
    }

    static func numericPresentation(of object: Object, key: String) -> NumericPresentation? {
        guard object.animationFallbackValues[key] != nil else { return nil }
        if let group = compoundEditGroup(of: object, containing: key), let field = group.fields.first(where: {
            $0.key == key && $0.type == .number && $0.allowsNumericPresentation
        }) {
            return .init(name: field.name, unit: field.unit ?? "", sliderRange: nil, integer: false,
                         sliderTracksValue: false, requiresPositive: field.minimum.map { $0 > 0 } ?? false)
        }
        return numberDefinitions(of: object)[key]?.presentation
    }
}

extension AnimatedProperty {
    func presentation(for shape: ShapeSpec?) -> WalavideoAPI.NumericPresentation? {
        let property = self
        if property == .shapeWidth || property == .shapeHeight {
            guard let shape, shape.kind.hasEditableSize,
                  property == .shapeWidth || shape.sizeSpec == .widthHeight else { return nil }
        }
        let name: String
        switch property {
        case .shapeWidth:
            name = shape?.sizeSpec == .aspectRatio ? WStrings.size : WStrings.width
        case .shapeHeight: name = WStrings.height
        case .shapeAspectRatio: name = WStrings.aspectRatio
        case .cornerRadius: name = WStrings.cornerRadius
        case .cornerRadiusTopLeft: name = WStrings.cornerRadiusTopLeft
        case .cornerRadiusTopRight: name = WStrings.cornerRadiusTopRight
        case .cornerRadiusBottomLeft: name = WStrings.cornerRadiusBottomLeft
        case .cornerRadiusBottomRight: name = WStrings.cornerRadiusBottomRight
        case .polygonSides: name = WStrings.polygonSides
        case .partialEffectX: name = WStrings.axisX
        case .partialEffectY: name = WStrings.axisY
        case .strokeWidth: name = WStrings.strokeWidth
        case .dashLength: name = WStrings.dashLength
        case .dashGap: name = WStrings.dashGap
        case .dashOffset: name = WStrings.startPosition
        case .trimStart: name = WStrings.trimStart
        case .trimEnd: name = WStrings.trimEnd
        case .trimOffset: name = WStrings.trimOffset
        }
        let unit: String
        switch property {
        case .cornerRadiusTopLeft, .cornerRadiusTopRight, .cornerRadiusBottomLeft, .cornerRadiusBottomRight,
             .shapeWidth, .shapeHeight, .cornerRadius, .partialEffectX, .partialEffectY,
             .strokeWidth, .dashLength, .dashGap, .dashOffset: unit = "px"
        case .trimStart, .trimEnd, .trimOffset: unit = "%"
        case .shapeAspectRatio, .polygonSides: unit = ""
        }
        let slider: ClosedRange<Double>?
        switch property {
        case .shapeWidth, .shapeHeight: slider = 0...1000
        case .cornerRadius, .trimStart, .trimEnd: slider = 0...100
        case .trimOffset: slider = -100...100
        default: slider = nil
        }
        return .init(name: name, unit: unit, sliderRange: slider, integer: property == .polygonSides,
                     sliderTracksValue: property == .shapeWidth || property == .shapeHeight || property == .cornerRadius,
                     requiresPositive: false)
    }
}
