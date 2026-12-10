import SwiftUI
import WalavideoCore

/// The same complete shape specification used by objects, masks and effect inputs.
struct AppleShape: Shape {
    var shape: ShapeSpec

    init(_ shape: ShapeSpec = ShapeSpec()) {
        self.shape = shape
    }

    func path(in rect: CGRect) -> Path {
        ShapePathBuilder.path(for: shape, in: rect)
    }
}
