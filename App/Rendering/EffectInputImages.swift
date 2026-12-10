import CoreImage
import Foundation
import WalavideoCore

/// Named external images resolved before a stage runs. Drawings carry no reference identities.
struct EffectInputImages: Sendable, Equatable, ExpressibleByDictionaryLiteral {
  var placementBoundaries: [UUID: SpatialObjectBoundary] = [:]
  /// The boundaries an enclosing effect reads, in ascending layer number.
  var enclosureBoundaries: [UUID: [SpatialObjectBoundary]] = [:]
  private var ranges: [UUID: [EffectImageSlot: ClosedRange<Double>]] = [:]
  private var values: [UUID: [EffectImageSlot: CIImage]] = [:]
  init(dictionaryLiteral elements: (UUID, CIImage)...) {
    for (id, image) in elements { self[id] = image }
  }
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.ranges == rhs.ranges && lhs.placementBoundaries == rhs.placementBoundaries
      && lhs.enclosureBoundaries == rhs.enclosureBoundaries
      && lhs.values.count == rhs.values.count
      && lhs.values.allSatisfy { id, images in images.hasSameEffectImages(as: rhs.inputs(for: id)) }
  }
  var isEmpty: Bool {
    values.isEmpty && ranges.isEmpty && placementBoundaries.isEmpty && enclosureBoundaries.isEmpty
  }
  subscript(_ id: UUID) -> CIImage? {
    get { self[id, .primary] }
    set { self[id, .primary] = newValue }
  }
  subscript(_ id: UUID, _ slot: EffectImageSlot) -> CIImage? {
    get { values[id]?[slot] }
    set {
      if let newValue {
        values[id, default: [:]][slot] = newValue
      } else {
        values[id]?.removeValue(forKey: slot)
        if values[id]?.isEmpty == true { values.removeValue(forKey: id) }
      }
      ranges[id]?.removeValue(forKey: slot)
      if ranges[id]?.isEmpty == true { ranges.removeValue(forKey: id) }
    }
  }
  mutating func set(
    _ image: CIImage, range: ClosedRange<Double>, for id: UUID, slot: EffectImageSlot
  ) {
    self[id, slot] = image
    ranges[id, default: [:]][slot] = range
  }
  func valueRange(for id: UUID, slot: EffectImageSlot) -> ClosedRange<Double>? {
    ranges[id]?[slot]
  }
  func inputs(for id: UUID) -> [EffectImageSlot: CIImage] {
    values[id] ?? [:]
  }
  func restricted(to effectIDs: Set<UUID>) -> Self {
    var result: Self = [:]
    result.placementBoundaries = placementBoundaries.filter { effectIDs.contains($0.key) }
    result.enclosureBoundaries = enclosureBoundaries.filter { effectIDs.contains($0.key) }
    result.ranges = ranges.filter { effectIDs.contains($0.key) }
    result.values = values.filter { effectIDs.contains($0.key) }
    return result
  }
}

extension Dictionary where Key == EffectImageSlot, Value == CIImage {
  func hasSameEffectImages(as other: Self) -> Bool {
    count == other.count && allSatisfy { slot, image in other[slot] === image }
  }
}
