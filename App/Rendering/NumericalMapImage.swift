import CoreImage
import Foundation
import WalavideoCore

/// Shared decoding for numerical images from files and rendered references.
enum NumericalMapImage {
  private final class TableKey: NSObject {
    let curve: MotionCurve
    let intervals: Int

    init(curve: MotionCurve, intervals: Int) {
      self.curve = curve
      self.intervals = intervals
    }

    override var hash: Int {
      var hasher = Hasher()
      hasher.combine(curve)
      hasher.combine(intervals)
      return hasher.finalize()
    }

    override func isEqual(_ object: Any?) -> Bool {
      guard let key = object as? TableKey else { return false }
      return curve == key.curve && intervals == key.intervals
    }
  }

  private final class Tables: @unchecked Sendable {
    let images = NSCache<TableKey, CIImage>()
    init() { images.totalCostLimit = 4 * 1024 * 1024 }
  }

  private static let tables = Tables()

  static func table(for curve: MotionCurve, intervals: Int) -> CIImage {
    let key = TableKey(curve: curve, intervals: intervals)
    if let image = tables.images.object(forKey: key) { return image }
    let values = curve.sampledValues(intervals: intervals)
    var pixels = [Float](repeating: 0, count: values.count * 4)
    for index in values.indices {
      pixels[index * 4] = Float(values[index])
      pixels[index * 4 + 3] = 1
    }
    let bytesPerRow = pixels.count * MemoryLayout<Float>.size
    let image = CIImage(
      bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: bytesPerRow,
      size: CGSize(width: values.count, height: 1), format: .RGBAf, colorSpace: nil)
    tables.images.setObject(image, forKey: key, cost: bytesPerRow)
    return image
  }

  private static let kernel: Result<CIColorKernel, Error> = Result {
    guard
      let url = Bundle.main.url(
        forResource: "walavideoNumericalMap.ci", withExtension: "metallib")
    else { throw CocoaError(.fileReadNoSuchFile) }
    return try CIColorKernel(
      functionName: "walavideoNumericalMapRange", fromMetalLibraryData: Data(contentsOf: url))
  }
  static func prepare(_ image: CIImage) throws -> CIImage {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let result = image.matchedFromWorkingSpace(to: space),
      let output = try kernel.get().apply(extent: result.extent, arguments: [result])
    else { throw CocoaError(.coderInvalidValue) }
    return output
  }
  static func placed(
    _ image: CIImage, source: EffectImageSource, geometry: VideoEffectGeometry, extent: CGRect
  ) throws -> CIImage {
    let bounds = geometry.boundaryRect
    let transform: CGAffineTransform
    if case .image = source {
      let rect = image.extent
      guard !rect.isEmpty, rect.width > 0, rect.height > 0, !rect.isInfinite else {
        return CIImage.empty()
      }
      transform = CGAffineTransform(translationX: -rect.minX, y: -rect.minY)
        .concatenating(
          CGAffineTransform(scaleX: bounds.width / rect.width, y: bounds.height / rect.height)
        )
        .concatenating(CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
    } else {
      transform = CGAffineTransform(translationX: bounds.minX, y: bounds.minY)
    }
    return try prepare(image).transformed(by: transform.concatenating(geometry.boundaryTransform))
      .cropped(to: extent)
  }
}

/// A local direction field changes the sampling axis, retaining all drawing channels and blend modes.
enum VectorMapBlurKernel {
  private static let kernel: Result<CIKernel, Error> = Result {
    guard
      let url = Bundle.main.url(
        forResource: "walavideoNumericalMap.ci", withExtension: "metallib")
    else { throw CocoaError(.fileReadNoSuchFile) }
    return try CIKernel(
      functionName: "walavideoVectorMapBlur", fromMetalLibraryData: Data(contentsOf: url))
  }
  static func apply(
    to frame: inout EffectFrame, direction: CIImage, radius: Double, angle: Double,
    fixesBounds: Bool = false
  ) throws {
    let extent = frame.extent
    for i in frame.drawings.indices {
      let bounds = frame.drawings[i].bounds
      try frame.drawings[i].mapImages { image in
        guard
          let output = try kernel.get().apply(
            extent: extent,
            roiCallback: { i, r in i == 0 ? r.insetBy(dx: -radius - 1, dy: -radius - 1) : r },
            arguments: [image, direction, radius, -angle * .pi / 180])
        else { throw CocoaError(.coderInvalidValue) }
        return output.cropped(to: fixesBounds ? bounds : extent)
      }
      if !fixesBounds { frame.drawings[i].bounds = bounds.insetBy(dx: -radius, dy: -radius) }
    }
  }
}
