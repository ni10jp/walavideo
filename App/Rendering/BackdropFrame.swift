import CoreGraphics
import CoreImage
import Foundation
import simd
import WalavideoCore

/// Only the compositor knows the source and destination of a backdrop object.
/// Its effect list uses the same image evaluator as every other visual object.
struct BackdropFrame {
    enum Operation {
        case partialEffect(PartialEffectSettings)
        case screenCopy(ScreenCopySettings)
    }

    let operation: Operation
    let effects: [VideoEffect]
    let regionEffects: [VideoEffect]
    let boundaryCornerRadius: Double?
    let projectSize: CGSize
    let placement: CGAffineTransform
    let blendMode: BlendMode
    let layerOpacityPercent: Double
    let dynamicRange: ProjectDynamicRange

    init?(object: Object, projectSize: CGSize, placement: CGAffineTransform,
          layerOpacityPercent: Double, dynamicRange: ProjectDynamicRange) {
        switch object.kind {
        case .partialEffect:
            guard let settings = object.partialEffect else { return nil }
            operation = .partialEffect(settings)
            blendMode = .normal
        case .screenCopy:
            guard let settings = object.screenCopy else { return nil }
            operation = .screenCopy(settings)
            blendMode = object.blendMode
        default:
            return nil
        }
        effects = object.imageVideoEffects
        regionEffects = object.regionEffects.compactMap(\.video)
        boundaryCornerRadius = object.boundaryCornerRadius
        self.projectSize = projectSize
        self.placement = placement
        self.layerOpacityPercent = layerOpacityPercent
        self.dynamicRange = dynamicRange
    }

    var bounds: CGRect { CGRect(origin: .zero, size: projectSize) }

    /// Rasterize only the region's shape, retaining it when its position or effects change.
    func makeMask(cache: EffectFrameRasterizer.SourceCache) -> CIImage? {
        guard case let .partialEffect(settings) = operation else { return nil }
        let rect = settings.bounds(in: projectSize)
        let padding: CGFloat = 2 + ceil(ShapePathBuilder.overflow(for: settings.shape, size: rect.size))
        let width = max(1, Int(ceil(rect.width + 2 * padding)))
        let height = max(1, Int(ceil(rect.height + 2 * padding)))
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        let colorSpace = EffectFrameRasterizer.colorSpace(for: .sdr)
        guard let frame = cache.frame(
            shape: settings.shape, size: rect.size, padding: padding, dynamicRange: .sdr,
            make: {
                let transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1,
                                                  tx: 0, ty: CGFloat(height))
                guard let mask = ShapePathBuilder.mask(
                    for: settings.shape,
                    in: CGRect(x: padding, y: padding, width: rect.width, height: rect.height),
                    transform: transform, extent: extent, colorSpace: colorSpace
                ) else { return nil }
                return EffectFrame(currentImage: mask, alphaMask: mask,
                                   drawingBounds: extent, objectBounds: extent)
            }
        ) else { return nil }
        return frame.drawings[0].alphaMask.transformed(by: CGAffineTransform(
            translationX: rect.minX - padding,
            y: projectSize.height - rect.minY + padding - CGFloat(height)
        ))
    }

    func outputImage(for backdrop: CIImage, mask: CIImage?,
                     effectImages: EffectInputImages = [:], contrastImages: [UUID: CIImage] = [:],
                     cache: ObjectRenderCache = ObjectRenderCache(),
                     spatialPlacement: simd_double4x4? = nil, camera: CameraSettings? = nil,
                     lights: [ResolvedSpatialLight] = [],
                     onBoundary: (RenderedObjectBoundary) -> Void = { _ in }) throws -> CIImage? {
        let source: CIImage
        let imageBoundaryRadius: Double?
        switch operation {
        case .partialEffect:
            source = backdrop
            imageBoundaryRadius = nil
        case let .screenCopy(settings):
            source = settings.preservesAlpha ? backdrop : backdrop.composited(over: CIImage(color: .black).cropped(to: bounds))
            imageBoundaryRadius = boundaryCornerRadius
        }
        let prepared = try EffectFrameRasterizer.prepareImage(
            source.cropped(to: bounds), effects: effects, dynamicRange: dynamicRange, blendMode: blendMode, effectImages: effectImages, contrastImages: contrastImages, projectSize: projectSize, cache: cache.effects,
            boundaryCornerRadius: imageBoundaryRadius
        )
        let unpad = CGAffineTransform(translationX: -prepared.padding, y: -prepared.padding)
        let opacity = CGFloat(min(max(layerOpacityPercent / 100, 0), 1))
        let flip = SpatialGeometry.affine(CGAffineTransform(a:1,b:0,c:0,d:-1,tx:0,ty:projectSize.height))
        func draw(_ image: PreparedEffectImage, over destination: CIImage, transform: CGAffineTransform,
                  spatial: simd_double4x4, opacity: CGFloat = 1) throws -> CIImage {
            if camera != nil || !lights.isEmpty || image.needsProjection
                || spatial != SpatialGeometry.affine(transform) {
                let group = try SpatialComposition.projectGroup(image, by: spatial, camera: camera,
                    projectSize: projectSize, opacity: opacity, lights: lights)
                if group.surfaces.count == 1, group.surfaces[0].planes.count == 1 {
                    return try SpatialComposition.composite(group.surfaces[0].planes, over: destination)
                }
                return try SpatialComposition.composite([group], over: destination)
            }
            return image.composited(over:destination,transform:transform,opacity:opacity)
        }

        switch operation {
        case let .partialEffect(settings):
            guard let mask else { return nil }
            let regionBounds = settings.bounds(in: projectSize)
            let preparedRegion = try EffectFrameRasterizer.prepareImage(
                mask, effects: regionEffects, dynamicRange: dynamicRange,
                objectBounds: CGRect(x: regionBounds.minX, y: projectSize.height - regionBounds.maxY,
                                   width: regionBounds.width, height: regionBounds.height),
                effectImages: effectImages, contrastImages: contrastImages, projectSize: projectSize, cache: cache.regionEffects,
                boundaryCornerRadius: boundaryCornerRadius
            )
            let regionTransform = CGAffineTransform(
                translationX: mask.extent.minX - preparedRegion.padding,
                y: mask.extent.minY - preparedRegion.padding
            )
            let inherited = spatialPlacement.map { flip * $0 * SpatialGeometry.affine(placement).inverse * flip.inverse } ?? matrix_identity_double4x4
            if let boundary = preparedRegion.objectBoundary {
                onBoundary(boundary.placedFromImage(by: flip * inherited * SpatialGeometry.affine(regionTransform)))
            }
            let region = try draw(preparedRegion,over:CIImage(color:.clear).cropped(to:bounds),
                transform:regionTransform,spatial:inherited * SpatialGeometry.affine(regionTransform))
            let weightedMask = region.applyingFilter("CIColorMatrix", parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity),
            ])
            let processed = try draw(prepared,over:CIImage(color:.clear).cropped(to:bounds),
                transform:unpad,spatial:SpatialGeometry.affine(unpad))
            return processed.applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputBackgroundImageKey: backdrop,
                kCIInputMaskImageKey: weightedMask,
            ]).cropped(to: backdrop.extent)
        case let .screenCopy(settings):
            let destination = settings.clearsSource
                ? CIImage(color: .clear).cropped(to: backdrop.extent)
                : backdrop
            let imageFlip = CGAffineTransform(a:1,b:0,c:0,d:-1,tx:0,ty:projectSize.height)
            let transform = unpad.concatenating(imageFlip).concatenating(placement).concatenating(imageFlip)
            let spatial = flip * (spatialPlacement ?? SpatialGeometry.affine(placement)) * flip.inverse * SpatialGeometry.affine(unpad)
            if let boundary = prepared.objectBoundary {
                onBoundary(boundary.placedFromImage(by: flip * spatial))
            }
            return try draw(prepared,over:destination,transform:transform,spatial:spatial,opacity:opacity)
        }
    }
}
