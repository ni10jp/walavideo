import CoreGraphics
import Foundation

/// The region where the processed composition replaces its input. Its position is
/// independent of the image transformations in the object's effect list.
public struct PartialEffectSettings: Codable, Sendable, Equatable {
    public var shape: ShapeSpec
    public var x: Double
    public var y: Double

    public init(shape: ShapeSpec = ShapeSpec(), x: Double = 0, y: Double = 0) {
        self.shape = shape
        self.x = x
        self.y = y
    }

    public func bounds(in projectSize: CGSize) -> CGRect {
        let size = ObjectPlacement.shapeSize(shape, projectSize: projectSize)
        return CGRect(
            x: (projectSize.width - size.width) / 2 + x,
            y: (projectSize.height - size.height) / 2 + y,
            width: size.width,
            height: size.height
        )
    }
}

/// Capture settings belong to the object, not to any effect in its list.
public struct ScreenCopySettings: Codable, Sendable, Equatable {
    public var preservesAlpha: Bool
    public var clearsSource: Bool

    public init(preservesAlpha: Bool = true, clearsSource: Bool = true) {
        self.preservesAlpha = preservesAlpha
        self.clearsSource = clearsSource
    }
}
