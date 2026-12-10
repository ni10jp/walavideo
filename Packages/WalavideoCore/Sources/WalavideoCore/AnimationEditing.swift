import Foundation

public enum ObjectKeyframeSpacingAlignment: String, CaseIterable, Sendable {
    case earlier, later, center, clickedPosition
}

public extension ObjectAnimationTimeline {
    /// Adjacent points move together; endpoints and points outside the interval remain fixed.
    mutating func setSpacing(from leftID: UUID, frames: Int,
                             alignment: ObjectKeyframeSpacingAlignment, clickedFrame: Double,
                             clickedFraction: Double) {
        guard let left = keyframes.firstIndex(where: { $0.id == leftID }),
              left + 1 < keyframes.count else { return }
        let right = left + 1
        let start = keyframes[left].frame
        let end = keyframes[right].frame
        let lower = left == 0 ? start : keyframes[left - 1].frame + 1
        let upper = right == keyframes.count - 1 ? end : keyframes[right + 1].frame - 1
        let gap = min(max(frames, 1), max(1, upper - lower))
        if left == 0 {
            if right < keyframes.count - 1 { keyframes[right].frame = start + gap }
            return
        }
        if right == keyframes.count - 1 { keyframes[left].frame = end - gap; return }
        let requested: Double
        switch alignment {
        case .earlier: requested = Double(start)
        case .later: requested = Double(end - gap)
        case .center: requested = (Double(start) + Double(end) - Double(gap)) / 2
        case .clickedPosition:
            requested = clickedFrame - min(max(clickedFraction, 0), 1) * Double(gap)
        }
        guard let newStart = Int(exactly: min(max(requested.rounded(), Double(lower)), Double(upper - gap))) else { return }
        keyframes[left].frame = newStart
        keyframes[right].frame = newStart + gap
    }
}

public extension Object {
    /// Numeric editing and animation share these bounds and the same property address.
    var animationNumberDefinitions: [String: AnimatedNumberDefinition] {
        var copy = self
        var access = AnimatedNumberAccess(.definitions)
        copy.visitAnimatedNumbers(&access)
        return access.definitions
    }

    /// Explicit property editing for both human controls and Insight. No selection or playhead is read.
    @discardableResult
    mutating func stopAnimation(for key: String, atLocalFrame frame: Double) -> Bool {
        guard let timeline = animationTimeline, timeline.properties[key] != nil,
              let fallback = animationFallbackValues[key] else { return false }
        let value = timeline.value(for: key, at: min(max(frame, 0), Double(durationFrame)), fallback: fallback)
        guard setAnimationStaticValue(value, for: key) else { return false }
        animationTimeline?.properties.removeValue(forKey: key)
        return true
    }

    /// Writes one existing scalar field using the same definition as animation and reading.
    @discardableResult
    mutating func setAnimationStaticValue(_ value: Double, for key: String) -> Bool {
        guard value.isFinite else { return false }
        var access = AnimatedNumberAccess(.write(key, value))
        if let id = EffectAnimationKey.referencedEffectID(in: key) {
            updateEffectValues(id: id) { $0.visitAnimatedNumbers(&access) }
        } else {
            visitAnimatedNumbers(&access)
        }
        return access.assigned
    }

    var animationFallbackValues: [String: Double] {
        var copy = self
        var access = AnimatedNumberAccess(.read)
        copy.visitAnimatedNumbers(&access)
        return access.values
    }

    /// Evaluates a copy. Speed has its own curve for mapping object time to source time.
    func resolvedAnimation(localTime: Double, durationSeconds: Double) -> Object {
        var copy = self
        let frame = durationSeconds > 0 ? localTime / durationSeconds * Double(max(1, durationFrame)) : 0
        var access = AnimatedNumberAccess(.evaluate(animationTimeline.map { AnimationFrameSampler($0, frame: frame) }))
        copy.visitAnimatedNumbers(&access)
        return copy
    }

    private mutating func visitAnimatedNumbers(_ access: inout AnimatedNumberAccess) {
        if case .number(var value) = variableValue {
            access.number(GraphFieldKey.variableValue, &value)
            variableValue = .number(value)
        }
        if case .color(var content) = variableValue {
            access.colorContent(&content, target: AnimatedColorTarget(rawValue: GraphFieldKey.variableValue))
            variableValue = .color(content)
        }
        if var camera {
            for parameter in CameraParameter.allCases {
                access.number(&camera, parameter.animationKey, parameter.keyPath,
                              presentation: access.presentation(parameter.displayName, parameter.unit))
            }
            self.camera = camera
        }
        if var light = parallelLight {
            for parameter in ParallelLightParameter.allCases {
                let presentation = switch parameter {
                case .azimuth: access.presentation(WStrings.spatialAzimuth, "°", slider: -180...180, tracks: true)
                case .elevation: access.presentation(WStrings.spatialElevation, "°", slider: -180...180, tracks: true)
                case .brightness: access.presentation(WStrings.lightBrightness, "%", slider: 0...200, tracks: true)
                }
                access.number(&light, parameter.animationKey, parameter.keyPath, presentation: presentation)
            }
            access.color(&light.color, target: ParallelLightSettings.colorTarget)
            parallelLight = light
        }
        if var camera = mapCamera {
            for parameter in MapCameraParameter.allCases {
                access.number(&camera, parameter.key, parameter.keyPath)
            }
            mapCamera = camera
        }
        if var region = partialEffect {
            region.shape.visitAnimatedNumbers(&access)
            let describes: Bool
            if case .definitions = access.operation { describes = true } else { describes = false }
            access.number(AnimatedProperty.partialEffectX.rawValue, &region.x,
                          presentation: describes ? AnimatedProperty.partialEffectX.presentation(for: nil) : nil)
            access.number(AnimatedProperty.partialEffectY.rawValue, &region.y,
                          presentation: describes ? AnimatedProperty.partialEffectY.presentation(for: nil) : nil)
            partialEffect = region
        } else {
            shape?.visitAnimatedNumbers(&access)
        }
        text?.visitAnimatedNumbers(&access)
        for scope in effectScopes {
            var effects = self[effects: scope]
            for index in effects.indices { effects[index].visitAnimatedNumbers(&access) }
            self[effects: scope] = effects
        }
    }
}

/// The storage bounds apply to edits; evaluation bounds constrain sampled animation values.
public struct AnimatedNumberDefinition: Equatable, Sendable {
    public let storageMinimum: Double?
    public let storageMaximum: Double?
    public let evaluationMinimum: Double?
    public let evaluationMaximum: Double?
    public let unit: String?
    public let presentation: WalavideoAPI.NumericPresentation?
}

extension ObjectEffect {
    mutating func visitAnimatedNumbers(_ access: inout AnimatedNumberAccess) {
        switch self {
        case var .video(effect):
            effect.visitAnimatedNumbers(&access)
            self = .video(effect)
        case var .audio(effect):
            let id = effect.id
            let shown: [String: WalavideoAPI.NumericPresentation]
            if case .definitions = access.operation { shown = effect.settings.numericPresentations(effectID: id) } else { shown = [:] }
            effect.settings.updateNumericValues(effectID: id) { access.number($0, &$1, presentation: shown[$0]) }
            self = .audio(effect)
        case var .speed(effect):
            if case .evaluate = access.operation { return }
            access.number(EffectAnimationKey.speed(effect.id), &effect.speedPercent, presentation: access.presentation(
                EffectDefinitionRegistry.definition(for: .speed)?.displayName ?? "", "%", slider: SpeedEffect.speedPercentRange))
            self = .speed(effect)
        }
    }
}

/// Each setting declares its key and storage once. Evaluation can constrain interpolated
/// values without changing the values stored in the document.
struct AnimatedNumberAccess {
    enum Operation {
        case read
        case definitions
        case write(String, Double)
        case evaluate(AnimationFrameSampler?)
    }

    let operation: Operation
    private(set) var values: [String: Double] = [:]
    private(set) var definitions: [String: AnimatedNumberDefinition] = [:]
    private(set) var assigned = false

    init(_ operation: Operation) { self.operation = operation }

    /// The one name, unit and ranges a number shows with, read by the inspector, the field links and Insight.
    /// Made only while definitions are collected.
    func presentation(_ name: @autoclosure () -> String, _ unit: String = "", slider: ClosedRange<Double>? = nil,
                      tracks: Bool = false, positive: Bool = false,
                      input: ClosedRange<Double>? = nil) -> WalavideoAPI.NumericPresentation? {
        guard case .definitions = operation else { return nil }
        return .init(name: name(), unit: unit, sliderRange: slider, integer: false, sliderTracksValue: tracks,
                     requiresPositive: positive, inputRange: input)
    }

    mutating func number(_ key: String, _ value: inout Double, minimum: Double = -.infinity,
                         maximum: Double = .infinity, storageMinimum: Double = -.infinity,
                         storageMaximum: Double = .infinity,
                         presentation: WalavideoAPI.NumericPresentation? = nil, unit: String? = nil) {
        switch operation {
        case .read:
            values[key] = value
        case .definitions:
            definitions[key] = AnimatedNumberDefinition(
                storageMinimum: storageMinimum.isFinite ? storageMinimum : nil,
                storageMaximum: storageMaximum.isFinite ? storageMaximum : nil,
                evaluationMinimum: minimum.isFinite ? minimum : nil,
                evaluationMaximum: maximum.isFinite ? maximum : nil,
                unit: unit ?? presentation.flatMap { $0.unit.isEmpty ? nil : $0.unit }, presentation: presentation)
        case let .write(field, newValue):
            if key == field {
                value = min(max(newValue, storageMinimum), storageMaximum)
                assigned = true
            }
        case let .evaluate(sampler):
            value = min(max(sampler?.value(for: key) ?? value, minimum), maximum)
        }
    }

    mutating func number<Settings>(_ settings: inout Settings, _ key: String,
                                   _ path: WritableKeyPath<Settings, Double>, minimum: Double = -.infinity,
                                   maximum: Double = .infinity, storageMinimum: Double = -.infinity,
                                   storageMaximum: Double = .infinity,
                                   presentation: WalavideoAPI.NumericPresentation? = nil, unit: String? = nil) {
        number(key, &settings[keyPath: path], minimum: minimum, maximum: maximum, storageMinimum: storageMinimum,
               storageMaximum: storageMaximum,
               presentation: presentation, unit: unit)
    }

    mutating func color(_ color: inout OKLCHColor, target: AnimatedColorTarget) {
        if case let .evaluate(sampler) = operation {
            if let sampler {
                color = Object.resolvedAnimatedColor(color, for: target, in: sampler.timeline) { key, fallback in
                    sampler.value(for: key) ?? fallback
                }
            }
            return
        }
        number(target.alphaPropertyKey, &color.alpha)
        for model in AnimatedColorModel.allCases {
            let keys = model.propertyKeys(for: target)
            var components = Object.animationComponents(for: color, model: model)
            for index in keys.indices {
                number(keys[index], &components[index])
            }
            if case let .write(key, _) = operation, keys.contains(key) {
                color = Object.color(fromAnimationComponents: components, model: model, alpha: color.alpha)
                return
            }
        }
    }

    mutating func colorContent(_ content: inout ColorContent, target: AnimatedColorTarget) {
        color(&content.color, target: target)
        number(target.gradientCenterX, &content.gradient.centerX)
        number(target.gradientCenterY, &content.gradient.centerY)
        number(target.gradientAngle, &content.gradient.angleDegrees)
        number(target.gradientWidth, &content.gradient.width, minimum: 0)
        number(target.gradientHeight, &content.gradient.height, minimum: 0)
        for index in content.gradient.stops.indices {
            let id = content.gradient.stops[index].id
            number(target.gradientStopPosition(id), &content.gradient.stops[index].positionPercent,
                   minimum: 0, maximum: 100)
            color(&content.gradient.stops[index].color, target: target.gradientStopColor(id))
        }
        if var pattern = content.pattern {
            number(target.patternSize, &pattern.size, minimum: ColorPattern.minimumSize,
                   maximum: ColorPattern.maximumSize, storageMinimum: ColorPattern.minimumSize,
                   storageMaximum: ColorPattern.maximumSize)
            number(target.patternPositionX, &pattern.positionX)
            number(target.patternPositionY, &pattern.positionY)
            number(target.patternAngle, &pattern.angleDegrees)
            for index in pattern.colors.indices {
                color(&pattern.colors[index], target: target.patternColor(index))
            }
            content.pattern = pattern
        }
        if content.kind == .material {
            for parameter in content.material.preset.parameters {
                let range = parameter.range
                number(parameter.animationKey(for: target), &content.material[keyPath: parameter.keyPath],
                       minimum: range.lowerBound, maximum: range.upperBound)
            }
        }
    }

    mutating func path(_ shape: inout ShapeSpec, prefix: String, respectsStrokeBody: Bool = false) {
        guard shape.kind == .path else { return }
        for (property, path) in ShapeSpec.pathScalarProperties {
            if case .evaluate = operation, respectsStrokeBody, shape.stroke.body != .dashed,
               [.dashLength, .dashGap, .dashOffset].contains(property) { continue }
            let presentation: WalavideoAPI.NumericPresentation?
            if case .definitions = operation { presentation = property.presentation(for: shape) }
            else { presentation = nil }
            number(&shape.stroke, prefix + property.rawValue, path, presentation: presentation)
        }
        switch operation {
        case .read:
            for (key, value) in shape.subpaths.animationFallbackValues { values[prefix + key] = value }
        case .definitions:
            for key in shape.subpaths.animationFallbackValues.keys {
                definitions[prefix + key] = AnimatedNumberDefinition(storageMinimum: nil, storageMaximum: nil,
                    evaluationMinimum: nil, evaluationMaximum: nil, unit: nil, presentation: nil)
            }
        case let .write(key, value):
            if key.hasPrefix(prefix), shape.subpaths.setAnimationValue(value, for: String(key.dropFirst(prefix.count))) {
                assigned = true
            }
        case let .evaluate(sampler?):
            shape.subpaths = shape.subpaths.animated { key, _ in
                sampler.value(for: prefix + key)
            }
        case .evaluate(nil):
            break
        }
    }
}

extension ShapeSpec {
    mutating func visitAnimatedNumbers(_ access: inout AnimatedNumberAccess, prefix: String = "") {
        let describes: Bool
        if case .definitions = access.operation { describes = true } else { describes = false }
        let shape: ShapeSpec? = describes ? self : nil
        func presentation(_ property: AnimatedProperty) -> WalavideoAPI.NumericPresentation? {
            describes ? property.presentation(for: shape) : nil
        }
        access.number(prefix + AnimatedProperty.shapeWidth.rawValue, &width, presentation: presentation(.shapeWidth))
        access.number(prefix + AnimatedProperty.shapeHeight.rawValue, &height, presentation: presentation(.shapeHeight))
        access.number(prefix + AnimatedProperty.shapeAspectRatio.rawValue, &aspectRatio, presentation: presentation(.shapeAspectRatio))
        access.number(prefix + AnimatedProperty.cornerRadius.rawValue, &cornerRadius, presentation: presentation(.cornerRadius))
        access.number(prefix + AnimatedProperty.cornerRadiusTopLeft.rawValue, &cornerRadiusTopLeft, presentation: presentation(.cornerRadiusTopLeft))
        access.number(prefix + AnimatedProperty.cornerRadiusTopRight.rawValue, &cornerRadiusTopRight, presentation: presentation(.cornerRadiusTopRight))
        access.number(prefix + AnimatedProperty.cornerRadiusBottomLeft.rawValue, &cornerRadiusBottomLeft, presentation: presentation(.cornerRadiusBottomLeft))
        access.number(prefix + AnimatedProperty.cornerRadiusBottomRight.rawValue, &cornerRadiusBottomRight, presentation: presentation(.cornerRadiusBottomRight))
        access.number(prefix + AnimatedProperty.polygonSides.rawValue, &polygonSides, presentation: presentation(.polygonSides))
        access.path(&self, prefix: prefix, respectsStrokeBody: true)
    }
}
