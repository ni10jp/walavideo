import CoreGraphics
import Foundation
import simd

/// プロジェクト座標上のオブジェクト境界。点は左上・右上・右下・左下の順。
public struct ObjectBoundary: Equatable {
    public var points: [CGPoint]

    public init(points: [CGPoint]) {
        precondition(points.count == 4, "ObjectBoundary requires four points")
        self.points = points
    }

    public init(rect: CGRect) {
        self.init(points: Self.corners(of: rect))
    }

    public var bounds: CGRect {
        guard let first = points.first else { return .null }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// 境界内の正規化点。回転境界では四辺形内を双線形補間する。
    public func point(at normalized: CGPoint) -> CGPoint {
        let top = Self.interpolate(points[0], points[1], amount: normalized.x)
        let bottom = Self.interpolate(points[3], points[2], amount: normalized.x)
        return Self.interpolate(top, bottom, amount: normalized.y)
    }

    public func applying(_ transform: CGAffineTransform) -> ObjectBoundary {
        ObjectBoundary(points: points.map { $0.applying(transform) })
    }

    public var axisAligned: ObjectBoundary { ObjectBoundary(rect: bounds) }

    private static func interpolate(_ start: CGPoint, _ end: CGPoint, amount: CGFloat) -> CGPoint {
        CGPoint(
            x: start.x + (end.x - start.x) * amount,
            y: start.y + (end.y - start.y) * amount
        )
    }

    private static func corners(of rect: CGRect) -> [CGPoint] {
        [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.maxY),
        ]
    }
}

/// 描画・選択枠・配置基準で共有する、1オブジェクト分の解決済み幾何。
public struct ResolvedObjectPlacement: Equatable {
    private var localSpatialBoundary: SpatialObjectBoundary
    /// The same evaluated boundary placed in its containing space.
    public var spatialBoundary: SpatialObjectBoundary {
        var result = localSpatialBoundary
        result.apply(spatialTransform, rotation: spatialOrientation)
        return result
    }
    public var localBounds: CGRect
    public var localAnchor: CGPoint
    public var target: CGPoint
    public var drawingTransform: CGAffineTransform
    public var spatialTransform: simd_double4x4
    public var spatialOrientation: simd_quatd
    public var objectBoundaryTransform: CGAffineTransform
    public var visualBoundary: ObjectBoundary
    public var objectBoundary: ObjectBoundary
    public var effectiveScale: Double
    public var effectiveRotationDegrees: Double
    public var boundaryRotationDegrees: Double
    public var boundaryFollowsRotation: Bool

    public init(
        localBounds: CGRect,
        localAnchor: CGPoint,
        target: CGPoint,
        drawingTransform: CGAffineTransform,
        objectBoundaryTransform: CGAffineTransform,
        visualBoundary: ObjectBoundary,
        objectBoundary: ObjectBoundary,
        effectiveScale: Double,
        effectiveRotationDegrees: Double,
        boundaryRotationDegrees: Double,
        boundaryFollowsRotation: Bool,
        localSpatialBoundary: SpatialObjectBoundary? = nil
    ) {
        self.localSpatialBoundary = localSpatialBoundary ?? SpatialObjectBoundary(
            size: SIMD3(Double(localBounds.width), Double(localBounds.height), 0),
            transform: SpatialGeometry.translation(Double(localBounds.midX), Double(localBounds.midY), 0))
        self.localBounds = localBounds
        self.localAnchor = localAnchor
        self.target = target
        self.drawingTransform = drawingTransform
        self.spatialTransform = SpatialGeometry.affine(drawingTransform)
        self.spatialOrientation = simd_quatd(SpatialGeometry.rotation(x: 0, y: 0, z: effectiveRotationDegrees))
        self.objectBoundaryTransform = objectBoundaryTransform
        self.visualBoundary = visualBoundary
        self.objectBoundary = objectBoundary
        self.effectiveScale = effectiveScale
        self.effectiveRotationDegrees = effectiveRotationDegrees
        self.boundaryRotationDegrees = boundaryRotationDegrees
        self.boundaryFollowsRotation = boundaryFollowsRotation
    }
}

/// オブジェクト配置の純関数（プレビューと書き出しで共有）。
/// → [docs/features/layout-rendering.md]
public enum ObjectPlacement {
    /// 描画サイズ。生メディアは常に元ピクセルサイズ（背景/非背景の分岐はしない）。
    public static func objectDrawSize(
        for object: Object,
        projectSize: CGSize,
        mediaPixelSize: (MediaRef) -> CGSize?,
        spacePixelSize: (UUID) -> CGSize,
        textLayoutSize: (TextSpec) -> CGSize? = { _ in nil }
    ) -> CGSize {
        switch object.kind {
        case .shape:
            return shapeSize(object.shape, projectSize: projectSize)
        case .spaceReference:
            return object.spaceID.map(spacePixelSize) ?? .zero
        case .image, .vectorImage, .video:
            if let media = object.media {
                return mediaPixelSize(media) ?? .zero
            }
            return .zero
        case .text:
            guard let text = object.text else { return .zero }
            return textLayoutSize(text) ?? projectSize
        default:
            return projectSize
        }
    }

    public static func shapeSize(_ shape: ShapeSpec?, projectSize: CGSize) -> CGSize {
        guard let shape else { return projectSize }
        if shape.kind.fillsProject { return projectSize }
        if shape.kind == .path || shape.kind == .svg {
            let box = shape.geometryBox
            return box.isNull ? .zero : box.size
        }
        return CGSize(width: shape.resolvedWidth, height: shape.resolvedHeight)
    }

    /// 実際の基準境界から配置原点と回転追従を解決する。
    public static func resolvedPlacement(
        localBounds: CGRect,
        relativeOrigin: CGPoint,
        anchor: CGPoint,
        projectSize: CGSize,
        base: ResolvedObjectPlacement? = nil,
        localObjectBoundary: ObjectBoundary? = nil,
        localAnchor: CGPoint? = nil,
        effectSyncedRotationDegrees: Double = 0,
        effectSyncsObjectBounds: Bool = false,
        localSpatialBoundary: SpatialObjectBoundary? = nil
    ) -> ResolvedObjectPlacement {
        // 退避が必要なのは null／非有限の境界だけ。幅または高さが
        // 0 の正当な境界はその軸だけを 0 のまま保持する。両軸を
        // 1×1 に置き換えると、ゼロでない側まで失われ、アンカー・
        // オブジェクト境界・選択枠のもう一方の軸が壊れる。
        let standardizedBounds = localBounds.standardized
        let isFiniteBounds = standardizedBounds.minX.isFinite
            && standardizedBounds.minY.isFinite
            && standardizedBounds.width.isFinite
            && standardizedBounds.height.isFinite
        let safeBounds: CGRect = standardizedBounds.isNull || !isFiniteBounds
            ? CGRect(origin: .zero, size: CGSize(width: 1, height: 1))
            : standardizedBounds
        let baseBoundary = base?.objectBoundary
            ?? ObjectBoundary(rect: CGRect(origin: .zero, size: projectSize))
        let placementOrigin = baseBoundary.point(at: relativeOrigin)
        let inheritedRotation = base?.boundaryFollowsRotation == true
            ? (base?.boundaryRotationDegrees ?? 0)
            : 0
        let localObjectBoundary = localObjectBoundary ?? ObjectBoundary(rect: safeBounds)
        let localAnchor = localAnchor ?? localObjectBoundary.point(at: anchor)
        let drawingTransform = affineTransform(
            localAnchor: localAnchor,
            target: placementOrigin,
            rotationDegrees: inheritedRotation
        )
        let visualBoundary = localObjectBoundary.applying(drawingTransform)
        let boundaryRotation = inheritedRotation
            + effectSyncedRotationDegrees
        let objectBoundary = effectSyncsObjectBounds ? visualBoundary : visualBoundary.axisAligned
        return ResolvedObjectPlacement(
            localBounds: safeBounds,
            localAnchor: localAnchor,
            target: placementOrigin,
            drawingTransform: drawingTransform,
            objectBoundaryTransform: drawingTransform,
            visualBoundary: visualBoundary,
            objectBoundary: objectBoundary,
            effectiveScale: 1,
            effectiveRotationDegrees: inheritedRotation,
            boundaryRotationDegrees: boundaryRotation,
            boundaryFollowsRotation: effectSyncsObjectBounds,
            localSpatialBoundary: localSpatialBoundary
        )
    }

    private static func affineTransform(
        localAnchor: CGPoint,
        target: CGPoint,
        rotationDegrees: Double
    ) -> CGAffineTransform {
        let radians = CGFloat(CyclicDegrees.phase(rotationDegrees) * .pi / 180)
        let cosine = cos(radians)
        let sine = sin(radians)
        let a = cosine
        let b = sine
        let c = -sine
        let d = cosine
        return CGAffineTransform(
            a: a,
            b: b,
            c: c,
            d: d,
            tx: target.x - a * localAnchor.x - c * localAnchor.y,
            ty: target.y - b * localAnchor.x - d * localAnchor.y
        )
    }

    /// スペース内のフレームから求める生メディアの再生秒。
    public static func mediaLocalSeconds(
        object: Object,
        currentFrame: Int,
        frameRate: Double
    ) -> Double {
        let fps = max(frameRate, 0.001)
        let localStart = object.startFrame
        return Double(currentFrame - localStart) / fps
    }
}
