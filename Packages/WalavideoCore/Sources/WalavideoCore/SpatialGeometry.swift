import CoreGraphics
import Foundation
import simd

/// Project-space lengths are pixels; X points right, Y down and Z away from the initial view.
public enum SpatialGeometry {
    public static func translation(_ x: Double, _ y: Double, _ z: Double) -> simd_double4x4 {
        var matrix = matrix_identity_double4x4
        matrix.columns.3 = SIMD4(x, y, z, 1)
        return matrix
    }

    public static func scale(_ x: Double, _ y: Double, _ z: Double) -> simd_double4x4 {
        simd_double4x4(diagonal: SIMD4(x, y, z, 1))
    }

    public static func affine(_ value: CGAffineTransform) -> simd_double4x4 {
        simd_double4x4(columns: (SIMD4(value.a, value.b, 0, 0), SIMD4(value.c, value.d, 0, 0),
                                SIMD4(0, 0, 1, 0), SIMD4(value.tx, value.ty, 0, 1)))
    }

    public static func rotation(x: Double, y: Double, z: Double) -> simd_double4x4 {
        let rx = simd_double4x4(simd_quatd(angle: CyclicDegrees.phase(x) * .pi / 180, axis: SIMD3(1, 0, 0)))
        let ry = simd_double4x4(simd_quatd(angle: CyclicDegrees.phase(y) * .pi / 180, axis: SIMD3(0, 1, 0)))
        let rz = simd_double4x4(simd_quatd(angle: CyclicDegrees.phase(z) * .pi / 180, axis: SIMD3(0, 0, 1)))
        return rz * ry * rx
    }

    public static func point(_ point: SIMD3<Double>, applying matrix: simd_double4x4) -> SIMD3<Double> {
        let result = matrix * SIMD4(point, 1)
        return SIMD3(result.x, result.y, result.z) / result.w
    }
}

/// Image coordinates and their plane in space survive every image-processing stage together.
public struct SpatialPlane: Equatable, Sendable {
    public var matrix = matrix_identity_double4x4
    public var origin: SIMD3<Double>
    public private(set) var imageTransform = CGAffineTransform.identity

    public init(bounds: CGRect) { origin = SIMD3(Double(bounds.midX), Double(bounds.midY), 0) }

    public var isFlat: Bool {
        simd_length(matrix.columns.0 - SIMD4(1, 0, 0, 0)) < 1e-12
            && simd_length(matrix.columns.1 - SIMD4(0, 1, 0, 0)) < 1e-12
            && simd_length(matrix.columns.3 - SIMD4(0, 0, 0, 1)) < 1e-12
    }

    public mutating func apply(imageTransform: CGAffineTransform, spatialTransform: simd_double4x4? = nil) {
        let image = SpatialGeometry.affine(imageTransform)
        let spatial = spatialTransform ?? image
        self.imageTransform = self.imageTransform.concatenating(imageTransform)
        origin = SpatialGeometry.point(origin, applying: spatial)
        // A collapsed image has no area to sample; avoid inverting a singular 2D transform.
        let determinant = imageTransform.a * imageTransform.d - imageTransform.b * imageTransform.c
        matrix = spatial * matrix * (determinant == 0 ? matrix_identity_double4x4 : image.inverse)
    }
}

/// Saved fields and their numeric keys are shared by static editing, animation, Graph and rendering.
public enum PositionParameter: String, CaseIterable, Sendable {
    case x, y, z, rotationX, rotationY, rotationZ, scale, scaleX, scaleY, scaleZ, centerX, centerY, centerZ

    public func animationKey(_ id: UUID) -> String {
        switch self {
        case .x: EffectAnimationKey.positionX(id)
        case .y: EffectAnimationKey.positionY(id)
        case .z: EffectAnimationKey.prefix(id) + "position.z"
        case .rotationZ: EffectAnimationKey.rotation(id)
        case .scale: EffectAnimationKey.scale(id)
        case .scaleX: EffectAnimationKey.scaleX(id)
        case .scaleY: EffectAnimationKey.scaleY(id)
        default: EffectAnimationKey.prefix(id) + "position." + rawValue
        }
    }

    public var keyPath: WritableKeyPath<PositionEffectSettings, Double> {
        switch self {
        case .x: \.x
        case .y: \.y
        case .z: \.z
        case .rotationX: \.rotationXDegrees
        case .rotationY: \.rotationYDegrees
        case .rotationZ: \.rotationDegrees
        case .scale: \.scalePercent
        case .scaleX: \.scaleXPercent
        case .scaleY: \.scaleYPercent
        case .scaleZ: \.scaleZPercent
        case .centerX: \.centerX
        case .centerY: \.centerY
        case .centerZ: \.centerZ
        }
    }
}

public enum PlacementParameter: String, CaseIterable, Sendable {
    case x, y, z, anchorX, anchorY, anchorZ

    public func animationKey(_ id: UUID) -> String {
        EffectAnimationKey.prefix(id) + "placement." + rawValue
    }

    public var keyPath: WritableKeyPath<PlacementEffectSettings, Double> {
        switch self {
        case .x: \.origin.x
        case .y: \.origin.y
        case .z: \.origin.z
        case .anchorX: \.anchor.x
        case .anchorY: \.anchor.y
        case .anchorZ: \.anchor.z
        }
    }
}

public enum SpatialTargetKind: String, Codable, CaseIterable, Sendable {
    case coordinates, layer
}

public enum CameraFocusKind: String, Codable, CaseIterable, Sendable {
    case distance, layer
}

public struct CameraSettings: Codable, Equatable, Hashable, Sendable {
    public var x: Double = 0
    public var y: Double = 0
    public var z: Double = -1024
    public var targetKind: SpatialTargetKind = .coordinates
    public var targetX: Double = 0
    public var targetY: Double = 0
    public var targetZ: Double = 0
    public var targetLayerID: UUID?
    public var rollDegrees: Double = 0
    public var fieldOfViewDegrees: Double
    /// nil means through the last real layer, including empty layers.
    public var lastLayerID: UUID?
    public var depthBlurPercent: Double = 0
    public var focusKind: CameraFocusKind = .distance
    public var focusDistance: Double = 1024
    public var focusLayerID: UUID?

    public init(spaceHeight: Double = 1080) {
        fieldOfViewDegrees = 2 * atan(spaceHeight / 2048) * 180 / .pi
    }
}

public extension Object {
    mutating func convertPositionCenterUnit(_ destination: RadialBlurCenterUnit, effectID: UUID, boundarySize: CGSize) {
        guard let scope = effectScope(containing: effectID),
              let index = self[effects: scope].firstIndex(where: { $0.id == effectID }),
              var effect = self[effects: scope][index].video,
              case var .position(settings) = effect.settings,
              settings.centerUnit != destination, boundarySize.width > 0, boundarySize.height > 0 else { return }
        func convert(_ value: Double, _ length: Double) -> Double {
            destination == .pixels ? (value - 0.5) * length : value / length + 0.5
        }
        settings.centerX = convert(settings.centerX, boundarySize.width)
        settings.centerY = convert(settings.centerY, boundarySize.height)
        settings.centerUnit = destination
        effect.settings = .position(settings)
        self[effects: scope][index] = .video(effect)
        for (parameter, length) in [(PositionParameter.centerX, boundarySize.width), (.centerY, boundarySize.height)] {
            let key = parameter.animationKey(effectID)
            guard var track = animationTimeline?.properties[key] else { continue }
            for index in track.values.indices { track.values[index].value = convert(track.values[index].value, length) }
            animationTimeline?.properties[key] = track
        }
    }
}

public enum CameraParameter: String, CaseIterable, Sendable {
    case x, y, z, targetX, targetY, targetZ, roll, fieldOfView, depthBlur, focusDistance
    public var animationKey: String { "camera." + rawValue }
    public var keyPath: WritableKeyPath<CameraSettings, Double> {
        switch self {
        case .x: \.x
        case .y: \.y
        case .z: \.z
        case .targetX: \.targetX
        case .targetY: \.targetY
        case .targetZ: \.targetZ
        case .roll: \.rollDegrees
        case .fieldOfView: \.fieldOfViewDegrees
        case .depthBlur: \.depthBlurPercent
        case .focusDistance: \.focusDistance
        }
    }
}

public struct ParallelLightSettings: Codable, Equatable, Hashable, Sendable {
    public var azimuthDegrees: Double = 0
    public var elevationDegrees: Double = 45
    public var brightnessPercent: Double = 100
    public var color = OKLCHColor.white
    public var castsShadow = false
    public var lastLayerID: UUID?
    public static let colorTarget = AnimatedColorTarget(rawValue: "light.color")
    public init() {}
}

public enum ParallelLightParameter: String, CaseIterable, Sendable {
    case azimuth, elevation, brightness
    public var animationKey: String { "light." + rawValue }
    public var keyPath: WritableKeyPath<ParallelLightSettings, Double> {
        switch self {
        case .azimuth: \.azimuthDegrees
        case .elevation: \.elevationDegrees
        case .brightness: \.brightnessPercent
        }
    }
}

/// A plane's projection before sampling its image. Matrices are evaluated data, never saved.
public struct PlaneProjection {
    public let imageToScreen: simd_double3x3
    public let screenToImage: simd_double3x3
    /// Camera distance = dot(distance, [image.x, image.y, 1]).
    public let distance: SIMD3<Double>
    public let nearDistance: Double

    public init?(surface: simd_double4x4, origin: SIMD3<Double>, size: CGSize,
                camera: CameraSettings? = nil) throws {
        let view = try SpatialView(origin: origin, size: size, camera: camera)
        let rows = (view.worldToScreen * surface).transpose
        let hx = SIMD3(rows.columns.0.x, rows.columns.0.y, rows.columns.0.w)
        let hy = SIMD3(rows.columns.1.x, rows.columns.1.y, rows.columns.1.w)
        let hw = SIMD3(rows.columns.3.x, rows.columns.3.y, rows.columns.3.w)
        nearDistance = view.nearDistance
        imageToScreen = simd_double3x3(rows: [hx, hy, hw])
        distance = hw
        let determinant = simd_determinant(imageToScreen)
        guard determinant.isFinite else { throw CocoaError(.coderInvalidValue) }
        guard determinant != 0 else { return nil }
        screenToImage = imageToScreen.inverse
    }

    public func project(_ point: CGPoint) -> CGPoint? {
        let p = SIMD3(Double(point.x), Double(point.y), 1)
        let d = simd_dot(distance, p)
        guard d > 0, d >= nearDistance else { return nil }
        let q = imageToScreen * p
        return CGPoint(x: q.x / q.z, y: q.y / q.z)
    }

    /// Current surface commands are sampled at the magnification of this projection, with no
    /// access to the source object or to any later processing stage.
    public func rasterScale(in bounds: CGRect, visibleIn viewport: CGRect) -> Double {
        let visible = visibleImageBounds(in:bounds,visibleIn:viewport)
        var points = [CGPoint(x: visible.midX, y: visible.midY)]
        for x in [bounds.minX, bounds.maxX] { for y in [bounds.minY, bounds.maxY] { points.append(CGPoint(x:x,y:y)) } }
        for x in [viewport.minX, viewport.midX, viewport.maxX] {
            for y in [viewport.minY, viewport.midY, viewport.maxY] {
                let q = screenToImage * SIMD3(x,y,1)
                if q.z != 0 { let p = CGPoint(x:q.x/q.z,y:q.y/q.z); if bounds.contains(p) { points.append(p) } }
            }
        }
        var scale = 1.0
        for p in points {
            guard let screen = project(p), viewport.insetBy(dx:-1,dy:-1).contains(screen) else { continue }
            let q = imageToScreen * SIMD3(p.x,p.y,1)
            let a = (imageToScreen.columns.0 * q.z - q * imageToScreen.columns.0.z) / (q.z*q.z)
            let b = (imageToScreen.columns.1 * q.z - q * imageToScreen.columns.1.z) / (q.z*q.z)
            let aa = a.x*a.x+a.y*a.y, bb = b.x*b.x+b.y*b.y, ab = a.x*b.x+a.y*b.y
            let magnitude = sqrt((aa+bb+sqrt((aa-bb)*(aa-bb)+4*ab*ab))/2)
            if magnitude.isFinite { scale = max(scale,magnitude) }
        }
        return scale
    }

    public func visibleImageBounds(in bounds: CGRect, visibleIn viewport: CGRect) -> CGRect {
        let rows = imageToScreen.transpose
        let x = rows.columns.0, y = rows.columns.1, w = rows.columns.2
        let clips = [x-viewport.minX*w,viewport.maxX*w-x,y-viewport.minY*w,viewport.maxY*w-y,
                     w-SIMD3(0,0,nearDistance)]
        var points = [CGPoint(x:bounds.minX,y:bounds.minY),CGPoint(x:bounds.maxX,y:bounds.minY),
                      CGPoint(x:bounds.maxX,y:bounds.maxY),CGPoint(x:bounds.minX,y:bounds.maxY)]
        for clip in clips {
            var output: [CGPoint] = []
            for index in points.indices {
                let a = points[index], b = points[(index+1)%points.count]
                let da = simd_dot(clip,SIMD3(a.x,a.y,1)), db = simd_dot(clip,SIMD3(b.x,b.y,1))
                if da >= 0 { output.append(a) }
                if (da >= 0) != (db >= 0) { let t = da/(da-db); output.append(CGPoint(x:a.x+(b.x-a.x)*t,y:a.y+(b.y-a.y)*t)) }
            }
            points = output
        }
        guard let first = points.first else { return .null }
        return points.dropFirst().reduce(CGRect(origin:first,size:.zero)) { $0.union(CGRect(origin:$1,size:.zero)) }
    }

    /// Clip in image coordinates before perspective division; a clipped rectangle need not have four corners.
    public func boundary(of rect: CGRect) -> [CGPoint] {
        boundary(of: [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                      CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)])
    }

    public func boundary(of input: [CGPoint]) -> [CGPoint] {
        var polygon: [CGPoint] = []
        for index in input.indices {
            let a = input[index], b = input[(index + 1) % input.count]
            let da = simd_dot(distance, SIMD3(a.x, a.y, 1)) - nearDistance
            let db = simd_dot(distance, SIMD3(b.x, b.y, 1)) - nearDistance
            if da >= 0 { polygon.append(a) }
            if (da >= 0) != (db >= 0) {
                let t = da / (da - db)
                polygon.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            }
        }
        return polygon.compactMap { p in
            let q = imageToScreen * SIMD3(Double(p.x), Double(p.y), 1)
            guard q.z > 0 else { return nil }
            return CGPoint(x: q.x / q.z, y: q.y / q.z)
        }
    }
}

/// Homogeneous screen coordinates and positive view distance for arbitrary surface points.
public struct SpatialView {
    public let worldToScreen: simd_double4x4
    public let nearDistance: Double
    public init(origin: SIMD3<Double>, size: CGSize, camera: CameraSettings?) throws {
        let hx: SIMD4<Double>, hy: SIMD4<Double>, depth: SIMD4<Double>
        if let camera {
            guard camera.fieldOfViewDegrees > 0, camera.fieldOfViewDegrees < 180 else { throw CocoaError(.coderInvalidValue) }
            let eye = SIMD3(camera.x, camera.y, camera.z)
            let aim = SIMD3(camera.targetX, camera.targetY, camera.targetZ)
            let length = simd_length(aim - eye)
            guard length > 0, length.isFinite else { throw CocoaError(.coderInvalidValue) }
            let forward = (aim - eye) / length
            var right = simd_cross(SIMD3<Double>(0, 1, 0), forward)
            right = simd_length_squared(right) == 0 ? SIMD3(1, 0, 0) : simd_normalize(right)
            let down = simd_cross(forward, right)
            let roll = CyclicDegrees.phase(camera.rollDegrees) * .pi / 180
            let horizontal = right * cos(roll) + down * sin(roll)
            let vertical = down * cos(roll) - right * sin(roll)
            let center = SIMD2(Double(size.width / 2), Double(size.height / 2))
            func row(_ axis: SIMD3<Double>) -> SIMD4<Double> {
                SIMD4(axis.x, -axis.y, axis.z, simd_dot(axis, SIMD3(-center.x, center.y, 0) - eye))
            }
            let focal = center.y / tan(camera.fieldOfViewDegrees * .pi / 360)
            depth = row(forward)
            hx = focal * row(horizontal) + center.x * depth
            hy = -focal * row(vertical) + center.y * depth
            nearDistance = focal * 0.05
        } else {
            hx = SIMD4(1024, 0, origin.x, 0)
            hy = SIMD4(0, 1024, origin.y, 0)
            depth = SIMD4(0, 0, 1, 1024)
            nearDistance = 0
        }
        worldToScreen = simd_double4x4(rows: [hx, hy, depth, depth])
    }
}
