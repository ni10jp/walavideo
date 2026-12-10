import Foundation

/// Scalar fields of the unified effect. Presentation and playback are not editing inputs.
public enum WalavideoManipulationComponent: CaseIterable, Hashable, Sendable {
    case x, y, rotation, scale, scaleX, scaleY

    public func animationKey(effectID: UUID) -> String {
        switch self {
        case .x: EffectAnimationKey.positionX(effectID)
        case .y: EffectAnimationKey.positionY(effectID)
        case .rotation: EffectAnimationKey.rotation(effectID)
        case .scale: EffectAnimationKey.scale(effectID)
        case .scaleX: EffectAnimationKey.scaleX(effectID)
        case .scaleY: EffectAnimationKey.scaleY(effectID)
        }
    }

    public var keyPath: WritableKeyPath<PositionEffectSettings, Double> {
        switch self {
        case .x: \.x
        case .y: \.y
        case .rotation: \.rotationDegrees
        case .scale: \.scalePercent
        case .scaleX: \.scaleXPercent
        case .scaleY: \.scaleYPercent
        }
    }
}

public extension Object {
    /// Existing points only; a drag never changes shared point times or untouched fields.
    @discardableResult
    mutating func editManipulation(
        effectID: UUID,
        keyframeID: UUID?,
        values: [WalavideoManipulationComponent: Double]
    ) -> Bool {
        guard let effect = videoEffects.first(where: { $0.id == effectID }),
              case let .position(settings) = effect.settings,
              values.values.allSatisfy(\.isFinite) else { return false }
        if let keyframeID {
            guard var timeline = animationTimeline,
                  let point = timeline.keyframes.first(where: { $0.id == keyframeID }) else { return false }
            for (component, value) in values {
                let key = component.animationKey(effectID: effectID)
                let fallback = settings[keyPath: component.keyPath]
                let previous = timeline.value(for: key, at: Double(point.frame), fallback: fallback)
                guard value != previous else { continue }
                timeline.ensureProperty(key, fallback: fallback, durationFrame: durationFrame)
                timeline.addValue(for: key, keyframeID: keyframeID)
                timeline.setValue(value, for: key, keyframeID: keyframeID)
            }
            animationTimeline = timeline
        } else {
            for (component, value) in values where value != settings[keyPath: component.keyPath] {
                setAnimationStaticValue(value, for: component.animationKey(effectID: effectID))
            }
        }
        return true
    }

    func manipulationPoints(effectID: UUID) -> [ObjectKeyframe] {
        guard let timeline = animationTimeline else { return [] }
        let keys = [EffectAnimationKey.positionX(effectID), EffectAnimationKey.positionY(effectID)]
        let used = Set(keys.flatMap { timeline.points(for: $0).map(\.id) })
        return timeline.keyframes.filter { used.contains($0.id) }
    }
}
