import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import simd
import WalavideoCore

/// The plane and optional deformation of paint that does not lie on the frame's base plane.
struct EffectDrawingSpace: Sendable, Equatable {
    var plane: SpatialPlane
    var surface: SpatialSurface?

    mutating func transform(by image: CGAffineTransform, spatial: simd_double4x4? = nil,
                            extent: CGRect) throws {
        plane.apply(imageTransform: image, spatialTransform: spatial)
        surface = try surface?.transformed(image: image, spatial: spatial ?? SpatialGeometry.affine(image), extent: extent)
    }
}

enum EffectDrawingFace: Hashable, Sendable {
    case front
    case back
}

/// One drawing passed between effects. No object or effect identity is retained.
struct EffectDrawing: Sendable, Equatable {
    var image: CIImage
    var alphaMask: CIImage
    var bounds: CGRect
    var blendMode: WalavideoCore.BlendMode = .normal
    var scalableImage: ScalableImage?
    var scalableAlpha: ScalableImage?
    var space: EffectDrawingSpace?
    var face: EffectDrawingFace?
    /// Input position during a single effect stage, used to merge results from different planes.
    var stageInputOrder: Int?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.image === rhs.image && lhs.alphaMask === rhs.alphaMask &&
        lhs.bounds == rhs.bounds && lhs.blendMode == rhs.blendMode &&
        lhs.scalableImage === rhs.scalableImage && lhs.scalableAlpha === rhs.scalableAlpha && lhs.space == rhs.space && lhs.face == rhs.face
    }

    mutating func mapImages(_ transform: (CIImage) throws -> CIImage) rethrows {
        scalableImage = nil
        scalableAlpha = nil
        let sharesAlpha = image === alphaMask
        if !image.extent.isEmpty { image = try transform(image) }
        alphaMask = sharesAlpha ? image : try transform(alphaMask)
    }

    /// Generated paint consumes the unpainted foreground, keeping actual source paint.
    var painted: Self {
        var value = self
        value.alphaMask = image
        value.scalableAlpha = scalableImage
        return value
    }

    mutating func retainScalableContent(from source: Self, transformedBy transform: CGAffineTransform) {
        scalableImage = source.scalableImage?.transformed(by: transform)
        scalableAlpha = source.scalableAlpha?.transformed(by: transform)
    }

    /// Resample shared coverage together, while retaining each paint and blend mode.
    static func transformed(_ drawings: [Self], by transform: CGAffineTransform, extent: CGRect) -> [Self] {
        let faces = Set(drawings.map(\.face))
        if faces.count > 1 {
            var result = drawings
            for face in faces {
                let indices = drawings.indices.filter { drawings[$0].face == face }
                let transformed = Self.transformed(indices.map { drawings[$0] }, by: transform, extent: extent)
                for (index, drawing) in zip(indices, transformed) { result[index] = drawing }
            }
            return result
        }
        var result = drawings.map { drawing in
            var value = drawing
            value.bounds = value.bounds.applying(transform)
            return value
        }
        // Unit axis transforms with integral offsets map pixel centres to pixel centres.
        let aligned = abs(transform.a) == 1 && abs(transform.d) == 1 && transform.b == 0 && transform.c == 0
            && transform.tx == transform.tx.rounded() && transform.ty == transform.ty.rounded()
        guard drawings.count > 1, !aligned else {
            for index in result.indices { result[index].mapImages { $0.transformed(by: transform) } }
            return result
        }
        var imageTransmission: CIImage?
        var alphaTransmission: CIImage?
        // A bilinear sample needs a one-pixel input halo; transmission outside the paints is one.
        let opaque = CIImage(color: .white).cropped(to: extent.insetBy(dx: -1, dy: -1))
        for index in drawings.indices.reversed() {
            let drawing = drawings[index]
            func resampled(_ image: CIImage, transmission: inout CIImage?) -> CIImage {
                guard !image.extent.isEmpty else { return image }
                let source = image.samplingLinear().transformed(by: transform)
                let remaining = transmission ?? opaque
                let output: CIImage
                if let upper = transmission {
                    let visible = image.applyingFilter("CISourceInCompositing", parameters: [
                        kCIInputBackgroundImageKey: upper,
                    ]).insertingIntermediate(cache: true)
                    guard let adjusted = coverageKernel.apply(extent: source.extent,
                        roiCallback: { _, rect in rect }, arguments: [source,
                            visible.samplingLinear().transformed(by: transform),
                            upper.samplingLinear().transformed(by: transform)])
                    else { preconditionFailure("Configured resampling kernel must produce an image.") }
                    output = adjusted
                } else { output = source }
                // Addition does not occlude the paints behind it.
                if drawing.blendMode != .plusLighter {
                    transmission = remaining.applyingFilter("CISourceOutCompositing", parameters: [
                        kCIInputBackgroundImageKey: image,
                    ]).insertingIntermediate(cache: true)
                }
                return output
            }
            let sharesAlpha = drawing.image === drawing.alphaMask && imageTransmission === alphaTransmission
            result[index].image = resampled(drawing.image, transmission: &imageTransmission)
            if sharesAlpha {
                result[index].alphaMask = result[index].image
                alphaTransmission = imageTransmission
            } else {
                result[index].alphaMask = resampled(drawing.alphaMask, transmission: &alphaTransmission)
            }
        }
        return result
    }

    /// Resamples shared coverage with a caller-provided image mapping, retaining each drawing.
    static func resampled(_ drawings: [Self], transmissionExtent: CGRect,
                          using transform: (CIImage) throws -> CIImage) throws -> [Self] {
        var result = drawings
        var imageTransmission: CIImage?
        var alphaTransmission: CIImage?
        let opaque = CIImage(color: .white).cropped(to: transmissionExtent)
        let transparent = CIImage(color: .clear).cropped(to: transmissionExtent)
        func padded(_ image: CIImage) -> CIImage {
            image.composited(over: transparent)
        }
        for index in drawings.indices.reversed() {
            let drawing = drawings[index]
            func resample(_ image: CIImage, transmission: inout CIImage?) throws -> CIImage {
                guard !image.extent.isEmpty else { return image }
                let source = try transform(padded(image))
                let remaining = transmission ?? opaque
                let output: CIImage
                if let upper = transmission {
                    let visible = image.applyingFilter("CISourceInCompositing", parameters: [
                        kCIInputBackgroundImageKey: upper,
                    ]).insertingIntermediate(cache: true)
                    let warpedVisible = try transform(padded(visible))
                    let warpedUpper = try transform(upper)
                    guard let adjusted = coverageKernel.apply(extent: source.extent, roiCallback: { _, rect in rect },
                                                              arguments: [source, warpedVisible, warpedUpper]) else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    output = adjusted
                } else {
                    output = source
                }
                if drawing.blendMode != .plusLighter {
                    transmission = remaining.applyingFilter("CISourceOutCompositing", parameters: [
                        kCIInputBackgroundImageKey: image,
                    ]).insertingIntermediate(cache: true)
                }
                return output
            }
            let sharesAlpha = drawing.image === drawing.alphaMask && imageTransmission === alphaTransmission
            result[index].scalableImage = nil
            result[index].scalableAlpha = nil
            result[index].image = try resample(drawing.image, transmission: &imageTransmission)
            if sharesAlpha {
                result[index].alphaMask = result[index].image
                alphaTransmission = imageTransmission
            } else {
                result[index].alphaMask = try resample(drawing.alphaMask, transmission: &alphaTransmission)
            }
        }
        return result
    }

    private static let coverageKernel: CIKernel = {
        do {
            guard let kernel = try CIKernel.kernels(withMetalString: """
                #include <metal_stdlib>
                #include <CoreImage/CoreImage.h>
                using namespace metal;
                extern "C" { namespace coreimage {
                float4 walavideoResampledCoverage(sample_t image, sample_t visible, sample_t transmission) [[ stitchable ]] {
                    // Retain shared coverage without subtracting nearly equal opaque alpha values.
                    // Keep hidden paint when the foreground is opaque; a later effect can reveal it.
                    float alpha = transmission.a > 0.0f
                        ? clamp(visible.a / transmission.a, 0.0f, 1.0f) : image.a;
                    return image.a > 0.0f ? float4(image.rgb * (alpha / image.a), alpha) : image;
                }
                }}
                """).first
            else { preconditionFailure("Missing built-in resampling kernel.") }
            return kernel
        } catch { preconditionFailure("Invalid built-in resampling kernel: \(error)") }
    }()
}

struct EffectFrame: Equatable {
    /// The common frame geometry still describes the entire input boundary.
    fileprivate var drawingPlane: SpatialPlane? = nil
    var spatialSurface: SpatialSurface? = nil
    var drawings: [EffectDrawing]
    var geometry: VideoEffectGeometry
    fileprivate var contourMeasurement: ContourBoundaryMeasurement? = nil
    var extent: CGRect

    var spatialPlane: SpatialPlane { drawingPlane ?? geometry.spatialPlane }

    var currentImage: CIImage {
        if drawings.count == 1 { return drawings[0].image }
        return PreparedEffectImage(drawings: drawings, extent: extent, padding: 0, dynamicRange: .hdrHLG).image
    }
    /// Read the current coverage without replacing the separate paint or blend modes.
    var currentAlphaMask: CIImage {
        if drawings.count == 1 { return drawings[0].alphaMask }
        let masks = drawings.map { drawing in
            var mask = drawing
            mask.image = drawing.alphaMask
            return mask
        }
        return PreparedEffectImage(drawings: masks, extent: extent, padding: 0, dynamicRange: .hdrHLG).image
    }
    var drawingBounds: CGRect { geometry.drawingBounds }
    var objectBounds: CGRect { geometry.objectBounds }

    mutating func rebaseSpaces(by transform: CGAffineTransform, extent: CGRect) throws {
        var rebased: [(input: EffectDrawingSpace, output: EffectDrawingSpace)] = []
        for index in drawings.indices {
            guard let input = drawings[index].space else { continue }
            if let prior = rebased.first(where: { $0.input == input }) {
                drawings[index].space = prior.output
            } else {
                var output = input
                try output.transform(by: transform, extent: extent)
                drawings[index].space = output
                rebased.append((input, output))
            }
        }
    }

    init(
        currentImage: CIImage, alphaMask: CIImage,
        drawingBounds: CGRect, objectBounds: CGRect,
        blendMode: WalavideoCore.BlendMode = .normal
    ) {
        drawings = [EffectDrawing(image: currentImage, alphaMask: alphaMask, bounds: drawingBounds,
                                  blendMode: blendMode)]
        extent = currentImage.extent.union(alphaMask.extent)
        geometry = VideoEffectGeometry(drawingBounds: drawingBounds, objectBounds: objectBounds,
                                       yAxisPointsDown: false)
    }
}

/// The drawings above an afterimage effect, evaluated at one earlier frame and
/// already placed in the current evaluation space.
struct AfterimageSample {
    var drawings: [EffectDrawing]
    var opacity: Double
}

/// Core側の保存定義へ描画処理を結び付ける。
struct VideoEffectRuntimeDefinition: @unchecked Sendable {
    let typeID: EffectTypeID
    let descriptor: EffectDefinitionDescriptor?
    /// The effect reads a backdrop image as an input of its own.
    let needsBackdrop: (VideoEffect) -> Bool
    /// The effect's drawings blend with or sample the composition behind them, so the compositor
    /// must supply that composition. It is the effect that answers, not the compositor.
    let blendsWithBackdrop: (VideoEffect) -> Bool
    let evaluatesWholeFrame: Bool
    fileprivate let apply: (VideoEffect, EffectStageInputs, inout EffectFrame) throws -> Void
}

private extension ColorContent {
    /// A material that reads the composition behind it as the backdrop input of its stage. The material
    /// finishes its pixels there, so later effects receive them like any other paint.
    var readsBackdrop: Bool {
        guard kind == .material else { return false }
        switch material.preset {
        case .frostedGlass: return material.frostedGlass.transparencyPercent < 100
        case .plastic: return material.plastic.isTransparent || material.plastic.reflectionPercent > 0
        case .mica, .acrylic: return false
        }
    }

    /// A material that shows the composition behind it, through the backdrop or through its own input.
    var samplesBackdrop: Bool {
        guard kind == .material else { return false }
        switch material.preset {
        case .frostedGlass, .plastic: return readsBackdrop
        case .mica, .acrylic: return material.fluent.source == .none
        }
    }
}

extension EffectStageInputs {
    static let runtimeDefinitions: [VideoEffectRuntimeDefinition] = {
        var definitions: [VideoEffectRuntimeDefinition] = []
        definitions.append(definition(
            for: .fill,
            blendsWithBackdrop: { effect in
                guard case let .fill(settings) = effect.settings else { return false }
                return settings.blendMode != .normal || settings.content.samplesBackdrop
            },
            settings: { effect -> FillEffectSettings? in if case let .fill(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                let extent = frame.extent
                guard settings.effectStrengthPercent != 0,
                      let fill = try inputs.paint(settings.content, frame: frame) else { return }
                let inverseBoundary = settings.isInverted ? try inputs.boundaryMask(for: frame.geometry, extent: extent) : nil
                frame.drawings = frame.drawings.flatMap { drawing in
                    var target = drawing.alphaMask
                    if let inverseBoundary {
                        target = inputs.subtract(target, from: inverseBoundary, extent: extent)
                    }
                    let shape = target
                    target = inputs.applyingOpacity(applyingOpacity: CGFloat(settings.effectStrengthPercent / 100),
                                             to: target, extent: extent)
                    var output = inputs.drawing(fill, tinted: inputs.masked(fill.tint, through: target, extent: extent), through: target,
                        shape: shape,
                        bounds: settings.isInverted ? frame.objectBounds : drawing.bounds, blendMode: settings.blendMode, extent: extent)
                    output.stageInputOrder = drawing.stageInputOrder
                    if !settings.isInverted, fill.material == nil, let mask = drawing.scalableAlpha {
                        let painted = mask.applyingOpacity(settings.effectStrengthPercent / 100).painted(with: fill.tint)
                        output.scalableImage = painted
                        output.scalableAlpha = painted
                    }
                    return drawing.image.extent.isEmpty ? [output] : [drawing.painted, output]
                }
                frame.geometry.apply(.fill(settings))
            }
        ))
        definitions.append(definition(
            for: .outline,
            blendsWithBackdrop: { effect in
                guard case let .outline(settings) = effect.settings else { return false }
                return settings.blendMode != .normal || settings.content.samplesBackdrop
            },
            settings: { effect -> OutlineEffectSettings? in if case let .outline(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                let width = CGFloat(max(0, settings.width))
                let extent = frame.extent
                guard width > 0, settings.effectStrengthPercent != 0,
                      let color = try inputs.paint(settings.content, frame: frame) else { return }
                // Sample the mask on a half-pixel grid; only the new stroke is resampled.
                let scale = CGAffineTransform(scaleX: 2, y: 2)
                let maskExtent = extent.applying(scale)
                let original = frame.currentAlphaMask
                let source = original.samplingLinear().transformed(by: scale)
                func expanded(_ spread: CGFloat) -> CIImage {
                    // Each output pixel center falls on the corner of four half-pixels, so linear sampling
                    // averages them: area coverage without the ringing a windowed-sinc filter adds at edges.
                    inputs.morphology(source, spread: spread, extent: maskExtent,
                               join: settings.lineJoin, miterLimit: settings.coreGraphicsMiterLimit)
                        .samplingLinear()
                        .transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
                        .cropped(to: extent)
                }
                let strokeMask: CIImage
                let expansion: CGFloat
                switch settings.position {
                case .outside:
                    strokeMask = inputs.outlineSubtract(original, from: expanded(width * 2), extent: extent)
                    expansion = width
                case .center:
                    strokeMask = inputs.subtract(expanded(-width), from: expanded(width), extent: extent)
                    expansion = width / 2
                case .inside:
                    strokeMask = inputs.subtract(expanded(-width * 2), from: original, extent: extent)
                    expansion = 0
                }
                let mask = inputs.applyingOpacity(applyingOpacity: CGFloat(settings.effectStrengthPercent / 100),
                                           to: inputs.cachedIntermediate(strokeMask), extent: extent)
                let output = inputs.drawing(color, tinted: inputs.masked(color.tint, through: mask, extent: extent), through: mask,
                    shape: strokeMask,
                    bounds: frame.drawingBounds.insetBy(dx: -expansion, dy: -expansion),
                    blendMode: settings.blendMode, extent: extent)
                let existing = frame.drawings.filter { !$0.image.extent.isEmpty }.map(\.painted)
                // Like a drop shadow, an outside ring lies behind the current coverage, whose antialiased
                // edge then composites over it. Centered and inside rings cover the body from the front.
                frame.drawings = settings.position == .outside ? [output] + existing : existing + [output]
                frame.geometry.apply(.outline(settings))
            }
        ))
        definitions.append(definition(
            for: .shadow,
            blendsWithBackdrop: { effect in
                guard case let .shadow(settings) = effect.settings else { return false }
                return settings.blendMode != .normal || settings.content.samplesBackdrop
            },
            settings: { effect -> ShadowEffectSettings? in if case let .shadow(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                let extent = frame.extent
                guard settings.content.isVisible, settings.effectStrengthPercent != 0,
                      let color = try inputs.paint(settings.content, frame: frame) else { return }
                let shift = CGAffineTransform(translationX: settings.x, y: -settings.y)
                let spread = CGFloat(settings.kind == .drop ? settings.spread : -settings.spread)
                let radius = max(0, settings.radius)
                let combinedAlpha = frame.currentAlphaMask
                let alpha = settings.locksAlpha ? inputs.opaqueAlphaMask(combinedAlpha) : inputs.clampedCoverageMask(combinedAlpha)
                // Keep intermediate pixels outside the output until after the shift.
                let spreadBounds = frame.drawingBounds.insetBy(dx: -spread, dy: -spread)
                let calculationExtent = extent.union(spreadBounds)
                let source = alpha.composited(over: CIImage(color: .clear).cropped(to: calculationExtent))
                let silhouette = inputs.cachedIntermediate(inputs.morphology(source, spread: spread, extent: calculationExtent)
                    .applyingGaussianBlur(sigma: radius)
                    .transformed(by: shift))
                let mask: CIImage
                let bounds: CGRect
                switch settings.kind {
                case .drop:
                    mask = silhouette.cropped(to: extent)
                    bounds = VideoEffectGeometry.gaussianBlurExtent(of: spreadBounds, sigma: radius)
                        .offsetBy(dx: settings.x, dy: -settings.y)
                case .inner:
                    mask = inputs.subtract(silhouette, from: alpha, extent: extent)
                    bounds = frame.drawingBounds
                }
                let coverage = inputs.applyingOpacity(applyingOpacity: CGFloat(settings.effectStrengthPercent / 100),
                                                to: mask, extent: extent)
                let existing = frame.drawings.filter { !$0.image.extent.isEmpty }.map(\.painted)
                let shadow = inputs.drawing(color, tinted: inputs.masked(color.tint, through: coverage, extent: extent),
                                          through: coverage, shape: mask, bounds: bounds, blendMode: settings.blendMode, extent: extent)
                frame.drawings = settings.kind == .drop ? [shadow] + existing : existing + [shadow]
                frame.geometry.apply(.shadow(settings))
            }
        ))
        definitions.append(definition(
            for: .glow,
            settings: { effect -> GlowEffectSettings? in if case let .glow(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                let strength = max(0, settings.intensityPercent / 100)
                guard strength > 0 else { return }
                let extent = frame.extent
                let color = try inputs.solidImage(settings.color, extent: extent)
                let kernel = try GlowKernel.source.get()
                let radius = max(0, settings.radius)
                frame.drawings = try frame.drawings.flatMap { drawing in
                    guard !drawing.image.extent.isEmpty else { return [drawing] }
                    guard let source = kernel.apply(extent: extent, roiCallback: { _, rect in rect },
                        arguments: [drawing.image, color, max(0, settings.threshold), strength]) else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    let light = source.applyingGaussianBlur(sigma: radius).cropped(to: extent)
                    let bounds = VideoEffectGeometry.gaussianBlurExtent(of: drawing.bounds, sigma: radius)
                    var glow = EffectDrawing(image: light, alphaMask: light, bounds: bounds, blendMode: .plusLighter)
                    glow.stageInputOrder = drawing.stageInputOrder
                    return [drawing, glow]
                }
                frame.geometry.apply(.glow(settings))
            }
        ))
        definitions.append(definition(
            for: .blur,
            settings: { effect -> BlurEffectSettings? in if case let .blur(value) = effect { value } else { nil } },
            apply: { settings, _, frame in
                // This is Core Image's identity threshold, including radius zero.
                guard settings.radius >= 0.16 else { return }
                let extent = frame.extent
                for index in frame.drawings.indices {
                    let bounds = frame.drawings[index].bounds
                    frame.drawings[index].mapImages { image in
                        if settings.extendsEdges {
                            return image.clamped(to: bounds).applyingGaussianBlur(sigma: settings.radius)
                                .cropped(to: bounds).cropped(to: extent)
                        }
                        return image.applyingGaussianBlur(sigma: settings.radius).cropped(to: extent)
                    }
                    if !settings.extendsEdges {
                        frame.drawings[index].bounds = VideoEffectGeometry.gaussianBlurExtent(of: bounds, sigma: settings.radius)
                    }
                }
                frame.geometry.apply(.blur(settings))
            }
        ))
        definitions.append(definition(
            for: .directionalBlur,
            settings: { effect -> DirectionalBlurSettings? in if case let .directionalBlur(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                guard settings.intensity > 0 else { return }
                if let image=inputs.externalImages[.direction] {
                    let direction=try NumericalMapImage.placed(image,source:settings.directionMap,geometry:frame.geometry,extent:frame.extent)
                    try VectorMapBlurKernel.apply(to:&frame,direction:direction,radius:settings.intensity,angle:settings.angleDegrees,fixesBounds:settings.fixesDrawingBounds)
                    frame.geometry.apply(.directionalBlur(settings))
                    return
                }
                settings.withFilter(yAxisPointsDown: false) { blur in
                    inputs.applyFilter(blur, to: &frame, fixesDrawingBounds: settings.fixesDrawingBounds)
                }
                frame.geometry.apply(.directionalBlur(settings))
            }
        ))
        definitions.append(definition(
            for: .lensBlur,
            settings: { effect -> LensBlurSettings? in if case let .lensBlur(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                try inputs.applySampledBlur(settings.sampling, to: &frame)
            }
        ))
        definitions.append(definition(
            for: .radialBlur,
            settings: { effect -> RadialBlurSettings? in if case let .radialBlur(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                if settings.origin.kind != .point {
                    try inputs.applySampledBlur(settings.sampling, to: &frame)
                    return
                }
                guard settings.intensity > 0 else { return }
                settings.withFilter(boundaryRect: frame.geometry.boundaryRect,
                    boundaryTransform: frame.geometry.boundaryTransform, yAxisPointsDown: false) { blur in
                    inputs.applyFilter(blur, to: &frame, fixesDrawingBounds: settings.fixesDrawingBounds)
                }
                frame.geometry.apply(.radialBlur(settings))
            }
        ))
        definitions.append(definition(
            for: .mosaic,
            settings: { effect -> MosaicSettings? in if case let .mosaic(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                settings.withFilter(boundaryRect: frame.geometry.boundaryRect,
                    boundaryTransform: frame.geometry.boundaryTransform, yAxisPointsDown: false) { pixelate in
                    inputs.applyFilter(pixelate, to: &frame, fixesDrawingBounds: settings.fixesDrawingBounds)
                }
                frame.geometry.apply(.mosaic(settings))
            }
        ))
        definitions.append(definition(
            for: .noise,
            blendsWithBackdrop: { effect in
                guard case let .noise(settings) = effect.settings else { return false }
                return settings.blendMode != .normal || settings.content.samplesBackdrop
            },
            settings: { effect -> NoiseSettings? in if case let .noise(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                let strength = settings.effectStrengthPercent / 100
                guard strength > 0, settings.grainSize >= 1 else { return }
                let extent = frame.extent
                let boundaryRect = frame.geometry.boundaryRect
                let x = settings.centerUnit == .percentage ? (settings.centerX / 100 - 0.5) * boundaryRect.width : settings.centerX
                let y = settings.centerUnit == .percentage ? (settings.centerY / 100 - 0.5) * boundaryRect.height : settings.centerY
                let origin = CGPoint(x: (boundaryRect.midX + x).rounded() + settings.shiftX, y: (boundaryRect.midY - y).rounded() - settings.shiftY)
                    .applying(frame.geometry.boundaryTransform)
                // 画素座標ごとの乱数を、粒の大きさだけ拡大して最近傍で並べ、中心に固定する。
                var grain = Self.nearestNoise?.transformed(by: CGAffineTransform(scaleX: settings.grainSize, y: settings.grainSize))
                    .transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y))
                    .applyingFilter("CIColorMatrix", parameters: Self.monochromeNoiseMatrix)
                let tint = try (settings.isColored ? inputs.paint(settings.content, frame: frame) : nil)
                if let tint {
                    grain = grain?.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: tint.tint])
                }
                guard let grain = grain?.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: strength, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: strength, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: strength, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: strength)
                ]) else { return }
                frame.drawings = frame.drawings.flatMap { drawing in
                    guard !drawing.image.extent.isEmpty else { return [drawing] }
                    let noise = grain.applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: drawing.image])
                        .cropped(to: extent)
                    var output = tint.map {
                        inputs.drawing($0, tinted: noise, through: noise, shape: noise, bounds: drawing.bounds,
                                     blendMode: settings.blendMode, extent: extent)
                    } ?? EffectDrawing(image: noise, alphaMask: noise, bounds: drawing.bounds, blendMode: settings.blendMode)
                    output.stageInputOrder = drawing.stageInputOrder
                    return [drawing, output]
                }
                frame.geometry.apply(.noise(settings))
            }
        ))
        definitions.append(definition(
            for: .blendWithBackground,
            needsBackdrop: { _ in true },
            blendsWithBackdrop: { _ in true },
            settings: { effect -> BlendWithBackgroundEffectSettings? in if case let .blendWithBackground(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                guard settings.effectStrengthPercent != 0, let backdrop = inputs.externalImages[.backdrop] else { return }
                let extent = frame.extent
                let radius = max(0, settings.radius)
                let light = backdrop.applyingGaussianBlur(sigma: radius).cropped(to: extent)
                let coverage = frame.currentAlphaMask
                let edge = inputs.subtract(coverage.applyingGaussianBlur(sigma: radius), from: coverage, extent: extent)
                let mask = inputs.applyingOpacity(applyingOpacity: CGFloat(settings.effectStrengthPercent / 100),
                                           to: inputs.cachedIntermediate(edge), extent: extent)
                let paint = inputs.masked(light, through: mask, extent: extent)
                let output = EffectDrawing(image: paint, alphaMask: paint, bounds: frame.drawingBounds,
                                           blendMode: settings.blendMode)
                frame.drawings = frame.drawings.filter { !$0.image.extent.isEmpty }.map(\.painted) + [output]
            }
        ))
        definitions.append(definition(
            for: .colorAdjustment,
            settings: { effect -> ColorAdjustmentEffectSettings? in if case let .colorAdjustment(value) = effect { value } else { nil } },
            apply: { settings, _, frame in
                // Preserve authored turns for animation; reduce only the filter's angle.
                let hue = settings.hueDegrees.truncatingRemainder(dividingBy: 360)
                let adjustsExposure = settings.exposureEV != 0
                let adjustsControls = settings.contrastPercent != 100 || settings.saturationPercent != 100
                let neutralTemperature = ColorAdjustmentEffectSettings.neutralTemperatureKelvin
                let temperatureRange = ColorAdjustmentEffectSettings.temperatureRangeKelvin
                let temperatureKelvin = min(max(settings.temperatureKelvin, temperatureRange.lowerBound), temperatureRange.upperBound)
                let adjustsTemperature = temperatureKelvin != neutralTemperature
                guard adjustsExposure || adjustsControls || hue != 0 || adjustsTemperature else { return }

                // Each invocation owns its mutable filters. Their output images retain the configured inputs.
                let exposure = adjustsExposure ? CIFilter.exposureAdjust() : nil
                exposure?.ev = Float(settings.exposureEV)
                let temperature = adjustsTemperature ? CIFilter.temperatureAndTint() : nil
                temperature?.neutral = CIVector(x: temperatureKelvin, y: 0)
                temperature?.targetNeutral = CIVector(x: neutralTemperature, y: 0)
                let controls = adjustsControls ? CIFilter.colorControls() : nil
                controls?.brightness = 0
                controls?.contrast = Float(settings.contrastPercent / 100)
                controls?.saturation = Float(settings.saturationPercent / 100)
                let hueAdjustment = hue != 0 ? CIFilter.hueAdjust() : nil
                hueAdjustment?.angle = Float(hue * .pi / 180)

                for index in frame.drawings.indices where !frame.drawings[index].image.extent.isEmpty {
                    var output: CIImage? = frame.drawings[index].image
                    if let exposure {
                        exposure.inputImage = output
                        output = exposure.outputImage
                    }
                    if let temperature {
                        temperature.inputImage = output
                        output = temperature.outputImage
                    }
                    if let controls {
                        controls.inputImage = output
                        output = controls.outputImage
                    }
                    if let hueAdjustment {
                        hueAdjustment.inputImage = output
                        output = hueAdjustment.outputImage
                    }
                    guard let output else {
                        preconditionFailure("Configured Core Image color filters must produce an image.")
                    }
                    frame.drawings[index].image = output.cropped(to: frame.extent)
                    frame.drawings[index].scalableImage = nil
                }
            }
        ))
        definitions.append(definition(
            for: .luminanceKey,
            settings: { effect -> LuminanceKeySettings? in if case let .luminanceKey(value) = effect { value } else { nil } },
            apply: { settings, _, frame in
                let kernel = try LuminanceKeyKernel.mask.get()
                let extent = frame.extent
                for index in frame.drawings.indices where !frame.drawings[index].image.extent.isEmpty {
                    guard let mask = kernel.apply(extent: extent, roiCallback: { _, rect in rect },
                        arguments: [frame.drawings[index].image, settings.reference / 4096,
                                    max(settings.range, 0) / 4096, settings.mode.rawValue]) else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    frame.drawings[index].mapImages { image in
                        image.applyingFilter("CISourceInCompositing", parameters: [
                            kCIInputBackgroundImageKey: mask,
                        ]).cropped(to: extent)
                    }
                }
            }
        ))
        definitions.append(definition(
            for: .binarize,
            settings: { effect -> BinarizeSettings? in if case let .binarize(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                let extent = frame.extent
                let bright = try inputs.solidImage(settings.brightColor, extent: extent)
                let dark = try inputs.solidImage(settings.darkColor, extent: extent)
                for index in frame.drawings.indices where !frame.drawings[index].image.extent.isEmpty {
                    guard let output = BinarizeKernel.binarize.apply(extent: extent, roiCallback: { _, rect in rect },
                        arguments: [frame.drawings[index].image, bright, dark,
                                    settings.threshold / 4096, settings.basis.rawValue]) else {
                        preconditionFailure("Configured binarize kernel must produce an image.")
                    }
                    frame.drawings[index].image = output.cropped(to: extent)
                    frame.drawings[index].scalableImage = nil
                }
            }
        ))
        definitions.append(definition(
            for: .chromaKey,
            settings: { effect -> ChromaKeyEffectSettings? in if case let .chromaKey(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                let extent = frame.extent
                var color = settings.color
                color.alpha = 1
                let key = try inputs.solidImage(color, extent: extent)
                for index in frame.drawings.indices where !frame.drawings[index].image.extent.isEmpty {
                    guard let mask = ChromaKeyKernel.mask.apply(extent: extent,
                        roiCallback: { _, rect in rect }, arguments: [frame.drawings[index].image, key,
                            min(max(settings.hueToleranceDegrees / 180, 0), 1),
                            min(max(settings.saturationTolerancePercent / 100, 0), 1),
                            min(max(settings.softnessPercent / 100, 0), 1)]) else {
                        preconditionFailure("Configured chroma key kernel must produce a mask.")
                    }
                    frame.drawings[index].mapImages { image in
                        image.applyingFilter("CISourceInCompositing", parameters: [
                            kCIInputBackgroundImageKey: mask,
                        ]).cropped(to: extent)
                    }
                }
            }
        ))
        definitions.append(definition(
            for: .pixelScale,
            settings: { effect -> PixelScaleSettings? in if case let .pixelScale(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                guard settings.width.isFinite, settings.height.isFinite,
                      settings.width > 0, settings.height > 0 else { throw CocoaError(.coderInvalidValue) }
                guard !frame.objectBounds.isEmpty else { return }
                let crop = frame.geometry.pixelScaleCropRect(settings)
                guard let transform = frame.geometry.apply(.pixelScale(settings)) else {
                    throw CocoaError(.coderInvalidValue)
                }
                try inputs.apply(transform, to: &frame)
                if settings.clipsOverflow {
                    for index in frame.drawings.indices {
                        frame.drawings[index].bounds = frame.drawings[index].bounds.intersection(crop)
                        frame.drawings[index].mapImages { $0.cropped(to: crop) }
                    }
                }
            }
        ))
        definitions.append(definition(
            for: .chromaticAberration,
            settings: { effect -> ChromaticAberrationSettings? in if case let .chromaticAberration(value) = effect { value } else { nil } },
            apply: { settings, _, frame in
                try ChromaticAberrationKernel.apply(settings, to: &frame)
            }
        ))
        definitions.append(definition(
            for: .spillSuppression,
            settings: { effect -> SpillSuppressionEffectSettings? in if case let .spillSuppression(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                let strength = min(max(settings.strengthPercent / 100, 0), 1)
                var color = settings.color
                color.alpha = 1
                let key = try inputs.solidImage(color, extent: frame.extent)
                let grayKey = key.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
                for index in frame.drawings.indices where !frame.drawings[index].image.extent.isEmpty {
                    let image = frame.drawings[index].image
                    let gray = image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
                    guard let output = ChromaKeyKernel.suppressSpill.apply(extent: frame.extent,
                        roiCallback: { _, rect in rect }, arguments: [image, gray, key, grayKey, strength]) else {
                        preconditionFailure("Configured spill suppression kernel must produce an image.")
                    }
                    frame.drawings[index].image = output
                    frame.drawings[index].scalableImage = nil
                }
            }
        ))
        definitions.append(definition(
            for: .contourMorph,
            settings: { effect -> ContourMorphSettings? in if case let .contourMorph(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                try ContourMorphKernel.apply(settings, to: &frame, targetImage: inputs.inputImage, projectSize: inputs.projectSize, externalImages: inputs.externalImages, valueRange:inputs.inputValueRange)
            }
        ))
        definitions.append(definition(
            for: .vectorFieldWarp,
            settings: { effect -> VectorFieldWarpSettings? in if case let .vectorFieldWarp(value) = effect { value } else { nil } },
            apply: { settings, _, frame in
                let resolved = settings.resolved(in: frame.objectBounds, yAxisPointsDown: false)
                guard !resolved.points.isEmpty, resolved.amount != 0, resolved.maximumDisplacement != 0 else {
                    frame.geometry.apply(.vectorFieldWarp(settings))
                    return
                }
                let extent = frame.extent
                let inputBounds = frame.drawingBounds.integral
                frame.drawings = try VectorFieldWarpKernel.apply(to: frame.drawings, inputBounds: inputBounds,
                                                               extent: extent, settings: resolved)
                if let surface = frame.spatialSurface {
                    frame.spatialSurface = SpatialSurface(try VectorFieldWarpKernel.apply(
                        to: surface.offsets, extent: extent, settings: resolved, offsetField: true, plane: frame.spatialPlane,
                        inputBounds: inputBounds))
                }
                for index in frame.drawings.indices {
                    if let space = frame.drawings[index].space, let surface = space.surface {
                        frame.drawings[index].space?.surface = SpatialSurface(try VectorFieldWarpKernel.apply(
                            to: surface.offsets, extent: extent, settings: resolved, offsetField: true, plane: space.plane,
                            inputBounds: inputBounds))
                    }
                }
                frame.geometry.apply(.vectorFieldWarp(settings))
            }
        ))
        definitions.append(definition(
            for: .meshWarp,
            settings: { effect -> MeshWarpSettings? in if case let .meshWarp(value) = effect { value } else { nil } },
            apply: { settings, _, frame in
                let bounds = frame.drawingBounds
                guard settings.hasValidDimensions else {
                    throw CocoaError(.coderInvalidValue)
                }
                guard !bounds.isEmpty else { return }
                let resolved = settings.renderingValues(yAxisPointsDown: false)
                if resolved.isIdentity {
                    frame.geometry.apply(.meshWarp(settings))
                    return
                }
                let triangles = MeshWarp.triangles(settings: resolved, origin: SIMD2(bounds.minX, bounds.minY),
                                                    size: SIMD2(bounds.width, bounds.height))
                let hasOffsets = frame.spatialSurface != nil || frame.drawings.contains { $0.space?.surface != nil }
                let mapping = hasOffsets ? MeshWarpProcessor.Mapping(settings: resolved, bounds: bounds, triangles: triangles) : nil
                frame.drawings = try MeshWarpProcessor.apply(to: frame.drawings, triangles: triangles,
                    extent: frame.extent, inputExtent: frame.extent, sourceDomain: bounds)
                if let surface = frame.spatialSurface, let mapping {
                    frame.spatialSurface = SpatialSurface(try MeshWarpProcessor.apply(to: surface.offsets,
                        triangles: triangles, extent: frame.extent, mapping: mapping, plane: frame.spatialPlane))
                }
                for index in frame.drawings.indices {
                    if let space = frame.drawings[index].space, let surface = space.surface, let mapping {
                        frame.drawings[index].space?.surface = SpatialSurface(try MeshWarpProcessor.apply(to: surface.offsets,
                            triangles: triangles, extent: frame.extent, mapping: mapping, plane: space.plane))
                    }
                }
                frame.geometry.apply(.meshWarp(settings))
            }
        ))
        definitions.append(definition(
            for: .displacementMap,
            settings: { effect -> DisplacementMapSettings? in if case let .displacementMap(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                guard !settings.isIdentity, settings.source?.isSelected == true else { return }
                guard let source = inputs.inputImage else { throw CocoaError(.fileReadUnknown) }
                try DisplacementKernel.apply(settings, to: &frame, source: source)
            }
        ))
        definitions.append(definition(
            for: .shapeCutout,
            settings: { effect -> ShapeCutoutSettings? in if case let .shapeCutout(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                let rect = frame.geometry.shapeCutoutRect(settings, projectSize: inputs.projectSize)
                try inputs.applyCutout(shape: settings.shape, rect: rect, inverted: settings.isInverted, to: &frame)
                frame.geometry.apply(.shapeCutout(settings), projectSize: inputs.projectSize)
            }
        ))
        definitions.append(definition(
            for: .clipping,
            settings: { effect -> ClippingSettings? in if case let .clipping(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                let rect = frame.geometry.clippingRect(settings)
                try inputs.applyCutout(shape: ShapeSpec(kind: .rectangle), rect: rect, inverted: false,
                                extendsEdges: settings.extendsEdges, to: &frame)
                frame.geometry.apply(.clipping(settings))
            }
        ))
        definitions.append(definition(
            for: .contourBoundary, evaluatesWholeFrame: true,
            settings: { effect -> ContourBoundarySettings? in if case let .contourBoundary(value) = effect { value } else { nil } },
            apply: { settings, _, frame in
                let measurement = try EffectFrameRasterizer.measureBoundary(in: frame, usesVisualSize: settings.usesVisualSize)
                frame.contourMeasurement = measurement
                frame.geometry.apply(.contourBoundary(settings), contourMeasurement: measurement)
            }
        ))
        definitions.append(definition(for: .applyScale, apply: { _, _, frame in
            frame.geometry.apply(.applyScale)
        }))
        definitions.append(definition(
            for: .placement,
            settings: { effect -> PlacementEffectSettings? in if case let .placement(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                guard let placementBoundary = inputs.placementBoundary else { throw CocoaError(.coderInvalidValue) }
                let stage = frame.geometry.placementTransform(settings, reference: placementBoundary, projectSize: inputs.projectSize)
                frame.geometry.apply(.placement(settings), projectSize: inputs.projectSize, placementBoundary: placementBoundary)
                try inputs.apply(stage.image, spatial: stage.spatial, to: &frame)
            }
        ))
        definitions.append(definition(
            for: .enclosure,
            settings: { effect -> EnclosureEffectSettings? in if case let .enclosure(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                // The new outline replaces the drawing: it becomes the unpainted shape that later effects paint.
                frame.geometry.apply(.enclosure(settings), projectSize: inputs.projectSize,
                                     enclosureBoundaries: inputs.enclosureBoundaries)
                let outline = try inputs.boundaryMask(for: frame.geometry, extent: frame.extent)
                frame.drawings = [EffectDrawing(image: CIImage.empty(), alphaMask: outline,
                                                bounds: frame.geometry.objectBounds)]
            }
        ))
        definitions.append(definition(
            for: .position,
            settings: { effect -> PositionEffectSettings? in if case let .position(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                let stage = frame.geometry.positionTransform(settings)
                frame.geometry.apply(.position(settings))
                try inputs.apply(stage.image, spatial: stage.spatial, to: &frame)
            }
        ))
        definitions.append(definition(
            for: .randomMove,
            // Drawn as the move its time resolves to; that move runs as `.position`.
            apply: { _, _, _ in }
        ))
        definitions.append(definition(
            for: .opacity,
            settings: { effect -> OpacityEffectSettings? in if case let .opacity(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                let factor = CGFloat(settings.opacityPercent / 100)
                let extent = frame.extent
                for index in frame.drawings.indices {
                    let source = frame.drawings[index]
                    frame.drawings[index].mapImages {
                        inputs.applyingOpacity(applyingOpacity: factor, to: $0, extent: extent)
                    }
                    frame.drawings[index].scalableImage = source.scalableImage?.applyingOpacity(Double(factor))
                    frame.drawings[index].scalableAlpha = source.scalableAlpha?.applyingOpacity(Double(factor))
                }
            }
        ))
        definitions.append(definition(
            for: .flip,
            settings: { effect -> FlipEffectSettings? in if case let .flip(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                guard let transform = frame.geometry.apply(.flip(settings)) else { return }
                try inputs.apply(transform, to: &frame)
            }
        ))
        definitions.append(definition(
            for: .fold,
            settings: { effect -> FoldEffectSettings? in if case let .fold(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                let back: CIImage?
                switch settings.backContent {
                case .same, .mirrored:
                    back = nil
                case let .color(content):
                    back = try inputs.colorImage(content.paint, geometry: frame.geometry, extent: frame.extent)
                case .space:
                    back = inputs.externalImages[.back]
                }
                try FoldSurface.apply(settings, resolvedBack: back, frame: &frame)
                frame.geometry.apply(.fold(settings), projectSize: inputs.projectSize)
            }
        ))
        definitions.append(definition(
            for: .adhesion,
            settings: { effect -> AdhesionEffectSettings? in if case let .adhesion(value) = effect { value } else { nil } },
            apply: { settings, inputs, frame in
                try AdhesionSurface.apply(settings, resolvedMap: inputs.inputImage, projectSize: inputs.projectSize, frame: &frame)
                frame.geometry.apply(.adhesion(settings), projectSize: inputs.projectSize)
            }
        ))
        return definitions
    }()

    private static func definition<Settings>(
        for typeID: EffectTypeID,
        needsBackdrop: @escaping (VideoEffect) -> Bool = { $0.settings.colorContent?.readsBackdrop ?? false },
        blendsWithBackdrop: @escaping (VideoEffect) -> Bool = { $0.settings.colorContent?.samplesBackdrop ?? false },
        evaluatesWholeFrame: Bool = false,
        settings: @escaping (VideoEffectSettings) -> Settings?,
        apply: @escaping (Settings, EffectStageInputs, inout EffectFrame) throws -> Void
    ) -> VideoEffectRuntimeDefinition {
        definition(for: typeID, needsBackdrop: needsBackdrop, blendsWithBackdrop: blendsWithBackdrop,
                   evaluatesWholeFrame: evaluatesWholeFrame) { effect, inputs, frame in
            guard let ownSettings = settings(effect.settings) else { return }
            try apply(ownSettings, inputs, &frame)
        }
    }

    private static func definition(
        for typeID: EffectTypeID,
        needsBackdrop: @escaping (VideoEffect) -> Bool = { $0.settings.colorContent?.readsBackdrop ?? false },
        blendsWithBackdrop: @escaping (VideoEffect) -> Bool = { $0.settings.colorContent?.samplesBackdrop ?? false },
        evaluatesWholeFrame: Bool = false,
        apply: @escaping (VideoEffect, EffectStageInputs, inout EffectFrame) throws -> Void
    ) -> VideoEffectRuntimeDefinition {
        return VideoEffectRuntimeDefinition(
            typeID: typeID,
            descriptor: EffectDefinitionRegistry.video.first(where: { $0.typeID == typeID }),
            needsBackdrop: needsBackdrop,
            blendsWithBackdrop: blendsWithBackdrop,
            evaluatesWholeFrame: evaluatesWholeFrame,
            apply: apply
        )
    }
}

/// 型付きの映像エフェクト列を、一覧と同じ上からの順で評価する。
struct EffectFrameEvaluator {
    var projectSize: CGSize = .zero
    let colorSpace: CGColorSpace
    static let runtimeDefinitions = EffectStageInputs.runtimeDefinitions

    init(projectSize: CGSize = .zero, colorSpace: CGColorSpace) {
        self.projectSize = projectSize
        self.colorSpace = colorSpace
    }

    func evaluate(_ effects: [VideoEffect], frame: EffectFrame) throws -> EffectFrame {
        try effects.reduce(frame) { try evaluate($1, frame: $0) }
    }

    func evaluate(_ effect: VideoEffect, frame input: EffectFrame, image: CIImage? = nil,
                  contrastImage: CIImage? = nil, history: [AfterimageSample] = [], externalImages: [EffectImageSlot:CIImage] = [:], inputValueRange:ClosedRange<Double>? = nil,
                  placementBoundary: SpatialObjectBoundary? = nil,
                  enclosureBoundaries: [SpatialObjectBoundary] = []) throws -> EffectFrame {
        guard effect.isEnabled, let definition = VideoEffectRuntimeRegistry.definition(for: effect.typeID) else {
            return input
        }
        let stage = EffectStageInputs(projectSize: projectSize, colorSpace: colorSpace, inputImage: image,
            contrastImage: contrastImage, externalImages: externalImages, inputValueRange: inputValueRange,
            history: history, placementBoundary: placementBoundary, enclosureBoundaries: enclosureBoundaries)
        var frame = input
        frame.contourMeasurement = nil
        guard !definition.evaluatesWholeFrame,
              input.drawings.contains(where: { $0.space != nil || $0.face != nil }) else {
            try definition.apply(effect, stage, &frame)
            return frame
        }
        var orderedInput = input.drawings
        for index in orderedInput.indices { orderedInput[index].stageInputOrder = index }
        var outputs: [(anchor: Int, position: Int, serial: Int, drawing: EffectDrawing)] = []
        for (index, group) in orderedInput.groupedBySpace().enumerated() {
            var layer = input
            layer.drawings = group.drawings
            layer.drawingPlane = group.space?.plane
            layer.spatialSurface = group.space?.surface ?? (group.space == nil ? input.spatialSurface : nil)
            try definition.apply(effect, stage, &layer)
            if index == 0 || group.space == nil { frame.geometry = layer.geometry }
            if group.space == nil { frame.spatialSurface = layer.spatialSurface }
            let space = layer.drawingPlane.map { EffectDrawingSpace(plane: $0, surface: layer.spatialSurface) }
            let lastSourceOutput = layer.drawings.lastIndex { $0.stageInputOrder != nil }
            var prior: Int?
            for (outputIndex, original) in layer.drawings.enumerated() {
                var drawing = original
                drawing.space = space
                drawing.face = original.face ?? group.face
                let anchor: Int
                let position: Int
                if let source = drawing.stageInputOrder {
                    anchor = source
                    position = 1
                    prior = source
                } else if let lastSourceOutput, outputIndex > lastSourceOutput {
                    anchor = group.lastIndex
                    position = 2
                } else if let source = prior {
                    anchor = source
                    position = 2
                } else {
                    anchor = group.firstIndex
                    position = 0
                }
                drawing.stageInputOrder = nil
                outputs.append((anchor, position, outputs.count, drawing))
            }
        }
        frame.drawings = outputs.sorted {
            if $0.anchor != $1.anchor { return $0.anchor < $1.anchor }
            if $0.position != $1.position { return $0.position < $1.position }
            return $0.serial < $1.serial
        }.map(\.drawing)
        return frame
    }

}

private struct EffectStageInputs {
    let projectSize: CGSize
    let colorSpace: CGColorSpace
    let inputImage: CIImage?
    let contrastImage: CIImage?
    let externalImages: [EffectImageSlot: CIImage]
    let inputValueRange: ClosedRange<Double>?
    let history: [AfterimageSample]
    let placementBoundary: SpatialObjectBoundary?
    let enclosureBoundaries: [SpatialObjectBoundary]

    /// With extended edges each drawing's rectangle is first stretched out by its edge pixels, as a
    /// blur extends them, so that the cut can reach past what is drawn.
    private func applyCutout(shape: ShapeSpec, rect: CGRect, inverted: Bool, extendsEdges: Bool = false,
                             to frame: inout EffectFrame) throws {
        let extent = frame.extent
        guard let mask = ShapePathBuilder.mask(
            for: shape, in: rect, transform: frame.geometry.boundaryTransform,
            extent: extent, colorSpace: colorSpace
        ) else { throw CocoaError(.coderInvalidValue) }
        let bounds = rect.applying(frame.geometry.boundaryTransform)
        for index in frame.drawings.indices {
            let drawn = frame.drawings[index].bounds
            let extends = extendsEdges && !drawn.isEmpty
            try frame.drawings[index].mapImages { image in
                let filter: CIFilter & CICompositeOperation = inverted
                    ? CIFilter.sourceOutCompositing() : CIFilter.sourceInCompositing()
                filter.inputImage = extends ? image.clamped(to: drawn) : image
                filter.backgroundImage = mask
                guard let output = filter.outputImage else { throw CocoaError(.coderInvalidValue) }
                return output.cropped(to: extent)
            }
            if !inverted { frame.drawings[index].bounds = extends ? bounds : drawn.intersection(bounds) }
        }
    }

    private struct Paint {
        enum Material {
            case frostedGlass(ColorMaterial.FrostedGlass)
            case plastic(ColorMaterial)
            case fluent(CIImage)
        }
        let tint: CIImage
        var material: Material?
        var contrastImage: CIImage?
        /// Where the object's boundary lies, which a material's texture is fixed to.
        var boundaryTransform = CGAffineTransform.identity
        /// The object's bounds, from which a material takes its sizes.
        var objectBounds = CGRect.zero
        var spatialMatrix = matrix_identity_double4x4
        var spatialOffsets = CIImage.empty()
        var backdrop: CIImage?

        /// The compositor supplies the backdrop to every stage whose material declares that it reads it
        /// (`ColorContent.readsBackdrop`).
        var requiredBackdrop: CIImage {
            guard let backdrop else { preconditionFailure("The compositor supplies the backdrop a material reads.") }
            return backdrop
        }
    }

    private func paint(_ content: ColorContent,
                       frame: EffectFrame) throws -> Paint? {
        let geometry = frame.geometry
        let extent = frame.extent
        let tint = try colorImage(content.paint, geometry: geometry, extent: extent)
        if content.kind == .material {
            let material: Paint.Material
            switch content.material.preset {
            case .frostedGlass: material = .frostedGlass(content.material.frostedGlass)
            case .plastic: material = .plastic(content.material)
            case .mica, .acrylic:
                guard let source = externalImages[.material] else { return nil }
                material = .fluent(FluentMaterial.render(source, isAcrylic: content.material.preset == .acrylic,
                    settings: content.material.fluent))
            }
            return Paint(tint: tint ?? CIImage(color: .clear).cropped(to: extent), material: material,
                         contrastImage: contrastImage, boundaryTransform: geometry.boundaryTransform, objectBounds: geometry.objectBounds,
                         spatialMatrix: frame.spatialPlane.matrix, spatialOffsets: frame.spatialSurface?.offsets ?? CIImage.empty(),
                         backdrop: externalImages[.backdrop])
        }
        return tint.map { Paint(tint: $0) }
    }

    /// `shape` is the coverage before the effect's strength scales it: the plastic's form does not
    /// fade with it.
    private func drawing(_ paint: Paint, tinted image: CIImage, through coverage: CIImage, shape: CIImage,
                         bounds: CGRect, blendMode: BlendMode, extent: CGRect) -> EffectDrawing {
        var output = EffectDrawing(image: image, alphaMask: image, bounds: bounds, blendMode: blendMode)
        guard let material = paint.material else { return output }
        switch material {
        case let .fluent(surface):
            output.image = paint.tint.composited(over: surface).applyingFilter("CISourceInCompositing", parameters: [
                kCIInputBackgroundImageKey: coverage,
            ]).cropped(to: extent)
            output.alphaMask = output.image
        case let .frostedGlass(glass):
            let sigma = 16 * (1 - min(max(glass.transparencyPercent, 0), 100) / 100)
            let grain = min(max(glass.grainPercent, 0), 100) / 100
            guard sigma > 0 || grain > 0 else { break }
            let mask = coverage.cropped(to: bounds.intersection(extent))
            var glassImage = image
            if grain > 0 {
                glassImage = Self.grain(grain, transform: paint.boundaryTransform, extent: extent)
                    .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: mask])
                    .composited(over: glassImage)
            }
            if sigma > 0 {
                let blurred = masked(paint.requiredBackdrop.applyingGaussianBlur(sigma: sigma), through: mask, extent: extent)
                glassImage = glassImage.composited(over: blurred)
            }
            output.image = glassImage.cropped(to: extent)
            output.alphaMask = mask
        case let .plastic(material):
            if material.plastic.isTransparent {
                let maskBounds = (bounds.isNull ? bounds : bounds.integral).intersection(extent)
                let mask = coverage.cropped(to: maskBounds)
                let glass = PlasticMaterial.renderClear(shape: shape, tint: image, coverage: mask, material: material,
                                                        backdrop: paint.requiredBackdrop, contrastImage: paint.contrastImage,
                                                        objectBounds: paint.objectBounds, extent: extent,
                                                        spatialMatrix: paint.spatialMatrix, spatialOffsets: paint.spatialOffsets)
                output.image = glass
                output.alphaMask = mask
            } else {
                let plastic = PlasticMaterial.render(shape: shape, tint: image, coverage: coverage,
                                                     material: material, objectBounds: paint.objectBounds, extent: extent,
                                                     spatialMatrix: paint.spatialMatrix, spatialOffsets: paint.spatialOffsets)
                output.image = material.plastic.reflectionPercent > 0
                    ? PlasticMaterial.reflect(plastic.image, field: plastic.reflection, backdrop: paint.requiredBackdrop)
                    : plastic.image
                output.alphaMask = plastic.image
            }
        }
        return output
    }

    /// Fine speckle fixed to the object's boundary. Each pixel's random value is a white or a black
    /// grain whose opacity is its distance from the middle, so the speckle lightens and darkens the
    /// glass alike on any backdrop.
    private static func grain(_ amount: Double, transform: CGAffineTransform, extent: CGRect) -> CIImage {
        guard let noise = CIFilter(name: "CIRandomGenerator")?.outputImage,
              let image = grainKernel.apply(extent: extent, roiCallback: { _, rect in rect },
                  arguments: [noise.samplingNearest().transformed(by: transform), Float(amount)]) else {
            preconditionFailure("Configured grain kernel must produce an image.")
        }
        return image
    }

    private static let grainKernel: CIKernel = {
        do {
            guard let kernel = try CIKernel.kernels(withMetalString: """
                #include <metal_stdlib>
                #include <CoreImage/CoreImage.h>
                using namespace metal;
                extern "C" { namespace coreimage {
                float4 walavideoGrain(sample_t noise, float amount) [[ stitchable ]] {
                    float offset = 2.0f * noise.r - 1.0f;
                    float alpha = min(abs(offset) * amount, 1.0f);
                    float shade = offset > 0.0f ? alpha : 0.0f;
                    return float4(shade, shade, shade, alpha);
                }
                }}
                """).first else { preconditionFailure("Missing built-in grain kernel.") }
            return kernel
        } catch { preconditionFailure("Invalid built-in grain kernel: \(error)") }
    }()

    /// The colour part over the whole extent; a gradient and an image or video are laid out on the
    /// object's boundary. An image or video is the one the renderer read for the effect.
    private func colorImage(_ content: ColorPaint, geometry: VideoEffectGeometry, extent: CGRect) throws -> CIImage? {
        switch content.kind {
        case .solid:
            return try solidImage(content.color, extent: extent)
        case .gradient:
            return FillGradientRenderer.image(
                settings: content.gradient, extent: extent,
                objectBounds: geometry.boundaryRect, colorSpace: colorSpace
            )?.transformed(by: geometry.boundaryTransform)
        case .pattern:
            guard let pattern = content.pattern else { return nil }
            return try ColorPatternRenderer.image(pattern, boundary: geometry.boundaryRect, colorSpace: colorSpace)?
                .transformed(by: geometry.boundaryTransform).cropped(to: extent)
        case .media:
            guard let source = inputImage else { return nil }
            return MediaTextureLayout.image(source, crop: content.media.crop, in: geometry.boundaryRect)
                .transformed(by: geometry.boundaryTransform)
                .composited(over: CIImage(color: .clear).cropped(to: extent))
                .cropped(to: extent)
        }
    }

    private func applySampledBlur(_ sampling: BlurSampling, to frame: inout EffectFrame) throws {
        try LensBlurKernel.apply(sampling, to: &frame, originInput: externalImages[.origin],
                                directionInput: externalImages[.direction], projectSize: projectSize)
    }

    private func applyFilter(_ filter: (CIImage) -> CIImage, to frame: inout EffectFrame, fixesDrawingBounds: Bool) {
        let extent = frame.extent
        for index in frame.drawings.indices {
            let bounds = frame.drawings[index].bounds
            let crop = fixesDrawingBounds ? bounds : extent
            frame.drawings[index].mapImages { image in
                filter(image).cropped(to: crop).cropped(to: extent)
            }
            if !fixesDrawingBounds {
                frame.drawings[index].bounds = filter(CIImage(color: .clear).cropped(to: bounds)).extent
            }
        }
    }

    private static let nearestNoise = CIFilter(name: "CIRandomGenerator")?.outputImage?.samplingNearest()
    private static let monochromeNoiseMatrix: [String: CIVector] = [
        "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
        "inputGVector": CIVector(x: 1, y: 0, z: 0, w: 0),
        "inputBVector": CIVector(x: 1, y: 0, z: 0, w: 0),
        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
        "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
    ]

    /// Samples arrive newest first. Older drawings are composited first, so newer ones lie over them.
    private func applyAfterimage(_ settings: AfterimageEffectSettings, to frame: inout EffectFrame) {
        let extent = frame.extent
        let trail = history.reversed().flatMap { sample in
            sample.drawings.map { drawing in
                var drawing = drawing
                drawing.mapImages { applyingOpacity(applyingOpacity: CGFloat(sample.opacity), to: $0, extent: extent) }
                if let blendMode = settings.blendMode { drawing.blendMode = blendMode }
                return drawing
            }
        }
        switch settings.placement {
        case .behind: frame.drawings = trail + frame.drawings
        case .front: frame.drawings += trail
        case .afterimageOnly: frame.drawings = trail
        }
    }

    private func solidImage(_ color: OKLCHColor, extent: CGRect) throws -> CIImage {
        CIImage(color: try ColorRenderConversion.ciColor(color, colorSpace: colorSpace)).cropped(to: extent)
    }

    private func masked(_ foreground: CIImage, through mask: CIImage, extent: CGRect) -> CIImage {
        foreground.applyingFilter("CISourceInCompositing", parameters: [
            kCIInputBackgroundImageKey: mask,
        ]).cropped(to: extent)
    }

    private func cachedIntermediate(_ image: CIImage) -> CIImage {
        image.insertingTiledIntermediate()
    }

    private func apply(_ transform: CGAffineTransform, spatial: simd_double4x4? = nil, to frame: inout EffectFrame) throws {
        frame.drawingPlane?.apply(imageTransform: transform, spatialTransform: spatial)
        frame.spatialSurface = try frame.spatialSurface?.transformed(image: transform, spatial: spatial ?? SpatialGeometry.affine(transform), extent: frame.extent)
        let extent = frame.extent
        let transparent = CIImage(color: .clear).cropped(to: extent)
        let original = frame.drawings
        let preservesPixelGrid = transform.a == 1 && transform.d == 1 && transform.b == 0 && transform.c == 0
            && transform.tx == transform.tx.rounded() && transform.ty == transform.ty.rounded()
        frame.drawings = EffectDrawing.transformed(frame.drawings, by: transform, extent: extent)
        for index in frame.drawings.indices {
            frame.drawings[index].mapImages { $0.composited(over: transparent).cropped(to: extent) }
            func transformed(_ image: ScalableImage?) throws -> (ScalableImage, CIImage?)? {
                guard let image else { return nil }
                let moved = image.transformed(by: transform)
                return (moved, preservesPixelGrid ? nil : try moved.rasterized(clip: extent, colorSpace: colorSpace))
            }
            if let (vector, image) = try transformed(original[index].scalableImage) {
                frame.drawings[index].scalableImage = vector; if let image { frame.drawings[index].image = image }
            }
            if let (vector, image) = try transformed(original[index].scalableAlpha) {
                frame.drawings[index].scalableAlpha = vector; if let image { frame.drawings[index].alphaMask = image }
            }
        }
    }

    private func applyingOpacity(
        applyingOpacity opacity: CGFloat,
        to image: CIImage,
        extent: CGRect
    ) -> CIImage {
        image.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity),
            ]
        ).cropped(to: extent)
    }

    private func boundaryMask(
        for geometry: VideoEffectGeometry,
        extent: CGRect
    ) throws -> CIImage {
        let boundary = geometry.spatialBoundary
        let radii = boundary.cornerRadii
        guard max(radii.minXMinY, radii.maxXMinY, radii.minXMaxY, radii.maxXMaxY) > 0 else {
            return CIImage(color: .white).cropped(to: geometry.boundaryRect)
                .transformed(by: geometry.boundaryTransform).cropped(to: extent)
        }
        // The mask is the boundary's own outline, whose unit axes are the frame's own.
        guard let mask = ShapePathBuilder.mask(outline: boundary.outline, in: geometry.boundaryRect,
            transform: geometry.boundaryTransform, extent: extent, colorSpace: colorSpace)
        else { throw CocoaError(.coderInvalidValue) }
        return mask
    }

    /// Ring coverage for drawing behind `subtraction`: compositing it over the ring yields `source`.
    private func outlineSubtract(_ subtraction: CIImage, from source: CIImage, extent: CGRect) -> CIImage {
        guard let output = Self.outlineDifferenceKernel.apply(extent: extent,
            roiCallback: { _, rect in rect }, arguments: [source, subtraction])
        else { preconditionFailure("Configured outline difference kernel must produce an image.") }
        return output
    }

    private static let outlineDifferenceKernel: CIKernel = {
        do {
            guard let kernel = try CIKernel.kernels(withMetalString: """
                #include <metal_stdlib>
                #include <CoreImage/CoreImage.h>
                using namespace metal;
                extern "C" { namespace coreimage {
                float4 walavideoOutlineDifference(sample_t outer, sample_t inner) [[ stitchable ]] {
                    float alpha = inner.a < 1.0 ? clamp((outer.a - inner.a) / (1.0 - inner.a), 0.0, 1.0) : 0.0;
                    return float4(alpha);
                }
                }}
                """).first
            else { preconditionFailure("Missing built-in outline difference kernel.") }
            return kernel
        } catch { preconditionFailure("Invalid built-in outline difference kernel: \(error)") }
    }()

    /// Positive spread dilates the contour; negative spread erodes it. Every pixel offset within the
    /// spread counts: CIMorphologyMaximum samples large radii sparsely, which facets and dents contours.
    private func morphology(_ image: CIImage, spread: CGFloat, extent: CGRect,
                            join: StrokeLineJoin = .round, miterLimit: CGFloat = 1) -> CIImage {
        guard spread != 0 else { return image }
        let radius = abs(spread)
        guard spread < 0 else { return contourMaximum(image, radius: radius, extent: extent, join: join, miterLimit: miterLimit) }
        // Erosion is the complement of dilating the complement; outside the image stays transparent.
        let opaque = CIImage(color: .white).cropped(to: extent.insetBy(dx: -radius - 1, dy: -radius - 1))
        let complement = opaque.applyingFilter("CISourceOutCompositing", parameters: [
            kCIInputBackgroundImageKey: image,
        ])
        return opaque.applyingFilter("CISourceOutCompositing", parameters: [
            kCIInputBackgroundImageKey: contourMaximum(complement, radius: radius, extent: extent, join: join, miterLimit: miterLimit),
        ]).cropped(to: extent)
    }

    private func contourMaximum(_ image: CIImage, radius: CGFloat, extent: CGRect,
                                join: StrokeLineJoin, miterLimit: CGFloat) -> CIImage {
        if join == .round { return diskMaximum(image, radius: radius, extent: extent) }
        do {
            return try OutlineAlphaProcessor.maximum(image, roundCoverage: diskMaximum(image, radius: radius, extent: extent),
                                                      radius: radius, extent: extent,
                                                      join: join, miterLimit: miterLimit)
        } catch { preconditionFailure("Invalid outline processor configuration: \(error)") }
    }

    /// Maximum over the pixel disk, row by row. Each row reads two values from a level of running
    /// maxima; the run length doubles per level, so a row of any width needs one level.
    private func diskMaximum(_ image: CIImage, radius: CGFloat, extent: CGRect) -> CIImage {
        let reach = ceil(radius) + 1
        // Scanning from the rim to the center visits each run length in ascending order.
        var bands: [(run: Int, first: Int, last: Int)] = []
        for row in (0...Int(radius)).reversed() {
            let halfWidth = Int((radius * radius - CGFloat(row * row)).squareRoot() + 0.0001)
            let run = 1 << (Int.bitWidth - 1 - (2 * halfWidth + 1).leadingZeroBitCount)
            let index = bands.count - 1
            if index >= 0 && bands[index].run == run {
                bands[index].first = row
            } else {
                bands.append((run, row, row))
            }
        }
        let longestRun = bands.last?.run ?? 1
        var level = image.samplingNearest()
        var levels = [1: level]
        var run = 1
        while run < longestRun {
            let step = CGFloat(run)
            guard let doubled = Self.diskKernels.run.apply(
                extent: extent.insetBy(dx: -reach, dy: -reach),
                roiCallback: { _, rect in CGRect(x: rect.minX, y: rect.minY, width: rect.width + step, height: rect.height) },
                arguments: [level, step]
            ) else { preconditionFailure("Configured running maximum kernel must produce an image.") }
            level = doubled.samplingNearest()
            run *= 2
            levels[run] = level
        }
        // The kernel recomputes each row's run; one row of margin absorbs float rounding at band edges.
        return bands.reduce(CIImage(color: .clear).cropped(to: extent)) { result, band in
            guard let level = levels[band.run],
                  let output = Self.diskKernels.rows.apply(
                      extent: extent,
                      roiCallback: { index, rect in index == 0 ? rect : rect.insetBy(dx: -reach, dy: -reach) },
                      arguments: [result, level, radius, CGFloat(band.run),
                                  CGFloat(max(0, band.first - 1)), CGFloat(band.last + 1)])
            else { preconditionFailure("Configured disk maximum kernel must produce an image.") }
            return output
        }
    }

    private static let diskKernels: (run: CIKernel, rows: CIKernel) = {
        do {
            let kernels = try CIKernel.kernels(withMetalString: """
                #include <metal_stdlib>
                #include <CoreImage/CoreImage.h>
                using namespace metal;
                extern "C" { namespace coreimage {
                float4 walavideoRunMaximum(sampler image, float step, destination dest) [[ stitchable ]] {
                    float2 p = dest.coord();
                    return max(image.sample(image.transform(p)), image.sample(image.transform(p + float2(step, 0.0))));
                }
                float4 walavideoDiskRows(sampler previous, sampler level, float radius, float run,
                                         float first, float last, destination dest) [[ stitchable ]] {
                    float2 p = dest.coord();
                    float4 result = previous.sample(previous.transform(p));
                    for (float row = first; row <= min(last, radius); row += 1.0) {
                        float halfWidth = floor(sqrt(max(radius * radius - row * row, 0.0)) + 0.0001);
                        if (exp2(floor(log2(2.0 * halfWidth + 1.0) + 0.0001)) != run) continue;
                        float left = p.x - halfWidth, right = p.x + halfWidth - run + 1.0;
                        for (float y = p.y - row; y <= p.y + row; y += max(2.0 * row, 1.0)) {
                            result = max(result, max(level.sample(level.transform(float2(left, y))),
                                                     level.sample(level.transform(float2(right, y)))));
                        }
                    }
                    return result;
                }
                }}
                """)
            guard let run = kernels.first(where: { $0.name == "walavideoRunMaximum" }),
                  let rows = kernels.first(where: { $0.name == "walavideoDiskRows" })
            else { preconditionFailure("Missing built-in disk maximum kernels.") }
            return (run, rows)
        } catch { preconditionFailure("Invalid built-in disk maximum kernels: \(error)") }
    }()

    /// `source - subtraction` のアルファ。
    private func subtract(_ subtraction: CIImage, from source: CIImage, extent: CGRect) -> CIImage {
        source.applyingFilter(
            "CISourceOutCompositing",
            parameters: [kCIInputBackgroundImageKey: subtraction]
        ).cropped(to: extent)
    }

    /// Clamp combined mask coverage to `[0, 1]` so additive draws do not extrapolate shadow masks.
    private func clampedCoverageMask(_ image: CIImage) -> CIImage {
        image.applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1),
        ])
    }

    /// Binarize only the mask used to generate a shadow; leave the input paint unchanged.
    private func opaqueAlphaMask(_ image: CIImage) -> CIImage {
        guard let output = Self.opaqueAlphaKernel.apply(
            extent: image.extent, roiCallback: { _, rect in rect }, arguments: [image]
        ) else { preconditionFailure("Configured alpha mask kernel must produce an image.") }
        return output
    }

    private static let opaqueAlphaKernel: CIKernel = {
        do {
            guard let kernel = try CIKernel.kernels(withMetalString: """
                #include <metal_stdlib>
                #include <CoreImage/CoreImage.h>
                using namespace metal;
                extern "C" { namespace coreimage {
                float4 walavideoOpaqueAlpha(sample_t image) [[ stitchable ]] {
                    return float4(image.a > 0.0 ? 1.0 : 0.0);
                }
                }}
                """).first
            else { preconditionFailure("Missing built-in alpha mask kernel.") }
            return kernel
        } catch {
            preconditionFailure("Invalid built-in alpha mask kernel: \(error)")
        }
    }()
}

/// 塗りとストップバーで共有する可変ストップの Core Image Metal 評価器。
/// ストップとカスタムカーブだけを小さな float テクスチャとして渡し、出力全体は GPU 上で評価する。
/// Lays an image or video on an object's boundary through its crop: the frame of the boundary's
/// aspect ratio, as large as the turned and flipped source allows at a zoom of one, around its
/// centre, straightened by its rotation. Outside the source it shows the source's extension, or
/// stays transparent without one.
enum MediaTextureLayout {
    static func image(_ source: CIImage, crop: MediaCrop, in bounds: CGRect) -> CIImage {
        guard bounds.width > 0, bounds.height > 0, !source.extent.isEmpty, !source.extent.isInfinite else {
            return CIImage.empty()
        }
        let turned = oriented(source, crop: crop)
        let size = turned.extent.size
        let extended = switch crop.extensionMethod {
        case .edges: turned.clampedToExtent()
        case nil: turned
        }
        let frame = frameSize(sourceSize: size, aspect: bounds.width / bounds.height, zoom: crop.zoom)
        // The crop's centre is measured from the top, Core Image's y from the bottom.
        let center = CGPoint(x: size.width * crop.centerX, y: size.height * (1 - crop.centerY))
        let transform = CGAffineTransform(translationX: -center.x, y: -center.y)
            .concatenating(CGAffineTransform(rotationAngle: -crop.rotationDegrees * .pi / 180))
            .concatenating(CGAffineTransform(scaleX: bounds.width / frame.width, y: bounds.height / frame.height))
            .concatenating(CGAffineTransform(translationX: bounds.midX, y: bounds.midY))
        return extended.transformed(by: transform).cropped(to: bounds)
    }

    /// The largest frame of `aspect` inside the source, divided by `zoom`.
    static func frameSize(sourceSize size: CGSize, aspect: CGFloat, zoom: Double) -> CGSize {
        let full = size.width / size.height > aspect
            ? CGSize(width: size.height * aspect, height: size.height)
            : CGSize(width: size.width, height: size.width / aspect)
        let scale = 1 / CGFloat(zoom)
        return CGSize(width: full.width * scale, height: full.height * scale)
    }

    /// The source after its quarter turns and flips, with its origin at zero.
    static func oriented(_ source: CIImage, crop: MediaCrop) -> CIImage {
        var image = source.transformed(by: CGAffineTransform(translationX: -source.extent.minX, y: -source.extent.minY))
        let size = image.extent.size
        let flip = CGAffineTransform(translationX: crop.flipsHorizontally ? size.width : 0, y: crop.flipsVertically ? size.height : 0)
            .scaledBy(x: crop.flipsHorizontally ? -1 : 1, y: crop.flipsVertically ? -1 : 1)
        image = image.transformed(by: flip)
        for _ in 0..<((crop.quarterTurns % 4 + 4) % 4) {
            // A quarter turn to the right, kept in the positive quadrant.
            image = image.transformed(by: CGAffineTransform(rotationAngle: -.pi / 2)
                .concatenating(CGAffineTransform(translationX: 0, y: image.extent.width)))
            image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        }
        return image
    }
}

enum FillGradientRenderer {
    private static let curveResolution = 256
    private static let stopBarWidth = 512
    private static let previewColorSpace = CGColorSpace(name: CGColorSpace.displayP3)
        ?? CGColorSpaceCreateDeviceRGB()
    private static let previewContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .workingColorSpace: previewColorSpace,
    ])

    private static let kernel: CIKernel? = {
        guard let kernels = try? CIKernel.kernels(withMetalString: metalSource) else { return nil }
        return kernels.first
    }()

    static func image(
        settings: FillGradientSettings,
        extent: CGRect,
        objectBounds: CGRect,
        colorSpace: CGColorSpace
    ) -> CIImage? {
        let stops = settings.evaluationStops
        guard let kernel,
              let stopImage = stopImage(for: stops),
              let curveImage = curveImage(for: settings.colorCurve)
        else { return nil }

        let bounds = objectBounds.isNull || objectBounds.isEmpty ? extent : objectBounds
        let usesLinearEDR = colorSpace.name == CGColorSpace.extendedLinearDisplayP3
            || colorSpace.name == CGColorSpace.extendedLinearSRGB
        let center: CGPoint
        let width: CGFloat
        let height: CGFloat
        switch settings.unit {
        case .percentage:
            center = CGPoint(
                x: bounds.midX + bounds.width * settings.centerX / 100,
                // UI のYは下方向が正、Core ImageのYは上方向が正のため反転する。
                y: bounds.midY - bounds.height * settings.centerY / 100
            )
            width = min(bounds.width, bounds.height) * settings.width / 100
            height = bounds.height * settings.height / 100
        case .pixels:
            center = CGPoint(x: bounds.midX + settings.centerX, y: bounds.midY - settings.centerY)
            width = settings.width
            height = settings.height
        }

        let seed = CIImage(color: .clear).cropped(to: extent)
        let arguments: [Any] = [
            seed,
            stopImage,
            curveImage,
            Float(stops.count),
            Float(shapeCode(settings.shape)),
            Float(repeatCode(settings.repetition)),
            Float(colorSpaceCode(settings.colorSpace)),
            Float(center.x), Float(center.y),
            Float(width), Float(height),
            Float(settings.angleDegrees),
            Float(usesLinearEDR ? 1 : 0),
        ]
        return kernel.apply(
            extent: extent,
            roiCallback: { index, destination in
                switch index {
                case 0: destination
                case 1: stopImage.extent
                default: curveImage.extent
                }
            },
            arguments: arguments
        )
    }

    /// ストップの 0...100% を左から右へ評価する。形状そのものは表示せず、
    /// 描画と同じストップ・反復・補間・カーブ評価だけをそのまま使う。
    static func stopBarCGImage(settings: FillGradientSettings) -> CGImage? {
        let extent = CGRect(x: 0, y: 0, width: stopBarWidth, height: 1)
        // ストップバーは高さ1pxでも、割合の幅をオブジェクトの短辺で評価する規則は
        // 本体と同じに保つ。正方形の仮想オブジェクト境界を使い、横方向だけを出力する。
        let objectBounds = CGRect(x: 0, y: 0, width: stopBarWidth, height: stopBarWidth)
        var ramp = settings
        ramp.shape = .linear
        ramp.centerX = 0
        ramp.centerY = 0
        ramp.angleDegrees = 0
        ramp.width = 100
        ramp.height = 100
        ramp.unit = .percentage
        guard let image = image(
            settings: ramp,
            extent: extent,
            objectBounds: objectBounds,
            colorSpace: previewColorSpace
        ) else { return nil }
        return previewContext.createCGImage(
            image,
            from: extent,
            format: .RGBA8,
            colorSpace: previewColorSpace
        )
    }

    /// バーと同じ 1 次元 GPU 出力から、新規ストップ用の色を復元する。
    /// アルファ 0 の画素は色相を保持できないため、直前ストップの正典色へ戻す。
    static func stopColor(
        at positionPercent: Double,
        settings: FillGradientSettings
    ) -> OKLCHColor? {
        guard let image = stopBarCGImage(settings: settings),
              let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data)
        else { return nil }
        let position = min(max(positionPercent, 0), 100) / 100
        let pixel = min(max(Int((position * Double(stopBarWidth - 1)).rounded()), 0), stopBarWidth - 1)
        let offset = pixel * 4
        let alpha = Double(bytes[offset + 3]) / 255
        guard alpha > 0 else { return nil }
        // CIContext の RGBA8 は premultiplied-last。正典色へ戻す前に戻す。
        let red = min(max(Double(bytes[offset]) / 255 / alpha, 0), 1)
        let green = min(max(Double(bytes[offset + 1]) / 255 / alpha, 0), 1)
        let blue = min(max(Double(bytes[offset + 2]) / 255 / alpha, 0), 1)
        return OKLCHConversion.oklch(
            fromDisplayRGB: DisplayRGB(red: red, green: green, blue: blue),
            alpha: alpha
        )
    }

    private static func stopImage(for stops: [FillGradientStop]) -> CIImage? {
        guard !stops.isEmpty else { return nil }
        var values = [Float]()
        var alphas = [Float]()
        values.reserveCapacity(stops.count * 4)
        alphas.reserveCapacity(stops.count * 4)
        for stop in stops {
            values += [
                Float(stop.positionPercent / 100),
                Float(stop.color.lightness),
                Float(stop.color.chroma),
                Float(stop.color.hue),
            ]
            alphas += [Float(stop.color.alpha), 0, 0, 1]
        }
        // 1ストップを同じ列の2行に置く。位置・色と不透明度を各一画素から読むため、
        // 補間対象のストップ値をテクスチャの隣接関係へ委ねない。
        return floatImage(values + alphas, width: stops.count, height: 2)
    }

    private static func curveImage(for curve: FillGradientColorCurve) -> CIImage? {
        var pixels = [Float]()
        pixels.reserveCapacity(curveResolution * 4)
        for index in 0..<curveResolution {
            let input = Double(index) / Double(curveResolution - 1)
            let value: Double = switch curve.kind {
            case .none: 0
            case .linear: input
            case .smooth: input * input * (3 - 2 * input)
            case .custom: min(max(curve.customCurve?.value(at: input) ?? input, 0), 1)
            }
            pixels += [Float(value), 0, 0, 1]
        }
        return floatImage(pixels, width: curveResolution, height: 1)
    }

    private static func floatImage(_ pixels: [Float], width: Int, height: Int) -> CIImage? {
        pixels.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return nil }
            let data = Data(
                bytes: baseAddress,
                count: buffer.count * MemoryLayout<Float>.stride
            )
            return CIImage(
                bitmapData: data,
                bytesPerRow: width * 4 * MemoryLayout<Float>.stride,
                size: CGSize(width: width, height: height),
                format: .RGBAf,
                colorSpace: nil
            )
        }
    }

    private static func shapeCode(_ shape: FillGradientShape) -> Int {
        switch shape {
        case .linear: 0
        case .radial: 1
        case .conic: 2
        case .diamond: 3
        case .reflected: 4
        }
    }

    private static func repeatCode(_ repetition: FillGradientRepeat) -> Int {
        switch repetition {
        case .none: 0
        case .repeatGradient: 1
        case .reflect: 2
        }
    }

    private static func colorSpaceCode(_ colorSpace: FillGradientColorSpace) -> Int {
        switch colorSpace {
        case .oklch: 0
        case .oklab: 1
        case .sRGB: 2
        case .linearSRGB: 3
        case .displayP3: 4
        case .linearDisplayP3: 5
        case .bt2020: 6
        case .linearBT2020: 7
        }
    }

    private static let metalSource = """
    #include <metal_stdlib>
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    extern "C" { namespace coreimage {
    float signedPow(float value, float exponent) {
        return value < 0.0 ? -pow(-value, exponent) : pow(value, exponent);
    }

    float3 oklabToLinearSRGB(float3 lab) {
        float l = lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z;
        float m = lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z;
        float s = lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z;
        l *= l * l; m *= m * m; s *= s * s;
        return float3(
            +4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
            -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
            -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
        );
    }

    float3 linearSRGBToOklab(float3 rgb) {
        float l = signedPow(0.4122214708 * rgb.x + 0.5363325363 * rgb.y + 0.0514459929 * rgb.z, 1.0 / 3.0);
        float m = signedPow(0.2119034982 * rgb.x + 0.6806995451 * rgb.y + 0.1073969566 * rgb.z, 1.0 / 3.0);
        float s = signedPow(0.0883024619 * rgb.x + 0.2817188376 * rgb.y + 0.6299787005 * rgb.z, 1.0 / 3.0);
        return float3(
            0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
            1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
            0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        );
    }

    float periodicDegrees(float value) {
        float phase = fmod(value, 360.0);
        return phase < 0.0 ? phase + 360.0 : phase;
    }

    float3 lchToLab(float3 lch) {
        float h = periodicDegrees(lch.z) * 3.141592653589793 / 180.0;
        return float3(lch.x, lch.y * cos(h), lch.y * sin(h));
    }

    float3 labToLch(float3 lab) {
        float hue = atan2(lab.z, lab.y) * 180.0 / 3.141592653589793;
        return float3(lab.x, length(lab.yz), hue < 0.0 ? hue + 360.0 : hue);
    }

    float gammaEncode(float value) {
        float absolute = abs(value);
        float encoded = absolute <= 0.0031308 ? 12.92 * absolute : 1.055 * pow(absolute, 1.0 / 2.4) - 0.055;
        return value < 0.0 ? -encoded : encoded;
    }

    float gammaDecode(float value) {
        float absolute = abs(value);
        float decoded = absolute <= 0.04045 ? absolute / 12.92 : pow((absolute + 0.055) / 1.055, 2.4);
        return value < 0.0 ? -decoded : decoded;
    }

    float bt2020Encode(float value) {
        float absolute = abs(value);
        float encoded = absolute < 0.0181 ? 4.5 * absolute : 1.0993 * pow(absolute, 0.45) - 0.0993;
        return value < 0.0 ? -encoded : encoded;
    }

    float bt2020Decode(float value) {
        float absolute = abs(value);
        float decoded = absolute < 0.08145 ? absolute / 4.5 : pow((absolute + 0.0993) / 1.0993, 1.0 / 0.45);
        return value < 0.0 ? -decoded : decoded;
    }

    float3 linearToTarget(float3 rgb, float mode) {
        if (mode < 4.0) return rgb;
        float3 xyz = float3(
            0.4123908 * rgb.x + 0.3575843 * rgb.y + 0.1804808 * rgb.z,
            0.2126390 * rgb.x + 0.7151687 * rgb.y + 0.0721923 * rgb.z,
            0.0193308 * rgb.x + 0.1191948 * rgb.y + 0.9505322 * rgb.z
        );
        if (mode < 6.0) return float3(
            2.4934969 * xyz.x - 0.9313836 * xyz.y - 0.4027108 * xyz.z,
            -0.8294890 * xyz.x + 1.7626640 * xyz.y + 0.0236247 * xyz.z,
            0.0358458 * xyz.x - 0.0761724 * xyz.y + 0.9568845 * xyz.z
        );
        return float3(
            1.7166512 * xyz.x - 0.3556708 * xyz.y - 0.2533663 * xyz.z,
            -0.6666844 * xyz.x + 1.6164812 * xyz.y + 0.0157685 * xyz.z,
            0.0176399 * xyz.x - 0.0427706 * xyz.y + 0.9421031 * xyz.z
        );
    }

    float3 targetToLinear(float3 rgb, float mode) {
        if (mode < 4.0) return rgb;
        float3 xyz;
        if (mode < 6.0) {
            xyz = float3(
                0.4865709 * rgb.x + 0.2656677 * rgb.y + 0.1982173 * rgb.z,
                0.2289746 * rgb.x + 0.6917385 * rgb.y + 0.0792869 * rgb.z,
                0.0 * rgb.x + 0.0451134 * rgb.y + 1.0439444 * rgb.z
            );
        } else {
            xyz = float3(
                0.6369580 * rgb.x + 0.1446169 * rgb.y + 0.1688809 * rgb.z,
                0.2627002 * rgb.x + 0.6779981 * rgb.y + 0.0593017 * rgb.z,
                0.0 * rgb.x + 0.0280727 * rgb.y + 1.0609851 * rgb.z
            );
        }
        return float3(
            3.2409699 * xyz.x - 1.5373832 * xyz.y - 0.4986108 * xyz.z,
            -0.9692436 * xyz.x + 1.8759675 * xyz.y + 0.0415551 * xyz.z,
            0.0556301 * xyz.x - 0.2039770 * xyz.y + 1.0569715 * xyz.z
        );
    }

    float4 loadStop(sampler stops, int index) {
        float x = float(index) + 0.5;
        float4 color = stops.sample(float2(x, 0.5));
        float alpha = stops.sample(float2(x, 1.5)).x;
        return float4(color.yzw, alpha);
    }

    float stopPosition(sampler stops, int index) {
        return stops.sample(float2(float(index) + 0.5, 0.5)).x;
    }

    float normalizedProgress(float value, float repetition) {
        if (repetition < 0.5) return clamp(value, 0.0, 1.0);
        float repeated = value - floor(value);
        if (repetition < 1.5) return repeated;
        float wave = value - floor(value * 0.5) * 2.0;
        return wave <= 1.0 ? wave : 2.0 - wave;
    }

    float4 interpolate(float4 lower, float4 upper, float progress, float mode) {
        float alpha = mix(lower.w, upper.w, progress);
        if (mode < 0.5) {
            float safeAlpha = max(alpha, 0.000001);
            float3 lowerLch = float3(lower.x, lower.y, lower.z) * lower.w;
            float3 upperLch = float3(upper.x, upper.y, upper.z) * upper.w;
            float3 lch = mix(lowerLch, upperLch, progress) / safeAlpha;
            return float4(oklabToLinearSRGB(lchToLab(lch)) * alpha, alpha);
        }
        if (mode < 1.5) {
            float safeAlpha = max(alpha, 0.000001);
            float3 lab = mix(
                lchToLab(lower.xyz) * lower.w,
                lchToLab(upper.xyz) * upper.w,
                progress
            ) / safeAlpha;
            return float4(oklabToLinearSRGB(lab) * alpha, alpha);
        }
        float3 a = oklabToLinearSRGB(lchToLab(lower.xyz));
        float3 b = oklabToLinearSRGB(lchToLab(upper.xyz));
        if (mode == 2.0 || mode == 4.0 || mode == 6.0) {
            a = mode == 6.0 ? float3(bt2020Encode(linearToTarget(a, mode).x), bt2020Encode(linearToTarget(a, mode).y), bt2020Encode(linearToTarget(a, mode).z)) : float3(gammaEncode(linearToTarget(a, mode).x), gammaEncode(linearToTarget(a, mode).y), gammaEncode(linearToTarget(a, mode).z));
            b = mode == 6.0 ? float3(bt2020Encode(linearToTarget(b, mode).x), bt2020Encode(linearToTarget(b, mode).y), bt2020Encode(linearToTarget(b, mode).z)) : float3(gammaEncode(linearToTarget(b, mode).x), gammaEncode(linearToTarget(b, mode).y), gammaEncode(linearToTarget(b, mode).z));
            float3 mixed = mix(a * lower.w, b * upper.w, progress) / max(alpha, 0.000001);
            mixed = mode == 6.0 ? float3(bt2020Decode(mixed.x), bt2020Decode(mixed.y), bt2020Decode(mixed.z)) : float3(gammaDecode(mixed.x), gammaDecode(mixed.y), gammaDecode(mixed.z));
            return float4(targetToLinear(mixed, mode) * alpha, alpha);
        }
        return float4(mix(a * lower.w, b * upper.w, progress), alpha);
    }

    float4 foregroundGradient(
        sampler source,
        sampler stops,
        sampler curve,
        float stopCount,
        float shape,
        float repetition,
        float interpolationMode,
        float centerX,
        float centerY,
        float width,
        float height,
        float angleDegrees,
        float linearOutput,
        destination destination
    ) [[ stitchable ]] {
        float2 point = destination.coord();
        float2 delta = point - float2(centerX, centerY);
        float phaseDegrees = periodicDegrees(angleDegrees);
        float radians = phaseDegrees * 3.141592653589793 / 180.0;
        float2 direction = float2(cos(radians), sin(radians));
        float2 perpendicular = float2(-direction.y, direction.x);
        float along = dot(delta, direction);
        float cross = dot(delta, perpendicular);
        float safeWidth = max(width, 0.000001);
        float safeHeight = max(height, 0.000001);
        float progress;
        if (shape < 0.5) progress = 0.5 + along / safeWidth;
        else if (shape < 1.5) progress = length(delta) / (safeWidth * 0.5);
        else if (shape < 2.5) progress = atan2(delta.y, delta.x) / (2.0 * 3.141592653589793) + 0.5 + phaseDegrees / 360.0;
        else if (shape < 3.5) progress = abs(along) / (safeWidth * 0.5) + abs(cross) / (safeHeight * 0.5);
        else progress = abs(along) / (safeWidth * 0.5);
        progress = normalizedProgress(progress, repetition);

        int count = max(1, int(stopCount));
        int minimum = 0;
        int maximum = 0;
        int lower = -1;
        int upper = -1;
        float minimumPosition = stopPosition(stops, 0);
        float maximumPosition = minimumPosition;
        float lowerPosition = -INFINITY;
        float upperPosition = INFINITY;
        for (int index = 0; index < count; ++index) {
            float position = stopPosition(stops, index);
            if (position < minimumPosition) { minimumPosition = position; minimum = index; }
            if (position >= maximumPosition) { maximumPosition = position; maximum = index; }
            if (position <= progress && position >= lowerPosition) { lowerPosition = position; lower = index; }
            if (position > progress && position < upperPosition) { upperPosition = position; upper = index; }
        }
        if (lower < 0) lower = minimum;
        if (upper < 0) upper = maximum;
        float from = stopPosition(stops, lower);
        float to = stopPosition(stops, upper);
        float local = abs(to - from) < 0.000001 ? 0.0 : clamp((progress - from) / (to - from), 0.0, 1.0);
        float curved = curve.sample(float2(local * 255.0 + 0.5, 0.5)).x;
        float4 result = interpolate(
            loadStop(stops, lower),
            loadStop(stops, upper),
            curved,
            interpolationMode
        );
        float3 unpremultiplied = result.w > 0.000001 ? result.xyz / result.w : float3(0.0);
        float3 output = linearOutput > 0.5 ? unpremultiplied : float3(gammaEncode(unpremultiplied.x), gammaEncode(unpremultiplied.y), gammaEncode(unpremultiplied.z));
        return float4(output * result.w, result.w);
    }
    }}
    """
}

struct EffectFrameRenderedImage: Sendable {
    let image: CGImage
    let padding: CGFloat
}

private extension Array where Element == EffectDrawing {
    func groupedBySpace() -> [(space: EffectDrawingSpace?, face: EffectDrawingFace?, drawings: [EffectDrawing], firstIndex: Int, lastIndex: Int)] {
        var groups: [(space: EffectDrawingSpace?, face: EffectDrawingFace?, drawings: [EffectDrawing], firstIndex: Int, lastIndex: Int)] = []
        for (drawingIndex, drawing) in enumerated() {
            if let index = groups.firstIndex(where: {
                $0.space?.plane.matrix == drawing.space?.plane.matrix &&
                    $0.space?.plane.origin == drawing.space?.plane.origin &&
                    $0.space?.surface == drawing.space?.surface && $0.face == drawing.face
            }) {
                groups[index].drawings.append(drawing)
                groups[index].lastIndex = drawingIndex
            } else {
                groups.append((drawing.space, drawing.face, [drawing], drawingIndex, drawingIndex))
            }
        }
        return groups
    }
}

struct RenderedObjectBoundary: Equatable, Sendable {
    let spatial: SpatialObjectBoundary
    let followsRotation: Bool

    func placedFromImage(by transform: simd_double4x4) -> Self {
        Self(spatial: spatial.placedFromImage(by: transform), followsRotation: followsRotation)
    }
}

/// A complete immutable graph; evaluating its pixels never requires the main actor.
struct PreparedEffectImage: Sendable, Equatable {
    let drawings: [EffectDrawing]
    var spatialPlane: SpatialPlane? = nil
    var spatialSurface: SpatialSurface? = nil
    var objectBoundary: RenderedObjectBoundary? = nil
    var needsProjection: Bool {
        spatialSurface != nil || spatialPlane?.isFlat == false || drawings.contains { $0.space != nil || $0.face != nil }
    }

    func surfaces() -> [PreparedEffectImage] {
        guard drawings.contains(where: { $0.space != nil }) else { return [self] }
        var groups: [(space: EffectDrawingSpace?, drawings: [EffectDrawing])] = []
        for drawing in drawings {
            if let last = groups.indices.last, groups[last].space == drawing.space {
                groups[last].drawings.append(drawing)
            } else {
                groups.append((drawing.space, [drawing]))
            }
        }
        return groups.map { group in
            PreparedEffectImage(drawings: group.drawings,
                spatialPlane: group.space?.plane ?? spatialPlane,
                spatialSurface: group.space == nil ? spatialSurface : group.space?.surface,
                extent: extent, padding: padding, dynamicRange: dynamicRange)
        }
    }

    var image: CIImage {
        composited(over: CIImage(color: .clear).cropped(to: extent))
    }

    func composited(over backdrop: CIImage, transform: CGAffineTransform = .identity,
                    opacity: CGFloat = 1) -> CIImage {
        Self.composite(EffectDrawing.transformed(drawings, by: transform, extent: extent),
            over: backdrop, opacity: opacity)
    }

    static func composite(_ drawings: [EffectDrawing], over backdrop: CIImage, opacity: CGFloat) -> CIImage {
        let result = drawings.reduce(backdrop) { base, drawing in
            let body = drawing.image
            let filter: String
            switch drawing.blendMode {
            case .normal: return body.composited(over: base)
            case .multiply: filter = "CIMultiplyBlendMode"
            case .screen: filter = "CIScreenBlendMode"
            case .overlay: filter = "CIOverlayBlendMode"
            case .darken: filter = "CIDarkenBlendMode"
            case .lighten: filter = "CILightenBlendMode"
            case .colorDodge: filter = "CIColorDodgeBlendMode"
            case .colorBurn: filter = "CIColorBurnBlendMode"
            case .softLight: filter = "CISoftLightBlendMode"
            case .hardLight: filter = "CIHardLightBlendMode"
            case .difference: filter = "CIDifferenceBlendMode"
            case .exclusion: filter = "CIExclusionBlendMode"
            case .hue: filter = "CIHueBlendMode"
            case .saturation: filter = "CISaturationBlendMode"
            case .color: filter = "CIColorBlendMode"
            case .luminosity: filter = "CILuminosityBlendMode"
            case .plusLighter: filter = "CIAdditionCompositing"
            }
            return body.applyingFilter(filter, parameters: [
                kCIInputBackgroundImageKey: base,
            ])
        }
        guard opacity != 1 else { return result }
        // Layer opacity weights the whole object against the prior composition;
        // it is not another opacity effect applied to each separate drawing.
        return result.applyingFilter("CIBlendWithAlphaMask", parameters: [
            kCIInputBackgroundImageKey: backdrop,
            kCIInputMaskImageKey: CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: opacity))
                .cropped(to: result.extent),
        ])
    }
    let extent: CGRect
    let padding: CGFloat
    let dynamicRange: ProjectDynamicRange

    /// The same coverage in black: what the object hid stays hidden, nothing of it is visible.
    func blackSilhouette() -> PreparedEffectImage {
        let silhouettes = surfaces().map { surface in
            let black = surface.image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
            return EffectDrawing(image: black, alphaMask: black, bounds: extent,
                                 space: surface.drawings.first?.space)
        }
        return PreparedEffectImage(drawings: silhouettes, spatialPlane: spatialPlane, spatialSurface: spatialSurface,
                                   extent: extent, padding: padding, dynamicRange: dynamicRange)
    }

    func render() -> EffectFrameRenderedImage? {
        guard let output = EffectFrameRasterizer.makeOutputImage(
            image, extent: extent, dynamicRange: dynamicRange
        ) else { return nil }
        return EffectFrameRenderedImage(image: output, padding: padding)
    }
}

/// Placed drawings can be reused while the backdrop or layer opacity changes.
final class EffectCompositionCache {
    private struct Placement {
        let content: PreparedEffectImage
        let transform: CGAffineTransform
        let drawings: [EffectDrawing]
    }
    private var placement: Placement?
    private var composite: (backdrop: CIImage, opacity: CGFloat, result: CIImage)?

    /// The drawings of `content` at their place, resampled once for this transform.
    func placed(_ content: PreparedEffectImage, transform: CGAffineTransform) -> [EffectDrawing] {
        if let placement, placement.transform == transform, placement.content == content {
            return placement.drawings
        }
        // The resampling fixes pixels; the drawing commands move with the same transform instead.
        var drawings = EffectDrawing.transformed(content.drawings, by: transform, extent: content.extent)
        for index in drawings.indices {
            drawings[index].retainScalableContent(from: content.drawings[index], transformedBy: transform)
        }
        placement = Placement(content: content, transform: transform, drawings: drawings)
        // A result composited from the previous placement does not belong to this one.
        composite = nil
        return drawings
    }

    /// The cropped result is kept, so the next stage's cache sees the same backdrop while nothing changes.
    func composite(_ content: PreparedEffectImage, over backdrop: CIImage, transform: CGAffineTransform,
                   opacity: CGFloat, croppedTo bounds: CGRect) -> CIImage {
        if let placement, placement.transform == transform, placement.content == content,
           let composite, composite.backdrop === backdrop, composite.opacity == opacity {
            return composite.result
        }
        let drawings = placed(content, transform: transform)
        let result = PreparedEffectImage.composite(drawings, over: backdrop, opacity: opacity).cropped(to: bounds)
        composite = (backdrop, opacity, result)
        return result
    }
}

/// One object's source and effect results have separate owners and lifetimes.
final class ObjectRenderCache {
    let source = EffectFrameRasterizer.SourceCache()
    let effects = EffectFrameCache()
    let regionEffects = EffectFrameCache()
    let composition = EffectCompositionCache()
    var textPartSource: TextPartSource?

    struct TextPartSource {
        let layout: TextLayoutResult
        let content: String
        let customizations: [TextPartCustomization]
        let dynamicRange: ProjectDynamicRange
        let effectImages: EffectInputImages
        let contrastImages: [UUID: CIImage]
        let projectSize: CGSize
        let frame: EffectFrame
        let padding: CGFloat
        let parts: [[Int]: TextPartDrawingSource]
    }

    struct TextPartDrawingSource {
        let bounds: CGRect
        let frame: EffectFrame
        let effects = EffectFrameCache()
    }
}

/// Reuse only the unchanged prefix of an immutable effect chain.
final class EffectFrameCache {
    private struct Input: Equatable {
        let frame: EffectFrame
        let size: CGSize
        let padding: CGFloat
        let minimumPadding: CGFloat
        let dynamicRange: ProjectDynamicRange
        let projectSize: CGSize
    }
    private struct Stage {
        let effect: VideoEffect
        let contrast: CIImage?
        let externalImages: [EffectImageSlot:CIImage]
        let valueRange:ClosedRange<Double>?
        let placementBoundary: SpatialObjectBoundary?
        let enclosureBoundaries: [SpatialObjectBoundary]
        var hasExternalInputs: Bool {
            contrast != nil || !externalImages.isEmpty || valueRange != nil || placementBoundary != nil
                || !enclosureBoundaries.isEmpty
        }
        func matches(contrast: CIImage?, images: [EffectImageSlot: CIImage],
                     valueRange: ClosedRange<Double>?, boundary: SpatialObjectBoundary?,
                     enclosure: [SpatialObjectBoundary]) -> Bool {
            self.contrast === contrast && self.valueRange == valueRange && placementBoundary == boundary
                && enclosureBoundaries == enclosure && externalImages.hasSameEffectImages(as: images)
        }
        let frame: EffectFrame
        let padding: CGFloat
        let paddingEvaluation: EffectFrameRasterizer.PaddingEvaluation
    }
    var contourMeasurements: [UUID: ContourBoundaryMeasurement] {
        Dictionary(stages.compactMap { stage in
            guard stage.effect.isEnabled, stage.effect.measuresContour,
                  let measurement = stage.frame.contourMeasurement else { return nil }
            return (stage.effect.id, measurement)
        }, uniquingKeysWith: { _, last in last })
    }

    func evaluatedFrame(effectID:UUID) -> EffectFrame? {stages.first {$0.effect.id == effectID}?.frame}
    private var preparedSource: (input: Input, frame: EffectFrame)?
    private var stages: [Stage] = []
    private struct PaddedFrame {
        let input:EffectFrame
        let extent:CGRect
        let offset:CGPoint
        let frame:EffectFrame
    }
    private var paddedFrames:[Int:PaddedFrame]=[:]

    /// `minimumPadding` keeps what the object draws outside its boundary, such as a line's stroke.
    func prepare(_ input: EffectFrame, effects: [VideoEffect], size: CGSize,
                 sourcePadding: CGFloat, minimumPadding: CGFloat = 0, dynamicRange: ProjectDynamicRange,
                 effectImages: EffectInputImages, contrastImages: [UUID: CIImage] = [:], projectSize: CGSize,
                 boundaryCornerRadius: Double? = nil) throws -> PreparedEffectImage {
        var source = input
        if let boundaryCornerRadius { source.geometry.setBoundaryCornerRadius(boundaryCornerRadius) }
        let next = Input(frame: source, size: size, padding: sourcePadding, minimumPadding: minimumPadding,
                         dynamicRange: dynamicRange, projectSize: projectSize)
        let sourceFrame: EffectFrame
        if let preparedSource, preparedSource.input == next {
            sourceFrame = preparedSource.frame
        } else {
            sourceFrame = try Self.normalized(source, dynamicRange: dynamicRange)
            stages.removeAll()
            paddedFrames.removeAll()
            preparedSource = (next, sourceFrame)
        }
        var frame = sourceFrame
        var padding = sourcePadding
        let evaluator = EffectFrameEvaluator(projectSize: projectSize,
            colorSpace: EffectFrameRasterizer.workingColorSpace)
        let hasExternalInputs = !effectImages.isEmpty || !contrastImages.isEmpty
        for (index, effect) in effects.enumerated() {
            if !hasExternalInputs, index < stages.count,
               !stages[index].hasExternalInputs, stages[index].effect == effect {
                (frame, padding) = (stages[index].frame, stages[index].padding)
                continue
            }
            let external = effectImages.inputs(for:effect.id)
            let image = external[.primary]
            let contrast = contrastImages[effect.id]
            let valueRange = effectImages.valueRange(for:effect.id,slot:.progress)
            let placementBoundary = effectImages.placementBoundaries[effect.id]
            let enclosureBoundaries = effectImages.enclosureBoundaries[effect.id] ?? []
            if hasExternalInputs, index < stages.count, stages[index].effect == effect,
               stages[index].matches(contrast: contrast, images: external, valueRange: valueRange,
                                     boundary: placementBoundary, enclosure: enclosureBoundaries) {
                (frame, padding) = (stages[index].frame, stages[index].padding)
                continue
            }
            // Only the prefix with matching geometry inputs reached this point.
            var currentPadding = index > 0 ? stages[index - 1].paddingEvaluation
                : EffectFrameRasterizer.PaddingEvaluation(bounds: source.objectBounds, drawingBounds: source.drawingBounds,
                                                          projectSize: projectSize)
            stages.removeSubrange(index..<stages.count)
            // A contour measurement changes geometry only from its result, which exists after evaluation.
            let measuresBoundary = effect.measuresContour
            if !measuresBoundary {
                currentPadding.apply(effect, images: external, valueRange: valueRange,
                                     placementBoundary: placementBoundary, enclosureBoundaries: enclosureBoundaries)
            }
            let requiredPadding = max(minimumPadding, currentPadding.padding)
            let extent = CGRect(x: 0, y: 0, width: max(1, ceil(size.width + requiredPadding * 2)),
                                height: max(1, ceil(size.height + requiredPadding * 2)))
            if padding != requiredPadding || frame.extent != extent {
                let offset = CGPoint(x: requiredPadding - padding, y: requiredPadding - padding)
                if let cached=paddedFrames[index],cached.input==frame,cached.extent==extent,cached.offset==offset {
                    frame=cached.frame
                } else {
                    let unpadded=frame
                    let shift = CGAffineTransform(translationX: offset.x, y: offset.y)
                    let transparent = CIImage(color: .clear).cropped(to: extent)
                    for drawing in frame.drawings.indices {
                        let original = frame.drawings[drawing]
                        frame.drawings[drawing].mapImages {
                            $0.transformed(by: shift).composited(over: transparent).cropped(to: extent)
                        }
                        frame.drawings[drawing].retainScalableContent(from: original, transformedBy: shift)
                        frame.drawings[drawing].bounds = frame.drawings[drawing].bounds.applying(shift)
                    }
                    if offset != .zero { try frame.rebaseSpaces(by: shift, extent: extent) }
                    frame.spatialSurface = try frame.spatialSurface?.transformed(image: shift, spatial: SpatialGeometry.affine(shift), extent: extent)
                    frame.geometry.translate(by: offset)
                    frame.extent = extent
                    paddedFrames[index]=PaddedFrame(input:unpadded,extent:extent,offset:offset,frame:frame)
                }
                padding = requiredPadding
            }
            var stageInputs = external
            if let material = external[.material] {
                stageInputs[.material] = material.transformed(by: CGAffineTransform(translationX: padding, y: padding))
            }
            // The compositor supplies the backdrop and the contrast reference in unpadded, y-down
            // drawing coordinates.
            let fromDrawing = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: padding, ty: frame.extent.height - padding)
            if let backdrop = external[.backdrop] {
                stageInputs[.backdrop] = backdrop.transformed(by: fromDrawing)
            }
            frame = try evaluator.evaluate(effect, frame: frame, image: image,
                contrastImage: contrast?.transformed(by: fromDrawing), externalImages: stageInputs,
                inputValueRange: valueRange, placementBoundary: placementBoundary, enclosureBoundaries: enclosureBoundaries)
            if measuresBoundary {
                currentPadding.apply(effect, images: external, valueRange: valueRange,
                    placementBoundary: placementBoundary, contourMeasurement: frame.contourMeasurement)
            }
            stages.append(Stage(effect: effect, contrast: contrast, externalImages: external,
                valueRange: valueRange, placementBoundary: placementBoundary, enclosureBoundaries: enclosureBoundaries,
                frame: frame, padding: padding, paddingEvaluation: currentPadding))
        }
        stages.removeSubrange(effects.count..<stages.count)
        paddedFrames=paddedFrames.filter {$0.key < effects.count}
        return PreparedEffectImage(drawings: frame.drawings, spatialPlane: frame.geometry.spatialPlane, spatialSurface: frame.spatialSurface,
                                   objectBoundary: .init(spatial: frame.geometry.spatialBoundary, followsRotation: frame.geometry.syncsObjectBounds),
                                   extent: frame.extent,
                                   padding: padding, dynamicRange: dynamicRange)
    }

    private static func normalized(_ source: EffectFrame, dynamicRange: ProjectDynamicRange) throws -> EffectFrame {
        var frame = source
        let origin = CGPoint(x: -source.extent.minX, y: -source.extent.minY)
        let transform = CGAffineTransform(translationX: origin.x, y: origin.y)
        let extent = frame.extent.applying(transform)
        for index in frame.drawings.indices {
            let original = frame.drawings[index]
            frame.drawings[index].mapImages { image in
                let image = dynamicRange == .sdr && image.contentHeadroom > 1
                    ? image.applyingFilter("CIToneMapHeadroom", parameters: [
                        "inputSourceHeadroom": image.contentHeadroom, "inputTargetHeadroom": 1,
                    ]) : image
                return origin == .zero ? image : image.transformed(by: transform)
            }
            frame.drawings[index].retainScalableContent(from: original, transformedBy: transform)
            if original.scalableImage != nil && dynamicRange == .sdr && original.image.contentHeadroom > 1 {
                frame.drawings[index].scalableImage = nil
            }
            frame.drawings[index].bounds = original.bounds.applying(transform)
        }
        if origin != .zero { try frame.rebaseSpaces(by: transform, extent: extent) }
        frame.geometry.translate(by: origin)
        frame.extent = extent
        return frame
    }
}

/// ベクター図形のプレビュも書き出しと同じ評価器へ通す。
enum EffectFrameRasterizer {
    nonisolated private static let sdrColorSpace = CGColorSpace(name: CGColorSpace.displayP3)
        ?? CGColorSpaceCreateDeviceRGB()
    nonisolated private static let hdrColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        ?? CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        ?? sdrColorSpace
    nonisolated static var workingColorSpace: CGColorSpace { hdrColorSpace }

    nonisolated static func makeVideoContext(name: String) -> CIContext {
        CIContext(options: [
            .useSoftwareRenderer: false,
            .workingColorSpace: hdrColorSpace,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
            .name: name,
        ])
    }

    /// Frames drawn at once, each in its own context. A context runs one render task's graph
    /// planning at a time on the CPU, so separate contexts let one frame be planned per
    /// performance core (Apple, "Tune CPU job scheduling for Apple silicon games": perflevel0).
    nonisolated static let concurrentVideoDraws: Int = {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("hw.perflevel0.logicalcpu", &count, &size, nil, 0) == 0, count > 0
        else { preconditionFailure("Apple silicon reports its performance cores as perflevel0.") }
        return Int(count)
    }()

    nonisolated private static let sharedContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .workingColorSpace: hdrColorSpace,
        .workingFormat: CIFormat.RGBAh,
    ])

    static func measureBoundary(in frame: EffectFrame, usesVisualSize: Bool) throws -> ContourBoundaryMeasurement? {
        let transform = frame.geometry.boundaryTransform
        let determinant = transform.a * transform.d - transform.b * transform.c
        guard determinant.isFinite, determinant != 0 else { return nil }
        let inverse = transform.inverted()
        let local = frame.currentAlphaMask.transformed(by: inverse)
        let drawingBounds = frame.drawings.reduce(CGRect.null) { $0.union($1.bounds) }
        let rect = drawingBounds.intersection(frame.extent).applying(inverse).integral
        guard !rect.isEmpty else { return nil }
        let finite = local.composited(over: CIImage(color: .clear).cropped(to: rect)).cropped(to: rect)
        guard let bitmap = sharedContext.createCGImage(finite, from: rect, format: .RGBA8,
            colorSpace: sdrColorSpace), bitmap.alphaInfo == .premultipliedLast,
            bitmap.bitsPerPixel == 32, let data = bitmap.dataProvider?.data,
            let bytes = CFDataGetBytePtr(data), CFDataGetLength(data) >= 4
        else { throw CocoaError(.coderInvalidValue) }
        // CGImage stores the top row first. Only the alpha byte of each pixel is sampled.
        let measured = withExtendedLifetime(data) {
            let alpha = UnsafeBufferPointer(start: bytes + 3, count: CFDataGetLength(data) - 3)
            return ContourBoundaryMeasurement.measure(alpha: alpha, width: bitmap.width,
                height: bitmap.height, usesVisualSize: usesVisualSize,
                bytesPerRow: bitmap.bytesPerRow, bytesPerPixel: 4)
        }
        guard let result = measured else { return nil }
        let bounds = frame.geometry.boundaryRect
        let relative = result.rect.offsetBy(dx: rect.minX - bounds.minX, dy: bounds.maxY - rect.maxY)
        return ContourBoundaryMeasurement(rect: relative, cornerRadius: result.cornerRadius)
    }

    /// Retains only the rasterized source, independent of every effect.
    final class SourceCache {
        private struct Key: Equatable {
            let shape: ShapeSpec?
            let text: TextSpec?
            let vector: ObjectIdentifier?
            let size: CGSize
            let padding: CGFloat
            let dynamicRange: ProjectDynamicRange
        }
        private var key: Key?
        private var source: EffectFrame?

        func frame(shape: ShapeSpec? = nil, text: TextSpec? = nil, vector: ScalableImage? = nil, size: CGSize,
                   padding: CGFloat, dynamicRange: ProjectDynamicRange,
                   make: () throws -> EffectFrame?) rethrows -> EffectFrame? {
            let next = Key(shape: shape, text: text, vector: vector.map(ObjectIdentifier.init), size: size,
                           padding: padding, dynamicRange: dynamicRange)
            if key == next, let source { return source }
            source = nil
            key = next
            source = try make()
            return source
        }
    }

    static func prepareShape(
        _ shape: ShapeSpec,
        effects: [VideoEffect],
        size: CGSize,
        dynamicRange: ProjectDynamicRange = .sdr,
        cache: ObjectRenderCache = ObjectRenderCache(),
        effectImages: EffectInputImages = [:],
        contrastImages: [UUID: CIImage] = [:],
        projectSize: CGSize = .zero,
        boundaryCornerRadius: Double? = nil
    ) throws -> PreparedEffectImage? {
        let colorSpace = colorSpace(for: dynamicRange)
        let overflow = ceil(ShapePathBuilder.overflow(for: shape, size: size))
        let sourcePadding: CGFloat = 2 + overflow
        let sourceWidth = max(1, Int(ceil(size.width + sourcePadding * 2)))
        let sourceHeight = max(1, Int(ceil(size.height + sourcePadding * 2)))
        guard let source = cache.source.frame(
            shape: shape, size: size, padding: sourcePadding, dynamicRange: dynamicRange,
            make: {
                let bounds = CGRect(x: sourcePadding, y: sourcePadding,
                                    width: size.width, height: size.height)
                let transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1,
                                                  tx: 0, ty: CGFloat(sourceHeight))
                guard let mask = ShapePathBuilder.mask(
                    for: shape, in: bounds, transform: transform,
                    extent: CGRect(x: 0, y: 0, width: sourceWidth, height: sourceHeight),
                    colorSpace: colorSpace
                ) else { return nil }
                return EffectFrame(
                    currentImage: CIImage.empty(),
                    alphaMask: mask,
                    drawingBounds: bounds.insetBy(dx: -overflow, dy: -overflow),
                    objectBounds: bounds
                )
        }) else { return nil }
        return try cache.effects.prepare(source, effects: effects, size: size,
            sourcePadding: sourcePadding, minimumPadding: sourcePadding, dynamicRange: dynamicRange,
            effectImages: effectImages, contrastImages: contrastImages, projectSize: projectSize,
            boundaryCornerRadius: boundaryCornerRadius)
    }

    static func renderImage(
        _ source: CGImage,
        effects: [VideoEffect],
        dynamicRange: ProjectDynamicRange = .sdr,
        projectSize: CGSize = .zero
    ) throws -> EffectFrameRenderedImage? {
        try prepareImage(CIImage(cgImage: source), effects: effects, dynamicRange: dynamicRange, projectSize: projectSize).render()
    }

    static func prepareImage(
        _ source: CIImage,
        effects: [VideoEffect],
        dynamicRange: ProjectDynamicRange = .sdr,
        blendMode: WalavideoCore.BlendMode = .normal,
        objectBounds: CGRect? = nil,
        effectImages: EffectInputImages = [:],
        contrastImages: [UUID: CIImage] = [:],
        projectSize: CGSize = .zero,
        cache: EffectFrameCache = EffectFrameCache(),
        boundaryCornerRadius: Double? = nil
    ) throws -> PreparedEffectImage {
        let bounds = objectBounds ?? source.extent
        let frame = EffectFrame(currentImage: source, alphaMask: source,
            drawingBounds: bounds, objectBounds: bounds, blendMode: blendMode)
        return try cache.prepare(frame, effects: effects, size: source.extent.size,
            sourcePadding: 0, dynamicRange: dynamicRange,
            effectImages: effectImages, contrastImages: contrastImages, projectSize: projectSize,
            boundaryCornerRadius: boundaryCornerRadius)
    }

    static func prepareScalableImage(_ vector: ScalableImage, effects: [VideoEffect],
        dynamicRange: ProjectDynamicRange, blendMode: WalavideoCore.BlendMode,
        effectImages: EffectInputImages, contrastImages: [UUID: CIImage], projectSize: CGSize,
        cache: ObjectRenderCache, boundaryCornerRadius: Double? = nil) throws -> PreparedEffectImage? {
        guard let source = try cache.source.frame(vector: vector, size: vector.bounds.size,
            padding: 0, dynamicRange: dynamicRange, make: {
                let image = try vector.rasterized(colorSpace: colorSpace(for: dynamicRange))
                var frame = EffectFrame(currentImage: image, alphaMask: image,
                    drawingBounds: vector.bounds, objectBounds: vector.bounds, blendMode: blendMode)
                frame.drawings[0].scalableImage = vector
                frame.drawings[0].scalableAlpha = vector
                return frame
            }) else { return nil }
        return try cache.effects.prepare(source, effects: effects, size: vector.bounds.size,
            sourcePadding: 0, dynamicRange: dynamicRange, effectImages: effectImages,
            contrastImages: contrastImages, projectSize: projectSize, boundaryCornerRadius: boundaryCornerRadius)
    }

    static func prepareText(
        _ text: TextSpec,
        effects: [VideoEffect],
        layout: TextLayoutResult,
        dynamicRange: ProjectDynamicRange = .sdr,
        cache: ObjectRenderCache = ObjectRenderCache(),
        effectImages: EffectInputImages = [:],
        contrastImages: [UUID: CIImage] = [:],
        projectSize: CGSize = .zero,
        boundaryCornerRadius: Double? = nil
    ) throws -> PreparedEffectImage? {
        let size = layout.size
        let customizations = text.partCustomizations.filter { $0.effects.contains(where: \.isEnabled) }
        if !customizations.isEmpty {
            let ids = Set(customizations.lazy.flatMap(\.effects).filter(\.isEnabled).map(\.id))
            let partInputs = effectImages.restricted(to: ids)
            let partContrasts = contrastImages.filter { ids.contains($0.key) }
            let source: EffectFrame
            let padding: CGFloat
            let previous = cache.textPartSource.flatMap { saved in
                saved.layout === layout && saved.content == text.content && saved.dynamicRange == dynamicRange
                    ? saved : nil
            }
            if let saved = previous, saved.customizations == customizations,
               saved.projectSize == projectSize, saved.effectImages == partInputs,
               saved.contrastImages.count == partContrasts.count,
               saved.contrastImages.allSatisfy({ partContrasts[$0.key] === $0.value }) {
                (source, padding) = (saved.frame, saved.padding)
            } else {
                let parts: [[Int]: ObjectRenderCache.TextPartDrawingSource]
                (source, padding, parts) = try prepareTextDrawings(
                    layout: layout, content: text.content, customizations: customizations,
                    dynamicRange: dynamicRange, effectImages: partInputs, contrastImages: partContrasts,
                    projectSize: projectSize, previousParts: previous?.parts ?? [:]
                )
                cache.textPartSource = .init(layout: layout, content: text.content, customizations: customizations, dynamicRange: dynamicRange,
                    effectImages: partInputs, contrastImages: partContrasts, projectSize: projectSize,
                    frame: source, padding: padding, parts: parts)
            }
            return try cache.effects.prepare(source, effects: effects, size: size,
                sourcePadding: padding, minimumPadding: padding, dynamicRange: dynamicRange,
                effectImages: effectImages, contrastImages: contrastImages, projectSize: projectSize,
                boundaryCornerRadius: boundaryCornerRadius)
        }
        cache.textPartSource = nil
        let colorSpace = colorSpace(for: dynamicRange)
        let sourcePadding: CGFloat = 2
        let sourceWidth = max(1, Int(ceil(size.width + sourcePadding * 2)))
        let sourceHeight = max(1, Int(ceil(size.height + sourcePadding * 2)))
        let sourceExtent = CGRect(x: 0, y: 0, width: sourceWidth, height: sourceHeight)
        guard let source = try cache.source.frame(
            text: text, size: size, padding: sourcePadding, dynamicRange: dynamicRange,
            make: {
                let origin = CGPoint(x: sourcePadding, y: sourcePadding)
                let bounds = CGRect(origin: origin, size: size)
                guard let vector = ScalableImage.recording(bounds: sourceExtent, draw: { context in
                    context.translateBy(x: 0, y: CGFloat(sourceHeight))
                    context.scaleBy(x: 1, y: -1)
                    layout.drawSource(in: context, at: origin)
                }) else { return nil }
                return try textSourceFrame(vector, bounds: bounds, colorSpace: colorSpace)
        }) else { return nil }
        return try cache.effects.prepare(source, effects: effects, size: size,
            sourcePadding: sourcePadding, dynamicRange: dynamicRange,
            effectImages: effectImages, contrastImages: contrastImages, projectSize: projectSize,
                boundaryCornerRadius: boundaryCornerRadius)
    }

    static func textPartBounds(_ range: TextUTF16Range, in text: TextSpec) -> CGRect {
        TextLayoutEngine.layout(text).positionedCharacters(in: text.content as NSString)
            .filter { $0.character.sourceRange.intersects(range) }
            .reduce(CGRect.null) { $0.union($1.bounds) }.integral
    }

    private static func prepareTextDrawings(
        layout: TextLayoutResult, content: String, customizations: [TextPartCustomization],
        dynamicRange: ProjectDynamicRange, effectImages: EffectInputImages,
        contrastImages: [UUID: CIImage], projectSize: CGSize,
        previousParts: [[Int]: ObjectRenderCache.TextPartDrawingSource]
    ) throws -> (EffectFrame, CGFloat, [[Int]: ObjectRenderCache.TextPartDrawingSource]) {
        let characters = layout.positionedCharacters(in: content as NSString)
        let effectLists = customizations.map { ($0.range, $0.effects.filter(\.isEnabled)) }
        var parts: [(effects: [VideoEffect], characters: [Int])] = []
        var partIndices: [[UUID]: Int] = [:]
        for (index, character) in characters.enumerated() {
            var effects: [VideoEffect] = []
            for (range, values) in effectLists where range.intersects(character.character.sourceRange) {
                effects.append(contentsOf: values)
            }
            let ids = effects.map(\.id)
            if let partIndex = partIndices[ids] {
                parts[partIndex].characters.append(index)
            } else {
                partIndices[ids] = parts.count
                parts.append((effects, [index]))
            }
        }

        let size = layout.size
        let textBounds = CGRect(origin: .zero, size: size)
        let colorSpace = colorSpace(for: dynamicRange)
        var sources: [[Int]: ObjectRenderCache.TextPartDrawingSource] = [:]
        var results: [(PreparedEffectImage, CGPoint)] = []
        var padding: CGFloat = 2
        let margin: CGFloat = 2
        for part in parts {
            let input: ObjectRenderCache.TextPartDrawingSource
            if let previous = previousParts[part.characters] {
                input = previous
            } else {
                let bounds = part.characters.reduce(CGRect.null) { $0.union(characters[$1].bounds) }.integral
                guard !bounds.isNull, !bounds.isEmpty else { continue }
                let extent = CGRect(origin: .zero, size: CGSize(width: bounds.width + margin * 2,
                                                               height: bounds.height + margin * 2))
                guard let vector = ScalableImage.recording(bounds: extent, draw: { context in
                    context.translateBy(x: 0, y: extent.height)
                    context.scaleBy(x: 1, y: -1)
                    let origin = CGPoint(x: margin - bounds.minX, y: margin - bounds.minY)
                    for index in part.characters { characters[index].draw(in: context, at: origin) }
                }) else { throw CocoaError(.coderInvalidValue) }
                let localBounds = CGRect(x: margin, y: margin, width: bounds.width, height: bounds.height)
                input = .init(bounds: bounds, frame: try textSourceFrame(vector, bounds: localBounds, colorSpace: colorSpace))
            }
            sources[part.characters] = input
            let bounds = input.bounds
            let bottom = ceil(size.height) - bounds.maxY
            var localInputs = effectImages
            var localContrast = contrastImages
            for effect in part.effects {
                if let image = effectImages[effect.id, .backdrop] {
                    localInputs[effect.id, .backdrop] = image.transformed(by: CGAffineTransform(
                        translationX: -bounds.minX, y: -bottom))
                }
                if let image = contrastImages[effect.id] {
                    localContrast[effect.id] = image.transformed(by: CGAffineTransform(
                        translationX: -bounds.minX, y: -bottom))
                }
                if let image = effectImages[effect.id, .material] {
                    localInputs[effect.id, .material] = image.transformed(by: CGAffineTransform(
                        translationX: -bounds.minX, y: -bottom))
                }
                if var boundary = effectImages.placementBoundaries[effect.id] {
                    boundary.apply(SpatialGeometry.translation(
                        Double(textBounds.midX - bounds.midX), Double(textBounds.midY - bounds.midY), 0))
                    localInputs.placementBoundaries[effect.id] = boundary
                }
                if var boundaries = effectImages.enclosureBoundaries[effect.id] {
                    for index in boundaries.indices {
                        boundaries[index].apply(SpatialGeometry.translation(
                            Double(textBounds.midX - bounds.midX), Double(textBounds.midY - bounds.midY), 0))
                    }
                    localInputs.enclosureBoundaries[effect.id] = boundaries
                }
            }
            let output = try input.effects.prepare(input.frame, effects: part.effects, size: bounds.size,
                sourcePadding: margin, dynamicRange: dynamicRange, effectImages: localInputs,
                contrastImages: localContrast, projectSize: projectSize)
            let origin = CGPoint(x: bounds.minX - output.padding,
                                 y: bottom - output.padding)
            for drawing in output.drawings where !drawing.bounds.isNull {
                let projected = drawing.bounds.offsetBy(dx: origin.x, dy: origin.y)
                padding = max(padding, margin - projected.minX, margin - projected.minY,
                              projected.maxX - size.width + margin, projected.maxY - size.height + margin)
            }
            results.append((output, origin))
        }

        padding = ceil(padding)
        let extent = CGRect(x: 0, y: 0, width: ceil(size.width + padding * 2), height: ceil(size.height + padding * 2))
        let bounds = textBounds.offsetBy(dx: padding, dy: padding)
        var source = EffectFrame(currentImage: .empty(), alphaMask: .empty(), drawingBounds: bounds, objectBounds: bounds)
        source.extent = extent
        source.drawings = try results.flatMap { output, origin in
            let transform = CGAffineTransform(translationX: origin.x + padding, y: origin.y + padding)
            var space = output.needsProjection
                ? output.spatialPlane.map { EffectDrawingSpace(plane: $0, surface: output.spatialSurface) }
                : nil
            try space?.transform(by: transform, extent: extent)
            space?.plane.origin = source.geometry.spatialPlane.origin
            return output.drawings.map { original in
                var drawing = original
                drawing.mapImages { $0.transformed(by: transform) }
                drawing.retainScalableContent(from: original, transformedBy: transform)
                drawing.bounds = original.bounds.applying(transform)
                drawing.space = space
                return drawing
            }
        }
        let drawingBounds = source.drawings.reduce(bounds) { $0.union($1.bounds) }
        source.geometry = VideoEffectGeometry(drawingBounds: drawingBounds, objectBounds: bounds, yAxisPointsDown: false)
        return (source, padding, sources)
    }

    private static func textSourceFrame(_ vector: ScalableImage, bounds: CGRect, colorSpace: CGColorSpace) throws -> EffectFrame {
        let image = try vector.rasterized(colorSpace: colorSpace)
        var frame = EffectFrame(currentImage: image, alphaMask: image, drawingBounds: bounds, objectBounds: bounds)
        frame.drawings[0].scalableImage = vector
        frame.drawings[0].scalableAlpha = vector
        return frame
    }

    static func makeContext(
        width: Int,
        height: Int,
        colorSpace: CGColorSpace
    ) -> CGContext? {
        let usesExtendedRange = CGColorSpaceUsesExtendedRange(colorSpace)
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: usesExtendedRange ? 16 : 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: usesExtendedRange
                ? CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.byteOrder16Little.rawValue
                    | CGBitmapInfo.floatComponents.rawValue
                : CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
        )
    }

    nonisolated static func context(for dynamicRange: ProjectDynamicRange) -> CIContext {
        sharedContext
    }

    nonisolated static func colorSpace(for dynamicRange: ProjectDynamicRange) -> CGColorSpace {
        dynamicRange == .hdrHLG ? hdrColorSpace : sdrColorSpace
    }

    nonisolated static func makeOutputImage(
        _ image: CIImage,
        extent: CGRect,
        dynamicRange: ProjectDynamicRange
    ) -> CGImage? {
        let isHDR = dynamicRange == .hdrHLG
        guard let output = sharedContext.createCGImage(
            image,
            from: extent,
            format: isHDR ? .RGBAh : .RGBA8,
            colorSpace: colorSpace(for: dynamicRange),
            deferred: false
        ) else { return nil }
        // Core Image's HDR statistics path reports mean luminance as headroom
        // on the tested OS. Measure the completed pixels so small highlights
        // cannot cause HDR content to be tagged as SDR.
        return isHDR ? output.copyWithCalculatedHDRStats() : output
    }

    nonisolated static func effectPadding(
        for effects: [VideoEffect],
        bounds: CGRect,
        drawingBounds: CGRect? = nil,
        projectSize: CGSize = .zero,
        effectInputs: EffectInputImages = [:]
    ) -> CGFloat {
        var evaluation = PaddingEvaluation(bounds: bounds, drawingBounds: drawingBounds, projectSize: projectSize)
        for effect in effects {
            evaluation.apply(effect, images: effectInputs.inputs(for: effect.id),
                             valueRange: effectInputs.valueRange(for: effect.id, slot: .progress),
                             placementBoundary: effectInputs.placementBoundaries[effect.id],
                             enclosureBoundaries: effectInputs.enclosureBoundaries[effect.id] ?? [])
        }
        return evaluation.padding
    }

    nonisolated struct PaddingEvaluation {
        private let bounds: CGRect
        private let projectSize: CGSize
        private let inputFlip: CGAffineTransform
        private var geometry: VideoEffectGeometry

        init(bounds: CGRect, drawingBounds: CGRect?, projectSize: CGSize) {
            self.bounds = bounds
            self.projectSize = projectSize
            let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bounds.midY * 2)
            inputFlip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bounds.height)
            geometry = VideoEffectGeometry(drawingBounds: drawingBounds?.applying(flip) ?? bounds,
                                           objectBounds: bounds, yAxisPointsDown: true)
        }

        mutating func apply(_ effect: VideoEffect, images: [EffectImageSlot: CIImage],
                            valueRange: ClosedRange<Double>?, placementBoundary: SpatialObjectBoundary?,
                            contourMeasurement: ContourBoundaryMeasurement? = nil,
                            enclosureBoundaries: [SpatialObjectBoundary] = []) {
            guard effect.isEnabled else { return }
            let inputBounds = images[.primary]?.extent.applying(inputFlip)
            geometry.apply(effect.settings, projectSize: projectSize, externalImageBounds:inputBounds,
                originImageBounds: images[.origin]?.extent.applying(inputFlip),
                valueRange: valueRange, placementBoundary: placementBoundary, contourMeasurement: contourMeasurement,
                enclosureBoundaries: enclosureBoundaries)
        }
        var padding: CGFloat { Self.padding(of: geometry, bounds: bounds) }

        static func padding(of geometry: VideoEffectGeometry, bounds: CGRect) -> CGFloat {
            let evaluated = geometry.evaluationBounds
            let expansion = max(
                bounds.minX - evaluated.minX,
                evaluated.maxX - bounds.maxX,
                bounds.minY - evaluated.minY,
                evaluated.maxY - bounds.maxY,
                0
            )
            return ceil(expansion + geometry.evaluatedJoinAllowance) + 2
        }
    }
}
