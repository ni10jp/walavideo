import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import WalavideoCore

enum ColorRenderConversion {
    static func ciColor(_ color: OKLCHColor, colorSpace: CGColorSpace) throws -> CIColor {
        let usesLinearEDR = colorSpace.name == CGColorSpace.extendedLinearDisplayP3
            || colorSpace.name == CGColorSpace.extendedLinearSRGB
        let rgb: DisplayRGB
        if usesLinearEDR {
            let unmapped = OKLCHConversion.unmappedLinearRGB(from: color)
            rgb = OKLCHConversion.linearRGB(from: color, headroom: max(1, unmapped.maxComponent))
        } else {
            rgb = OKLCHConversion.displayRGB(from: color)
        }
        guard let result = CIColor(
            red: CGFloat(max(0, rgb.red)), green: CGFloat(max(0, rgb.green)),
            blue: CGFloat(max(0, rgb.blue)), alpha: CGFloat(min(max(color.alpha, 0), 1)),
            colorSpace: colorSpace
        ) else { throw CocoaError(.coderInvalidValue) }
        return result
    }
}

/// Renders into the colour part's local coordinates before its boundary transform.
enum ColorPatternRenderer {
    /// Renders a complete colour value in the object's untransformed boundary coordinates.
    static func image(_ pattern: ColorPattern, boundary: CGRect, colorSpace: CGColorSpace) throws -> CIImage? {
        let size = CGFloat(pattern.size)
        guard ColorPattern.acceptsSize(pattern.size),
              pattern.colors.count >= 2, pattern.positionX.isFinite, pattern.positionY.isFinite,
              pattern.angleDegrees.isFinite else { return nil }
        let origin = CGPoint(x: boundary.midX + pattern.positionX, y: boundary.midY + pattern.positionY)
        let colors = Array(pattern.colors.prefix(2))
        let angle = pattern.angleDegrees
        switch pattern.kind {
        case .checkerboard, .stripes:
            return try image(kind: pattern.kind, colors: colors, width: size * 0.5, origin: origin,
                         angleDegrees: angle, sharpness: 1, colorSpace: colorSpace)
        case .noise:
            return try noiseImage(colors: colors, grainSize: size * 0.1, origin: origin,
                              angleDegrees: angle, colorSpace: colorSpace)
        case .dots, .grid, .triangles, .diamonds, .hexagons, .concentricCircles, .scales,
             .octagonsAndSquares, .quatrefoil, .stars, .gingham, .houndstooth, .basketWeave,
             .flowerDiamonds, .steppedDiamonds, .leaves, .feathers, .bubbles, .flowers,
             .smallFlowers, .cypressFence, .glenCheck, .fans, .haze, .clouds, .paisley, .lace, .arabesqueVines, .arabesque, .linkedI, .damask, .sayagata:
            let width: CGFloat
            switch pattern.kind {
            case .octagonsAndSquares, .basketWeave, .cypressFence: width = size * 0.0625
            case .leaves, .feathers, .flowers, .smallFlowers, .fans, .haze, .clouds, .paisley, .lace, .arabesqueVines, .arabesque: width = size * 0.75
            case .stars, .quatrefoil, .flowerDiamonds, .steppedDiamonds, .bubbles: width = size * 0.75
            default: width = size * 0.375
            }
            return try geometricImage(kind: pattern.kind, colors: colors, period: size, markWidth: width,
                                      edgeWidth: 1, origin: origin, angleDegrees: angle, colorSpace: colorSpace)
        case .brickwork, .net, .zigzag, .wavyLines, .cross, .plusMinus, .windowpane, .stitching,
             .sevenTreasures, .hempLeaf, .basketLattice, .threeBars, .arrowFeathers, .risingSteam,
             .herringbone, .linkedRings, .snow, .thunder, .linkedWeights, .flowingWater:
            let periodX: CGFloat
            let periodY: CGFloat
            let amplitude: CGFloat
            switch pattern.kind {
            case .net: (periodX, periodY, amplitude) = (size, size, size * 0.0625)
            case .wavyLines, .zigzag: (periodX, periodY, amplitude) = (size, size * 0.75, size * 0.15625)
            case .stitching, .cross, .plusMinus, .threeBars: (periodX, periodY, amplitude) = (size, size, size * 0.3125)
            case .arrowFeathers: (periodX, periodY, amplitude) = (size, size * 2, size * 0.4375)
            case .risingSteam: (periodX, periodY, amplitude) = (size, size * 2, size * 0.25)
            case .herringbone: (periodX, periodY, amplitude) = (size, size * 0.5, size * 0.25)
            case .linkedRings: (periodX, periodY, amplitude) = (size * 0.75, size * 1.5, size * 0.5)
            case .snow: (periodX, periodY, amplitude) = (size, size, size * 0.375)
            case .flowingWater: (periodX, periodY, amplitude) = (size * 3, size * 1.5, size * 0.375)
            default: (periodX, periodY, amplitude) = (size, size, size * 0.25)
            }
            return try lineImage(kind: pattern.kind, colors: colors, periodX: periodX, periodY: periodY,
                                 amplitude: amplitude, lineWidth: size * 0.0625, edgeWidth: 1,
                                 origin: origin, angleDegrees: angle, colorSpace: colorSpace)
        case .oceanWaves:
            return try oceanWavesImage(colors: colors, radius: size * 0.75, arcSpacing: size * 0.1875,
                                       arcCount: 3, lineWidth: size * 0.0625, edgeWidth: 1,
                                       origin: origin, angleDegrees: angle, colorSpace: colorSpace)
        case .spiral, .rays:
            return try radialImage(kind: pattern.kind, colors: colors, rayCount: pattern.kind == .rays ? 12 : nil,
                                   turnSpacing: pattern.kind == .spiral ? size * 0.75 : nil,
                                   lineWidth: size * 0.0625, edgeWidth: 1,
                                   origin: origin, angleDegrees: angle, colorSpace: colorSpace)
        case .argyle:
            guard pattern.colors.count >= 3 else { return nil }
            return try argyleImage(colors: Array(pattern.colors.prefix(3)), period: size,
                                   lineWidth: size * 0.05, edgeWidth: 1, origin: origin,
                                   angleDegrees: angle, colorSpace: colorSpace)
        case .tartan:
            guard pattern.colors.count >= 4 else { return nil }
            return try tartanImage(colors: Array(pattern.colors.prefix(4)),
                                   stripeWidths: [size * 0.25714, size * 0.05714, size * 0.14286, size * 0.04286],
                                   edgeWidth: 1, origin: origin, angleDegrees: angle, colorSpace: colorSpace)
        case .camouflage, .leopard, .tortoiseshell, .stone:
            guard pattern.colors.count >= 3 else { return nil }
            let three = Array(pattern.colors.prefix(3))
            switch pattern.kind {
            case .camouflage: return try camouflageImage(colors: three, scale: size * 0.5, edgeWidth: 1, origin: origin, angleDegrees: angle, colorSpace: colorSpace)
            case .leopard: return try leopardImage(colors: three, scale: size * 1.25, edgeWidth: 1, origin: origin, angleDegrees: angle, colorSpace: colorSpace)
            case .tortoiseshell: return try tortoiseshellImage(colors: three, scale: size * 0.625, origin: origin, angleDegrees: angle, colorSpace: colorSpace)
            case .stone: return try stoneImage(colors: three, grainSize: size * 0.21875, edgeWidth: 1, origin: origin, angleDegrees: angle, colorSpace: colorSpace)
            default: return nil
            }
        case .zebra:
            return try zebraImage(colors: colors, scale: size * 0.5, edgeWidth: 1,
                                  origin: origin, angleDegrees: angle, colorSpace: colorSpace)
        case .waterSurface:
            return try waterSurfaceImage(colors: colors, scale: size,
                                         origin: origin, angleDegrees: angle, colorSpace: colorSpace)
        case .woodGrain:
            return try woodGrainImage(colors: colors, scale: size,
                                      origin: origin, angleDegrees: angle, colorSpace: colorSpace)
        case .marble:
            return try marbleImage(colors: colors, scale: size,
                                   origin: origin, angleDegrees: angle, colorSpace: colorSpace)
        }
    }

    private static let geometryKernel: Result<CIKernel, Error> = Result {
        guard let kernel = try CIKernel.kernels(withMetalString: geometrySource).first else {
            throw CocoaError(.coderInvalidValue)
        }
        return kernel
    }

    private static let lineKernel: Result<CIKernel, Error> = Result {
        guard let kernel = try CIKernel.kernels(withMetalString: lineSource).first else {
            throw CocoaError(.coderInvalidValue)
        }
        return kernel
    }

    private static let radialKernel: Result<CIKernel, Error> = Result {
        guard let kernel = try CIKernel.kernels(withMetalString: radialSource).first else {
            throw CocoaError(.coderInvalidValue)
        }
        return kernel
    }

    private static let argyleKernel: Result<CIKernel, Error> = Result {
        guard let kernel = try CIKernel.kernels(withMetalString: argyleSource).first else {
            throw CocoaError(.coderInvalidValue)
        }
        return kernel
    }

    private static let tartanKernel: Result<CIKernel, Error> = Result {
        guard let kernel = try CIKernel.kernels(withMetalString: tartanSource).first else {
            throw CocoaError(.coderInvalidValue)
        }
        return kernel
    }

    private static let camouflageKernel: Result<CIKernel, Error> = Result {
        guard let kernel = try CIKernel.kernels(withMetalString: camouflageSource)
            .first(where: { $0.name == "walavideoCamouflage" }) else {
            throw CocoaError(.coderInvalidValue)
        }
        return kernel
    }

    private static let leopardKernel: Result<CIKernel, Error> = Result {
        guard let kernel = try CIKernel.kernels(withMetalString: leopardSource).first else {
            throw CocoaError(.coderInvalidValue)
        }
        return kernel
    }

    private static let zebraKernel: Result<CIKernel, Error> = Result {
        guard let kernel = try CIKernel.kernels(withMetalString: zebraSource)
            .first(where: { $0.name == "walavideoZebra" }) else {
            throw CocoaError(.coderInvalidValue)
        }
        return kernel
    }

    private static let tortoiseshellKernel: Result<CIKernel, Error> = Result {
        guard let kernel = try CIKernel.kernels(withMetalString: tortoiseshellSource)
            .first(where: { $0.name == "walavideoTortoiseshell" }) else {
            throw CocoaError(.coderInvalidValue)
        }
        return kernel
    }

    private static let stoneKernel: Result<CIKernel, Error> = Result {
        guard let kernel = try CIKernel.kernels(withMetalString: stoneSource).first else {
            throw CocoaError(.coderInvalidValue)
        }
        return kernel
    }

    private static let woodGrainKernel: Result<CIKernel, Error> = Result {
        guard let kernel = try CIKernel.kernels(withMetalString: woodGrainSource).first else {
            throw CocoaError(.coderInvalidValue)
        }
        return kernel
    }

    static func woodGrainImage(colors: [OKLCHColor], scale: CGFloat,
                               origin: CGPoint, angleDegrees: Double,
                               colorSpace: CGColorSpace) throws -> CIImage? {
        guard colors.count == 2, scale.isFinite, Float(scale).isFinite, Float(scale) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let images = try colors.map { CIImage(color: try ColorRenderConversion.ciColor($0, colorSpace: colorSpace)) }
        let result = try woodGrainKernel.get().apply(extent: .infinite, roiCallback: { _, rect in rect },
            arguments: [images[0], images[1], Float(scale)])
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return result?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    private static let waterSurfaceKernel: Result<CIKernel, Error> = Result {
        guard let kernel = try CIKernel.kernels(withMetalString: waterSurfaceSource).first else {
            throw CocoaError(.coderInvalidValue)
        }
        return kernel
    }

    private static let marbleKernel: Result<CIKernel, Error> = Result {
        guard let kernel = try CIKernel.kernels(withMetalString: marbleSource).first else {
            throw CocoaError(.coderInvalidValue)
        }
        return kernel
    }

    static func marbleImage(colors: [OKLCHColor], scale: CGFloat,
                            origin: CGPoint, angleDegrees: Double,
                            colorSpace: CGColorSpace) throws -> CIImage? {
        guard colors.count == 2, scale.isFinite, Float(scale).isFinite, Float(scale) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let images = try colors.map { CIImage(color: try ColorRenderConversion.ciColor($0, colorSpace: colorSpace)) }
        let result = try marbleKernel.get().apply(
            extent: .infinite, roiCallback: { _, rect in rect },
            arguments: [images[0], images[1], Float(scale)])
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return result?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    static func waterSurfaceImage(colors: [OKLCHColor], scale: CGFloat,
                                  origin: CGPoint, angleDegrees: Double,
                                  colorSpace: CGColorSpace) throws -> CIImage? {
        guard colors.count == 2, scale.isFinite, Float(scale).isFinite, Float(scale) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let images = try colors.map { CIImage(color: try ColorRenderConversion.ciColor($0, colorSpace: colorSpace)) }
        let result = try waterSurfaceKernel.get().apply(
            extent: .infinite, roiCallback: { _, rect in rect },
            arguments: [images[0], images[1], Float(scale)])
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return result?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    static func stoneImage(colors: [OKLCHColor], grainSize: CGFloat, edgeWidth: CGFloat,
                           origin: CGPoint, angleDegrees: Double,
                           colorSpace: CGColorSpace) throws -> CIImage? {
        guard colors.count == 3, grainSize.isFinite, Float(grainSize).isFinite, Float(grainSize) > 0,
              edgeWidth.isFinite, Float(edgeWidth).isFinite, Float(edgeWidth) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let images = try colors.map { CIImage(color: try ColorRenderConversion.ciColor($0, colorSpace: colorSpace)) }
        let result = try stoneKernel.get().apply(
            extent: .infinite, roiCallback: { _, rect in rect },
            arguments: [images[0], images[1], images[2], Float(grainSize), Float(edgeWidth)])
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return result?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    static func tortoiseshellImage(colors: [OKLCHColor], scale: CGFloat,
                                  origin: CGPoint, angleDegrees: Double,
                                  colorSpace: CGColorSpace) throws -> CIImage? {
        guard colors.count == 3, scale.isFinite, Float(scale).isFinite, Float(scale) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let images = try colors.map { CIImage(color: try ColorRenderConversion.ciColor($0, colorSpace: colorSpace)) }
        let result = try tortoiseshellKernel.get().apply(
            extent: .infinite, roiCallback: { _, rect in rect },
            arguments: [images[0], images[1], images[2], Float(scale)])
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return result?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    static func zebraImage(colors: [OKLCHColor], scale: CGFloat, edgeWidth: CGFloat,
                           origin: CGPoint, angleDegrees: Double,
                           colorSpace: CGColorSpace) throws -> CIImage? {
        guard colors.count == 2, scale.isFinite, Float(scale).isFinite, Float(scale) > 0,
              edgeWidth.isFinite, Float(edgeWidth).isFinite, Float(edgeWidth) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let images = try colors.map { CIImage(color: try ColorRenderConversion.ciColor($0, colorSpace: colorSpace)) }
        let result = try zebraKernel.get().apply(
            extent: .infinite, roiCallback: { _, rect in rect },
            arguments: [images[0], images[1], Float(scale), Float(edgeWidth)])
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return result?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    static func leopardImage(colors: [OKLCHColor], scale: CGFloat, edgeWidth: CGFloat,
                             origin: CGPoint, angleDegrees: Double,
                             colorSpace: CGColorSpace) throws -> CIImage? {
        guard colors.count == 3, scale.isFinite, Float(scale).isFinite, Float(scale) > 0,
              edgeWidth.isFinite, Float(edgeWidth).isFinite, Float(edgeWidth) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let images = try colors.map { CIImage(color: try ColorRenderConversion.ciColor($0, colorSpace: colorSpace)) }
        let result = try leopardKernel.get().apply(
            extent: .infinite, roiCallback: { _, rect in rect },
            arguments: [images[0], images[1], images[2], Float(scale), Float(edgeWidth)])
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return result?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    /// The three colours, spatial scale and edge width are supplied by the caller.
    static func camouflageImage(colors: [OKLCHColor], scale: CGFloat, edgeWidth: CGFloat,
                                 origin: CGPoint, angleDegrees: Double,
                                 colorSpace: CGColorSpace) throws -> CIImage? {
        guard colors.count == 3, scale.isFinite, Float(scale).isFinite, Float(scale) > 0,
              edgeWidth.isFinite, Float(edgeWidth).isFinite, Float(edgeWidth) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let images = try colors.map { CIImage(color: try ColorRenderConversion.ciColor($0, colorSpace: colorSpace)) }
        let result = try camouflageKernel.get().apply(
            extent: .infinite, roiCallback: { _, rect in rect },
            arguments: [images[0], images[1], images[2], Float(scale), Float(edgeWidth)])
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return result?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    /// The four colors and their half-set widths are supplied in sequence by the caller.
    static func tartanImage(colors: [OKLCHColor], stripeWidths: [CGFloat], edgeWidth: CGFloat,
                            origin: CGPoint, angleDegrees: Double, colorSpace: CGColorSpace) throws -> CIImage? {
        let widths = stripeWidths.map(Float.init)
        let total = widths.reduce(0, +)
        guard colors.count == 4, widths.count == 4,
              stripeWidths.allSatisfy(\.isFinite), widths.allSatisfy({ $0.isFinite && $0 > 0 }),
              total.isFinite, (total * 2).isFinite,
              edgeWidth.isFinite, Float(edgeWidth).isFinite, Float(edgeWidth) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let images = try colors.map { CIImage(color: try ColorRenderConversion.ciColor($0, colorSpace: colorSpace)) }
        let result = try tartanKernel.get().apply(
            extent: .infinite, roiCallback: { _, rect in rect },
            arguments: [images[0], images[1], images[2], images[3],
                        CIVector(x: CGFloat(widths[0]), y: CGFloat(widths[1]),
                                 z: CGFloat(widths[2]), w: CGFloat(widths[3])), Float(edgeWidth)])
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return result?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    /// Three supplied colors describe the two diamond colors and the overlaid lines.
    static func argyleImage(colors: [OKLCHColor], period: CGFloat, lineWidth: CGFloat,
                             edgeWidth: CGFloat, origin: CGPoint, angleDegrees: Double,
                             colorSpace: CGColorSpace) throws -> CIImage? {
        guard colors.count == 3, period.isFinite, Float(period).isFinite, Float(period) > 0,
              lineWidth.isFinite, Float(lineWidth).isFinite, Float(lineWidth) > 0,
              edgeWidth.isFinite, Float(edgeWidth).isFinite, Float(edgeWidth) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let images = try colors.map { CIImage(color: try ColorRenderConversion.ciColor($0, colorSpace: colorSpace)) }
        let result = try argyleKernel.get().apply(
            extent: .infinite, roiCallback: { _, rect in rect },
            arguments: [images[0], images[1], images[2], Float(period), Float(lineWidth), Float(edgeWidth)])
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return result?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    /// The caller supplies either a ray count or the spacing between consecutive spiral turns.
    static func radialImage(kind: ColorPatternKind, colors: [OKLCHColor], rayCount: Int?,
                            turnSpacing: CGFloat?, lineWidth: CGFloat, edgeWidth: CGFloat,
                            origin: CGPoint, angleDegrees: Double, colorSpace: CGColorSpace) throws -> CIImage? {
        let parameter: Float
        let mode: Float
        switch kind {
        case .rays:
            guard let count = rayCount, count >= 2, let exact = Float(exactly: count) else { return nil }
            parameter = exact
            mode = 0
        case .spiral:
            guard let spacing = turnSpacing, spacing.isFinite, Float(spacing).isFinite,
                  Float(spacing) > 0 else { return nil }
            parameter = Float(spacing)
            mode = 1
        default: return nil
        }
        guard colors.count == 2, lineWidth.isFinite, Float(lineWidth).isFinite, Float(lineWidth) > 0,
              edgeWidth.isFinite, Float(edgeWidth).isFinite, Float(edgeWidth) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let foreground = CIImage(color: try ColorRenderConversion.ciColor(colors[0], colorSpace: colorSpace))
        let background = CIImage(color: try ColorRenderConversion.ciColor(colors[1], colorSpace: colorSpace))
        let result = try radialKernel.get().apply(
            extent: .infinite, roiCallback: { _, rect in rect },
            arguments: [foreground, background, parameter, Float(lineWidth), Float(edgeWidth), mode])
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return result?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    private static let oceanWavesKernel: Result<CIKernel, Error> = Result {
        guard let kernel = try CIKernel.kernels(withMetalString: oceanWavesSource).first else {
            throw CocoaError(.coderInvalidValue)
        }
        return kernel
    }

    /// Wave radius, spacing and number of arcs are resolved by the caller.
    static func oceanWavesImage(colors: [OKLCHColor], radius: CGFloat, arcSpacing: CGFloat,
                                arcCount: Int, lineWidth: CGFloat, edgeWidth: CGFloat,
                                origin: CGPoint, angleDegrees: Double, colorSpace: CGColorSpace) throws -> CIImage? {
        guard colors.count == 2, radius.isFinite, Float(radius).isFinite, Float(radius) > 0,
              arcSpacing.isFinite, Float(arcSpacing).isFinite, Float(arcSpacing) > 0,
              arcCount > 0,
              lineWidth.isFinite, Float(lineWidth).isFinite, Float(lineWidth) > 0,
              edgeWidth.isFinite, Float(edgeWidth).isFinite, Float(edgeWidth) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let foreground = CIImage(color: try ColorRenderConversion.ciColor(colors[0], colorSpace: colorSpace))
        let background = CIImage(color: try ColorRenderConversion.ciColor(colors[1], colorSpace: colorSpace))
        let result = try oceanWavesKernel.get().apply(
            extent: .infinite, roiCallback: { _, rect in rect },
            arguments: [foreground, background, Float(radius), Float(arcSpacing), Float(arcCount),
                        Float(lineWidth), Float(edgeWidth)])
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return result?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    /// Line geometry is specified in local coordinates. Amplitude controls the curve of a net,
    /// a wave's height, the bend of arrow feathers or rising steam, the height of a herringbone
    /// diagonal, the radius of a linked ring or snow crystal, or half the span of a cross,
    /// minus sign, stitch or three-bar mark.
    static func lineImage(kind: ColorPatternKind, colors: [OKLCHColor], periodX: CGFloat,
                          periodY: CGFloat, amplitude: CGFloat, lineWidth: CGFloat,
                          edgeWidth: CGFloat, origin: CGPoint, angleDegrees: Double,
                          colorSpace: CGColorSpace) throws -> CIImage? {
        guard colors.count == 2, periodX.isFinite, Float(periodX).isFinite, Float(periodX) > 0,
              periodY.isFinite, Float(periodY).isFinite, Float(periodY) > 0,
              amplitude.isFinite, Float(amplitude).isFinite, amplitude >= 0,
              lineWidth.isFinite, Float(lineWidth).isFinite, Float(lineWidth) > 0,
              edgeWidth.isFinite, Float(edgeWidth).isFinite, Float(edgeWidth) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let mode: Float
        switch kind {
        case .brickwork: mode = 0
        case .net: mode = 1
        case .zigzag: mode = 2
        case .wavyLines: mode = 3
        case .cross: mode = 4
        case .plusMinus: mode = 5
        case .windowpane: mode = 6
        case .stitching: mode = 7
        case .sevenTreasures: mode = 8
        case .hempLeaf: mode = 9
        case .basketLattice: mode = 10
        case .threeBars: mode = 11
        case .arrowFeathers: mode = 12
        case .risingSteam:
            guard amplitude < periodX * 0.5 else { return nil }
            mode = 13
        case .herringbone: mode = 14
        case .linkedRings:
            guard amplitude > periodX * 0.5, amplitude < periodX, amplitude < periodY * 0.5 else { return nil }
            mode = 15
        case .snow:
            guard amplitude > 0, amplitude < min(periodX, periodY) * 0.5 else { return nil }
            mode = 16
        case .thunder: mode = 17
        case .linkedWeights:
            guard amplitude < min(periodX, periodY) * 0.5 else { return nil }
            mode = 18
        case .flowingWater: mode = 19
        default: return nil
        }
        let foreground = CIImage(color: try ColorRenderConversion.ciColor(colors[0], colorSpace: colorSpace))
        let background = CIImage(color: try ColorRenderConversion.ciColor(colors[1], colorSpace: colorSpace))
        let result = try lineKernel.get().apply(
            extent: .infinite, roiCallback: { _, rect in rect },
            arguments: [foreground, background, Float(periodX), Float(periodY), Float(amplitude),
                        Float(lineWidth), Float(edgeWidth), mode])
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return result?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    /// `grainSize` is the already resolved size of one noise sample in local coordinates.
    static func noiseImage(colors: [OKLCHColor], grainSize: CGFloat, origin: CGPoint,
                           angleDegrees: Double, colorSpace: CGColorSpace) throws -> CIImage? {
        guard colors.count == 2, grainSize.isFinite, grainSize > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let generator = CIFilter.randomGenerator()
        guard let noise = generator.outputImage else { return nil }
        let blend = CIFilter.blendWithAlphaMask()
        blend.inputImage = CIImage(color: try ColorRenderConversion.ciColor(colors[0], colorSpace: colorSpace))
        blend.backgroundImage = CIImage(color: try ColorRenderConversion.ciColor(colors[1], colorSpace: colorSpace))
        blend.maskImage = noise.samplingNearest().transformed(by: CGAffineTransform(scaleX: grainSize, y: grainSize))
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return blend.outputImage?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    /// Width is the dot or triangle's circumdiameter, the line, ring or diamond's width, or twice
    /// the hexagon's inradius, the star, quatrefoil, flower-diamond, stepped-diamond, leaf, feather
    /// bubble or flower's outer diameter, the octagon tiling's line width, or the gap between basket-weave strands.
    /// All dimensions are resolved by the caller.
    static func geometricImage(kind: ColorPatternKind, colors: [OKLCHColor], period: CGFloat,
                               markWidth: CGFloat, edgeWidth: CGFloat, origin: CGPoint, angleDegrees: Double,
                               colorSpace: CGColorSpace) throws -> CIImage? {
        guard colors.count == 2, period.isFinite, Float(period).isFinite, Float(period) > 0,
              markWidth.isFinite, Float(markWidth).isFinite, Float(markWidth) > 0,
              edgeWidth.isFinite, Float(edgeWidth).isFinite, Float(edgeWidth) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite else { return nil }
        let mode: Float
        switch kind {
        case .dots: mode = 0
        case .grid: mode = 1
        case .triangles: mode = 2
        case .diamonds: mode = 3
        case .hexagons: mode = 4
        case .concentricCircles: mode = 5
        case .scales: mode = 6
        case .octagonsAndSquares: mode = 7
        case .quatrefoil: mode = 8
        case .stars: mode = 9
        case .gingham: mode = 10
        case .houndstooth: mode = 11
        case .basketWeave: mode = 12
        case .flowerDiamonds: mode = 13
        case .steppedDiamonds: mode = 14
        case .leaves: mode = 15
        case .feathers: mode = 16
        case .bubbles: mode = 17
        case .flowers: mode = 18
        case .smallFlowers: mode = 19
        case .cypressFence: mode = 20
        case .glenCheck: mode = 21
        case .fans: mode = 22
        case .haze: mode = 23
        case .clouds: mode = 24
        case .paisley: mode = 25
        case .lace: mode = 26
        case .arabesqueVines: mode = 27
        case .arabesque: mode = 28
        case .linkedI: mode = 29
        case .damask: mode = 30
        case .sayagata: mode = 31
        default: return nil
        }
        let foreground = CIImage(color: try ColorRenderConversion.ciColor(colors[0], colorSpace: colorSpace))
        let background = CIImage(color: try ColorRenderConversion.ciColor(colors[1], colorSpace: colorSpace))
        let result = try geometryKernel.get().apply(
            extent: .infinite, roiCallback: { _, rect in rect },
            arguments: [foreground, background, Float(period), Float(markWidth), Float(edgeWidth), mode])
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return result?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    static func image(kind: ColorPatternKind, colors: [OKLCHColor], width: CGFloat,
                      origin: CGPoint, angleDegrees: Double, sharpness: Float,
                      colorSpace: CGColorSpace) throws -> CIImage? {
        guard colors.count == 2, width.isFinite, Float(width).isFinite, Float(width) > 0,
              origin.x.isFinite, origin.y.isFinite, angleDegrees.isFinite, sharpness.isFinite else { return nil }
        let first = try ColorRenderConversion.ciColor(colors[0], colorSpace: colorSpace)
        let second = try ColorRenderConversion.ciColor(colors[1], colorSpace: colorSpace)
        let image: CIImage?
        switch kind {
        case .checkerboard:
            let filter = CIFilter.checkerboardGenerator()
            filter.center = .zero
            filter.color0 = first
            filter.color1 = second
            filter.width = Float(width)
            filter.sharpness = sharpness
            image = filter.outputImage
        case .stripes:
            let filter = CIFilter.stripesGenerator()
            filter.center = .zero
            filter.color0 = first
            filter.color1 = second
            filter.width = Float(width)
            filter.sharpness = sharpness
            image = filter.outputImage
        default:
            return nil
        }
        let angle = CGFloat(angleDegrees.remainder(dividingBy: 360) * .pi / 180)
        return image?.transformed(by: CGAffineTransform(rotationAngle: angle)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
    }

    private static let tartanSource = """
    #include <metal_stdlib>
    #include <CoreImage/CoreImage.h>
    using namespace metal;
    extern "C" { namespace coreimage {
    float4 walavideoTartanBand(float position, float4 a, float4 b, float4 c, float4 d,
                              float4 widths, float edgeWidth) {
        float total = widths.x + widths.y + widths.z + widths.w;
        float phase = position - 2.0 * total * floor(position / (2.0 * total));
        float x = min(phase, 2.0 * total - phase);
        float4 color = mix(a, b, clamp(0.5 + (x - widths.x) / edgeWidth, 0.0, 1.0));
        color = mix(color, c, clamp(0.5 + (x - widths.x - widths.y) / edgeWidth, 0.0, 1.0));
        return mix(color, d, clamp(0.5 + (x - widths.x - widths.y - widths.z) / edgeWidth, 0.0, 1.0));
    }
    float4 walavideoTartan(sample_t a, sample_t b, sample_t c, sample_t d,
                           float4 widths, float edgeWidth, destination dest) [[ stitchable ]] {
        float2 p = dest.coord();
        float4 vertical = walavideoTartanBand(p.x, a, b, c, d, widths, edgeWidth);
        float4 horizontal = walavideoTartanBand(p.y, a, b, c, d, widths, edgeWidth);
        return mix(vertical, horizontal, 0.5);
    }
    } }
    """

    private static let argyleSource = """
    #include <metal_stdlib>
    #include <CoreImage/CoreImage.h>
    using namespace metal;
    extern "C" { namespace coreimage {
    float4 walavideoArgyle(sample_t first, sample_t second, sample_t line,
                           float period, float lineWidth, float edgeWidth,
                           destination dest) [[ stitchable ]] {
        float2 p = dest.coord();
        float2 uv = float2(p.x + p.y, p.x - p.y) / period;
        float2 phase = uv - 2.0 * floor(uv * 0.5);
        float2 distance = min(phase - 1.0, 2.0 - phase) * period * 0.7071067812;
        float2 bands = clamp(0.5 + distance / edgeWidth, 0.0, 1.0);
        float check = bands.x + bands.y - 2.0 * bands.x * bands.y;
        float2 mid = abs(uv - floor(uv) - 0.5) * period * 0.7071067812;
        float lineCoverage = clamp(0.5 + (lineWidth * 0.5 - min(mid.x, mid.y)) / edgeWidth, 0.0, 1.0);
        return mix(mix(second, first, check), line, lineCoverage);
    }
    } }
    """

    private static let radialSource = """
    #include <metal_stdlib>
    #include <CoreImage/CoreImage.h>
    using namespace metal;
    extern "C" { namespace coreimage {
    float4 walavideoRadialPattern(sample_t foreground, sample_t background,
                                  float parameter, float lineWidth, float edgeWidth, float mode,
                                  destination dest) [[ stitchable ]] {
        float2 p = dest.coord();
        float radius = length(p);
        float angle = atan2(p.y, p.x);
        float distance;
        if (mode < 0.5) {
            float phase = angle * parameter / 6.28318530718;
            float delta = (phase - floor(phase + 0.5)) * 6.28318530718 / parameter;
            distance = radius * abs(sin(delta));
        } else {
            float turn = angle < 0.0 ? angle / 6.28318530718 + 1.0 : angle / 6.28318530718;
            float index = max(0.0, floor(radius / parameter - turn + 0.5));
            float offset = radius - parameter * (turn + index);
            float slope = parameter / (6.28318530718 * max(radius, 0.000001));
            distance = abs(offset) / sqrt(1.0 + slope * slope);
        }
        float coverage = clamp(0.5 + (lineWidth * 0.5 - distance) / edgeWidth, 0.0, 1.0);
        return mix(background, foreground, coverage);
    }
    } }
    """

    private static let leopardSource = """
    #include <metal_stdlib>
    #include <CoreImage/CoreImage.h>
    using namespace metal;
    extern "C" { namespace coreimage {
    float walavideoLeopardHash(float2 p) {
        return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453);
    }
    float4 walavideoLeopard(sample_t spot, sample_t centerColor, sample_t background,
                             float scale, float edgeWidth, destination dest) [[ stitchable ]] {
        float2 p = dest.coord() / scale;
        float2 base = floor(p);
        float centerCoverage = 0.0;
        float spotCoverage = 0.0;
        float edge = edgeWidth / scale;
        for (int y = -1; y <= 1; ++y) {
            for (int x = -1; x <= 1; ++x) {
                float2 cell = base + float2(float(x), float(y));
                float2 jitter = float2(walavideoLeopardHash(cell), walavideoLeopardHash(cell + 31.0));
                float2 local = p - (cell + 0.25 + 0.5 * jitter);
                float randomAngle = walavideoLeopardHash(cell + 57.0) * 6.28318530718;
                float2 axis = float2(cos(randomAngle), sin(randomAngle));
                local = float2(dot(local, axis), dot(local, float2(-axis.y, axis.x)) * 1.15);
                float a = atan2(local.y, local.x);
                float radius = 0.23 + 0.025 * sin(3.0 * a + randomAngle)
                                    + 0.02 * sin(5.0 * a - randomAngle);
                float r = length(local);
                centerCoverage = max(centerCoverage, clamp(0.5 + (radius - r) / edge, 0.0, 1.0));
                float ring = clamp(0.5 + (0.045 - abs(r - radius)) / edge, 0.0, 1.0);
                float segments = clamp(0.5 + (sin(3.0 * a + randomAngle) + 0.55) * 0.06 / edge, 0.0, 1.0);
                spotCoverage = max(spotCoverage, min(ring, segments));
            }
        }
        return mix(mix(background, centerColor, centerCoverage), spot, spotCoverage);
    }
    } }
    """

    private static let textureNoiseSource = """
    #include <metal_stdlib>
    #include <CoreImage/CoreImage.h>
    using namespace metal;
    extern "C" { namespace coreimage {
    float walavideoTextureHash(float2 cell) {
        return fract(sin(dot(cell, float2(127.1, 311.7))) * 43758.5453);
    }
    float walavideoTextureNoise(float2 p) {
        float2 cell = floor(p);
        float2 f = fract(p);
        f = f * f * (3.0 - 2.0 * f);
        return mix(mix(walavideoTextureHash(cell), walavideoTextureHash(cell + float2(1.0, 0.0)), f.x),
                   mix(walavideoTextureHash(cell + float2(0.0, 1.0)),
                       walavideoTextureHash(cell + float2(1.0, 1.0)), f.x), f.y);
    }
    """

    private static let camouflageSource = textureNoiseSource + "\n" + """
    float4 walavideoCamouflage(sample_t first, sample_t second, sample_t third,
                                float scale, float edgeWidth, destination dest) [[ stitchable ]] {
        float2 p = dest.coord() / scale;
        float value = walavideoTextureNoise(p) * 0.6
                    + walavideoTextureNoise(p * 2.0 + 13.0) * 0.3
                    + walavideoTextureNoise(p * 4.0 + 37.0) * 0.1;
        float edge = min(edgeWidth / scale, 0.1);
        float4 lower = mix(first, second, smoothstep(0.42 - edge, 0.42 + edge, value));
        return mix(lower, third, smoothstep(0.58 - edge, 0.58 + edge, value));
    }
    } }
    """

    private static let zebraSource = textureNoiseSource + "\n" + """
    float4 walavideoZebra(sample_t first, sample_t second, float scale, float edgeWidth,
                          destination dest) [[ stitchable ]] {
        float2 p = dest.coord() / scale;
        float deformation = walavideoTextureNoise(p * float2(0.65, 0.35)) * 10.0
                          + walavideoTextureNoise(p * float2(1.3, 0.7) + 19.0) * 2.0;
        float width = walavideoTextureNoise(p * float2(0.4, 0.3) + 37.0) * 1.6 - 0.8;
        float value = cos(p.x * 6.28318530718 + deformation) + width;
        float edge = min(edgeWidth / scale * 6.28318530718, 0.5);
        return mix(second, first, smoothstep(-edge, edge, value));
    }
    } }
    """

    private static let tortoiseshellSource = textureNoiseSource + "\n" + """
    float4 walavideoTortoiseshell(sample_t first, sample_t second, sample_t third,
                                  float scale, destination dest) [[ stitchable ]] {
        float2 p = dest.coord() / scale;
        float broad = walavideoTextureNoise(p) * 0.7 + walavideoTextureNoise(p * 2.0 + 11.0) * 0.3;
        float fine = walavideoTextureNoise(p * 2.5 + 41.0) * 0.7
                   + walavideoTextureNoise(p * 5.0 + 73.0) * 0.3;
        float4 mottled = mix(first, second, smoothstep(0.32, 0.66, broad));
        return mix(mottled, third, smoothstep(0.57, 0.73, fine));
    }
    } }
    """

    private static let stoneSource = textureNoiseSource + "\n" + """
    float4 walavideoStone(sample_t first, sample_t second, sample_t third,
                          float grainSize, float edgeWidth, destination dest) [[ stitchable ]] {
        float2 p = dest.coord() / grainSize;
        float2 base = floor(p);
        float nearest = INFINITY;
        float next = INFINITY;
        float4 nearestColor = first;
        float4 nextColor = first;
        for (int y = -2; y <= 2; ++y) {
            for (int x = -2; x <= 2; ++x) {
                float2 cell = base + float2(float(x), float(y));
                float2 point = cell + float2(walavideoTextureHash(cell), walavideoTextureHash(cell + 31.0));
                float d = length(p - point);
                float choice = walavideoTextureHash(cell + 57.0);
                float4 color = choice < 0.45 ? float4(first) : (choice < 0.85 ? float4(second) : float4(third));
                if (d < nearest) {
                    next = nearest;
                    nextColor = nearestColor;
                    nearest = d;
                    nearestColor = color;
                } else if (d < next) {
                    next = d;
                    nextColor = color;
                }
            }
        }
        float blend = 0.5 * (1.0 - smoothstep(0.0, edgeWidth / grainSize, next - nearest));
        return mix(nearestColor, nextColor, blend);
    }
    } }
    """

    private static let woodGrainSource = textureNoiseSource + "\n" + """
    float4 walavideoWoodGrain(sample_t grain, sample_t base, float scale, destination dest) [[ stitchable ]] {
        float2 p = dest.coord() / scale;
        float warp = (walavideoTextureNoise(p * float2(0.65, 0.4)) - 0.5) * 1.2 + (walavideoTextureNoise(p * float2(3.0, 0.3)) - 0.5) * 0.07;
        float radial = length(float2(p.x + warp, (p.y + 2.0) * 0.35));
        float layer = radial * 4.0 + walavideoTextureNoise(float2(radial * 4.0, 19.0)) * 0.75 + walavideoTextureNoise(p * float2(2.0, 0.22)) * 0.7;
        float phase = fract(layer);
        float band = smoothstep(0.55, 0.82, phase) * (1.0 - smoothstep(0.93, 1.0, phase));
        float n = walavideoTextureNoise(p * float2(30.0, 0.7));
        float fibers = smoothstep(0.54, 0.8, n) * 0.35;
        return mix(base, grain, max(band * 0.75, fibers));
    }
    } }
    """
    private static let marbleSource = textureNoiseSource + "\n" + """
    float4 walavideoMarble(sample_t vein, sample_t base, float scale,
                           destination dest) [[ stitchable ]] {
        float2 p = dest.coord() / scale;
        float2 warp = float2(walavideoTextureNoise(p * 0.65), walavideoTextureNoise(p * 0.65 + 31.0));
        float2 q = p + (warp - 0.5) * 1.8;
        float field = q.x * 0.55 + q.y * 0.2
                    + walavideoTextureNoise(q * 1.2) * 0.8
                    + walavideoTextureNoise(q * 3.5 + 19.0) * 0.17
                    + walavideoTextureNoise(q * 9.0 + 37.0) * 0.04;
        float phase = abs(fract(field) - 0.5);
        float lines = 1.0 - smoothstep(0.008, 0.035, phase);
        float cloud = walavideoTextureNoise(q * 2.0 + 73.0) * 0.16;
        return mix(base, vein, max(lines * 0.9, cloud));
    }
    } }
    """

    private static let waterSurfaceSource = textureNoiseSource + "\n" + """
    float4 walavideoWaterSurface(sample_t first, sample_t second, float scale,
                                 destination dest) [[ stitchable ]] {
        float2 p = dest.coord() / scale;
        float2 distortion = float2(walavideoTextureNoise(p * 0.8),
                                   walavideoTextureNoise(p * 0.8 + 29.0));
        p += (distortion - 0.5) * 1.4;
        float a = dot(p, float2(4.7, 1.8));
        float b = dot(p, float2(-2.4, 5.9));
        float c = dot(p, float2(7.2, -4.3));
        float2 slope = cos(a) * float2(0.38, 0.15)
                     + cos(b) * float2(-0.18, 0.44)
                     + cos(c) * float2(0.2, -0.12);
        float3 normal = normalize(float3(-slope, 1.0));
        float3 halfVector = normalize(float3(0.24, 0.16, 1.0));
        float highlight = pow(max(0.0, dot(normal, halfVector)), 36.0);
        return mix(first, second, highlight);
    }
    } }
    """

    private static let geometrySource = """
    #include <metal_stdlib>
    #include <CoreImage/CoreImage.h>
    using namespace metal;
    extern "C" { namespace coreimage {
    float walavideoGeometrySegmentDistance(float2 p, float2 a, float2 b) {
        float2 v = b - a;
        float t = clamp(dot(p - a, v) / dot(v, v), 0.0, 1.0);
        return length(p - (a + t * v));
    }
    float walavideoGeometryCubicDistance(float2 p, float2 a, float2 b, float2 c, float2 d) {
        float nearest = INFINITY;
        float2 previous = a;
        for (int i = 1; i <= 12; ++i) {
            float t = float(i) / 12.0;
            float u = 1.0 - t;
            float2 point = u * u * u * a + 3.0 * u * u * t * b + 3.0 * u * t * t * c + t * t * t * d;
            nearest = min(nearest, walavideoGeometrySegmentDistance(p, previous, point));
            previous = point;
        }
        return nearest;
    }
    float walavideoHoundstoothColor(float2 index) {
        float2 block = floor(index * 0.25);
        float2 colors = block - 2.0 * floor(block * 0.5);
        float phase = index.x - index.y;
        phase -= 4.0 * floor(phase * 0.25);
        return phase < 2.0 ? colors.x : colors.y;
    }
    float walavideoGlenThread(float index) {
        float phase = index - 24.0 * floor(index / 24.0);
        return phase < 16.0 ? fmod(floor(phase / 4.0), 2.0) : fmod(floor((phase - 16.0) / 2.0), 2.0);
    }
    float walavideoGlenColor(float2 index) {
        float phase = index.x - index.y;
        phase -= 4.0 * floor(phase * 0.25);
        return phase < 2.0 ? walavideoGlenThread(index.x) : walavideoGlenThread(index.y);
    }
    float4 walavideoPatternGeometry(sample_t foreground, sample_t background,
                                    float period, float markWidth, float edgeWidth, float mode,
                                    destination dest) [[ stitchable ]] {
        float2 p = dest.coord();
        if (mode > 30.5) {
            float unit = period / 14.142135624;
            float2 stretched = float2(p.x, p.y / 0.75);
            float2 q = float2(stretched.x + stretched.y, stretched.y - stretched.x) * 0.7071067812 / unit;
            float nearest = INFINITY;
            for (int i = 0; i < 4; ++i) {
                float2 center = float2(float(i % 2) * 5.0, float(i / 2) * 5.0);
                float2 a = q - center - 10.0 * floor((q - center) / 10.0 + 0.5);
                if (i == 1 || i == 2) a = a.yx;
                a = abs(a);
                float stem = max(a.x - 0.5, a.y - 4.5);
                float bar = max(a.x - 3.5, abs(a.y - 4.0) - 0.5);
                float ends = max(abs(a.x - 2.0) - 0.5, abs(a.y - 3.0) - 0.5);
                nearest = min(nearest, min(stem, min(bar, ends)));
            }
            float coverage = clamp(0.5 - (nearest + 0.13) * unit * 0.75 / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 29.5) {
            float2 cell = p - period * floor(p / period + 0.5);
            float2 q = cell / period;
            float2 a = abs(q);
            float d = length(q) - 0.04;
            for (int i = 0; i < 8; ++i) {
                float angle = float(i) * 0.7853981634;
                float2 axis = float2(cos(angle), sin(angle));
                float2 normal = float2(-axis.y, axis.x);
                float2 c1 = axis * 0.105 + normal * 0.045;
                float2 c2 = axis * 0.105 - normal * 0.045;
                d = min(d, max(length(q - c1), length(q - c2)) - 0.1);
            }
            float curve = walavideoGeometryCubicDistance(a, float2(0.03, 0.08), float2(0.3, 0.08), float2(0.38, 0.25), float2(0.22, 0.38));
            curve = min(curve, walavideoGeometryCubicDistance(a, float2(0.22, 0.38), float2(0.13, 0.44), float2(0.08, 0.35), float2(0.17, 0.32)));
            curve = min(curve, walavideoGeometryCubicDistance(a, float2(0.15, 0.15), float2(0.2, 0.28), float2(0.05, 0.35), float2(0.0, 0.48)));
            d = min(d, curve - 0.015);
            float leaf1 = max(length(a - float2(0.16, 0.16)), length(a - float2(0.3, 0.21))) - 0.105;
            float leaf2 = max(length(a - float2(0.25, 0.28)), length(a - float2(0.35, 0.36))) - 0.10;
            float leaf3 = max(length(a - float2(0.04, 0.3)), length(a - float2(0.14, 0.38))) - 0.09;
            d = min(d, min(leaf1, min(leaf2, leaf3)));
            float coverage = clamp(0.5 - d * period / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 28.5) {
            // The I-shaped units form a diagonal lattice. Undo the rotation and
            // vertical compression before measuring their rectangular strokes.
            float unit = period / 4.242640687;
            float2 stretched = float2(p.x, p.y / 0.75);
            float2 q = float2(stretched.x + stretched.y, stretched.y - stretched.x) * 0.7071067812 / unit;
            float nearest = INFINITY;
            for (int i = 0; i < 2; ++i) {
                float2 center = float2(float(i) * 3.0);
                float2 a = abs(q - center - 6.0 * floor((q - center) / 6.0 + 0.5));
                float stem = max(a.x - 0.5, a.y - 3.0);
                float bar = max(a.x - 2.5, abs(a.y - 2.5) - 0.5);
                float ends = max(abs(a.x - 2.0) - 0.5, abs(a.y - 1.5) - 0.5);
                nearest = min(nearest, min(stem, min(bar, ends)));
            }
            float coverage = clamp(0.5 - (nearest + 0.18) * unit * 0.75 / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 27.5) {
            float2 cell = p - period * floor(p / period + 0.5);
            float2 q = abs(cell / period);
            float nearest = walavideoGeometryCubicDistance(q, float2(0.0, 0.0), float2(0.12, 0.06),
                                                          float2(0.4, 0.05), float2(0.36, 0.28));
            nearest = min(nearest, walavideoGeometryCubicDistance(q, float2(0.36, 0.28), float2(0.5, 0.37),
                                                                 float2(0.35, 0.49), float2(0.25, 0.38)));
            nearest = min(nearest, walavideoGeometryCubicDistance(q, float2(0.0, 0.0), float2(0.05, 0.15),
                                                                 float2(0.05, 0.4), float2(0.28, 0.36)));
            nearest = min(nearest, walavideoGeometryCubicDistance(q, float2(0.36, 0.28), float2(0.4, 0.24),
                                                                 float2(0.45, 0.25), float2(0.5, 0.25)));
            nearest = min(nearest, walavideoGeometryCubicDistance(q, float2(0.28, 0.36), float2(0.24, 0.4),
                                                                 float2(0.25, 0.45), float2(0.25, 0.5)));
            float leaf1 = max(length((q - float2(0.12, 0.11)) * float2(1.2, 1.0)),
                              length((q - float2(0.24, 0.23)) * float2(1.2, 1.0))) - 0.14;
            float leaf2 = max(length((q - float2(0.28, 0.2)) * float2(1.0, 1.4)),
                              length((q - float2(0.42, 0.15)) * float2(1.0, 1.4))) - 0.13;
            float distance = min(nearest - 0.015, min(leaf1, leaf2)) * period;
            float coverage = clamp(0.5 - distance / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 26.5) {
            float2 cell = p - period * floor(p / period + 0.5);
            float2 q = cell / period;
            float nearest = walavideoGeometryCubicDistance(q, float2(-0.5, 0.0), float2(-0.25, 0.35),
                                                          float2(0.25, -0.35), float2(0.5, 0.0));
            nearest = min(nearest, walavideoGeometryCubicDistance(q, float2(-0.2, 0.1), float2(-0.45, 0.2),
                                                                 float2(-0.3, 0.44), float2(-0.12, 0.36)));
            nearest = min(nearest, walavideoGeometryCubicDistance(q, float2(-0.12, 0.36), float2(0.0, 0.3),
                                                                 float2(-0.04, 0.2), float2(-0.12, 0.25)));
            nearest = min(nearest, walavideoGeometryCubicDistance(q, float2(0.2, -0.1), float2(0.45, -0.2),
                                                                 float2(0.3, -0.44), float2(0.12, -0.36)));
            nearest = min(nearest, walavideoGeometryCubicDistance(q, float2(0.12, -0.36), float2(0.0, -0.3),
                                                                 float2(0.04, -0.2), float2(0.12, -0.25)));
            float leaf1 = max(length((q - float2(-0.28, 0.1)) * float2(1.0, 1.5)),
                              length((q - float2(-0.4, 0.14)) * float2(1.0, 1.5))) - 0.13;
            float leaf2 = max(length((q - float2(0.28, -0.1)) * float2(1.0, 1.5)),
                              length((q - float2(0.4, -0.14)) * float2(1.0, 1.5))) - 0.13;
            float distance = min(nearest - 0.018, min(leaf1, leaf2)) * period;
            float coverage = clamp(0.5 - distance / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 25.5) {
            float2 cell = p - period * floor(p / period + 0.5);
            float r = markWidth * 0.5;
            float radial = length(cell);
            float nearest = min(abs(radial - r * 0.75), abs(radial - r * 0.18));
            for (int i = 0; i < 8; ++i) {
                float a = float(i) * 0.7853981634;
                float2 center = float2(cos(a), sin(a)) * r * 0.45;
                nearest = min(nearest, abs(length(cell - center) - r * 0.2));
            }
            float2 rotated = float2(p.x + p.y, p.y - p.x);
            float spacing = period * 0.125;
            float2 mesh = abs(rotated - spacing * floor(rotated / spacing + 0.5));
            float meshDistance = min(mesh.x, mesh.y) * 0.7071067812;
            float threadWidth = max(r * 0.025, edgeWidth * 0.3);
            float medallion = clamp(0.5 + (threadWidth - nearest) / edgeWidth, 0.0, 1.0);
            float net = clamp(0.5 + (threadWidth * 0.5 - meshDistance) / edgeWidth, 0.0, 1.0)
                      * clamp(0.5 + (radial - r * 0.78) / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, max(medallion, net));
        }
        if (mode > 24.5) {
            float row = floor(p.y / period + 0.5);
            float parity = row - 2.0 * floor(row * 0.5);
            float x = p.x - parity * period * 0.5;
            float2 cell = float2(x - period * floor(x / period + 0.5), p.y - row * period);
            float r = markWidth * 0.5;
            float2 q = cell / r;
            float nearest = walavideoGeometryCubicDistance(q, float2(0.0, -0.82), float2(0.72, -0.82),
                                                          float2(0.74, -0.12), float2(0.42, 0.18));
            nearest = min(nearest, walavideoGeometryCubicDistance(q, float2(0.42, 0.18), float2(0.12, 0.48),
                                                                 float2(-0.45, 0.48), float2(-0.4, 0.88)));
            nearest = min(nearest, walavideoGeometryCubicDistance(q, float2(-0.4, 0.88), float2(-0.82, 0.65),
                                                                 float2(-0.76, 0.32), float2(-0.5, 0.15)));
            nearest = min(nearest, walavideoGeometryCubicDistance(q, float2(-0.5, 0.15), float2(-0.76, -0.36),
                                                                 float2(-0.54, -0.82), float2(0.0, -0.82)));
            float stalk = walavideoGeometryCubicDistance(q, float2(-0.04, -0.65), float2(-0.05, -0.18),
                                                        float2(0.0, 0.13), float2(-0.32, 0.48));
            float leaf1 = length((q - float2(-0.22, -0.36)) * float2(1.0, 1.7)) - 0.13;
            float leaf2 = length((q - float2(0.19, -0.2)) * float2(1.0, 1.7)) - 0.13;
            float leaf3 = length((q - float2(-0.17, 0.04)) * float2(1.0, 1.7)) - 0.1;
            float line = min(nearest, stalk) - 0.035;
            float shape = min(line, min(leaf1, min(leaf2, leaf3))) * r;
            float coverage = clamp(0.5 - shape / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 23.5) {
            float row = floor(p.y / period + 0.5);
            float parity = row - 2.0 * floor(row * 0.5);
            float x = p.x - parity * period * 0.5;
            float2 cell = float2(x - period * floor(x / period + 0.5), p.y - row * period);
            float r = markWidth * 0.5;
            float body = min(length(cell - float2(-r * 0.48, 0.0)) - r * 0.42,
                             length(cell - float2(0.0, r * 0.18)) - r * 0.58);
            body = min(body, length(cell - float2(r * 0.48, 0.0)) - r * 0.42);
            body = max(body, -cell.y - r * 0.25);
            float coverage = clamp(0.5 - body / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 22.5) {
            float row = floor(p.y / period + 0.5);
            float parity = row - 2.0 * floor(row * 0.5);
            float x = p.x - parity * period * 0.5;
            float2 cell = float2(x - period * floor(x / period + 0.5), p.y - row * period);
            float r = markWidth * 0.5;
            float stroke = r * 0.12;
            float nearest = walavideoGeometrySegmentDistance(cell, float2(-r * 0.8, -r * 0.35), float2(r * 0.6, -r * 0.35));
            nearest = min(nearest, walavideoGeometrySegmentDistance(cell, float2(-r, 0.0), float2(r, 0.0)));
            nearest = min(nearest, walavideoGeometrySegmentDistance(cell, float2(-r * 0.6, r * 0.35), float2(r * 0.8, r * 0.35)));
            nearest = min(nearest, walavideoGeometrySegmentDistance(cell, float2(-r * 0.35, -r * 0.35), float2(-r * 0.35, r * 0.35)));
            float coverage = clamp(0.5 + (stroke - nearest) / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 21.5) {
            float2 cell = p - period * floor(p / period + 0.5);
            float radius = markWidth * 0.5;
            float r = length(cell);
            float a = atan2(cell.x, cell.y);
            float nearest = INFINITY;
            if (abs(a) <= 1.0471975512) {
                nearest = min(abs(r - radius), abs(r - radius * 0.35));
            }
            for (int i = -3; i <= 3; ++i) {
                float angle = float(i) * 0.3490658504;
                float2 direction = float2(sin(angle), cos(angle));
                nearest = min(nearest, walavideoGeometrySegmentDistance(
                    cell, direction * radius * 0.35, direction * radius));
            }
            float lineWidth = radius * 0.07;
            float coverage = clamp(0.5 + (lineWidth * 0.5 - nearest) / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 20.5) {
            float stepWidth = period / 24.0;
            float2 grid = p / stepWidth;
            float2 index = floor(grid);
            float2 fraction = grid - index;
            float2 direction = select(float2(-1.0), float2(1.0), fraction >= 0.5);
            float2 blend = clamp(0.5 - min(fraction, 1.0 - fraction) * stepWidth / edgeWidth, 0.0, 0.5);
            float c00 = walavideoGlenColor(index);
            float c10 = walavideoGlenColor(index + float2(direction.x, 0.0));
            float c01 = walavideoGlenColor(index + float2(0.0, direction.y));
            float c11 = walavideoGlenColor(index + direction);
            float coverage = mix(mix(c00, c10, blend.x), mix(c01, c11, blend.x), blend.y);
            return mix(background, foreground, coverage);
        }
        if (mode > 19.5) {
            p = float2(p.x + p.y, p.y - p.x) * 0.7071067812;
            mode = 12.0;
        }
        if (mode > 17.5) {
            float cellSize = mode > 18.5 ? period * 0.5 : period;
            float row = floor(p.y / cellSize + 0.5);
            float parity = row - 2.0 * floor(row * 0.5);
            float x = p.x - (mode > 18.5 ? parity * cellSize * 0.5 : 0.0);
            float2 cell = float2(x - cellSize * floor(x / cellSize + 0.5), p.y - row * cellSize);
            float r = markWidth * (mode > 18.5 ? 0.25 : 0.5);
            float body = INFINITY;
            for (int i = 0; i < 5; ++i) {
                float angle = float(i) * 1.2566370614;
                float2 center = float2(cos(angle), sin(angle)) * r * 0.55;
                body = min(body, length(cell - center) - r * 0.45);
            }
            float centerHole = length(cell) - r * 0.18;
            float coverage = clamp(0.5 - max(body, -centerHole) / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 16.5) {
            float row = floor(p.y / period + 0.5);
            float parity = row - 2.0 * floor(row * 0.5);
            float x = p.x - parity * period * 0.5;
            float2 cell = float2(x - period * floor(x / period + 0.5), p.y - row * period);
            float r = markWidth * 0.5;
            float radial = length(cell);
            float ring = abs(radial - r) - r * 0.07;
            float highlight = max(abs(radial - r * 0.68) - r * 0.04,
                                  max(cell.x + r * 0.1, r * 0.1 - cell.y));
            float coverage = clamp(0.5 - min(ring, highlight) / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 14.5) {
            float2 cell = p - period * floor(p / period + 0.5);
            float r = markWidth * 0.5;
            if (mode > 15.5) cell.x -= 0.12 * (cell.y + r);
            float offset = mode < 15.5 ? 0.7 : 1.35;
            float2 side = float2(offset * r, 0.0);
            float body = max(length(cell - side), length(cell + side)) - r * sqrt(1.0 + offset * offset);
            float line = walavideoGeometrySegmentDistance(cell, float2(0.0, -r), float2(0.0, r));
            int count = mode < 15.5 ? 3 : 5;
            float spread = mode < 15.5 ? 0.34 : 0.22;
            for (int i = 0; i < count; ++i) {
                float y = r * (-0.6 + 1.2 * (float(i) + 0.5) / float(count));
                float2 center = float2(0.0, y);
                float2 tip = float2(spread * r, y + 0.2 * r);
                line = min(line, walavideoGeometrySegmentDistance(cell, center, tip));
                line = min(line, walavideoGeometrySegmentDistance(cell, center, float2(-tip.x, tip.y)));
            }
            float cut = line - max(r * 0.045, edgeWidth * 0.3);
            float coverage = clamp(0.5 - max(body, -cut) / edgeWidth, 0.0, 1.0);
            if (mode > 15.5) {
                float shaft = walavideoGeometrySegmentDistance(cell, float2(0.0, -r * 1.25),
                                                                float2(0.0, -r * 0.9));
                coverage = max(coverage, clamp(0.5 + (r * 0.045 - shaft) / edgeWidth, 0.0, 1.0));
            }
            return mix(background, foreground, coverage);
        }
        if (mode > 13.5) {
            float2 cell = p - period * floor(p / period + 0.5);
            float r = markWidth * 0.5;
            float2 large = float2(r, r * 0.55);
            float2 small = float2(r * 0.65, r * 0.33);
            float main = (abs(cell.x) / large.x + abs(cell.y) / large.y - 1.0) / length(1.0 / large);
            float sideY = abs(abs(cell.y) - r * 0.55);
            float sides = (abs(cell.x) / small.x + sideY / small.y - 1.0) / length(1.0 / small);
            float coverage = clamp(0.5 - min(main, sides) / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 12.5) {
            float2 cell = p - period * floor(p / period + 0.5);
            float r = markWidth * 0.25;
            float nearest = INFINITY;
            for (int i = 0; i < 4; ++i) {
                float angle = float(i) * 1.5707963268;
                float2 axis = float2(cos(angle), sin(angle));
                float2 normal = float2(-axis.y, axis.x);
                float2 middle = axis * r;
                float petal = max(length(cell - middle - normal * r),
                                  length(cell - middle + normal * r)) - r * 1.4142135624;
                nearest = min(nearest, petal);
            }
            float coverage = clamp(0.5 - nearest / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 11.5) {
            float2 index = floor(p / period);
            float2 local = p - index * period;
            float parity = index.x + index.y;
            parity -= 2.0 * floor(parity * 0.5);
            float edge = min(min(local.x, period - local.x), min(local.y, period - local.y));
            float middle = abs((parity < 0.5 ? local.y : local.x) - period * 0.5);
            float distance = min(edge, middle) - markWidth * 0.5;
            float coverage = clamp(0.5 + distance / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 10.5) {
            float stepWidth = period * 0.125;
            float2 grid = p / stepWidth;
            float2 index = floor(grid);
            float2 fraction = grid - index;
            float2 direction = select(float2(-1.0), float2(1.0), fraction >= 0.5);
            float2 blend = clamp(0.5 - min(fraction, 1.0 - fraction) * stepWidth / edgeWidth, 0.0, 0.5);
            float c00 = walavideoHoundstoothColor(index);
            float c10 = walavideoHoundstoothColor(index + float2(direction.x, 0.0));
            float c01 = walavideoHoundstoothColor(index + float2(0.0, direction.y));
            float c11 = walavideoHoundstoothColor(index + direction);
            float coverage = mix(mix(c00, c10, blend.x), mix(c01, c11, blend.x), blend.y);
            return mix(background, foreground, coverage);
        }
        if (mode > 9.5) {
            float2 phase = p - 2.0 * period * floor(p / (2.0 * period));
            float2 distance = min(phase - period, 2.0 * period - phase);
            float2 bands = clamp(0.5 + distance / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, (bands.x + bands.y) * 0.5);
        }
        float2 cell = p - period * floor(p / period + 0.5);
        float radius = markWidth * 0.5;
        float2 pAbs = abs(cell);
        float distance;
        if (mode < 0.5) distance = length(cell) - radius;
        else if (mode < 1.5) distance = min(pAbs.x, pAbs.y) - radius;
        else if (mode < 2.5) distance = max(-cell.y - radius * 0.5,
            0.8660254038 * pAbs.x + 0.5 * cell.y - radius * 0.5);
        else if (mode < 3.5) distance = (pAbs.x + pAbs.y - radius) * 0.7071067812;
        else if (mode < 4.5) distance = max(0.8660254038 * pAbs.x + 0.5 * pAbs.y, pAbs.y) - radius;
        else if (mode < 5.5) {
            float radial = length(p);
            distance = abs(radial - period * floor(radial / period + 0.5)) - radius;
        } else if (mode < 6.5) {
            float h = period * 0.8660254038;
            float2 uv = float2(p.x / period - p.y / (2.0 * h), p.y / h);
            float2 f = uv - floor(uv);
            float sum = f.x + f.y;
            float edge = sum < 1.0 ? min(min(f.x, f.y), 1.0 - sum)
                                   : min(min(1.0 - f.x, 1.0 - f.y), sum - 1.0);
            distance = (sum < 1.0 ? -edge : edge) * h;
        } else if (mode < 7.5) {
            distance = max(max(pAbs.x, pAbs.y) - (period * 0.5 - radius),
                           (pAbs.x + pAbs.y - period * 0.7071067812) * 0.7071067812 + radius);
        } else if (mode < 8.5) {
            float r = radius * 0.5;
            distance = min(min(length(cell - float2(r, 0.0)), length(cell + float2(r, 0.0))),
                           min(length(cell - float2(0.0, r)), length(cell + float2(0.0, r)))) - r;
        } else {
            float nearest = INFINITY;
            bool inside = false;
            for (int i = 0; i < 10; ++i) {
                float a = 1.5707963268 + float(i) * 0.6283185307;
                float b = 1.5707963268 + float(i + 1) * 0.6283185307;
                float ra = (i % 2 == 0) ? radius : radius * 0.3819660113;
                float rb = (i % 2 == 0) ? radius * 0.3819660113 : radius;
                float2 v = float2(cos(a), sin(a)) * ra;
                float2 w = float2(cos(b), sin(b)) * rb;
                float2 e = w - v;
                float t = clamp(dot(cell - v, e) / dot(e, e), 0.0, 1.0);
                nearest = min(nearest, length(cell - (v + t * e)));
                if ((v.y > cell.y) != (w.y > cell.y)) {
                    inside = inside != (cell.x < v.x + (cell.y - v.y) * e.x / e.y);
                }
            }
            distance = inside ? -nearest : nearest;
        }
        float coverage = clamp(0.5 - distance / edgeWidth, 0.0, 1.0);
        return mix(background, foreground, coverage);
    }
    } }
    """

    private static let lineSource = """
    #include <metal_stdlib>
    #include <CoreImage/CoreImage.h>
    using namespace metal;
    extern "C" { namespace coreimage {
    float walavideoPatternSegmentDistance(float2 p, float2 a, float2 b) {
        float2 d = b - a;
        float t = clamp(dot(p - a, d) / dot(d, d), 0.0, 1.0);
        return length(p - (a + t * d));
    }
    float4 walavideoPatternLines(sample_t foreground, sample_t background,
                                 float periodX, float periodY, float amplitude,
                                 float lineWidth, float edgeWidth, float mode,
                                 destination dest) [[ stitchable ]] {
        float2 p = dest.coord();
        float distance;
        if (mode > 18.5) {
            float phase = p.x * 6.28318530718 / periodX;
            float y = p.y - amplitude * sin(phase);
            y -= periodY * floor(y / periodY + 0.5);
            float nearest = min(abs(y), abs(abs(y) - periodY * 0.12));
            float slope = amplitude * 6.28318530718 / periodX * cos(phase);
            nearest /= sqrt(1.0 + slope * slope);
            float coverage = clamp(0.5 + (lineWidth * 0.5 - nearest) / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 17.5) {
            float2 q = float2(p.x + p.y, p.y - p.x) * 0.7071067812;
            float phaseX = q.x * 6.28318530718 / periodX;
            float phaseY = q.y * 6.28318530718 / periodY;
            float horizontal = q.y - amplitude * cos(phaseX);
            float vertical = q.x - amplitude * cos(phaseY);
            horizontal -= periodY * floor(horizontal / periodY + 0.5);
            vertical -= periodX * floor(vertical / periodX + 0.5);
            float slopeX = amplitude * 6.28318530718 / periodX * sin(phaseX);
            float slopeY = amplitude * 6.28318530718 / periodY * sin(phaseY);
            float nearest = min(abs(horizontal) / sqrt(1.0 + slopeX * slopeX),
                                abs(vertical) / sqrt(1.0 + slopeY * slopeY));
            float coverage = clamp(0.5 + (lineWidth * 0.5 - nearest) / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 16.5) {
            float2 size = float2(periodX, periodY);
            float2 cell = p - size * floor(p / size);
            float2 points[10] = {
                float2(-0.1, 0.1), float2(0.9, 0.1), float2(0.9, 0.9),
                float2(0.1, 0.9), float2(0.1, 0.3), float2(0.7, 0.3),
                float2(0.7, 0.7), float2(0.3, 0.7), float2(0.3, 0.5), float2(0.5, 0.5)
            };
            float nearest = INFINITY;
            for (int y = -1; y <= 1; ++y) {
                for (int x = -1; x <= 1; ++x) {
                    float2 offset = float2(float(x), float(y)) * size;
                    for (int i = 0; i < 9; ++i) {
                        nearest = min(nearest, walavideoPatternSegmentDistance(
                            cell, points[i] * size + offset, points[i + 1] * size + offset));
                    }
                }
            }
            float coverage = clamp(0.5 + (lineWidth * 0.5 - nearest) / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 15.5) {
            float2 size = float2(periodX, periodY);
            float2 cell = p - size * floor(p / size + 0.5);
            float nearest = INFINITY;
            for (int i = 0; i < 6; ++i) {
                float a = float(i) * 1.0471975512;
                float2 axis = float2(cos(a), sin(a));
                float2 normal = float2(-axis.y, axis.x);
                float2 junction = axis * amplitude * 0.65;
                float2 branch = axis * amplitude * 0.4;
                nearest = min(nearest, walavideoPatternSegmentDistance(cell, float2(0.0), axis * amplitude));
                nearest = min(nearest, walavideoPatternSegmentDistance(cell, junction, branch + normal * amplitude * 0.22));
                nearest = min(nearest, walavideoPatternSegmentDistance(cell, junction, branch - normal * amplitude * 0.22));
            }
            float coverage = clamp(0.5 + (lineWidth * 0.5 - nearest) / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 14.5) {
            float column = floor(p.x / periodX + 0.5);
            float y = p.y - periodY * floor(p.y / periodY + 0.5);
            float nearest = INFINITY;
            for (int i = -1; i <= 1; ++i) {
                float x = p.x - (column + float(i)) * periodX;
                nearest = min(nearest, abs(length(float2(x, y)) - amplitude));
            }
            float coverage = clamp(0.5 + (lineWidth * 0.5 - nearest) / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 13.5) {
            float column = floor(p.x / periodX + 0.5);
            float x = p.x - column * periodX;
            float parity = column - 2.0 * floor(column * 0.5);
            float slope = amplitude * 2.0 / periodX;
            float y = p.y - (parity < 0.5 ? slope : -slope) * x + parity * periodY * 0.25;
            float nearest = abs(y - periodY * floor(y / periodY + 0.5)) / sqrt(1.0 + slope * slope);
            float coverage = clamp(0.5 + (lineWidth * 0.5 - nearest) / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 12.5) {
            float index = floor(p.x / periodX);
            float phase = p.y * 6.28318530718 / periodY;
            float displacement = amplitude * cos(phase);
            float slope = amplitude * 6.28318530718 / periodY * sin(phase);
            float normal = sqrt(1.0 + slope * slope);
            float nearest = INFINITY;
            for (int i = -1; i <= 1; ++i) {
                float column = index + float(i);
                float parity = column - 2.0 * floor(column * 0.5);
                float x = column * periodX + (parity < 0.5 ? displacement : -displacement);
                nearest = min(nearest, abs(p.x - x) / normal);
            }
            float coverage = clamp(0.5 + (lineWidth * 0.5 - nearest) / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 11.5) {
            float column = floor(p.x / periodX + 0.5);
            float x = p.x - column * periodX;
            float parity = column - 2.0 * floor(column * 0.5);
            float slope = 2.0 * amplitude / periodX;
            float y = p.y + slope * abs(x) + parity * periodY * 0.5;
            float band = y - periodY * floor(y / periodY + 0.5);
            float feather = max((abs(band) - periodY * 0.25) / sqrt(1.0 + slope * slope),
                                max(lineWidth - abs(x), abs(x) - periodX * 0.5 + lineWidth));
            float shaft = abs(x) - lineWidth * 0.5;
            float coverage = clamp(0.5 - min(feather, shaft) / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode > 10.5) {
            float2 index = floor(p / float2(periodX, periodY) + 0.5);
            float2 cell = p - index * float2(periodX, periodY);
            float parity = index.x + index.y;
            parity -= 2.0 * floor(parity * 0.5);
            float along = parity < 0.5 ? cell.x : cell.y;
            float across = parity < 0.5 ? cell.y : cell.x;
            float spacing = (parity < 0.5 ? periodY : periodX) * 0.25;
            float nearest = min(abs(across), abs(abs(across) - spacing));
            float signedDistance = max(abs(along) - amplitude, nearest - lineWidth * 0.5);
            float coverage = clamp(0.5 - signedDistance / edgeWidth, 0.0, 1.0);
            return mix(background, foreground, coverage);
        }
        if (mode < 0.5) {
            float row = floor(p.y / periodY);
            float y = p.y - periodY * floor(p.y / periodY + 0.5);
            float parity = row - 2.0 * floor(row * 0.5);
            float x = p.x - parity * periodX * 0.5;
            x -= periodX * floor(x / periodX + 0.5);
            distance = min(abs(x), abs(y));
        } else if (mode < 1.5) {
            float2 diagonal = float2(p.x / periodX + p.y / periodY,
                                     p.x / periodX - p.y / periodY);
            float bend = amplitude / periodX;
            float2 phase = diagonal.yx * 6.28318530718;
            float2 warped = diagonal + bend * sin(phase);
            float2 nearest = abs(warped - floor(warped + 0.5));
            float2 slope = bend * 6.28318530718 * cos(phase);
            float2 normalU = float2((1.0 + slope.x) / periodX, (1.0 - slope.x) / periodY);
            float2 normalV = float2((1.0 + slope.y) / periodX, (slope.y - 1.0) / periodY);
            distance = min(nearest.x / length(normalU), nearest.y / length(normalV));
        } else if (mode < 3.5) {
            float phase = p.x / periodX - floor(p.x / periodX);
            float wave;
            float slope;
            if (mode < 2.5) {
                wave = amplitude * (1.0 - 4.0 * abs(phase - 0.5));
                slope = (phase < 0.5 ? 4.0 : -4.0) * amplitude / periodX;
            } else {
                float a = phase * 6.28318530718;
                wave = amplitude * sin(a);
                slope = amplitude * 6.28318530718 * cos(a) / periodX;
            }
            float y = p.y - wave;
            y -= periodY * floor(y / periodY + 0.5);
            distance = abs(y) / sqrt(1.0 + slope * slope);
        } else if (mode < 5.5) {
            float2 cellIndex = floor(p / float2(periodX, periodY) + 0.5);
            float2 cell = p - cellIndex * float2(periodX, periodY);
            float horizontal = max(abs(cell.x) - amplitude, abs(cell.y) - lineWidth * 0.5);
            float vertical = max(abs(cell.y) - amplitude, abs(cell.x) - lineWidth * 0.5);
            float parity = cellIndex.x + cellIndex.y;
            parity -= 2.0 * floor(parity * 0.5);
            float signedDistance = mode < 4.5 || parity < 0.5 ? min(horizontal, vertical) : horizontal;
            distance = signedDistance + lineWidth * 0.5;
        } else if (mode < 7.5) {
            float2 cell = p - float2(periodX, periodY) * floor(p / float2(periodX, periodY) + 0.5);
            if (mode < 6.5) distance = min(abs(cell.x), abs(cell.y));
            else distance = max(abs(cell.x) - amplitude, abs(cell.y) - lineWidth * 0.5) + lineWidth * 0.5;
        } else if (mode < 8.5) {
            float2 a = p - periodX * floor(p / periodX + 0.5);
            float2 b = p - periodX * (floor(p / periodX) + 0.5);
            float radius = periodX * 0.5;
            distance = min(abs(length(a) - radius), abs(length(b) - radius));
        } else {
            float h = periodX * 0.8660254038;
            float2 uv = float2(p.x / periodX - p.y / (2.0 * h), p.y / h);
            float2 f = uv - floor(uv);
            float2 a = float2(periodX, 0.0), b = float2(periodX * 0.5, h);
            float2 point = f.x * a + f.y * b;
            float2 v0 = f.x + f.y < 1.0 ? float2(0.0) : a + b;
            if (mode < 9.5) {
                float2 center = (v0 + a + b) / 3.0;
                distance = min(min(walavideoPatternSegmentDistance(point, v0, a),
                                   walavideoPatternSegmentDistance(point, a, b)),
                               walavideoPatternSegmentDistance(point, b, v0));
                distance = min(distance, min(min(walavideoPatternSegmentDistance(point, center, v0),
                                                 walavideoPatternSegmentDistance(point, center, a)),
                                             walavideoPatternSegmentDistance(point, center, b)));
            } else {
                float2 m0 = (v0 + a) * 0.5, m1 = (a + b) * 0.5, m2 = (b + v0) * 0.5;
                distance = min(min(walavideoPatternSegmentDistance(point, m0, m1),
                                   walavideoPatternSegmentDistance(point, m1, m2)),
                               walavideoPatternSegmentDistance(point, m2, m0));
            }
        }
        float coverage = clamp(0.5 + (lineWidth * 0.5 - distance) / edgeWidth, 0.0, 1.0);
        return mix(background, foreground, coverage);
    }
    } }
    """

    private static let oceanWavesSource = """
    #include <metal_stdlib>
    #include <CoreImage/CoreImage.h>
    using namespace metal;
    extern "C" { namespace coreimage {
    float4 walavideoPatternOceanWaves(sample_t foreground, sample_t background,
                                      float radius, float arcSpacing, float arcCount,
                                      float lineWidth, float edgeWidth,
                                      destination dest) [[ stitchable ]] {
        float2 p = dest.coord();
        float row = floor(p.y / radius);
        float parity = row - 2.0 * floor(row * 0.5);
        float x = p.x - parity * radius;
        x -= 2.0 * radius * floor(x / (2.0 * radius) + 0.5);
        float2 local = float2(x, p.y - row * radius);
        float radial = length(local);
        float maxIndex = min(arcCount - 1.0, ceil(radius / arcSpacing) - 1.0);
        float index = clamp(round((radius - radial) / arcSpacing), 0.0, maxIndex);
        float arcRadius = radius - index * arcSpacing;
        float distance = abs(radial - arcRadius);
        float coverage = radial <= radius + (lineWidth + edgeWidth) * 0.5
            ? clamp(0.5 + (lineWidth * 0.5 - distance) / edgeWidth, 0.0, 1.0) : 0.0;
        return mix(background, foreground, coverage);
    }
    } }
    """
}
