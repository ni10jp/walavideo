import CoreGraphics
import Foundation
import SwiftUI
import simd

/// Radii of the four corners, named by the sign of the boundary's own axes: `minXMinY` is the
/// corner at the negative end of both.
public struct BoundaryCornerRadii: Equatable, Sendable {
    public var minXMinY: Double
    public var maxXMinY: Double
    public var minXMaxY: Double
    public var maxXMaxY: Double

    public init(minXMinY: Double, maxXMinY: Double, minXMaxY: Double, maxXMaxY: Double) {
        self.minXMinY = minXMinY
        self.maxXMinY = maxXMinY
        self.minXMaxY = minXMaxY
        self.maxXMaxY = maxXMaxY
    }

    public init(_ radius: Double) {
        self.init(minXMinY: radius, maxXMinY: radius, minXMaxY: radius, maxXMaxY: radius)
    }

    var isUniform: Bool { minXMinY == maxXMinY && minXMinY == minXMaxY && minXMinY == maxXMaxY }

    func fitted(in size: CGSize) -> Self {
        Self(minXMinY: fittedBoundaryCornerRadius(minXMinY, in: size),
             maxXMinY: fittedBoundaryCornerRadius(maxXMinY, in: size),
             minXMaxY: fittedBoundaryCornerRadius(minXMaxY, in: size),
             maxXMaxY: fittedBoundaryCornerRadius(maxXMaxY, in: size))
    }
}

/// A boundary with authored dimensions and scale. `transform` maps centered unit coordinates
/// into its containing space and preserves the exact shape even when its axes are sheared.
public struct SpatialObjectBoundary: Equatable, Sendable {
    public private(set) var size: SIMD3<Double>
    public private(set) var cornerRadius: Double
    /// The radius of each corner while they differ; the outline uses `cornerRadius` when nil.
    private var individualCornerRadii: BoundaryCornerRadii?
    /// Apple's continuous corner curve instead of a circular arc.
    public private(set) var usesContinuousCorners = false
    private var outlineSize: CGSize
    public private(set) var scale: SIMD3<Double>
    public private(set) var transform: simd_double4x4
    /// Authored orientation, independent of scale, reflected axes and image Y direction.
    public private(set) var orientation = simd_quatd(angle: 0, axis: SIMD3(0, 0, 1))

    public init(size: SIMD3<Double>, scale: SIMD3<Double> = SIMD3(repeating: 1),
                transform: simd_double4x4 = matrix_identity_double4x4,
                cornerRadius: Double = 0) {
        self.size = size
        self.scale = scale
        outlineSize = CGSize(width: size.x, height: size.y)
        self.cornerRadius = fittedBoundaryCornerRadius(cornerRadius, in: outlineSize)
        self.transform = transform * SpatialGeometry.scale(size.x * scale.x, size.y * scale.y, size.z * scale.z)
    }

    /// A normalized boundary point, with 0 at the negative edge and 0.5 at the center.
    public func point(at normalized: SIMD3<Double>) -> SIMD3<Double> {
        SpatialGeometry.point(normalized - SIMD3(repeating: 0.5), applying: transform)
    }

    /// The radius of every corner, whether they are equal or not.
    public var cornerRadii: BoundaryCornerRadii { individualCornerRadii ?? BoundaryCornerRadii(cornerRadius) }

    /// Outline in the same centered unit coordinates used by the boundary transform.
    public var outline: CGPath {
        let rect = CGRect(x: -0.5, y: -0.5, width: 1, height: 1)
        if individualCornerRadii == nil, !usesContinuousCorners {
            guard cornerRadius > 0 else { return CGPath(rect: rect, transform: nil) }
            return CGPath(roundedRect: rect, cornerWidth: cornerRadius / outlineSize.width,
                          cornerHeight: cornerRadius / outlineSize.height, transform: nil)
        }
        guard outlineSize.width > 0, outlineSize.height > 0 else { return CGPath(rect: rect, transform: nil) }
        let radii = cornerRadii
        // The curve is built at the boundary's own pixel size, then mapped into unit coordinates.
        let pixels = Path(roundedRect: CGRect(origin: .zero, size: outlineSize), cornerRadii: RectangleCornerRadii(
            topLeading: CGFloat(radii.minXMinY), bottomLeading: CGFloat(radii.minXMaxY),
            bottomTrailing: CGFloat(radii.maxXMaxY), topTrailing: CGFloat(radii.maxXMinY)),
            style: usesContinuousCorners ? .continuous : .circular).cgPath
        var toUnit = CGAffineTransform(scaleX: 1 / outlineSize.width, y: 1 / outlineSize.height)
            .concatenating(CGAffineTransform(translationX: -0.5, y: -0.5))
        return pixels.copy(using: &toUnit) ?? CGPath(rect: rect, transform: nil)
    }

    /// Place a raster-coordinate boundary into its Y-down containing space.
    public func placedFromImage(by matrix: simd_double4x4) -> Self {
        var placed = self
        placed.transform = matrix * transform * SpatialGeometry.scale(1, -1, 1)
        // The flip of the unit Y axis moves each radius to the corner it already belonged to.
        placed.individualCornerRadii = individualCornerRadii.map {
            BoundaryCornerRadii(minXMinY: $0.minXMaxY, maxXMinY: $0.maxXMaxY,
                                minXMaxY: $0.minXMinY, maxXMaxY: $0.maxXMinY)
        }
        return placed
    }

    /// Project the boundary using the composition's camera and selection alignment.
    public func projectedOutline(in canvas: CGSize, camera: CameraSettings?,
                                 followsRotation: Bool) throws -> CGPath? {
        let unitRect = CGRect(x: -0.5, y: -0.5, width: 1, height: 1)
        let shape = followsRotation ? outline : CGPath(rect: unitRect, transform: nil)
        let projected: CGPath
        let displayScale: Double
        if camera == nil, transform.columns.0.z == 0, transform.columns.1.z == 0, transform.columns.3.z == 0 {
            var affine = CGAffineTransform(a: transform.columns.0.x, b: transform.columns.0.y,
                c: transform.columns.1.x, d: transform.columns.1.y,
                tx: transform.columns.3.x, ty: transform.columns.3.y)
            guard let path = shape.copy(using: &affine) else { return nil }
            projected = path
            displayScale = min(hypot(affine.a, affine.b) / outlineSize.width, hypot(affine.c, affine.d) / outlineSize.height)
        } else {
            let flip = SpatialGeometry.translation(0, Double(canvas.height), 0) * SpatialGeometry.scale(1, -1, 1)
            let surface = flip * transform
            guard let projection = try PlaneProjection(surface: surface,
                origin: SpatialGeometry.point(.zero, applying: surface), size: canvas, camera: camera)
            else { return nil }
            let threshold = 0.125 / max(1, canvas.width, canvas.height)
            var input: [CGPoint] = []
            shape.flattened(threshold: threshold).applyWithBlock { element in
                if element.pointee.type == .moveToPoint || element.pointee.type == .addLineToPoint {
                    input.append(element.pointee.points[0])
                }
            }
            let points = projection.boundary(of: input)
            guard let first = points.first else { return nil }
            let path = CGMutablePath()
            path.move(to: CGPoint(x: first.x, y: canvas.height - first.y))
            for point in points.dropFirst() { path.addLine(to: CGPoint(x: point.x, y: canvas.height - point.y)) }
            path.closeSubpath()
            projected = path
            let x = projection.project(CGPoint(x: 0.5, y: 0))
            let y = projection.project(CGPoint(x: 0, y: 0.5))
            let center = projection.project(.zero)
            if let center, let x, let y {
                displayScale = min(2 * hypot(x.x - center.x, x.y - center.y) / outlineSize.width,
                                   2 * hypot(y.x - center.x, y.y - center.y) / outlineSize.height)
            } else {
                displayScale = min(projected.boundingBoxOfPath.width / outlineSize.width, projected.boundingBoxOfPath.height / outlineSize.height)
            }
        }
        if followsRotation { return projected }
        let rect = projected.boundingBoxOfPath
        let radius = fittedBoundaryCornerRadius(cornerRadius * displayScale, in: rect.size)
        guard radius > 0 else { return CGPath(rect: rect, transform: nil) }
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    public var axisLengths: SIMD3<Double> {
        SIMD3((0..<3).map { axis in
            let vector = transform[axis]
            return simd_length(SIMD3(vector.x, vector.y, vector.z))
        })
    }

    public func point(atPixelOffset offset: SIMD3<Double>) -> SIMD3<Double> {
        var point = self.point(at: SIMD3(repeating: 0.5))
        let lengths = axisLengths
        let axes = simd_double3x3(orientation)
        for axis in 0..<3 {
            let column = transform[axis]
            let direction = lengths[axis] == 0 ? axes[axis]
                : SIMD3(column.x, column.y, column.z) / lengths[axis]
            point += direction * offset[axis]
        }
        return point
    }

    /// The full map retains rotations, reflections, shear and collapsed axes without decomposition.
    public mutating func apply(_ matrix: simd_double4x4, scale factor: SIMD3<Double> = SIMD3(repeating: 1),
                              rotation: simd_quatd = simd_quatd(angle: 0, axis: SIMD3(0, 0, 1))) {
        transform = matrix * transform
        scale *= factor
        orientation = simd_normalize(rotation * orientation)
    }

    /// Canonical X, Y, Z angles for the same Rz * Ry * Rx convention as SpatialGeometry.
    /// At the pole X is zero; the remaining rotation is represented by Z.
    public var rotationDegrees: SIMD3<Double> {
        let matrix = simd_double3x3(orientation)
        let y = asin(min(1, max(-1, -matrix.columns.0.z)))
        let x: Double
        let z: Double
        if abs(cos(y)) > 1e-10 {
            x = atan2(matrix.columns.1.z, matrix.columns.2.z)
            z = atan2(matrix.columns.0.y, matrix.columns.0.x)
        } else {
            x = 0
            z = atan2(-matrix.columns.1.x, matrix.columns.1.y)
        }
        return SIMD3(x == 0 ? 0 : x, y == 0 ? 0 : y, z == 0 ? 0 : z) * (180 / .pi)
    }

    /// Moves scale into the dimensions while preserving every point of the boundary.
    public mutating func applyScale() {
        size *= SIMD3(abs(scale.x), abs(scale.y), abs(scale.z))
        scale = SIMD3(repeating: 1)
    }

    /// A single radius replaces the whole outline's corners, including any individual ones.
    mutating func setCornerRadius(_ value: Double, in localSize: CGSize) {
        outlineSize = localSize
        cornerRadius = fittedBoundaryCornerRadius(value, in: localSize)
        individualCornerRadii = nil
        usesContinuousCorners = false
    }

    /// Replaces the outline's corners, fitted to the boundary's own size. `cornerRadius` follows the
    /// radii only while they are equal; for different radii it keeps its value.
    mutating func setCorners(_ radii: BoundaryCornerRadii, continuous: Bool) {
        let fitted = radii.fitted(in: outlineSize)
        if fitted.isUniform {
            cornerRadius = fitted.minXMinY
            individualCornerRadii = nil
        } else {
            individualCornerRadii = fitted
        }
        usesContinuousCorners = continuous
    }

    /// Changes the boundary's coverage in the current image coordinates. No matrix inversion is
    /// needed, including when a scale axis has collapsed. Its unscaled size then remains known.
    public mutating func reframe(_ bounds: CGRect, imageToSpace: simd_double4x4) {
        let map = imageToSpace
            * SpatialGeometry.translation(Double(bounds.midX), Double(bounds.midY), 0)
            * SpatialGeometry.scale(Double(bounds.width), Double(bounds.height), 0)
        for axis in 0..<2 where scale[axis] != 0 {
            let edge = map[axis]
            size[axis] = simd_length(SIMD3(edge.x, edge.y, edge.z)) / abs(scale[axis])
        }
        transform = map
        let radii = individualCornerRadii
        let continuous = usesContinuousCorners
        setCornerRadius(cornerRadius, in: bounds.size)
        individualCornerRadii = radii?.fitted(in: bounds.size)
        usesContinuousCorners = continuous
    }
}
