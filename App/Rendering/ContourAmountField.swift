import CoreImage
import Foundation
import WalavideoCore

/// Scalar maps use sRGB code values; colour drawings remain in the working colour space.
enum ContourAmountField {
  private static let kernel: Result<CIKernel, Error> = Result {
    guard
      let url = Bundle.main.url(forResource: "walavideoContourMorph.ci", withExtension: "metallib")
    else {
      throw CocoaError(.fileReadNoSuchFile)
    }
    return try CIKernel(
      functionName: "walavideoContourAmount", fromMetalLibraryData: Data(contentsOf: url))
  }
  static func make(
    _ settings: ContourMorphSettings, inputs: [EffectImageSlot: CIImage],
    bounds: CGRect, extent: CGRect, transform: CGAffineTransform = .identity
  ) throws -> CIImage {
    func map(_ slot: EffectImageSlot, source: EffectImageSource) throws -> CIImage {
      guard var image = inputs[slot] else { return CIImage(color: .white).cropped(to: extent) }
      if case .image = source {
        let size = image.extent
        guard !size.isEmpty, size.width > 0, size.height > 0, !size.isInfinite else {
          return CIImage(color: .white).cropped(to: extent)
        }
        image = image.transformed(
          by: CGAffineTransform(translationX: -size.minX, y: -size.minY)
            .concatenating(
              CGAffineTransform(scaleX: bounds.width / size.width, y: bounds.height / size.height)
            )
            .concatenating(CGAffineTransform(translationX: bounds.minX, y: bounds.minY)))
      } else {
        image = image.transformed(by: CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
      }
      guard let space = CGColorSpace(name: CGColorSpace.sRGB),
        let numerical = image.transformed(by: transform).matchedFromWorkingSpace(to: space)
      else {
        throw CocoaError(.coderInvalidValue)
      }
      return numerical.composited(over: CIImage(color: .clear).cropped(to: extent)).cropped(
        to: extent)
    }
    let curve = NumericalMapImage.table(
      for: settings.distribution, intervals: 4096)
    let progress =
      inputs[.progress]
      ?? CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
    let amount = try map(.amount, source: settings.amountMap)
    let time = try map(.time, source: settings.timeMap)
    guard
      let result = try kernel.get().apply(
        extent: extent,
        roiCallback: { index, rect in index < 2 ? rect : index == 2 ? curve.extent : progress.extent
        },
        arguments: [
          amount, time, curve, progress, settings.amount / 100, settings.amountMapStrength / 100,
          Int32(inputs[.amount] == nil ? 0 : 1), Int32(settings.invertsAmountMap ? 1 : 0),
          Int32(inputs[.progress] == nil ? 0 : 1), Double(progress.extent.width),
        ])
    else { throw CocoaError(.coderInvalidValue) }
    return result
  }

  /// Only correspondence needs CPU vertex values. Distance interpolation stays on the GPU.
  static func sample(_ image: CIImage, extent: CGRect, spacing: Double) throws -> (CGPoint) ->
    Double
  {
    guard !extent.isEmpty, extent.width > 0, extent.height > 0 else { return { _ in 0 } }
    let width = max(2, Int(ceil(extent.width / max(1, spacing))) + 1)
    let height = max(2, Int(ceil(extent.height / max(1, spacing))) + 1)
    let scaled = image.transformed(
      by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
        .concatenating(
          CGAffineTransform(
            scaleX: Double(width - 1) / extent.width, y: Double(height - 1) / extent.height)
        )
        .concatenating(CGAffineTransform(translationX: 0.5, y: 0.5)))
    var pixels = [Float](repeating: 0, count: width * height * 4)
    EffectFrameRasterizer.context(for: .sdr).render(
      scaled, toBitmap: &pixels, rowBytes: width * 16,
      bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBAf, colorSpace: nil)
    let values = pixels
    return { p in
      let x = min(max((p.x - extent.minX) / extent.width * Double(width - 1), 0), Double(width - 1))
      let y = min(
        max((p.y - extent.minY) / extent.height * Double(height - 1), 0), Double(height - 1))
      let ix = min(Int(x), width - 2)
      let iy = min(Int(y), height - 2)
      func value(_ x: Int, _ y: Int) -> Double {
        Double(values[((height - 1 - y) * width + x) * 4])
      }
      let a = value(ix, iy) * (1 - (x - Double(ix))) + value(ix + 1, iy) * (x - Double(ix))
      let b = value(ix, iy + 1) * (1 - (x - Double(ix))) + value(ix + 1, iy + 1) * (x - Double(ix))
      return a * (1 - (y - Double(iy))) + b * (y - Double(iy))
    }
  }
}
