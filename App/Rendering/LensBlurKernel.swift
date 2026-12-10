import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import WalavideoCore

/// Shared geometric input. Colour, source kinds and effect identities do not enter the sampler.
enum BlurOriginField {
  static func make(
    _ origin: BlurOrigin, geometry: VideoEffectGeometry, extent: CGRect,
    input: CIImage?, projectSize: CGSize
  ) throws -> (image: CIImage, bounds: CGRect) {
    let kernels = try LensBlurKernel.kernels.get()
    let bounds = geometry.boundaryRect
    let transform = geometry.boundaryTransform
    if origin.kind == .point {
      let point = origin.point(in: bounds, transform: transform)
      guard
        let image = kernels.point.apply(
          extent: extent, roiCallback: { _, r in r },
          arguments: [CIVector(cgPoint: point)])
      else { throw CocoaError(.coderInvalidValue) }
      return (image, CGRect(origin: point, size: .zero))
    }
    if origin.kind == .line {
      var matrix = origin.pathTransform(
        in: bounds, transform: transform,
        projectSize: projectSize, yAxisPointsDown: false)
      let path = origin.shape.pathGeometry.copy(using: &matrix) ?? origin.shape.pathGeometry
      let lines = segments(path)
      guard !lines.isEmpty else { throw CocoaError(.coderInvalidValue) }
      let data = lines.flatMap { [Float($0.0.x), Float($0.0.y), Float($0.1.x), Float($0.1.y)] }
      let table = CIImage(
        bitmapData: data.withUnsafeBytes { Data($0) }, bytesPerRow: data.count * 4,
        size: CGSize(width: lines.count, height: 1), format: .RGBAf, colorSpace: nil)
      guard
        let image = kernels.line.apply(
          extent: extent, roiCallback: { _, _ in table.extent },
          arguments: [table, Int32(lines.count)])
      else { throw CocoaError(.coderInvalidValue) }
      return (image, path.boundingBoxOfPath)
    }
    let mask: CIImage
    let sourceBounds: CGRect
    if origin.source.kind == .none {
      let size = ObjectPlacement.shapeSize(origin.shape, projectSize: projectSize)
      let rect = CGRect(
        x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width,
        height: size.height)
      guard
        let image = ShapePathBuilder.mask(
          for: origin.shape, in: rect,
          transform: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: rect.minY + rect.maxY)
            .concatenating(transform),
          extent: extent, colorSpace: EffectFrameRasterizer.workingColorSpace)
      else { throw CocoaError(.coderInvalidValue) }
      mask = image
      sourceBounds = rect.applying(transform)
    } else {
      guard var image = input else { throw CocoaError(.fileReadUnknown) }
      if case .image = origin.source {
        let r = image.extent
        guard !r.isEmpty, r.width > 0, r.height > 0, !r.isInfinite else {
          throw CocoaError(.fileReadUnknown)
        }
        image = image.transformed(
          by: CGAffineTransform(translationX: -r.minX, y: -r.minY)
            .concatenating(
              CGAffineTransform(scaleX: bounds.width / r.width, y: bounds.height / r.height)
            )
            .concatenating(CGAffineTransform(translationX: bounds.minX, y: bounds.minY)))
        mask = image.transformed(by: transform)
      } else {
        mask = image.transformed(by: origin.referenceTransform(in: geometry))
      }
      sourceBounds = mask.extent
    }
    let analysis = extent.union(sourceBounds).insetBy(dx: -2, dy: -2)
    let alpha = mask.composited(over: CIImage(color: .clear).cropped(to: analysis)).cropped(
      to: analysis
    )
    .applyingFilter(
      "CIColorMatrix",
      parameters: [
        "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
        "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
      ]).cropped(to: analysis)
    let reach = max(1, hypot(analysis.width, analysis.height))
    func distance(_ image: CIImage, _ maximum: Double) throws -> CIImage {
      let f = CIFilter.signedDistanceGradientFromRedMask()
      f.inputImage = image
      f.maximumDistance = Float(maximum)
      guard let output = f.outputImage else { throw CocoaError(.coderInvalidValue) }
      return output
    }
    let fine = try distance(alpha, min(reach, 1000))
    let scale = min(1, 1000 / reach)
    let coarse =
      scale < 1
      ? try distance(
        alpha.transformed(by: CGAffineTransform(scaleX: scale, y: scale)), reach * scale) : fine
    guard
      let image = kernels.area.apply(
        extent: extent,
        roiCallback: { index, r in
          (index == 0 ? r : r.applying(CGAffineTransform(scaleX: scale, y: scale))).insetBy(
            dx: -2, dy: -2)
        }, arguments: [fine, coarse, reach, scale])
    else { throw CocoaError(.coderInvalidValue) }
    return (image, sourceBounds)
  }

  /// Adaptive de Casteljau subdivision bounds the geometric error to a quarter pixel.
  static func segments(_ path: CGPath) -> [(CGPoint, CGPoint)] {
    var result: [(CGPoint, CGPoint)] = []
    var current = CGPoint.zero
    var start = CGPoint.zero
    func midpoint(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
      CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
    }
    func flatten(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint, _ depth: Int = 0) {
      func deviation(_ p: CGPoint) -> Double {
        let dx = d.x - a.x
        let dy = d.y - a.y
        let n = hypot(dx, dy)
        return n > 0
          ? abs(dy * p.x - dx * p.y + d.x * a.y - d.y * a.x) / n : hypot(p.x - a.x, p.y - a.y)
      }
      // Flatness alone would lose collinear curves that reverse beyond their end points.
      let polygon =
        hypot(b.x - a.x, b.y - a.y) + hypot(c.x - b.x, c.y - b.y) + hypot(d.x - c.x, d.y - c.y)
      if depth == 20
        || (max(deviation(b), deviation(c)) <= 0.25
          && polygon - hypot(d.x - a.x, d.y - a.y) <= 0.25)
      {
        result.append((a, d))
        return
      }
      let ab = midpoint(a, b)
      let bc = midpoint(b, c)
      let cd = midpoint(c, d)
      let abc = midpoint(ab, bc)
      let bcd = midpoint(bc, cd)
      let m = midpoint(abc, bcd)
      flatten(a, ab, abc, m, depth + 1)
      flatten(m, bcd, cd, d, depth + 1)
    }
    path.applyWithBlock { pointer in
      let e = pointer.pointee
      switch e.type {
      case .moveToPoint:
        current = e.points[0]
        start = current
      case .addLineToPoint:
        result.append((current, e.points[0]))
        current = e.points[0]
      case .addQuadCurveToPoint:
        let b = CGPoint(
          x: current.x + (e.points[0].x - current.x) * 2 / 3,
          y: current.y + (e.points[0].y - current.y) * 2 / 3)
        let c = CGPoint(
          x: e.points[1].x + (e.points[0].x - e.points[1].x) * 2 / 3,
          y: e.points[1].y + (e.points[0].y - e.points[1].y) * 2 / 3)
        flatten(current, b, c, e.points[1])
        current = e.points[1]
      case .addCurveToPoint:
        flatten(current, e.points[0], e.points[1], e.points[2])
        current = e.points[2]
      case .closeSubpath:
        result.append((current, start))
        current = start
      @unknown default: break
      }
    }
    return result
  }
}

enum LensBlurKernel {
  struct Kernels: Sendable {
    let point: CIKernel
    let line: CIKernel
    let area: CIKernel
    let blur: CIKernel
  }
  static let kernels: Result<Kernels, Error> = Result {
    guard let url = Bundle.main.url(forResource: "walavideoLensBlur.ci", withExtension: "metallib")
    else { throw CocoaError(.fileReadNoSuchFile) }
    let data = try Data(contentsOf: url)
    return try Kernels(
      point: CIKernel(functionName: "walavideoBlurPoint", fromMetalLibraryData: data),
      line: CIKernel(functionName: "walavideoBlurLine", fromMetalLibraryData: data),
      area: CIKernel(functionName: "walavideoBlurArea", fromMetalLibraryData: data),
      blur: CIKernel(functionName: "walavideoLensBlur", fromMetalLibraryData: data))
  }
  private static let aperture: CIImage = {
    var pixels: [Float] = []
    for sample in BlurSampling.samples {
      pixels += [Float(sample.x), Float(sample.y), Float(sample.z), 1]
    }
    return CIImage(
      bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: pixels.count * 4,
      size: CGSize(width: 64, height: 1), format: .RGBAf, colorSpace: nil)
  }()

  /// Uses an already resolved distance field; its blue channel is distance in the field's units.
  static func applyResolvedDistance(
    to image: CIImage, field: CIImage, radius: Double, start: Double, span: Double, curve: MotionCurve, extent: CGRect
  ) throws -> CIImage {
    guard radius.isFinite else { throw CocoaError(.coderInvalidValue) }
    guard radius > 0 else { return image }
    guard start.isFinite, span.isFinite, span > 0 else { throw CocoaError(.coderInvalidValue) }
    let table = NumericalMapImage.table(for: curve, intervals: 1024)
    let padding = ceil(radius) + 1
    guard let result = try kernels.get().blur.apply(extent: extent, roiCallback: { index, rect in
      switch index {
      case 0: return rect.insetBy(dx: -padding, dy: -padding)
      case 2: return table.extent
      case 3: return aperture.extent
      default: return rect
      }
    }, arguments: [image, field, table, aperture, CIImage.empty(), radius, 0.0,
                   Int32(0), Int32(0), CIVector(x: 1, y: 0), Int32(2), span, start, Int32(0)])
    else { throw CocoaError(.coderInvalidValue) }
    return result
  }

  static func apply(
    _ sampling: BlurSampling, to frame: inout EffectFrame, originInput: CIImage? = nil,
    directionInput: CIImage? = nil,
    projectSize: CGSize = .zero
  ) throws {
    guard !sampling.isIdentity else { return }
    let extent = frame.extent
    let origin =
      sampling.needsOrigin
      ? try BlurOriginField.make(
        sampling.origin, geometry: frame.geometry, extent: extent, input: originInput,
        projectSize: projectSize)
      : (image: CIImage.empty(), bounds: CGRect.zero)
    let padding = sampling.padding(in: frame.drawingBounds, originBounds: origin.bounds)
    guard padding.isFinite else { throw CocoaError(.coderInvalidValue) }
    let curve = sampling.distribution == .distance
      ? NumericalMapImage.table(for: sampling.curve, intervals: 1024)
      : CIImage.empty()
    let directions = try directionInput.map {
      try NumericalMapImage.placed(
        $0, source: sampling.directionMap, geometry: frame.geometry, extent: extent)
    }
    let directionImage = directions ?? CIImage(color: .clear).cropped(to: extent)
    let angle = -sampling.angleDegrees * .pi / 180
    let kernel = try kernels.get().blur
    for i in frame.drawings.indices {
      let bounds = frame.drawings[i].bounds
      try frame.drawings[i].mapImages { image in
        let source = sampling.extendsEdges ? image.clamped(to: bounds) : image
        guard
          let output = kernel.apply(
            extent: extent,
            roiCallback: { index, r in
              switch index {
              case 0:
                if sampling.flow == .radial && sampling.flowUnit == .percentage {
                  let q = origin.bounds
                  let a = max(0, sampling.flowAmount) / 100
                  let x =
                    max(abs(r.minX - q.maxX), abs(r.maxX - q.minX)) * a + max(0, sampling.radius)
                    + 1
                  let y =
                    max(abs(r.minY - q.maxY), abs(r.maxY - q.minY)) * a + max(0, sampling.radius)
                    + 1
                  return r.insetBy(dx: -x, dy: -y)
                }
                return r.insetBy(dx: -padding, dy: -padding)
              case 2: return curve.extent
              case 3: return aperture.extent
              default: return r
              }
            },
            arguments: [
              source, origin.image, curve, aperture, directionImage, max(0, sampling.radius),
              max(0, sampling.flowAmount),
              Int32(sampling.flow == .none ? 0 : sampling.flow == .directional ? 1 : 2),
              Int32(sampling.flowUnit == .percentage ? 1 : 0),
              CIVector(x: cos(angle), y: sin(angle)),
              Int32(sampling.distribution == .distance ? 1 : 0), sampling.distance, 0.0,
              Int32(directions == nil ? 0 : 1),
            ])
        else { throw CocoaError(.coderInvalidValue) }
        return output.cropped(to: sampling.fixesDrawingBounds ? bounds : extent)
      }
      if !sampling.fixesDrawingBounds {
        frame.drawings[i].bounds = bounds.insetBy(dx: -padding, dy: -padding)
      }
    }
    if !sampling.fixesDrawingBounds {
      frame.geometry.expandDrawingBounds(by: padding)
    }
  }
}
