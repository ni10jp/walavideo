import CoreGraphics
import Foundation

/// An address for a rendered image. A layer is its own transparent composite, not a backdrop prefix.
public enum RenderSourceReference: Codable, Sendable, Equatable, Hashable {
  case space(UUID)
  case background(UUID)
  case layer(spaceID: UUID, layerID: UUID)
  public var containsObjects: Bool {
    if case .background = self { return false }
    return true
  }
  public var spaceID: UUID {
    switch self {
    case .space(let id), .background(let id), .layer(let id, _): id
    }
  }
}

public enum ContourTargetKind: String, Codable, CaseIterable, Sendable {
  case space, layer, shape
  public var displayName: String {
    switch self {
    case .space: WStrings.space
    case .layer: WStrings.contourLayer
    case .shape: WStrings.shape
    }
  }
}

public enum ContourHolePolicy: String, Codable, CaseIterable, Sendable {
  case target, source, filled
  public var displayName: String {
    switch self {
    case .target: WStrings.contourTargetHoles
    case .source: WStrings.contourSourceHoles
    case .filled: WStrings.contourFillHoles
    }
  }
}

public enum ContourMorphMethod: String, Codable, CaseIterable, Sendable {
  case correspondence, distanceField
  public var displayName: String {
    self == .correspondence ? WStrings.contourCorrespondenceMethod : WStrings.contourDistanceMethod
  }
}
public enum ContourMatchBasis: String, Codable, CaseIterable, Sendable {
  case position, area, similarity
  public var displayName: String {
    switch self {
    case .position: WStrings.position
    case .area: WStrings.contourArea
    case .similarity: WStrings.contourSimilarity
    }
  }
}
public enum ContourUnmatchedPolicy: String, Codable, CaseIterable, Sendable {
  case collapse, merge
  public var displayName: String {
    self == .collapse ? WStrings.contourCollapse : WStrings.contourMerge
  }
}
public struct ContourPair: Codable, Sendable, Equatable, Hashable, Identifiable {
  public var id = UUID()
  public var source: Int = 0
  public var target: Int = 0
  public init() {}
}
public struct ContourPointPair: Codable, Sendable, Equatable, Hashable, Identifiable {
  public var id = UUID()
  public var sourceX: Double = 0
  public var sourceY: Double = 0
  public var targetX: Double = 0
  public var targetY: Double = 0
  public var source: CGPoint {
    get { CGPoint(x: sourceX, y: sourceY) }
    set {
      sourceX = newValue.x
      sourceY = newValue.y
    }
  }
  public var target: CGPoint {
    get { CGPoint(x: targetX, y: targetY) }
    set {
      targetX = newValue.x
      targetY = newValue.y
    }
  }
  public init() {}
}
public struct ContourFixedPoint: Codable, Sendable, Equatable, Hashable, Identifiable {
  public var id = UUID()
  public var x: Double = 0
  public var y: Double = 0
  public var point: CGPoint {
    get { CGPoint(x: x, y: y) }
    set {
      x = newValue.x
      y = newValue.y
    }
  }
  public init() {}
}

public extension ContourMorphSettings {
    /// How the reference follows time: held at its own seconds, or at the speed and offset of the object.
    func timing(effectID: UUID) -> ReferenceTiming {
        followsTargetTime
            ? ReferenceTiming(.followsObject(offsetKey: ContourMorphParameter.timeOffsetSeconds.animationKey(effectID),
                speedKey: ContourMorphParameter.speedPercent.animationKey(effectID), minimumSpeedPercent: 0))
            : ReferenceTiming(.fixedSeconds(key: ContourMorphParameter.referenceSeconds.animationKey(effectID)))
    }

    /// The frame of a reference lasting `duration` frames that a position falls on, after the tail rule.
    func sourceFrame(atPosition position: Double, duration: Int) -> Int? {
        guard duration > 0, let frame = Int(exactly: floor(position)) else { return nil }
        switch tailMode {
        case .loop: return ((frame % duration) + duration) % duration
        case .holdLastFrame: return min(max(frame, 0), duration - 1)
        }
    }
}

public enum ContourAlignment: String, Codable, CaseIterable, Sendable {
  case placement, center, bounds
  public var displayName: String {
    switch self {
    case .placement: WStrings.contourUsePlacement
    case .center: WStrings.contourAlignCenter
    case .bounds: WStrings.contourAlignBounds
    }
  }
}
public enum ContourSizing: String, Codable, CaseIterable, Sendable {
  case original, fit, stretch
  public var displayName: String {
    switch self {
    case .original: WStrings.contourOriginalSize
    case .fit: WStrings.contourFitAspect
    case .stretch: WStrings.contourStretch
    }
  }
}
public enum ContourExpansion: String, Codable, CaseIterable, Sendable {
  case extendColor, targetImage
  public var displayName: String {
    self == .extendColor ? WStrings.contourExtendColor : WStrings.contourUseTargetImage
  }
}
public enum ContourInterpolation: String, Codable, CaseIterable, Sendable {
  case nearest, linear, highQuality
  public var displayName: String {
    switch self {
    case .nearest: WStrings.contourNearest
    case .linear: WStrings.contourLinear
    case .highQuality: WStrings.contourHighQuality
    }
  }
}
public enum ContourBoundaryPrecision: String, Codable, CaseIterable, Sendable {
  case standard, high
  public var displayName: String {
    self == .standard ? WStrings.contourStandard : WStrings.contourHighPrecision
  }
  public var scale: Double { self == .standard ? 1 : 2 }
}

public struct ContourMorphSettings: Codable, Sendable, Equatable, Hashable {
  public var alignment: ContourAlignment = .placement
  public var sizing: ContourSizing = .original
  public var expansion: ContourExpansion = .extendColor
  public var interpolation: ContourInterpolation = .linear
  public var boundaryPrecision: ContourBoundaryPrecision = .standard
  public var amountMap: EffectImageSource = .none
  public var timeMap: EffectImageSource = .none
  public var invertsAmountMap = false
  public var amountMapStrength: Double = 100
  public var distribution = MotionCurve.linear
  public var timeShiftSeconds: Double = 0
  public var method: ContourMorphMethod = .correspondence
  public var matchBasis: ContourMatchBasis = .position
  public var pairs: [ContourPair] = []
  public var pointPairs: [ContourPointPair] = []
  public var fixedPoints: [ContourFixedPoint] = []
  public var allowsTopologyChanges = true
  public var unmatched: ContourUnmatchedPolicy = .collapse
  public var reversesDirection = false
  public var suppressesSelfIntersection = false
  public var startOffset: Double = 0
  public var pointPairStrength: Double = 100
  public var convergenceX: Double = 0
  public var convergenceY: Double = 0
  public var mergeTarget: Double = 0
  public var cornerRetention: Double = 100
  public var smoothness: Double = 0
  public var areaPreservation: Double = 0
  public var patternUniformity: Double = 0
  public var fixedStrength: Double = 100
  public var minimumRegion: Double = 0
  public var tolerance: Double = 0.5
  public var pointSpacing: Double = 4
  public var gridSpacing: Double = 16
  public var extractionResolution: Double = 1024
  public var targetKind: ContourTargetKind = .shape
  public var reference: RenderSourceReference?
  public var shape = ShapeSpec(kind: .ellipse)
  public var amount: Double = 0
  public var x: Double = 0
  public var y: Double = 0
  public var scalePercent: Double = 100
  public var aspect: Double = 0
  public var rotationDegrees: Double = 0
  public var followsTargetTime = true
  public var referenceSeconds: Double = 0
  public var timeOffsetSeconds: Double = 0
  public var speedPercent: Double = 100
  public var tailMode: MediaTailMode = .holdLastFrame
  public var deformsPattern = true
  public var holes: ContourHolePolicy = .target
  public var threshold: Double = 0.5
  public var outlineBlur: Double = 0
  public init() {}

  public func targetTransform(source: CGRect, target: CGRect, yAxisPointsDown: Bool)
    -> CGAffineTransform
  {
    guard target.width > 0, target.height > 0 else {
      return CGAffineTransform(
        a: 0, b: 0, c: 0, d: 0, tx: source.midX + x, ty: source.midY + (yAxisPointsDown ? y : -y))
    }
    let sx = source.width / target.width
    let sy = source.height / target.height
    let fit = min(sx, sy)
    let sizeX = sizing == .original ? 1 : sizing == .fit ? fit : sx
    let sizeY = sizing == .original ? 1 : sizing == .fit ? fit : sy
    let destination: CGPoint =
      switch alignment {
      case .placement: CGPoint(x: target.midX, y: target.midY)
      case .center: CGPoint(x: source.midX, y: source.midY)
      case .bounds:
        CGPoint(
          x: source.minX + target.width * sizeX / 2,
          y: yAxisPointsDown
            ? source.minY + target.height * sizeY / 2 : source.maxY - target.height * sizeY / 2)
      }
    let scale = scalePercent / 100
    let ratio = min(max(aspect, -100), 100) / 100
    return CGAffineTransform(translationX: -target.midX, y: -target.midY)
      .concatenating(
        CGAffineTransform(
          scaleX: sizeX * scale * (1 + min(ratio, 0)), y: sizeY * scale * (1 - max(ratio, 0)))
      )
      .concatenating(
        CGAffineTransform(rotationAngle: (yAxisPointsDown ? 1 : -1) * rotationDegrees * .pi / 180)
      )
      .concatenating(
        CGAffineTransform(
          translationX: destination.x + x, y: destination.y + (yAxisPointsDown ? y : -y)))
  }

  func pointScalarKeys(effectID: UUID) -> Set<String> {
    var copy = self
    var access = AnimatedNumberAccess(.read)
    copy.visitPointScalars(effectID: effectID, &access)
    return Set(access.values.keys)
  }

  mutating func visitPointScalars(effectID: UUID, _ access: inout AnimatedNumberAccess) {
    let prefix = EffectAnimationKey.prefix(effectID) + "contourMorph."
    for index in pointPairs.indices {
      let key = prefix + "point." + pointPairs[index].id.uuidString + "."
      access.number(key + "sourceX", &pointPairs[index].sourceX)
      access.number(key + "sourceY", &pointPairs[index].sourceY)
      access.number(key + "targetX", &pointPairs[index].targetX)
      access.number(key + "targetY", &pointPairs[index].targetY)
    }
    for index in fixedPoints.indices {
      let key = prefix + "fixed." + fixedPoints[index].id.uuidString + "."
      access.number(key + "x", &fixedPoints[index].x)
      access.number(key + "y", &fixedPoints[index].y)
    }
  }

  public func targetRect(in bounds: CGRect, projectSize: CGSize) -> CGRect {
    let size = ObjectPlacement.shapeSize(shape, projectSize: projectSize)
    return CGRect(
      x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
      width: size.width, height: size.height)
  }
}

public enum ContourMorphParameter: String, CaseIterable, Sendable {
  case amountMapStrength, timeShiftSeconds
  case startOffset, pointPairStrength, convergenceX, convergenceY, mergeTarget
  case cornerRetention, smoothness, areaPreservation, patternUniformity, fixedStrength
  case minimumRegion, tolerance, pointSpacing, gridSpacing, extractionResolution
  case amount, x, y, scalePercent, aspect, rotationDegrees
  case referenceSeconds, timeOffsetSeconds, speedPercent, threshold, outlineBlur
  case width, height, aspectRatio, cornerRadius, cornerRadiusTopLeft, cornerRadiusTopRight
  case cornerRadiusBottomLeft, cornerRadiusBottomRight, polygonSides
  public var keyPath: WritableKeyPath<ContourMorphSettings, Double> {
    switch self {
    case .amountMapStrength: \.amountMapStrength
    case .timeShiftSeconds: \.timeShiftSeconds
    case .startOffset: \.startOffset
    case .pointPairStrength: \.pointPairStrength
    case .convergenceX: \.convergenceX
    case .convergenceY: \.convergenceY
    case .mergeTarget: \.mergeTarget
    case .cornerRetention: \.cornerRetention
    case .smoothness: \.smoothness
    case .areaPreservation: \.areaPreservation
    case .patternUniformity: \.patternUniformity
    case .fixedStrength: \.fixedStrength
    case .minimumRegion: \.minimumRegion
    case .tolerance: \.tolerance
    case .pointSpacing: \.pointSpacing
    case .gridSpacing: \.gridSpacing
    case .extractionResolution: \.extractionResolution
    case .amount: \.amount
    case .x: \.x
    case .y: \.y
    case .scalePercent: \.scalePercent
    case .aspect: \.aspect
    case .rotationDegrees: \.rotationDegrees
    case .referenceSeconds: \.referenceSeconds
    case .timeOffsetSeconds: \.timeOffsetSeconds
    case .speedPercent: \.speedPercent
    case .threshold: \.threshold
    case .outlineBlur: \.outlineBlur
    case .width: \.shape.width
    case .height: \.shape.height
    case .aspectRatio: \.shape.aspectRatio
    case .cornerRadius: \.shape.cornerRadius
    case .cornerRadiusTopLeft: \.shape.cornerRadiusTopLeft
    case .cornerRadiusTopRight: \.shape.cornerRadiusTopRight
    case .cornerRadiusBottomLeft: \.shape.cornerRadiusBottomLeft
    case .cornerRadiusBottomRight: \.shape.cornerRadiusBottomRight
    case .polygonSides: \.shape.polygonSides
    }
  }
  public func animationKey(_ id: UUID) -> String {
    EffectAnimationKey.prefix(id) + "contourMorph." + rawValue
  }
}

public extension WalavideoAPI {
  static func videoSettings(effectID: UUID, objectID: UUID) -> Field<VideoEffectSettings> {
    WalavideoAPI.effectAddress(effectID, in: objectID).field(
      get: { $0.video?.settings },
      set: { effect, settings in
        guard case .video(var video) = effect else { return }
        video.settings = settings
        effect = .video(video)
      })
  }
}

struct RenderSourceDependency: Hashable {
  enum Timing: Hashable {
    case sameFrame
    /// The input resolves a source frame that can differ from the composition frame.
    case sourceFrame
  }

  let reference: RenderSourceReference
  let timing: Timing
}

extension VideoEffect {
  var storedRenderSourceReferences: [RenderSourceReference] {
    let declaration = settings.declaration
    var references: [RenderSourceReference] = []
    if let reference = declaration.colorContent?.material.fluent.source.reference {
      references.append(reference)
    }
    references.append(contentsOf: declaration.imageInputs.compactMap(\.source.reference))
    return references
  }

  var drawingRenderSourceDependencies: [RenderSourceDependency] {
    guard isEnabled else { return [] }
    var dependencies: [RenderSourceDependency] = []
    if let reference = settings.compositionImageInput?.source.reference {
      dependencies.append(RenderSourceDependency(reference: reference, timing: .sameFrame))
    }
    for input in settings.declaration.imageInputs where input.readMode != .unused {
      if let reference = input.source.reference {
        dependencies.append(RenderSourceDependency(reference: reference, timing: .sourceFrame))
      }
    }
    return dependencies
  }
}

extension Object {
  /// References retained in the project, including inputs drawing cannot currently read.
  public var renderSourceReferences: [RenderSourceReference] {
    var references = allVideoEffects.flatMap(\.storedRenderSourceReferences)
    if let spaceID { references.append(.space(spaceID)) }
    return references
  }

  /// Sources that the object's enabled drawing stages can read.
  public var drawingRenderSourceReferences: [RenderSourceReference] {
    drawingRenderSourceDependencies.map(\.reference)
  }

  var drawingRenderSourceDependencies: [RenderSourceDependency] {
    var dependencies = allVideoEffects.flatMap(\.drawingRenderSourceDependencies)
    if let spaceID {
      dependencies.append(RenderSourceDependency(reference: .space(spaceID), timing: .sourceFrame))
    }
    return dependencies
  }
}

extension Project {
  func renderSourceExists(_ reference: RenderSourceReference) -> Bool {
    guard let space = spaces.first(where: { $0.id == reference.spaceID }) else { return false }
    if case let .layer(_, layerID) = reference {
      return space.timeline.layers.contains { $0.id == layerID }
    }
    return true
  }

  /// Includes both whole-space and layer dependencies, so a layer reference cannot hide a cycle.
  public func canReferenceRenderSource(
    _ target: RenderSourceReference, from source: RenderSourceReference
  ) -> Bool {
    canReferenceRenderSource(target, from: source, stageDependencies: [:])
  }

  func canReferenceRenderSource(
    _ target: RenderSourceReference, from source: RenderSourceReference,
    stageDependencies: [RenderSourceReference: Set<RenderSourceReference>]
  ) -> Bool {
    guard renderSourceExists(target) else { return false }
    var visited = Set<RenderSourceReference>()
    func reaches(_ node: RenderSourceReference) -> Bool {
      if node == source { return true }
      guard visited.insert(node).inserted,
        let space = spaces.first(where: { $0.id == node.spaceID })
      else { return false }
      switch node {
      case .background: return false
      case .space:
        return stageDependencies[node]?.contains(where: reaches) == true
          || space.timeline.layers.contains { reaches(.layer(spaceID: space.id, layerID: $0.id)) }
      case .layer(_, let layerID):
        guard let layer = space.timeline.layers.first(where: { $0.id == layerID }) else {
          return false
        }
        return stageDependencies[node]?.contains(where: reaches) == true || layer.objects.contains { object in
          object.supportsDrawing && object.drawingRenderSourceDependencies.contains { reaches($0.reference) }
        }
      }
    }
    return !reaches(target)
  }
}

/// A common visual input selector; unselected references do not manufacture an object.
public enum EffectImageSource: Codable, Sendable, Equatable, Hashable {
  case none
  case image(MediaRef?)
  case space(UUID?)
  case background(UUID)
  case layer(spaceID: UUID?, layerID: UUID?)
  public enum Kind: String, CaseIterable, Sendable {
    case none, image, space, layer
    public var displayName: String {
      switch self {
      case .none: WStrings.none
      case .image: WStrings.image
      case .space: WStrings.space
      case .layer: WStrings.contourLayer
      }
    }
  }
  public var kind: Kind {
    switch self {
    case .none: .none
    case .image: .image
    case .space: .space
    case .layer, .background: .layer
    }
  }
  public var reference: RenderSourceReference? {
    switch self {
    case .space(let id): return id.map(RenderSourceReference.space)
    case .background(let id): return .background(id)
    case .layer(let space, let layer):
      guard let space, let layer else { return nil }
      return .layer(spaceID: space, layerID: layer)
    case .none, .image: return nil
    }
  }
  public var media: MediaRef? {
    get { if case .image(let ref) = self { ref } else { nil } }
    set { if case .image = self { self = .image(newValue) } }
  }
}

extension VideoEffectSettings {
  /// External images consumed at the owning object's local time.
  public var localImageInputs: [(slot: EffectImageSlot, source: EffectImageSource)] {
    declaration.imageInputs.filter(\.readsAtLocalTime).map { ($0.slot, $0.source) }
  }
}

/// Stable addresses for resolved external inputs and their media playback paths.
public enum EffectImageSlot: String, CaseIterable, Sendable {
  case primary, amount, time, progress, origin, direction, material, backdrop, back
  public var pathComponent: UUID {
    let byte: UInt8 =
      switch self {
      case .primary: 0
      case .amount: 1
      case .time: 2
      case .progress: 3
      case .origin: 4
      case .direction: 5
      case .material: 6
      case .backdrop: 7
      case .back: 8
      }
    return UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
  }
}
