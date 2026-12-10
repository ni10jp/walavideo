import Foundation
import simd

/// References are resolved by the containing space; placement receives the resolved boundary,
/// never an object or timeline.
public struct PlacementEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var targetObjectID: UUID?
    public var origin = SIMD3<Double>(repeating: 0.5)
    public var anchorUnit: RadialBlurCenterUnit = .percentage
    public var anchor = SIMD3<Double>(repeating: 0.5)
    public var matchesScaleX = false
    public var matchesScaleY = false
    public var matchesScaleZ = false
    public var matchesRotationX = false
    public var matchesRotationY = false
    public var matchesRotationZ = false

    public init(targetObjectID: UUID? = nil, origin: SIMD3<Double> = .init(repeating: 0.5),
                anchor: SIMD3<Double> = .init(repeating: 0.5)) {
        self.targetObjectID = targetObjectID
        self.origin = origin
        self.anchor = anchor
    }

    public func anchorPoint(in boundary: SpatialObjectBoundary) -> SIMD3<Double> {
        if anchorUnit == .percentage { return boundary.point(at: anchor) }
        // Pixels are distances along the authored local axes, from the center. This also gives
        // planar and collapsed boundaries a well-defined Z anchor without inventing a depth.
        return boundary.point(atPixelOffset: anchor)
    }

    public func inheritedScale(from boundary: SpatialObjectBoundary) -> SIMD3<Double> {
        SIMD3(matchesScaleX ? boundary.scale.x : 1,
              matchesScaleY ? boundary.scale.y : 1,
              matchesScaleZ ? boundary.scale.z : 1)
    }

    public func inheritedRotation(from boundary: SpatialObjectBoundary) -> simd_quatd {
        let angles = boundary.rotationDegrees
        return simd_quatd(SpatialGeometry.rotation(
            x: matchesRotationX ? angles.x : 0,
            y: matchesRotationY ? angles.y : 0,
            z: matchesRotationZ ? angles.z : 0))
    }

    /// Places the current input anchor at the resolved reference point.
    public func transform(input: SpatialObjectBoundary, reference: SpatialObjectBoundary) -> simd_double4x4 {
        let target = reference.point(at: origin)
        let anchor = anchorPoint(in: input)
        let scale = inheritedScale(from: reference)
        let axes = simd_double4x4(input.orientation)
        return SpatialGeometry.translation(target.x, target.y, target.z)
            * simd_double4x4(inheritedRotation(from: reference))
            * axes * SpatialGeometry.scale(scale.x, scale.y, scale.z) * axes.transpose
            * SpatialGeometry.translation(-anchor.x, -anchor.y, -anchor.z)
    }
}

public extension Object {
    mutating func convertPlacementAnchorUnit(_ unit: RadialBlurCenterUnit, effectID: UUID,
                                             boundary: SpatialObjectBoundary) {
        guard let scope = effectScope(containing: effectID),
              let index = self[effects: scope].firstIndex(where: { $0.id == effectID }),
              var effect = self[effects: scope][index].video,
              case var .placement(settings) = effect.settings,
              settings.anchorUnit != unit else { return }
        let lengths = boundary.axisLengths
        let parameters: [PlacementParameter] = [.anchorX, .anchorY, .anchorZ]
        // A nonzero pixel distance along a zero-length axis has no percentage representation.
        if unit == .percentage {
            for axis in 0..<3 where lengths[axis] == 0 {
                let key = parameters[axis].animationKey(effectID)
                guard settings.anchor[axis] == 0,
                      animationTimeline?.properties[key]?.values.allSatisfy({ $0.value == 0 }) ?? true else { return }
            }
        }
        func convert(_ value: Double, axis: Int) -> Double {
            if unit == .pixels { return (value - 0.5) * lengths[axis] }
            return lengths[axis] == 0 ? 0.5 : value / lengths[axis] + 0.5
        }
        for axis in 0..<3 {
            settings.anchor[axis] = convert(settings.anchor[axis], axis: axis)
            let key = parameters[axis].animationKey(effectID)
            if var track = animationTimeline?.properties[key] {
                for index in track.values.indices { track.values[index].value = convert(track.values[index].value, axis: axis) }
                animationTimeline?.properties[key] = track
            }
        }
        settings.anchorUnit = unit
        effect.settings = .placement(settings)
        self[effects: scope][index] = .video(effect)
    }

    var placementTargetIDs: Set<UUID> { allVideoEffects.placementTargetIDs }

    mutating func mapPlacementTargets(_ transform: (UUID) -> UUID?) {
        for scope in effectScopes {
            var effects = self[effects: scope]
            for index in effects.indices {
                guard case var .video(video) = effects[index],
                      case var .placement(settings) = video.settings,
                      let target = settings.targetObjectID else { continue }
                settings.targetObjectID = transform(target)
                video.settings = .placement(settings)
                effects[index] = .video(video)
            }
            self[effects: scope] = effects
        }
    }
}

extension Collection where Element == VideoEffect {
    var placementTargetIDs: Set<UUID> {
        Set(compactMap { effect in
            guard case let .placement(settings) = effect.settings else { return nil }
            return settings.targetObjectID
        })
    }
}
