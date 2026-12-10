import CoreGraphics
import CoreImage
import Foundation
import Vision
import WalavideoCore

/// CPU preparation of contour correspondence; the original images and HDR colour stay on the GPU.
enum ContourGeometry {
  struct Ring {
    let points: [CGPoint]
    let isHole: Bool
    let area: Double
    let center: CGPoint
    let perimeter: Double

    init(points: [CGPoint], isHole: Bool) {
      self.points = points
      self.isHole = isHole
      area = abs(signedArea(points))
      center = meanPoint(points)
      perimeter = closedLength(points)
    }
  }
  private final class Key: NSObject {
    let image: CIImage
    let values: [Double]
    init(_ image: CIImage, extent: CGRect, settings: ContourMorphSettings) {
      self.image = image
      values = [
        extent.minX, extent.minY, extent.width, extent.height, settings.tolerance,
        settings.minimumRegion, settings.extractionResolution, settings.smoothness,
        settings.cornerRetention,
      ]
    }
    override var hash: Int {
      var h = Hasher()
      h.combine(ObjectIdentifier(image))
      h.combine(values)
      return h.finalize()
    }
    override func isEqual(_ object: Any?) -> Bool {
      guard let other = object as? Key else { return false }
      return image === other.image && values == other.values
    }
  }
  private final class Rings: NSObject {
    let value: [Ring]
    init(_ value: [Ring]) { self.value = value }
  }
  private final class PhaseKey: NSObject {
    let source: [CGPoint], target: [CGPoint]
    init(_ source: [CGPoint], _ target: [CGPoint]) {
      self.source = source
      self.target = target
    }
    override var hash: Int {
      var h = Hasher()
      for points in [source, target] {
        for p in points {
          h.combine(p.x)
          h.combine(p.y)
        }
      }
      return h.finalize()
    }
    override func isEqual(_ object: Any?) -> Bool {
      guard let key = object as? PhaseKey else { return false }
      return source == key.source && target == key.target
    }
  }
  private final class Storage: @unchecked Sendable {
    let rings = NSCache<Key, Rings>()
    let phases = NSCache<PhaseKey, NSNumber>()
  }
  private static let storage = Storage()

  static func extract(_ image: CIImage, extent: CGRect, settings: ContourMorphSettings) throws
    -> [Ring]
  {
    let key = Key(image, extent: extent, settings: settings)
    if let stored = storage.rings.object(forKey: key) { return stored.value }
    let context = EffectFrameRasterizer.context(for: .sdr)
    let analysis = extent.insetBy(dx: -1, dy: -1)
    guard
      let bitmap = context.createCGImage(
        image, from: analysis, format: .RGBA8,
        colorSpace: CGColorSpaceCreateDeviceRGB()),
      let dimension = Int(exactly: max(64, settings.extractionResolution.rounded()))
    else {
      throw CocoaError(.coderInvalidValue)
    }
    let request = VNDetectContoursRequest()
    request.detectsDarkOnLight = false
    request.contrastAdjustment = 1
    request.maximumImageDimension = dimension
    try VNImageRequestHandler(cgImage: bitmap).perform([request])
    guard let observation = request.results?.first else { throw CocoaError(.coderInvalidValue) }
    var result: [Ring] = []
    func append(_ contour: VNContour, depth: Int) throws {
      let chosen =
        settings.tolerance > 0
        ? try contour.polygonApproximation(
          epsilon: Float(settings.tolerance / max(extent.width, extent.height))) : contour
      var points = chosen.normalizedPoints.map {
        CGPoint(
          x: analysis.minX + Double($0.x) * analysis.width,
          y: analysis.minY + Double($0.y) * analysis.height)
      }
      if points.count >= 3 {
        if points.first == points.last { points.removeLast() }
        let strength = min(max(settings.smoothness / 100, 0), 1)
        if strength > 0 {
          let old = points
          for i in old.indices {
            let prev = old[(i + old.count - 1) % old.count]
            let p = old[i]
            let next = old[(i + 1) % old.count]
            let a = vector(prev, p)
            let b = vector(p, next)
            let length = hypot(a.x, a.y) * hypot(b.x, b.y)
            let bend = length > 0 ? 1 - (a.x * b.x + a.y * b.y) / length : 0
            let keep = min(max(settings.cornerRetention / 100, 0), 1) * min(1, max(0, bend * 2))
            points[i] = mix(p, mix(prev, next, 0.5), strength * (1 - keep))
          }
        }
        let ring = Ring(points: points, isHole: !depth.isMultiple(of: 2))
        if ring.area >= max(0, settings.minimumRegion) { result.append(ring) }
      }
      for child in contour.childContours { try append(child, depth: depth + 1) }
    }
    for contour in observation.topLevelContours { try append(contour, depth: 0) }
    // Indices in the correspondence table are deterministic and independent of render order.
    result.sort {
      if $0.isHole != $1.isHole { return !$0.isHole }
      if $0.center.x != $1.center.x { return $0.center.x < $1.center.x }
      if $0.center.y != $1.center.y { return $0.center.y < $1.center.y }
      return $0.area > $1.area
    }
    storage.rings.setObject(Rings(result), forKey: key)
    return result
  }

  struct Result {
    let mask: CIImage
    let inverseMap: CIImage
    let inverseRange: Double
  }
  private struct Pair {
    var source: Ring
    var target: Ring
  }

  static func interpolate(
    source: [Ring], target: [Ring], settings: ContourMorphSettings,
    extent: CGRect, bounds: CGRect, amountAtPoint: ((CGPoint) -> Double)? = nil
  ) throws -> Result {
    var source = source
    var target = target
    switch settings.holes {
    case .target: break
    case .source:
      target.removeAll { $0.isHole }
      target += source.filter(\.isHole)
    case .filled:
      source.removeAll { $0.isHole }
      target.removeAll { $0.isHole }
    }
    var usedSource = Set<Int>()
    var usedTarget = Set<Int>()
    var pairs: [Pair] = []
    for pair in settings.pairs
    where source.indices.contains(pair.source) && target.indices.contains(pair.target) {
      if !settings.allowsTopologyChanges
        && (usedSource.contains(pair.source) || usedTarget.contains(pair.target))
      {
        continue
      }
      usedSource.insert(pair.source)
      usedTarget.insert(pair.target)
      pairs.append(Pair(source: source[pair.source], target: target[pair.target]))
    }
    let diagonal = max(1, hypot(extent.width, extent.height))
    func score(_ a: Ring, _ b: Ring) -> Double {
      switch settings.matchBasis {
      case .position: return hypot(a.center.x - b.center.x, a.center.y - b.center.y) / diagonal
      case .area: return abs(log(max(a.area, 0.001) / max(b.area, 0.001)))
      case .similarity:
        let ac = a.perimeter * a.perimeter / max(a.area, 0.001)
        let bc = b.perimeter * b.perimeter / max(b.area, 0.001)
        return abs(log(max(ac, 0.001) / max(bc, 0.001)))
      }
    }
    for i in source.indices where !usedSource.contains(i) {
      let candidates = target.indices.filter {
        !usedTarget.contains($0) && target[$0].isHole == source[i].isHole
      }
      let ring = source[i]
      if let index = candidates.lazy.map({ (index: $0, score: score(ring, target[$0])) })
        .min(by: { $0.score < $1.score })?.index
      {
        usedSource.insert(i)
        usedTarget.insert(index)
        pairs.append(Pair(source: source[i], target: target[index]))
      }
    }
    let convergence = CGPoint(
      x: bounds.midX + settings.convergenceX, y: bounds.midY - settings.convergenceY)
    for i in source.indices where !usedSource.contains(i) {
      let destination: Ring
      if !settings.allowsTopologyChanges {
        destination = source[i]
      } else if settings.unmatched == .merge,
        let index = Int(exactly: settings.mergeTarget.rounded()), target.indices.contains(index)
      {
        destination = target[index]
      } else {
        destination = Ring(
          points: [convergence, convergence, convergence], isHole: source[i].isHole)
      }
      pairs.append(Pair(source: source[i], target: destination))
    }
    if settings.allowsTopologyChanges {
      for i in target.indices where !usedTarget.contains(i) {
        pairs.append(
          Pair(
            source: Ring(
              points: [convergence, convergence, convergence], isHole: target[i].isHole),
            target: target[i]))
      }
    }
    var rings: [Ring] = []
    var controls: [ContourGrid.Control] = []
    let amount = settings.amount / 100
    let pointAssignments = settings.pointPairs.map { anchor in
      let origin = anchor.source
      let distances = pairs.enumerated().lazy.map { index, pair -> (index: Int, distance: Double) in
        let distance = pair.source.points.lazy.map { squared($0, origin) }.min() ?? .infinity
        return (index, distance)
      }
      return distances.min { $0.distance < $1.distance }?.index
    }
    for (pairIndex, pair) in pairs.enumerated() {
      guard
        let count = Int(
          exactly: max(
            8,
            ceil(
              max(pair.source.perimeter, pair.target.perimeter) / max(0.25, settings.pointSpacing)))
        )
      else {
        throw CocoaError(.coderInvalidValue)
      }
      let from = resample(pair.source, count: count)
      var to = resample(pair.target, count: count)
      if signedArea(from) * signedArea(to) < 0 { to.reverse() }
      if settings.reversesDirection { to.reverse() }
      let phase = Double(alignedPhase(from, to)) + settings.startOffset / 100 * Double(count)
      to = (0..<count).map { i in
        let f = (Double(i) + phase).truncatingRemainder(dividingBy: Double(count))
        let wrapped = f < 0 ? f + Double(count) : f
        let j = Int(wrapped)
        return mix(to[j], to[(j + 1) % count], wrapped - Double(j))
      }
      if settings.holes == .source && pair.source.isHole { to = from }
      for (anchorIndex, anchor) in settings.pointPairs.enumerated()
      where pointAssignments[anchorIndex] == pairIndex
        && !(settings.holes == .source && pair.source.isHole)
      {
        guard
          let i = from.indices.min(by: {
            squared(from[$0], anchor.source) < squared(from[$1], anchor.source)
          })
        else { continue }
        to[i] = mix(to[i], anchor.target, min(max(settings.pointPairStrength / 100, 0), 1))
      }
      let progress = from.map { amountAtPoint?($0) ?? amount }
      var current = from.indices.map { mix(from[$0], to[$0], progress[$0]) }
      if settings.areaPreservation != 0 {
        let area = abs(signedArea(current))
        let average = progress.reduce(0, +) / Double(progress.count)
        let desired = max(0, abs(signedArea(from)) * (1 - average) + abs(signedArea(to)) * average)
        if area > 0.000001 {
          let scale =
            1 + (sqrt(desired / area) - 1) * min(max(settings.areaPreservation / 100, 0), 1)
          let center = meanPoint(current)
          current = current.map {
            CGPoint(
              x: center.x + ($0.x - center.x) * scale, y: center.y + ($0.y - center.y) * scale)
          }
        }
      }
      if settings.suppressesSelfIntersection { untangle(&current) }
      controls += zip(from, current).map { ContourGrid.Control(source: $0, current: $1, weight: 1) }
      rings.append(Ring(points: current, isHole: pair.target.isHole))
    }
    for pin in settings.fixedPoints where settings.fixedStrength > 0 {
      controls.append(
        ContourGrid.Control(
          source: pin.point, current: pin.point, weight: settings.fixedStrength / 100))
    }
    let map = try ContourGrid.make(
      controls, extent: extent, spacing: settings.gridSpacing,
      uniformity: settings.patternUniformity)
    return try Result(
      mask: rasterize(rings, extent: extent, scale: settings.boundaryPrecision.scale),
      inverseMap: map.image, inverseRange: map.range)
  }

  private static func rasterize(_ rings: [Ring], extent: CGRect, scale: Double) throws -> CIImage {
    // Coverage is scalar, so an 8-bit native mask needs no HDR colour buffer.
    guard
      let context = CGContext(
        data: nil, width: Int(ceil(extent.width * scale)), height: Int(ceil(extent.height * scale)),
        bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue)
    else { throw CocoaError(.coderInvalidValue) }
    context.clear(CGRect(origin: .zero, size: extent.size))
    context.scaleBy(x: scale, y: scale)
    context.translateBy(x: -extent.minX, y: -extent.minY)
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    for hole in [false, true] {
      context.setBlendMode(hole ? .clear : .normal)
      for ring in rings where ring.isHole == hole && ring.points.count >= 3 {
        context.beginPath()
        context.addLines(between: ring.points)
        context.closePath()
        context.fillPath()
      }
    }
    guard let data = context.data else { throw CocoaError(.coderInvalidValue) }
    let pixels = Data(bytes: data, count: context.bytesPerRow * context.height)
    return CIImage(
      bitmapData: pixels, bytesPerRow: context.bytesPerRow,
      size: CGSize(width: context.width, height: context.height), format: .A8, colorSpace: nil
    ).transformed(
      by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)
        .concatenating(CGAffineTransform(translationX: extent.minX, y: extent.minY)))
  }

  /// Native contour extraction can choose different initial vertices for otherwise aligned paths.
  private static func alignedPhase(_ source: [CGPoint], _ target: [CGPoint]) -> Int {
    let key = PhaseKey(source, target)
    if let stored = storage.phases.object(forKey: key) { return stored.intValue }
    let a = meanPoint(source)
    let b = meanPoint(target)
    let sa = max(0.0001, sqrt(source.reduce(0) { $0 + squared($1, a) } / Double(source.count)))
    let sb = max(0.0001, sqrt(target.reduce(0) { $0 + squared($1, b) } / Double(target.count)))
    let step = max(1, source.count / 32)
    let samples = stride(from: 0, to: source.count, by: step).map {
      CGPoint(x: (source[$0].x - a.x) / sa, y: (source[$0].y - a.y) / sa)
    }
    let normalizedTarget = target.map { CGPoint(x: ($0.x - b.x) / sb, y: ($0.y - b.y) / sb) }
    var best = 0
    var bestScore = Double.infinity
    for shift in target.indices {
      var score = 0.0
      var index = shift
      for p in samples {
        let q = normalizedTarget[index]
        let x = p.x - q.x
        let y = p.y - q.y
        score += x * x + y * y
        index += step
        if index >= target.count { index -= target.count }
      }
      if score < bestScore {
        bestScore = score
        best = shift
      }
    }
    storage.phases.setObject(NSNumber(value: best), forKey: key)
    return best
  }

  private static func resample(_ ring: Ring, count: Int) -> [CGPoint] {
    let points = ring.points
    guard !points.isEmpty else { return [] }
    let length = ring.perimeter
    if length == 0 { return Array(repeating: points[0], count: count) }
    var segments = [0.0]
    segments.reserveCapacity(points.count + 1)
    for i in points.indices {
      segments.append(
        segments[i]
          + hypot(
            points[(i + 1) % points.count].x - points[i].x,
            points[(i + 1) % points.count].y - points[i].y))
    }
    var segment = 0
    return (0..<count).map { i in
      let distance = Double(i) * length / Double(count)
      while segment + 1 < points.count && segments[segment + 1] < distance { segment += 1 }
      let span = segments[segment + 1] - segments[segment]
      return mix(
        points[segment], points[(segment + 1) % points.count],
        span > 0 ? (distance - segments[segment]) / span : 0)
    }
  }
  private static func untangle(_ points: inout [CGPoint]) {
    guard points.count > 3 else { return }
    for _ in 0..<points.count {
      var changed = false
      for i in 0..<(points.count - 2) {
        let j = (i + 1) % points.count
        for k in (i + 2)..<points.count {
          let l = (k + 1) % points.count
          if l == i { continue }
          func cross(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> Double {
            (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
          }
          if cross(points[i], points[j], points[k]) * cross(points[i], points[j], points[l]) < 0
            && cross(points[k], points[l], points[i]) * cross(points[k], points[l], points[j]) < 0
          {
            points[j...k].reverse()
            changed = true
          }
        }
      }
      if !changed { break }
    }
  }
  private static func vector(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
    CGPoint(x: b.x - a.x, y: b.y - a.y)
  }
  private static func squared(_ a: CGPoint, _ b: CGPoint) -> Double {
    pow(a.x - b.x, 2) + pow(a.y - b.y, 2)
  }
  private static func mix(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
    CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
  }
  private static func meanPoint(_ points: [CGPoint]) -> CGPoint {
    guard !points.isEmpty else { return .zero }
    return CGPoint(
      x: points.reduce(0) { $0 + $1.x } / Double(points.count),
      y: points.reduce(0) { $0 + $1.y } / Double(points.count))
  }
  private static func closedLength(_ points: [CGPoint]) -> Double {
    guard !points.isEmpty else { return 0 }
    return points.indices.reduce(0) {
      $0
        + hypot(
          points[($1 + 1) % points.count].x - points[$1].x,
          points[($1 + 1) % points.count].y - points[$1].y)
    }
  }
  private static func signedArea(_ points: [CGPoint]) -> Double {
    guard !points.isEmpty else { return 0 }
    return points.indices.reduce(0) {
      $0 + points[$1].x * points[($1 + 1) % points.count].y - points[($1 + 1) % points.count].x
        * points[$1].y
    } / 2
  }
}
