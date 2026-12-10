import CoreGraphics
import Foundation
import simd

public enum EnclosureShape: String, Codable, CaseIterable, Sendable {
    case pill, roundedRectangle

    public var displayName: String {
        switch self {
        case .pill: WStrings.enclosureShapePill
        case .roundedRectangle: WStrings.enclosureShapeRoundedRectangle
        }
    }
}

/// How a corner of a rounded rectangle takes its radius: from the outline, or as typed.
public enum EnclosureCornerRadiusMode: String, Codable, CaseIterable, Sendable {
    case automatic, custom

    public var displayName: String {
        switch self {
        case .automatic: WStrings.automatic
        case .custom: WStrings.custom
        }
    }
}

/// One corner of a rounded rectangle: the outline's own value, or the number typed for it.
public struct EnclosureCorner: Codable, Sendable, Equatable, Hashable {
    public var mode = EnclosureCornerRadiusMode.automatic
    public var radius = 0.0

    public init(mode: EnclosureCornerRadiusMode = .automatic, radius: Double = 0) {
        self.mode = mode
        self.radius = radius
    }
}

/// The layers are references: the containing space resolves their boundaries, and this stage
/// receives only those boundaries, never a layer or a timeline.
public struct EnclosureEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var layerIDs: [UUID] = []
    public var shape: EnclosureShape = .roundedRectangle
    public var usesUniformPadding = true
    public var padding = 0.0
    public var paddingTopLeft = 0.0
    public var paddingTopRight = 0.0
    public var paddingBottomLeft = 0.0
    public var paddingBottomRight = 0.0
    public var usesManualWidth = false
    public var width = 0.0
    public var usesManualHeight = false
    public var height = 0.0
    public var usesManualAngle = false
    public var angleDegrees = 0.0
    public var usesLegacyCorners = false
    public var cornerTopLeft = EnclosureCorner()
    public var cornerTopRight = EnclosureCorner()
    public var cornerBottomLeft = EnclosureCorner()
    public var cornerBottomRight = EnclosureCorner()

    public init(layerIDs: [UUID] = []) {
        self.layerIDs = layerIDs
    }

    /// The key of the layers in the shared effect fields and in creation.
    public static let layersKey = "enclosure.layers"

    private struct ReferenceExtent {
        var uLow: Double
        var uHigh: Double
        var vLow: Double
        var vHigh: Double
        /// The centres of the four corner arcs, along the same axes.
        var cornerU: [Double]
        var cornerV: [Double]
    }

    /// The outline in the containing space, or nil while no boundary is referenced. `references`
    /// run in ascending layer number. The last one gives the orientation, tilt included, unless
    /// the angle is typed: then only that rotation about the depth axis is used.
    func boundary(enclosing references: [SpatialObjectBoundary]) -> SpatialObjectBoundary? {
        guard let last = references.last else { return nil }
        let orientation = usesManualAngle
            ? simd_quatd(SpatialGeometry.rotation(x: 0, y: 0, z: angleDegrees)) : last.orientation
        let axes = simd_double3x3(orientation)
        let along = axes.columns.0
        let across = axes.columns.1
        let normal = axes.columns.2

        let extents = references.map { reference -> ReferenceExtent in
            var result = ReferenceExtent(uLow: .infinity, uHigh: -.infinity, vLow: .infinity, vHigh: -.infinity,
                                         cornerU: [], cornerV: [])
            for x in [0.0, 1] {
                for y in [0.0, 1] {
                    let point = reference.point(at: SIMD3(x, y, 0.5))
                    let u = simd_dot(point, along)
                    let v = simd_dot(point, across)
                    result.uLow = min(result.uLow, u)
                    result.uHigh = max(result.uHigh, u)
                    result.vLow = min(result.vLow, v)
                    result.vHigh = max(result.vHigh, v)
                }
            }
            // Each arc's centre lies a radius in from both edges of its corner, in the reference's own axes.
            let lengths = reference.axisLengths
            let radii = reference.cornerRadii
            let corners = [(-1.0, -1.0, radii.minXMinY), (1.0, -1.0, radii.maxXMinY),
                           (-1.0, 1.0, radii.minXMaxY), (1.0, 1.0, radii.maxXMaxY)]
            for (signX, signY, radius) in corners {
                let center = reference.point(atPixelOffset: SIMD3(
                    signX * (lengths.x / 2 - radius * abs(reference.scale.x)),
                    signY * (lengths.y / 2 - radius * abs(reference.scale.y)), 0))
                result.cornerU.append(simd_dot(center, along))
                result.cornerV.append(simd_dot(center, across))
            }
            return result
        }
        guard let lowU = extents.min(by: { $0.uLow < $1.uLow }), let highU = extents.max(by: { $0.uHigh < $1.uHigh }),
              let lowV = extents.min(by: { $0.vLow < $1.vLow }), let highV = extents.max(by: { $0.vHigh < $1.vHigh })
        else { return nil }

        // Each edge takes the smaller padding of the two corners at its ends.
        let left = usesUniformPadding ? padding : min(paddingTopLeft, paddingBottomLeft)
        let right = usesUniformPadding ? padding : min(paddingTopRight, paddingBottomRight)
        let top = usesUniformPadding ? padding : min(paddingTopLeft, paddingTopRight)
        let bottom = usesUniformPadding ? padding : min(paddingBottomLeft, paddingBottomRight)
        var uMin = lowU.uLow - left
        var uMax = highU.uHigh + right
        var vMin = lowV.vLow - top
        var vMax = highV.vHigh + bottom
        let tolerance = 1e-9
        if shape == .pill {
            // The outermost references are resolved first; the centres of their arcs, in the pill's
            // axes, are where its caps begin. References reaching equally far all count, and the
            // arc centre furthest out of them is taken.
            // A typed length is the one the caps are measured with.
            let lengthU = usesManualWidth ? width : uMax - uMin
            let lengthV = usesManualHeight ? height : vMax - vMin
            if lengthU >= lengthV {
                let half = lengthV / 2
                let start = extents.filter { $0.uLow <= lowU.uLow + tolerance }.compactMap { $0.cornerU.min() }.min()
                let end = extents.filter { $0.uHigh >= highU.uHigh - tolerance }.compactMap { $0.cornerU.max() }.max()
                if let start, let end {
                    uMin = start - half
                    uMax = end + half
                }
            } else {
                let half = lengthU / 2
                let start = extents.filter { $0.vLow <= lowV.vLow + tolerance }.compactMap { $0.cornerV.min() }.min()
                let end = extents.filter { $0.vHigh >= highV.vHigh - tolerance }.compactMap { $0.cornerV.max() }.max()
                if let start, let end {
                    vMin = start - half
                    vMax = end + half
                }
            }
        }

        // A typed size replaces only that length; the position still follows the references.
        let centerU = (uMin + uMax) / 2
        let centerV = (vMin + vMax) / 2
        let outlineWidth = max(0, usesManualWidth ? width : uMax - uMin)
        let outlineHeight = max(0, usesManualHeight ? height : vMax - vMin)

        let corner = { (value: EnclosureCorner, automatic: Double) -> Double in
            max(0, value.mode == .custom ? value.radius : automatic)
        }
        let radii: BoundaryCornerRadii
        if shape == .pill {
            radii = BoundaryCornerRadii(min(outlineWidth, outlineHeight) / 2)
        } else {
            let topLeft = corner(cornerTopLeft, min(left, top))
            let topRight = corner(cornerTopRight, min(right, top))
            let bottomLeft = corner(cornerBottomLeft, min(left, bottom))
            let bottomRight = corner(cornerBottomRight, min(right, bottom))
            let distanceTolerance = usesManualWidth && usesManualHeight ? 0 : tolerance
            let nearestRadius = { (horizontal: Double, vertical: Double) -> Double in
                if abs(outlineWidth - outlineHeight) <= distanceTolerance {
                    return horizontal / 2 + vertical / 2
                }
                return outlineWidth < outlineHeight ? horizontal : vertical
            }
            radii = BoundaryCornerRadii(
                minXMinY: cornerTopLeft.mode == .custom ? topLeft : nearestRadius(topRight, bottomLeft),
                maxXMinY: cornerTopRight.mode == .custom ? topRight : nearestRadius(topLeft, bottomRight),
                minXMaxY: cornerBottomLeft.mode == .custom ? bottomLeft : nearestRadius(bottomRight, topLeft),
                maxXMaxY: cornerBottomRight.mode == .custom ? bottomRight : nearestRadius(bottomLeft, topRight))
        }

        // Along the depth axis the outline stays where the last reference is.
        let center = along * centerU + across * centerV + normal * simd_dot(last.point(at: SIMD3(repeating: 0.5)), normal)
        var result = SpatialObjectBoundary(size: SIMD3(outlineWidth, outlineHeight, 0))
        result.apply(SpatialGeometry.translation(center.x, center.y, center.z) * simd_double4x4(orientation),
                     rotation: orientation)
        result.setCorners(radii, continuous: !usesLegacyCorners)
        return result
    }
}

extension EnclosureEffectSettings {
    static var editableChoiceDefinitions: [EffectChoiceDefinition<EnclosureEffectSettings>] {
        [EffectChoiceDefinition("enclosure.shape", \.shape),
         EffectChoiceDefinition("enclosure.cornerTopLeft.mode", \.cornerTopLeft.mode),
         EffectChoiceDefinition("enclosure.cornerTopRight.mode", \.cornerTopRight.mode),
         EffectChoiceDefinition("enclosure.cornerBottomLeft.mode", \.cornerBottomLeft.mode),
         EffectChoiceDefinition("enclosure.cornerBottomRight.mode", \.cornerBottomRight.mode)]
    }

    mutating func visitEditableBooleans(_ visit: (String, inout Bool) -> Void) {
        visit("enclosure.usesUniformPadding", &usesUniformPadding)
        visit("enclosure.usesManualWidth", &usesManualWidth)
        visit("enclosure.usesManualHeight", &usesManualHeight)
        visit("enclosure.usesManualAngle", &usesManualAngle)
        visit("enclosure.usesLegacyCorners", &usesLegacyCorners)
    }
}

public enum EnclosureParameter: String, CaseIterable, Sendable {
    case padding, paddingTopLeft, paddingTopRight, paddingBottomLeft, paddingBottomRight
    case width, height, angle
    case cornerRadiusTopLeft, cornerRadiusTopRight, cornerRadiusBottomLeft, cornerRadiusBottomRight

    public var keyPath: WritableKeyPath<EnclosureEffectSettings, Double> {
        switch self {
        case .padding: \.padding
        case .paddingTopLeft: \.paddingTopLeft
        case .paddingTopRight: \.paddingTopRight
        case .paddingBottomLeft: \.paddingBottomLeft
        case .paddingBottomRight: \.paddingBottomRight
        case .width: \.width
        case .height: \.height
        case .angle: \.angleDegrees
        case .cornerRadiusTopLeft: \.cornerTopLeft.radius
        case .cornerRadiusTopRight: \.cornerTopRight.radius
        case .cornerRadiusBottomLeft: \.cornerBottomLeft.radius
        case .cornerRadiusBottomRight: \.cornerBottomRight.radius
        }
    }

    public var displayName: String {
        switch self {
        case .padding: WStrings.enclosurePadding
        case .paddingTopLeft: WStrings.enclosurePaddingTopLeft
        case .paddingTopRight: WStrings.enclosurePaddingTopRight
        case .paddingBottomLeft: WStrings.enclosurePaddingBottomLeft
        case .paddingBottomRight: WStrings.enclosurePaddingBottomRight
        case .width: WStrings.enclosureWidth
        case .height: WStrings.enclosureHeight
        case .angle: WStrings.angle
        case .cornerRadiusTopLeft: WStrings.enclosureCornerRadiusTopLeft
        case .cornerRadiusTopRight: WStrings.enclosureCornerRadiusTopRight
        case .cornerRadiusBottomLeft: WStrings.enclosureCornerRadiusBottomLeft
        case .cornerRadiusBottomRight: WStrings.enclosureCornerRadiusBottomRight
        }
    }

    /// The width and height names carry their unit.
    public var unit: String {
        switch self {
        case .width, .height: ""
        case .angle: "°"
        default: "px"
        }
    }

    /// Paddings take either sign; a radius takes none below zero.
    public var minimum: Double {
        switch self {
        case .cornerRadiusTopLeft, .cornerRadiusTopRight, .cornerRadiusBottomLeft, .cornerRadiusBottomRight: 0
        default: -.infinity
        }
    }

    public func animationKey(_ id: UUID) -> String {
        EffectAnimationKey.prefix(id) + "enclosure." + rawValue
    }
}

public extension Object {
    /// The layers whose boundaries the object's effects enclose.
    var enclosureLayerIDs: Set<UUID> { allVideoEffects.enclosureLayerIDs }

    mutating func mapEnclosureLayers(_ transform: (UUID) -> UUID?) {
        for scope in effectScopes {
            var effects = self[effects: scope]
            for index in effects.indices {
                guard case var .video(video) = effects[index],
                      case var .enclosure(settings) = video.settings else { continue }
                settings.layerIDs = settings.layerIDs.compactMap(transform)
                video.settings = .enclosure(settings)
                effects[index] = .video(video)
            }
            self[effects: scope] = effects
        }
    }
}

extension Collection where Element == VideoEffect {
    var enclosureLayerIDs: Set<UUID> {
        Set(flatMap { effect -> [UUID] in
            guard case let .enclosure(settings) = effect.settings else { return [] }
            return settings.layerIDs
        })
    }
}
