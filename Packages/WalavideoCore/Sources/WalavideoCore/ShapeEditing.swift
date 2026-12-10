import Foundation

/// The owner of a shared shape. Path editing uses the same shape data for objects and effects.
public enum ShapeEditAddress: Codable, Hashable, Sendable {
  case object(UUID)
  case effect(objectID: UUID, effectID: UUID)
  public var objectID: UUID {
    switch self {
    case .object(let id), .effect(let id, _): id
    }
  }
  public var animationPrefix: String {
    switch self {
    case .object: ""
    case .effect(_, let id): EffectAnimationKey.prefix(id) + "shape."
    }
  }
  public func animationKey(_ key: String) -> String { animationPrefix + key }
  public func shape(in object: Object) -> ShapeSpec? {
    switch self {
    case .object: return object.shape
    case .effect(_, let id):
      guard let declaration = object.allVideoEffects.first(where: { $0.id == id })?.settings.declaration,
            declaration.ownedShapeIsUsed else { return nil }
      return declaration.ownedShape
    }
  }
  public func setShape(_ shape: ShapeSpec, in object: inout Object) {
    switch self {
    case .object: object.shape = shape
    case .effect(_, let id):
      object.updateEffectValues(id: id) { entry in
        guard case var .video(effect) = entry,
              let replacing = effect.settings.declaration.replacingOwnedShape else { return }
        effect.settings = replacing(shape)
        entry = .video(effect)
      }
    }
    object.pruneUnusedPathAnimationTracks(target: self)
  }
  public func usesPathStroke(in object: Object) -> Bool {
    if case .effect(_, let id) = self,
       let origin = object.allVideoEffects.first(where: { $0.id == id })?.settings.storedBlurOrigin {
      return origin.kind != .line
    }
    return true
  }
  public var target: WalavideoAPI.Field<ShapeSpec> {
    WalavideoAPI.objectFieldAddress(objectID).field(
      get: { shape(in: $0) }, set: { setShape($1, in: &$0) })
  }
  public func animatedHandles(in object: Object) -> Set<PathHandle> {
    guard let shape = shape(in: object), let timeline = object.animationTimeline else { return [] }
    var result: Set<PathHandle> = []
    for address in shape.subpaths.addresses {
      guard let anchor = shape.subpaths.anchor(at: address) else { continue }
      for (role, properties) in [
        (PathHandle.Role.anchor, [PathPointProperty.x, .y]), (.handleIn, [.handleInX, .handleInY]),
        (.handleOut, [.handleOutX, .handleOutY]),
      ] {
        if properties.contains(where: {
          timeline.properties[animationKey($0.key(anchor.id))] != nil
        }) {
          result.insert(PathHandle(address: address, role: role))
        }
      }
    }
    return result
  }
}

extension ShapeSpec {
  public mutating func setKind(_ kind: ShapeKind, canvasSize: CGSize) {
    self.kind = kind
    if kind == .path && subpaths.isEmpty {
      subpaths = [PathSubpath(anchors: [PathAnchor(x: canvasSize.width * 3 / 8, y: canvasSize.height / 2),
                                      PathAnchor(x: canvasSize.width * 5 / 8, y: canvasSize.height / 2)])]
    }
  }

  public static var pathScalarProperties: [(AnimatedProperty, WritableKeyPath<StrokeStyle, Double>)]
  {
    [
      (.strokeWidth, \.width), (.dashLength, \.dashLength), (.dashGap, \.dashGap),
      (.dashOffset, \.dashOffset),
      (.trimStart, \.trimStart), (.trimEnd, \.trimEnd), (.trimOffset, \.trimOffset),
    ]
  }

}

extension VideoEffect {
  /// Removing a stored point also removes its tracks through the common effect address.
  var ownedPointAnimationKeys: Set<String> {
    let prefix = EffectAnimationKey.prefix(id) + "shape."
    let declaration = settings.declaration
    var keys = declaration.ownedPointScalarKeys?(id) ?? []
    if let shape = declaration.ownedShape {
      keys.formUnion(shape.subpaths.animationFallbackValues.keys.map { prefix + $0 })
    }
    return keys
  }
}
