import CoreGraphics
import Foundation

public enum BlurOriginKind: String, Codable, CaseIterable, Sendable {
  case point, line, area
  public var displayName: String {
    switch self {
    case .point: WStrings.blurOriginPoint
    case .line: WStrings.blurOriginLine
    case .area: WStrings.blurOriginArea
    }
  }
}

/// Geometry only. The common compositor supplies referenced alpha images in local coordinates.
public struct BlurOrigin: Codable, Sendable, Equatable, Hashable {
  public var kind: BlurOriginKind = .point
  public var centerX: Double = 50
  public var centerY: Double = 50
  public var centerUnit: RadialBlurCenterUnit = .percentage
  public var shape = ShapeSpec(kind: .ellipse)
  public var source: EffectImageSource = .none
  public init() {}
  public var imageSource: EffectImageSource { kind == .area ? source : .none }
  public func point(
    in bounds: CGRect, transform: CGAffineTransform = .identity,
    yAxisPointsDown: Bool = false
  ) -> CGPoint {
    let x = centerUnit == .percentage ? (centerX / 100 - 0.5) * bounds.width : centerX
    let y = centerUnit == .percentage ? (centerY / 100 - 0.5) * bounds.height : centerY
    return CGPoint(x: bounds.midX + x, y: bounds.midY + (yAxisPointsDown ? y : -y)).applying(
      transform)
  }
  /// Path coordinates are local to the incoming boundary; area paths share shape normalization.
  public func pathTransform(
    in bounds: CGRect, transform: CGAffineTransform = .identity,
    projectSize: CGSize, yAxisPointsDown: Bool
  ) -> CGAffineTransform {
    let offset: CGPoint
    if kind == .line {
      offset = bounds.origin
    } else {
      let size = ObjectPlacement.shapeSize(shape, projectSize: projectSize)
      let box = shape.geometryBox
      offset = CGPoint(
        x: bounds.midX - size.width / 2 - (box.isNull ? 0 : box.minX),
        y: bounds.midY - size.height / 2 - (box.isNull ? 0 : box.minY))
    }
    let local = CGAffineTransform(translationX: offset.x, y: offset.y)
    let orientation =
      yAxisPointsDown
      ? CGAffineTransform.identity
      : CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bounds.minY + bounds.maxY)
    return local.concatenating(orientation).concatenating(transform)
  }
  /// A resolved space or layer reference is local to the source, so its origin is the source's
  /// local origin, not the current boundary's, which earlier effects may have moved.
  public func referenceTransform(in geometry: VideoEffectGeometry) -> CGAffineTransform {
    CGAffineTransform(translationX: geometry.sourceOrigin.x, y: geometry.sourceOrigin.y)
      .concatenating(geometry.boundaryTransform)
  }
  public func bounds(
    in bounds: CGRect, transform: CGAffineTransform, referenceTransform: CGAffineTransform,
    projectSize: CGSize, imageBounds: CGRect?, yAxisPointsDown: Bool
  ) -> CGRect {
    if kind == .point {
      return CGRect(
        origin: point(in: bounds, transform: transform, yAxisPointsDown: yAxisPointsDown),
        size: .zero)
    }
    if kind == .line {
      var t = pathTransform(
        in: bounds, transform: transform, projectSize: projectSize,
        yAxisPointsDown: yAxisPointsDown)
      return shape.pathGeometry.copy(using: &t)?.boundingBoxOfPath ?? .null
    }
    if source.kind != .none && source.kind != .image {
      return (imageBounds ?? CGRect(origin: .zero, size: projectSize)).applying(referenceTransform)
    }
    if source.kind == .image { return bounds.applying(transform) }
    let size = ObjectPlacement.shapeSize(shape, projectSize: projectSize)
    return CGRect(
      x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width,
      height: size.height
    ).applying(transform)
  }
  public var usesShape: Bool { kind == .line || (kind == .area && source.kind == .none) }
}

public enum LensBlurFlow: String, Codable, CaseIterable, Sendable {
  case none, directional, radial
  public var displayName: String {
    switch self {
    case .none: WStrings.none
    case .directional: WStrings.lensBlurDirectional
    case .radial: WStrings.lensBlurRadial
    }
  }
}
public enum LensBlurDistribution: String, Codable, CaseIterable, Sendable {
  case uniform, distance
  public var displayName: String {
    self == .uniform ? WStrings.lensBlurUniform : WStrings.lensBlurDistance
  }
}
public struct LensBlurSettings: Codable, Sendable, Equatable, Hashable {
  public var directionMap: EffectImageSource = .none

  public var radius: Double = 10
  public var flow: LensBlurFlow = .none
  public var flowAmount: Double = 0
  public var flowUnit: RadialBlurCenterUnit = .pixels
  public var angleDegrees: Double = 0
  public var distribution: LensBlurDistribution = .uniform
  public var distance: Double = 200
  public var curve = MotionCurve.linear
  public var origin = BlurOrigin()
  public var fixesDrawingBounds = false
  public var extendsEdges = false
  public init() {}
  public var needsOrigin: Bool { sampling.needsOrigin }

  public var sampling: BlurSampling {
    BlurSampling(radius: radius, flow: flow, flowAmount: flowAmount, flowUnit: flowUnit,
      angleDegrees: angleDegrees, distribution: distribution, distance: distance, curve: curve,
      origin: origin, directionMap: directionMap, fixesDrawingBounds: fixesDrawingBounds, extendsEdges: extendsEdges)
  }
}

/// Inputs to the common sampling calculation. Neither the sampler nor the bounds
/// calculation requires an effect's saved settings.
public struct BlurSampling: Sendable {
  public let radius: Double
  public let flow: LensBlurFlow
  public let flowAmount: Double
  public let flowUnit: RadialBlurCenterUnit
  public let angleDegrees: Double
  public let distribution: LensBlurDistribution
  public let distance: Double
  public let curve: MotionCurve
  public let origin: BlurOrigin
  public let directionMap: EffectImageSource
  public let fixesDrawingBounds: Bool
  public let extendsEdges: Bool
  public var isIdentity: Bool { radius <= 0 && (flow == .none || flowAmount <= 0) }
  public var needsOrigin: Bool { distribution == .distance || flow == .radial }
  /// Fixed, symmetric aperture/exposure samples shared with the GPU and support calculation.
  public static let samples: [SIMD3<Double>] = {
    var samples: [SIMD3<Double>] = []
    for i in 0..<32 {
      let r: Double = sqrt((Double(i) + 0.5) / 32)
      let angle: Double = Double(i) * Double.pi * (3 - sqrt(5.0))
      let exposure: Double = ((Double(i) + 0.5) * 0.7548776662466927).truncatingRemainder(
        dividingBy: 1)
      let value = SIMD3<Double>(cos(angle) * r, sin(angle) * r, 2 * exposure - 1)
      samples.append(value)
      samples.append(-value)
    }
    return samples
  }()
  public func padding(in bounds: CGRect, originBounds: CGRect) -> Double {
    let r = max(0, radius)
    let amount = max(0, flowAmount)
    guard flow == .radial && flowUnit == .percentage && amount > 0 else {
      return ceil(r + (flow == .none ? 0 : amount)) + 1
    }
    let gain = distribution == .distance ? min(max(curve.value(at: 1), 0), 1) : 1
    var output = bounds
    for sample in Self.samples {
      let h = amount / 100 * sample.z * gain
      let divisor = 1 + h
      guard abs(divisor) > 1e-10 else { return .infinity }
      var lowX = Double.infinity
      var highX = -Double.infinity
      var lowY = Double.infinity
      var highY = -Double.infinity
      for x in [Double(bounds.minX), Double(bounds.maxX)] {
        for q in [Double(originBounds.minX), Double(originBounds.maxX)] {
          let position: Double = (x + h * q - r * sample.x * gain) / divisor
          lowX = min(lowX, position)
          highX = max(highX, position)
        }
      }
      for y in [Double(bounds.minY), Double(bounds.maxY)] {
        for q in [Double(originBounds.minY), Double(originBounds.maxY)] {
          let position: Double = (y + h * q - r * sample.y * gain) / divisor
          lowY = min(lowY, position)
          highY = max(highY, position)
        }
      }
      output = output.union(CGRect(x: lowX, y: lowY, width: highX - lowX, height: highY - lowY))
    }
    if distribution == .distance {
      output = output.union(
        originBounds.insetBy(dx: -max(0, distance) - r, dy: -max(0, distance) - r))
    }
    return ceil(
      max(
        bounds.minX - output.minX, output.maxX - bounds.maxX, bounds.minY - output.minY,
        output.maxY - bounds.maxY, 0)) + 1
  }

}

public enum LensBlurParameter: String, CaseIterable, Sendable {
  case radius, flowAmount, angleDegrees, distance
  public var keyPath: WritableKeyPath<LensBlurSettings, Double> {
    switch self {
    case .radius: \.radius
    case .flowAmount: \.flowAmount
    case .angleDegrees: \.angleDegrees
    case .distance: \.distance
    }
  }
  public func animationKey(_ id: UUID) -> String {
    EffectAnimationKey.prefix(id) + "lensBlur." + rawValue
  }
}

public enum BlurOriginParameter: String, CaseIterable, Sendable {
  case centerX, centerY, width, height, cornerRadius, cornerRadiusTopLeft, cornerRadiusTopRight
  case cornerRadiusBottomLeft, cornerRadiusBottomRight, polygonSides, aspectRatio
  public var keyPath: WritableKeyPath<BlurOrigin, Double> {
    switch self {
    case .centerX: \.centerX
    case .centerY: \.centerY
    case .width: \.shape.width
    case .height: \.shape.height
    case .cornerRadius: \.shape.cornerRadius
    case .cornerRadiusTopLeft: \.shape.cornerRadiusTopLeft
    case .cornerRadiusTopRight: \.shape.cornerRadiusTopRight
    case .cornerRadiusBottomLeft: \.shape.cornerRadiusBottomLeft
    case .cornerRadiusBottomRight: \.shape.cornerRadiusBottomRight
    case .polygonSides: \.shape.polygonSides
    case .aspectRatio: \.shape.aspectRatio
    }
  }
  public func animationKey(_ id: UUID) -> String {
    EffectAnimationKey.prefix(id) + "blurOrigin." + rawValue
  }
}

extension VideoEffectSettings {
  public var blurOrigin: BlurOrigin? {
    get {
      switch self {
      case .lensBlur(let s): s.needsOrigin ? s.origin : nil
      case .radialBlur(let s): s.origin
      default: nil
      }
    }
    set {
      guard let newValue else { return }
      switch self {
      case .lensBlur(var s):
        s.origin = newValue
        self = .lensBlur(s)
      case .radialBlur(var s):
        s.origin = newValue
        self = .radialBlur(s)
      default: break
      }
    }
  }
  /// The stored geometry is available for editing even while its processing mode doesn't use it.
  public var storedBlurOrigin: BlurOrigin? {
    switch self {
    case .lensBlur(let s): s.origin
    case .radialBlur(let s): s.origin
    default: nil
    }
  }
}

extension Object {
  public mutating func convertBlurOriginUnit(
    _ destination: RadialBlurCenterUnit, effectID: UUID, boundarySize: CGSize
  ) {
    var effects = videoEffects
    guard let index = effects.firstIndex(where: { $0.id == effectID }),
      var origin = effects[index].settings.storedBlurOrigin,
      origin.centerUnit != destination, boundarySize.width > 0, boundarySize.height > 0
    else { return }
    func convert(_ value: Double, _ length: Double) -> Double {
      destination == .pixels ? (value - 50) * length / 100 : value * 100 / length + 50
    }
    origin.centerX = convert(origin.centerX, boundarySize.width)
    origin.centerY = convert(origin.centerY, boundarySize.height)
    origin.centerUnit = destination
    effects[index].settings.blurOrigin = origin
    videoEffects = effects
    for (p, length) in [
      (BlurOriginParameter.centerX, boundarySize.width), (.centerY, boundarySize.height),
    ] {
      let key = p.animationKey(effectID)
      guard var track = animationTimeline?.properties[key] else { continue }
      for i in track.values.indices {
        track.values[i].value = convert(track.values[i].value, length)
      }
      animationTimeline?.properties[key] = track
    }
  }
}
