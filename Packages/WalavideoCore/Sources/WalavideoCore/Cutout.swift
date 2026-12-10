import CoreGraphics
import Foundation

/// A shape owned by this effect; its offset is relative to the current boundary centre.
public struct ShapeCutoutSettings: Codable, Sendable, Equatable, Hashable {
    public var shape: ShapeSpec
    public var x: Double
    public var y: Double
    public var isInverted: Bool

    public init(shape: ShapeSpec, x: Double = 0, y: Double = 0, isInverted: Bool = false) {
        self.shape = shape
        self.x = x
        self.y = y
        self.isInverted = isInverted
    }
}

/// Distances from the four current boundary edges. Negative values expand the allowed area, which
/// the drawing's edge pixels fill when the edges are extended, as a blur extends them.
public struct ClippingSettings: Codable, Sendable, Equatable, Hashable {
    public var top: Double
    public var bottom: Double
    public var left: Double
    public var right: Double
    public var extendsEdges: Bool

    public init(top: Double = 0, bottom: Double = 0, left: Double = 0, right: Double = 0,
                extendsEdges: Bool = false) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
        self.extendsEdges = extendsEdges
    }
}

public enum ShapeCutoutParameter: String, CaseIterable, Sendable {
    case width, height, aspectRatio, cornerRadius, cornerRadiusTopLeft, cornerRadiusTopRight, cornerRadiusBottomLeft, cornerRadiusBottomRight, polygonSides, x, y

    public var keyPath: WritableKeyPath<ShapeCutoutSettings, Double> {
        switch self {
        case .width: \.shape.width
        case .height: \.shape.height
        case .aspectRatio: \.shape.aspectRatio
        case .cornerRadius: \.shape.cornerRadius
        case .cornerRadiusTopLeft: \.shape.cornerRadiusTopLeft
        case .cornerRadiusTopRight: \.shape.cornerRadiusTopRight
        case .cornerRadiusBottomLeft: \.shape.cornerRadiusBottomLeft
        case .cornerRadiusBottomRight: \.shape.cornerRadiusBottomRight
        case .polygonSides: \.shape.polygonSides

        case .x: \.x
        case .y: \.y
        }
    }

    public func animationKey(_ id: UUID) -> String {
        EffectAnimationKey.prefix(id) + "shapeCutout." + rawValue
    }
}

public enum ClippingParameter: String, CaseIterable, Sendable {
    case top, bottom, left, right

    public var keyPath: WritableKeyPath<ClippingSettings, Double> {
        switch self {
        case .top: \.top
        case .bottom: \.bottom
        case .left: \.left
        case .right: \.right
        }
    }

    public func animationKey(_ id: UUID) -> String {
        EffectAnimationKey.prefix(id) + "clipping." + rawValue
    }
}
