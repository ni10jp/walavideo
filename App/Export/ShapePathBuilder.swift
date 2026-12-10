import CoreGraphics
import CoreImage
import Foundation
import SwiftUI
import WalavideoCore

struct ShapeStrokeFillGeometry {
    let path: CGPath
    let usesEvenOddFill: Bool

    var boundingBoxOfPath: CGRect { path.boundingBoxOfPath }

    func contains(_ point: CGPoint) -> Bool {
        path.contains(point, using: usesEvenOddFill ? .evenOdd : .winding)
    }

    func contains(_ point: CGPoint, using _: CGPathFillRule) -> Bool {
        contains(point)
    }
}

/// Apple 純正の角丸をプレビュと書き出しで共有する正準経路。
enum ShapePathBuilder {
    private final class MaskKey: NSObject {
        let shape: ShapeSpec
        let coordinates: [CGFloat]
        let colorSpace: CGColorSpace

        init(shape: ShapeSpec, size: CGSize, extent: CGRect, colorSpace: CGColorSpace) {
            self.shape = shape
            coordinates = [size.width, size.height, extent.origin.x, extent.origin.y, extent.width, extent.height]
            self.colorSpace = colorSpace
        }

        override var hash: Int {
            var hasher = Hasher()
            hasher.combine(shape)
            hasher.combine(coordinates)
            hasher.combine(ObjectIdentifier(colorSpace))
            return hasher.finalize()
        }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? MaskKey else { return false }
            return shape == other.shape && coordinates == other.coordinates
                && colorSpace === other.colorSpace
        }
    }

    // NSCache synchronizes concurrent access and may discard regenerable masks.
    private final class MaskCache: @unchecked Sendable {
        let images = NSCache<MaskKey, CIImage>()
    }
    private static let maskCache = MaskCache()

    /// Rasterize only the finite input canvas, even when the shape extends far outside it.
    static func mask(for shape: ShapeSpec, in rect: CGRect,
                     transform: CGAffineTransform = .identity, extent: CGRect,
                     colorSpace: CGColorSpace) -> CIImage? {
        guard !extent.isEmpty else { return CIImage.empty() }
        let localRect = CGRect(origin: .zero, size: rect.size)
        return rasterized(regions(for: shape, in: localRect), shape: shape, in: rect,
                          transform: transform, extent: extent, colorSpace: colorSpace)
    }

    /// The mask of an outline given in centred unit coordinates, as a boundary supplies it, so that
    /// the mask and the boundary's own outline are one path.
    static func mask(outline: CGPath, in rect: CGRect,
                     transform: CGAffineTransform = .identity, extent: CGRect,
                     colorSpace: CGColorSpace) -> CIImage? {
        guard !extent.isEmpty else { return CIImage.empty() }
        var toLocal = CGAffineTransform(scaleX: rect.width, y: rect.height)
            .concatenating(CGAffineTransform(translationX: rect.width / 2, y: rect.height / 2))
        guard let local = outline.copy(using: &toLocal) else { return nil }
        return rasterized([local], shape: nil, in: rect, transform: transform, extent: extent, colorSpace: colorSpace)
    }

    /// `shape` keys the cache and supplies per-point opacity; a bare outline has neither.
    private static func rasterized(_ localPaths: [CGPath], shape: ShapeSpec?, in rect: CGRect,
                                   transform: CGAffineTransform, extent: CGRect,
                                   colorSpace: CGColorSpace) -> CIImage? {
        let localRect = CGRect(origin: .zero, size: rect.size)
        let localBounds = localPaths.reduce(CGRect.null) { $0.union($1.boundingBoxOfPath) }
        guard localPaths.contains(where: { !$0.isEmpty }) else { return CIImage(color: .clear).cropped(to: extent) }
        let position = CGAffineTransform(translationX: rect.minX, y: rect.minY).concatenating(transform)
        // Include a pixel around the path for antialiasing, restricted to the input's needed area.
        // A line reaches past its box by its stroke, so the path's own extent is included.
        let canvas = extent.applying(position.inverted())
            .intersection(localRect.union(localBounds).insetBy(dx: -1, dy: -1)).integral
        guard !canvas.isEmpty else { return CIImage(color: .clear).cropped(to: extent) }
        guard canvas.width.isFinite, canvas.height.isFinite,
              canvas.width < CGFloat(Int.max), canvas.height < CGFloat(Int.max)
        else { return nil }
        let key = shape.map { MaskKey(shape: $0, size: rect.size, extent: canvas, colorSpace: colorSpace) }
        if let key, let image = maskCache.images.object(forKey: key) {
            return image.samplingLinear().transformed(by: position)
                .composited(over: CIImage(color: .clear).cropped(to: extent)).cropped(to: extent)
        }
        guard let context = EffectFrameRasterizer.makeContext(
            width: Int(canvas.width), height: Int(canvas.height), colorSpace: colorSpace
        ) else { return nil }
        context.clear(CGRect(origin: .zero, size: canvas.size))
        context.translateBy(x: -canvas.minX, y: -canvas.minY)
        if let shape, let opacity = opacityMap(for: shape, in: localRect, canvas: canvas) {
            context.clip(to: canvas, mask: opacity)
        }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        for path in localPaths {
            context.addPath(path)
            context.fillPath()
        }
        guard let bitmap = context.makeImage() else { return nil }
        let image = CIImage(cgImage: bitmap).transformed(by: CGAffineTransform(
            translationX: canvas.minX, y: canvas.minY
        ))
        if let key { maskCache.images.setObject(image, forKey: key) }
        return image.samplingLinear().transformed(by: position)
            .composited(over: CIImage(color: .clear).cropped(to: extent)).cropped(to: extent)
    }

    static func path(for shape: ShapeSpec, in rect: CGRect) -> Path {
        path(for: shape, in: rect, cornerRadiusOffset: 0)
    }

    /// 前景の領域を、箱の原点が `rect` の原点に来るよう動かして返す。領域ごとに別々に塗る。
    static func regions(for shape: ShapeSpec, in rect: CGRect) -> [CGPath] {
        guard shape.kind == .path || shape.kind == .svg else { return [path(for: shape, in: rect).cgPath] }
        let outline = pathOutline(for: shape)
        guard !outline.box.isNull else { return [] }
        var move = CGAffineTransform(translationX: rect.minX - outline.box.minX, y: rect.minY - outline.box.minY)
        return outline.regions.compactMap { $0.copy(using: &move) }
    }

    private static func path(
        for shape: ShapeSpec,
        in rect: CGRect,
        cornerRadiusOffset: CGFloat
    ) -> Path {
        switch shape.kind {
        case .background:
            return Path(rect)
        case .path, .svg:
            let combined = CGMutablePath()
            for region in regions(for: shape, in: rect) { combined.addPath(region) }
            return Path(combined)
        case .ellipse:
            return Path(ellipseIn: rect)
        case .polygon:
            let count = max(3, shape.polygonVertexCount)
            var result = Path()
            for i in 0..<count {
                let angle = Double(i) * 2 * Double.pi / Double(count) - Double.pi / 2
                let point = CGPoint(x: rect.midX + rect.width * cos(angle) / 2,
                                    y: rect.midY + rect.height * sin(angle) / 2)
                if i == 0 { result.move(to: point) } else { result.addLine(to: point) }
            }
            result.closeSubpath()
            return result
        case .rectangle:
            if shape.usesIndividualCornerRadii {
                func radius(_ value: Double) -> CGFloat { max(0, CGFloat(value) + cornerRadiusOffset) }
                return Path(roundedRect: rect, cornerRadii: RectangleCornerRadii(
                    topLeading: radius(shape.cornerRadiusTopLeft),
                    bottomLeading: radius(shape.cornerRadiusBottomLeft),
                    bottomTrailing: radius(shape.cornerRadiusBottomRight),
                    topTrailing: radius(shape.cornerRadiusTopRight)),
                    style: shape.legacyCorner ? .circular : .continuous)
            }
            let radius = max(0, CGFloat(shape.cornerRadius) + cornerRadiusOffset)
            guard radius > 0 else { return Path(rect) }
            return Path(
                roundedRect: rect,
                cornerRadius: radius,
                style: shape.legacyCorner ? .circular : .continuous
            )
        }
    }

    private final class OutlineKey: NSObject {
        let shape: ShapeSpec
        init(_ shape: ShapeSpec) { self.shape = shape }
        override var hash: Int { shape.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? OutlineKey)?.shape == shape }
    }

    private final class Outline {
        /// 前景の領域。各領域は別々に塗る。
        let regions: [CGPath]
        /// 点ごとの不透明度を描く断片。不透明度が1でない点がないときは空。
        let pieces: [VariableStroke.OpacityPiece]
        /// 中心線の外接矩形。図形の箱はこの大きさで、原点がこの左上に置かれる。
        let box: CGRect
        init(regions: [CGPath], pieces: [VariableStroke.OpacityPiece], box: CGRect) {
            self.regions = regions
            self.pieces = pieces
            self.box = box
        }
    }

    // 輪郭化は線の長さに応じて重いので、同じ図形の値では1回だけ求める。NSCache は並行アクセスに対して同期する。
    private final class OutlineCache: @unchecked Sendable {
        let outlines = NSCache<OutlineKey, Outline>()
    }
    private static let outlineCache = OutlineCache()

    private static func pathOutline(for shape: ShapeSpec) -> Outline {
        let key = OutlineKey(shape)
        if let cached = outlineCache.outlines.object(forKey: key) { return cached }
        let outline: Outline
        if shape.kind == .svg {
            outline = Outline(regions: shape.foregroundRegions, pieces: [], box: shape.geometryBox)
        } else {
            let geometry = shape.strokeGeometry
            outline = Outline(regions: [geometry.outline], pieces: geometry.pieces, box: shape.geometryBox)
        }
        outlineCache.outlines.setObject(outline, forKey: key)
        return outline
    }

    /// 点ごとの不透明度を表すグレー画像。断片を最大値で合成するので、結合や交差の重なりで透明度が二重にならない。
    /// 縁のアンチエイリアスが被覆と二重に掛からないよう、各断片は外側へ0.75px広げて同じ値で塗る。
    /// クリップのマスクに使えるのは8ビットのグレー画像だけ(16ビットは常に不透明になる)。
    private static func opacityMap(for shape: ShapeSpec, in localRect: CGRect, canvas: CGRect) -> CGImage? {
        guard shape.kind == .path else { return nil }
        let outline = pathOutline(for: shape)
        guard !outline.pieces.isEmpty, !outline.box.isNull else { return nil }
        let gray = CGColorSpaceCreateDeviceGray()
        guard let context = CGContext(
            data: nil, width: Int(canvas.width), height: Int(canvas.height), bitsPerComponent: 8,
            bytesPerRow: 0, space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(colorSpace: gray, components: [0, 1])!)
        context.fill(CGRect(origin: .zero, size: canvas.size))
        context.translateBy(x: -canvas.minX + localRect.minX - outline.box.minX,
                            y: -canvas.minY + localRect.minY - outline.box.minY)
        context.setBlendMode(.lighten)
        func color(_ value: Double) -> CGColor { CGColor(colorSpace: gray, components: [CGFloat(value), 1])! }
        for piece in outline.pieces {
            let polygon = CGMutablePath()
            polygon.addLines(between: piece.polygon)
            polygon.closeSubpath()
            let ring = polygon.copy(strokingWithWidth: 1.5, lineCap: .butt, lineJoin: .miter, miterLimit: 10)
            let gradient = piece.opacityFrom == piece.opacityTo || piece.from == piece.to ? nil
                : CGGradient(colorsSpace: gray, colors: [color(piece.opacityFrom), color(piece.opacityTo)] as CFArray,
                             locations: [0, 1])
            for region in [polygon, ring] {
                context.saveGState()
                context.addPath(region)
                context.clip(using: .winding)
                if let gradient {
                    context.drawLinearGradient(gradient, start: piece.from, end: piece.to,
                                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                } else {
                    context.setFillColor(color(piece.opacityFrom))
                    context.fill(region.boundingBoxOfPath)
                }
                context.restoreGState()
            }
        }
        return context.makeImage()
    }

    /// 図形が箱の外へはみ出す最大の幅。線の端と線幅のぶん。
    static func overflow(for shape: ShapeSpec, size: CGSize) -> CGFloat {
        let rect = CGRect(origin: .zero, size: size)
        let box = cgPath(for: shape, in: rect).boundingBoxOfPath
        guard !box.isNull else { return 0 }
        return max(0, rect.minX - box.minX, rect.minY - box.minY, box.maxX - rect.maxX, box.maxY - rect.maxY)
    }

    static func cgPath(for shape: ShapeSpec, in rect: CGRect) -> CGPath {
        path(for: shape, in: rect).cgPath
    }

    static func strokeFillPath(
        for shape: ShapeSpec,
        settings: OutlineEffectSettings,
        in rect: CGRect
    ) -> ShapeStrokeFillGeometry? {
        let width = CGFloat(max(0, settings.width))
        guard width > 0 else { return nil }
        let sourcePath = cgPath(for: shape, in: rect)
        switch settings.position {
        case .center:
            let stroked = sourcePath.copy(
                strokingWithWidth: width,
                lineCap: .butt,
                lineJoin: CGLineJoin(settings.lineJoin),
                miterLimit: CGFloat(miterLimit(for: settings.miterLimitAngleDegrees))
            )
            return ShapeStrokeFillGeometry(path: stroked, usesEvenOddFill: false)

        case .inside:
            let innerRect = rect.insetBy(dx: width, dy: width)
            guard innerRect.width > 0, innerRect.height > 0 else {
                return ShapeStrokeFillGeometry(path: sourcePath, usesEvenOddFill: false)
            }
            let innerPath = path(
                for: shape,
                in: innerRect,
                cornerRadiusOffset: shape.hasRoundedCorners ? -width : 0
            ).cgPath
            return ring(outer: sourcePath, inner: innerPath)

        case .outside:
            let outerRect = rect.insetBy(dx: -width, dy: -width)
            let outerPath = outsideContour(
                for: shape,
                settings: settings,
                in: outerRect,
                width: width
            )
            return ring(outer: outerPath, inner: sourcePath)
        }
    }

    private static func ring(outer: CGPath, inner: CGPath) -> ShapeStrokeFillGeometry {
        let path = CGMutablePath()
        path.addPath(outer)
        path.addPath(inner)
        return ShapeStrokeFillGeometry(path: path, usesEvenOddFill: true)
    }

    private static func outsideContour(
        for shape: ShapeSpec,
        settings: OutlineEffectSettings,
        in rect: CGRect,
        width: CGFloat
    ) -> CGPath {
        if shape.kind == .rectangle, !shape.hasRoundedCorners {
            switch settings.lineJoin {
            case .miter:
                // 90°角の必要マイター比は√2。限界未満ならCore Graphics同様ベベルへ落とす。
                if miterLimit(for: settings.miterLimitAngleDegrees) < Double(2).squareRoot() {
                    return beveledRect(in: rect, amount: width)
                }
                return Path(rect).cgPath
            case .round:
                return Path(
                    roundedRect: rect,
                    cornerRadius: width,
                    style: .circular
                ).cgPath
            case .bevel:
                return beveledRect(in: rect, amount: width)
            }
        }
        return path(
            for: shape,
            in: rect,
            cornerRadiusOffset: shape.hasRoundedCorners ? width : 0
        ).cgPath
    }

    private static func miterLimit(for angleDegrees: Double) -> Double {
        let radians = min(max(angleDegrees, 0.1), 179.9) * .pi / 180
        return 1 / max(sin(radians / 2), 0.000_001)
    }

    private static func beveledRect(in rect: CGRect, amount: CGFloat) -> CGPath {
        let bevel = min(max(0, amount), min(rect.width, rect.height) / 2)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + bevel, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - bevel, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + bevel))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bevel))
        path.addLine(to: CGPoint(x: rect.maxX - bevel, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + bevel, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - bevel))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + bevel))
        path.closeSubpath()
        return path
    }
}

extension CGLineJoin {
    init(_ join: StrokeLineJoin) {
        switch join {
        case .miter: self = .miter
        case .round: self = .round
        case .bevel: self = .bevel
        }
    }
}

extension CGLineCap {
    init(_ cap: StrokeLineCap) {
        switch cap {
        case .butt: self = .butt
        case .round: self = .round
        case .square: self = .square
        }
    }
}
