import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Metal
import Vision
import WalavideoCore

/// Geometry is extracted from the current coverage. No source object or neighbouring effect is read.
enum ContourMorphKernel {
  private struct Kernels {
    let mask: CIColorKernel
    let coverage: CIColorKernel
    let morph: CIKernel
    let growth: CIColorKernel
    let distance: CIKernel
  }
  private static let kernels: Result<Kernels, Error> = Result {
    guard
      let url = Bundle.main.url(forResource: "walavideoContourMorph.ci", withExtension: "metallib")
    else {
      throw CocoaError(.fileReadNoSuchFile)
    }
    let data = try Data(contentsOf: url)
    return try Kernels(
      mask: CIColorKernel(functionName: "walavideoContourMask", fromMetalLibraryData: data),
      coverage: CIColorKernel(functionName: "walavideoContourCoverage", fromMetalLibraryData: data),
      morph: CIKernel(functionName: "walavideoContourMorph", fromMetalLibraryData: data),
      growth: CIColorKernel(functionName: "walavideoContourGrowth", fromMetalLibraryData: data),
      distance: CIKernel(functionName: "walavideoContourDistanceRanges", fromMetalLibraryData: data)
    )
  }
  private final class Key: NSObject {
    let image: CIImage
    let threshold: Double
    let blur: Double
    let extent: CGRect
    let filled: Bool
    let resolution: Double
    let precision: ContourBoundaryPrecision
    let distanceRequired: Bool
    init(
      _ image: CIImage, _ settings: ContourMorphSettings, extent: CGRect, filled: Bool,
      distanceRequired: Bool
    ) {
      self.image = image
      threshold = settings.threshold
      blur = settings.outlineBlur
      self.extent = extent
      self.filled = filled
      resolution = filled ? settings.extractionResolution : 0
      precision = settings.boundaryPrecision
      self.distanceRequired = distanceRequired
    }
    override var hash: Int {
      var h = Hasher()
      h.combine(ObjectIdentifier(image))
      h.combine(threshold)
      h.combine(blur)
      h.combine(extent.minX)
      h.combine(extent.minY)
      h.combine(extent.width)
      h.combine(extent.height)
      h.combine(filled)
      h.combine(resolution)
      h.combine(precision)
      h.combine(distanceRequired)
      return h.finalize()
    }
    override func isEqual(_ object: Any?) -> Bool {
      guard let k = object as? Key else { return false }
      return image === k.image && threshold == k.threshold && blur == k.blur && extent == k.extent
        && filled == k.filled && resolution == k.resolution && precision == k.precision
        && distanceRequired == k.distanceRequired
    }
  }
  private final class Field: NSObject {
    let mask: CIImage
    let binary: CIImage
    let distance: CIImage
    init(mask: CIImage, binary: CIImage, distance: CIImage) {
      self.mask = mask
      self.binary = binary
      self.distance = distance
    }
  }
  private final class TargetKey: NSObject {
    let shape: ShapeSpec?
    let image: CIImage?
    let values: [Double]
    init(
      shape: ShapeSpec?, image: CIImage?, bounds: CGRect, extent: CGRect,
      transform: CGAffineTransform
    ) {
      self.shape = shape
      self.image = image
      values = [
        bounds.minX, bounds.minY, bounds.width, bounds.height, extent.minX, extent.minY,
        extent.width, extent.height,
        transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty,
      ]
    }
    override var hash: Int {
      var h = Hasher()
      h.combine(shape)
      h.combine(image.map(ObjectIdentifier.init))
      h.combine(values)
      return h.finalize()
    }
    override func isEqual(_ object: Any?) -> Bool {
      guard let key = object as? TargetKey else { return false }
      return shape == key.shape && image === key.image && values == key.values
    }
  }
  private final class Storage: @unchecked Sendable {
    let fields = NSCache<Key, Field>()
    let targets = NSCache<TargetKey, CIImage>()
    let queue: MTLCommandQueue?
    let context: CIContext?
    init() {
      fields.totalCostLimit = 512 * 1024 * 1024
      fields.countLimit = 32
      targets.totalCostLimit = 128 * 1024 * 1024
      queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()
      context = queue.map {
        CIContext(
          mtlCommandQueue: $0,
          options: [
            .workingFormat: CIFormat.RGBAf,
            .workingColorSpace: EffectFrameRasterizer.workingColorSpace, .cacheIntermediates: false,
          ])
      }
    }
  }
  private static let storage = Storage()

  private static func prepare(
    _ image: CIImage, settings: ContourMorphSettings, extent: CGRect,
    filled: Bool, reach: Double, distanceRequired: Bool = true
  ) throws -> Field {
    let key = Key(
      image, settings, extent: extent, filled: filled, distanceRequired: distanceRequired)
    if let field = storage.fields.object(forKey: key) { return field }
    let scale = settings.boundaryPrecision.scale
    let large = extent.applying(CGAffineTransform(scaleX: scale, y: scale))
    let alpha = image.applyingGaussianBlur(sigma: max(0, settings.outlineBlur)).transformed(
      by: CGAffineTransform(scaleX: scale, y: scale))
    guard
      var mask = try kernels.get().mask.apply(
        extent: large, arguments: [alpha, settings.threshold])
    else {
      throw CocoaError(.coderInvalidValue)
    }
    if filled {
      mask = try fillingHoles(
        mask, extent: large, resolution: settings.extractionResolution * scale)
    }
    func distance(_ mask: CIImage, maximum: Double) throws -> CIImage {
      let filter = CIFilter.signedDistanceGradientFromRedMask()
      filter.inputImage = mask
      filter.maximumDistance = Float(maximum)
      guard let result = filter.outputImage else { throw CocoaError(.coderInvalidValue) }
      return result
    }
    let small = CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)
    let fineRange = min(reach, 1000 / scale)
    let fine = distanceRequired ? try distance(mask, maximum: fineRange * scale) : CIImage.empty()
    let coarseScale = min(1, 1000 / reach)
    let coarse: CIImage
    if distanceRequired && reach > fineRange {
      let ratio = coarseScale / scale
      let coarseMask = mask.applyingFilter(
        "CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 0.5 / ratio]
      )
      .transformed(by: CGAffineTransform(scaleX: ratio, y: ratio))
      coarse = try distance(coarseMask, maximum: min(1000, reach * coarseScale))
    } else {
      coarse = CIImage.empty()
    }
    let fieldDistance: CIImage
    if distanceRequired {
      guard
        let combined = try kernels.get().distance.apply(
          extent: extent.insetBy(dx: -17, dy: -17),
          roiCallback: { index, rect in
            rect.applying(
              CGAffineTransform(
                scaleX: index == 0 ? scale : coarseScale, y: index == 0 ? scale : coarseScale))
          },
          arguments: [
            fine, coarse, scale, coarseScale, fineRange, reach, Int32(reach > fineRange ? 1 : 0),
          ])
      else { throw CocoaError(.coderInvalidValue) }
      fieldDistance = combined
    } else {
      fieldDistance = CIImage.empty()
    }
    // The distance input is opaque red; coverage consumed downstream must use alpha.
    let binary = mask.applyingFilter(
      "CIColorMatrix",
      parameters: [
        "inputAVector": CIVector(x: 1, y: 0, z: 0, w: 0)
      ]
    ).transformed(by: small).cropped(to: extent)
    let coverage: CIImage
    if filled {
      coverage = binary
    } else {
      guard
        let image = try kernels.get().coverage.apply(
          extent: large, arguments: [alpha, settings.threshold])
      else { throw CocoaError(.coderInvalidValue) }
      coverage = image.transformed(by: small).cropped(to: extent)
    }
    let field = Field(
      mask: coverage, binary: binary,
      distance: distanceRequired
        ? try materializeEncoded(fieldDistance, extent: extent.insetBy(dx: -17, dy: -17))
        : CIImage.empty())
    storage.fields.setObject(
      field, forKey: key,
      cost: Int(ceil(extent.width + 34) * ceil(extent.height + 34)) * (distanceRequired ? 16 : 8))
    return field
  }

  /// Retain the completed numerical field on the GPU, rather than caching its lazy recipe.
  static func materializeEncoded(_ image: CIImage, extent: CGRect) throws -> CIImage {
    let rect = extent.integral
    guard let queue = storage.queue, let context = storage.context else {
      throw CocoaError(.coderInvalidValue)
    }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba32Float, width: Int(rect.width), height: Int(rect.height), mipmapped: false)
    descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
    descriptor.storageMode = .private
    guard let texture = queue.device.makeTexture(descriptor: descriptor) else {
      throw CocoaError(.coderInvalidValue)
    }
    let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
    destination.colorSpace = nil
    destination.isClamped = false
    destination.isDithered = false
    destination.alphaMode = .none
    let task = try context.startTask(toRender: image, from: rect, to: destination, at: .zero)
    _ = try task.waitUntilCompleted()
    guard let result = CIImage(mtlTexture: texture, options: [.colorSpace: NSNull()]) else {
      throw CocoaError(.coderInvalidValue)
    }
    return result
  }

  private static func fillingHoles(_ mask: CIImage, extent: CGRect, resolution: Double) throws
    -> CIImage
  {
    let context = EffectFrameRasterizer.context(for: .sdr)
    let analysis = extent.insetBy(dx: -1, dy: -1)
    guard
      let bitmap = context.createCGImage(
        mask, from: analysis, format: .RGBA8,
        colorSpace: CGColorSpaceCreateDeviceRGB())
    else { throw CocoaError(.coderInvalidValue) }
    let request = VNDetectContoursRequest()
    request.detectsDarkOnLight = false
    request.contrastAdjustment = 1
    guard let dimension = Int(exactly: max(64, resolution.rounded())) else {
      throw CocoaError(.coderInvalidValue)
    }
    request.maximumImageDimension = dimension
    try VNImageRequestHandler(cgImage: bitmap).perform([request])
    guard let observation = request.results?.first,
      let canvas = EffectFrameRasterizer.makeContext(
        width: bitmap.width, height: bitmap.height,
        colorSpace: EffectFrameRasterizer.workingColorSpace)
    else { throw CocoaError(.coderInvalidValue) }
    canvas.clear(CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height))
    canvas.setFillColor(CGColor(gray: 1, alpha: 1))
    canvas.scaleBy(x: CGFloat(bitmap.width), y: CGFloat(bitmap.height))
    for contour in observation.topLevelContours {
      canvas.addPath(contour.normalizedPath)
      canvas.fillPath()
    }
    guard let result = canvas.makeImage() else { throw CocoaError(.coderInvalidValue) }
    return CIImage(cgImage: result).transformed(
      by: CGAffineTransform(translationX: analysis.minX, y: analysis.minY)
    ).cropped(to: extent)
  }

  static func apply(
    _ settings: ContourMorphSettings, to frame: inout EffectFrame, targetImage: CIImage?,
    projectSize: CGSize, externalImages: [EffectImageSlot: CIImage] = [:],
    valueRange: ClosedRange<Double>? = nil
  ) throws {
    guard settings.amount != 0 || externalImages[.progress] != nil else { return }
    if settings.targetKind != .shape && settings.reference == nil { return }
    if settings.targetKind != .shape && targetImage == nil { throw CocoaError(.fileReadUnknown) }
    let bounds = frame.geometry.boundaryRect
    let extent = frame.extent
    let targetBounds =
      settings.targetKind == .shape
      ? settings.targetRect(in: bounds, projectSize: projectSize)
      : (targetImage?.extent ?? .zero).offsetBy(dx: bounds.minX, dy: bounds.minY)
    let transform = settings.targetTransform(
      source: bounds, target: targetBounds, yAxisPointsDown: false
    )
    .concatenating(frame.geometry.boundaryTransform)
    let key = TargetKey(
      shape: settings.targetKind == .shape ? settings.shape : nil, image: targetImage,
      bounds: targetBounds, extent: extent, transform: transform)
    let target: CIImage
    if let stored = storage.targets.object(forKey: key) {
      target = stored
    } else if transform.a * transform.d - transform.b * transform.c == 0 {
      target = CIImage(color: .clear).cropped(to: extent)
      storage.targets.setObject(
        target, forKey: key, cost: Int(ceil(extent.width) * ceil(extent.height)) * 8)
    } else {
      let raw: CIImage
      if settings.targetKind == .shape {
        guard
          let mask = ShapePathBuilder.mask(
            for: settings.shape, in: targetBounds, transform: .identity,
            extent: extent.applying(transform.inverted()).integral,
            colorSpace: EffectFrameRasterizer.workingColorSpace)
        else { throw CocoaError(.coderInvalidValue) }
        raw = mask
      } else {
        guard let targetImage else { throw CocoaError(.fileReadUnknown) }
        raw = targetImage.transformed(
          by: CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
      }
      target = raw.transformed(by: transform).composited(
        over: CIImage(color: .clear).cropped(to: extent)
      ).cropped(to: extent)
        .insertingIntermediate(cache: true)
      storage.targets.setObject(
        target, forKey: key, cost: Int(ceil(extent.width) * ceil(extent.height)) * 8)
    }
    let reach = max(1, hypot(extent.width, extent.height))
    let coverage = frame.currentAlphaMask
    let filled = settings.holes != .target
    let original = try prepare(
      coverage, settings: settings, extent: extent, filled: false, reach: reach)
    let source =
      filled
      ? try prepare(
        coverage, settings: settings, extent: extent, filled: true, reach: reach,
        distanceRequired: settings.method == .distanceField) : original
    let destination = try prepare(
      target, settings: settings, extent: extent, filled: filled, reach: reach,
      distanceRequired: settings.method == .distanceField)
    let sourceHoles: CIImage
    if settings.holes == .source {
      sourceHoles = source.mask.applyingFilter(
        "CISourceOutCompositing", parameters: [kCIInputBackgroundImageKey: original.mask])
    } else {
      sourceHoles = CIImage(color: .clear).cropped(to: extent)
    }
    let amountField = try ContourAmountField.make(
      settings, inputs: externalImages, bounds: bounds, extent: extent,
      transform: frame.geometry.boundaryTransform)
    let geometry: ContourGeometry.Result?
    if settings.method == .correspondence {
      let originalTarget =
        filled
        ? try prepare(
          target, settings: settings, extent: extent, filled: false, reach: reach,
          distanceRequired: false) : destination
      let from = try ContourGeometry.extract(original.binary, extent: extent, settings: settings)
      let to = try ContourGeometry.extract(
        originalTarget.binary, extent: extent, settings: settings)
      var canvasSettings = settings
      let convergence = CGPoint(
        x: bounds.midX + settings.convergenceX, y: bounds.midY - settings.convergenceY
      )
      .applying(frame.geometry.boundaryTransform)
      canvasSettings.convergenceX = convergence.x - bounds.midX
      canvasSettings.convergenceY = bounds.midY - convergence.y
      func point(_ p: CGPoint) -> CGPoint {
        CGPoint(x: bounds.minX + p.x, y: bounds.maxY - p.y).applying(
          frame.geometry.boundaryTransform)
      }
      for i in canvasSettings.pointPairs.indices {
        canvasSettings.pointPairs[i].source = point(settings.pointPairs[i].source)
        canvasSettings.pointPairs[i].target = point(settings.pointPairs[i].target)
      }
      for i in canvasSettings.fixedPoints.indices {
        canvasSettings.fixedPoints[i].point = point(settings.fixedPoints[i].point)
      }
      let sample =
        externalImages[.amount] != nil || externalImages[.progress] != nil
        ? try ContourAmountField.sample(amountField, extent: extent, spacing: settings.gridSpacing)
        : nil
      geometry = try ContourGeometry.interpolate(
        source: from, target: to, settings: canvasSettings, extent: extent, bounds: bounds,
        amountAtPoint: sample)
    } else {
      geometry = nil
    }
    let empty = CIImage(color: .clear).cropped(to: extent)
    let kernel = try kernels.get().morph
    frame.geometry.apply(
      .contourMorph(settings), projectSize: projectSize, externalImageBounds: targetImage?.extent,
      valueRange: valueRange)
    let targetCoverage =
      settings.method == .distanceField
      || (settings.allowsTopologyChanges && settings.pointPairs.isEmpty && settings.smoothness == 0
        && settings.areaPreservation == 0 && settings.minimumRegion == 0)
    func morph(_ image: CIImage, coverageOnly: Bool = false) throws -> CIImage {
      guard
        let output = kernel.apply(
          extent: extent,
          roiCallback: { index, _ in
            switch index {
            case 1: return source.distance.extent
            case 2: return destination.distance.extent
            case 3: return original.distance.extent
            case 7: return geometry?.inverseMap.extent ?? empty.extent
            default: return extent
            }
          },
          arguments: [
            image, source.distance, destination.distance, original.distance, destination.mask,
            sourceHoles, geometry?.mask ?? empty, geometry?.inverseMap ?? empty, amountField,
            settings.amount / 100, reach, 0.5 / settings.boundaryPrecision.scale,
            Int32(settings.deformsPattern ? 1 : 0), Int32(settings.holes == .source ? 1 : 0),
            Int32(settings.method == .correspondence ? 1 : 0),
            Int32(
              settings.interpolation == .nearest ? 0 : settings.interpolation == .linear ? 1 : 2),
            Int32(coverageOnly ? 1 : 0), Int32(targetCoverage ? 1 : 0), geometry?.inverseRange ?? 1,
            CIVector(
              x: geometry?.inverseMap.extent.width ?? 1, y: geometry?.inverseMap.extent.height ?? 1),
            CIVector(cgRect: extent),
          ])
      else { throw CocoaError(.coderInvalidValue) }
      return output
    }
    let useTarget = settings.expansion == .targetImage && settings.targetKind != .shape
    let expanded: CIImage?
    let region: CIImage?
    if useTarget {
      let coverage = try morph(coverage, coverageOnly: true)
      let growth = try kernels.get().growth
      guard
        let mask = growth.apply(
          extent: extent, arguments: [coverage, original.binary, amountField, Int32(0)]),
        let paint = growth.apply(
          extent: extent, arguments: [coverage, original.binary, amountField, Int32(1)])
      else { throw CocoaError(.coderInvalidValue) }
      region = mask
      expanded = paint
    } else {
      expanded = nil
      region = nil
    }
    for index in frame.drawings.indices {
      try frame.drawings[index].mapImages { image in
        let output = try morph(image)
        return region.map {
          output.applyingFilter(
            "CISourceOutCompositing", parameters: [kCIInputBackgroundImageKey: $0])
        } ?? output
      }
      frame.drawings[index].bounds = frame.geometry.drawingBounds
    }
    if let expanded {
      let paint = target.applyingFilter(
        "CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: expanded])
      frame.drawings.append(
        EffectDrawing(image: paint, alphaMask: paint, bounds: frame.geometry.drawingBounds))
    }
  }
}
