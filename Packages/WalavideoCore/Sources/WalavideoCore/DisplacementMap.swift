import CoreGraphics
import Foundation

/// Placement of a numerical image relative to the current object's bounds.
public struct NumericalMapPlacement: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var rotationDegrees: Double
    public var size: Double
    public var aspect: Double
    public var fitsObjectBounds: Bool

    public init(x: Double = 0, y: Double = 0, rotationDegrees: Double = 0, size: Double = 200,
                aspect: Double = 0, fitsObjectBounds: Bool = false) {
        self.x = x; self.y = y; self.rotationDegrees = rotationDegrees
        self.size = size; self.aspect = aspect; self.fitsObjectBounds = fitsObjectBounds
    }

    public func transform(source: CGRect, bounds: CGRect) -> CGAffineTransform? {
        guard !source.isEmpty, size > 0 || fitsObjectBounds else { return nil }
        let aspect = min(max(aspect, -100), 100)
        let width = fitsObjectBounds ? bounds.width : size * (1 - max(aspect, 0) / 100)
        let height = fitsObjectBounds ? bounds.height : size * source.height / source.width * (1 + min(aspect, 0) / 100)
        guard width > 0, height > 0 else { return nil }
        let center = CGPoint(x: bounds.midX + x, y: bounds.midY - y)
        return CGAffineTransform(translationX: -source.midX, y: -source.midY)
            .concatenating(CGAffineTransform(scaleX: width / source.width, y: height / source.height))
            .concatenating(CGAffineTransform(rotationAngle: -rotationDegrees * .pi / 180))
            .concatenating(CGAffineTransform(translationX: center.x, y: center.y))
    }
}

public enum DisplacementMethod: String, Codable, Sendable, CaseIterable {
    case translation
    case scale
    case rotation
}

/// Content selection; no placement Object or player is manufactured for a pattern.
public enum DisplacementMapSource: Codable, Sendable, Equatable, Hashable {
    case image(MediaRef?)
    case space(UUID?)

    public enum Kind: Sendable, Hashable { case space, image }
    public var kind: Kind {
        switch self {
        case .space: .space
        case .image: .image
        }
    }
    public var isSelected: Bool {
        switch self {
        case let .space(id): id != nil
        case let .image(media): media != nil
        }
    }
}

/// Time mapping of a space chosen as the pattern. A setting of this effect, not of the object.
public struct DisplacementPlayback: Codable, Sendable, Equatable, Hashable {
    public var sourceOffsetSeconds: Double
    public var speedPercent: Double
    public var tailMode: MediaTailMode

    public init(sourceOffsetSeconds: Double = 0, speedPercent: Double = 100,
                tailMode: MediaTailMode = .holdLastFrame) {
        self.sourceOffsetSeconds = sourceOffsetSeconds
        self.speedPercent = speedPercent
        self.tailMode = tailMode
    }
}

public struct DisplacementMapSettings: Codable, Sendable, Equatable, Hashable {
    public static let maximumBlurRadius: Double = 1_000

    public static func constrainedBlurRadius(_ value: Double) -> Double {
        min(max(0, value), maximumBlurRadius)
    }

    public var method: DisplacementMethod
    public var source: DisplacementMapSource?
    public var playback: DisplacementPlayback
    public var displacementX: Double
    public var displacementY: Double
    public var displacementZ: Double
    public var scaleAmount: Double
    public var scaleAspect: Double
    public var rotationAmount: Double
    public var x: Double
    public var y: Double
    public var rotationDegrees: Double
    public var size: Double
    public var aspect: Double
    public var blurRadius: Double {
        didSet { blurRadius = Self.constrainedBlurRadius(blurRadius) }
    }
    public var fitsObjectBounds: Bool

    public var placement: NumericalMapPlacement {
        NumericalMapPlacement(x: x, y: y, rotationDegrees: rotationDegrees, size: size,
                              aspect: aspect, fitsObjectBounds: fitsObjectBounds)
    }

    public init(method: DisplacementMethod = .translation,
                source: DisplacementMapSource? = nil,
                playback: DisplacementPlayback = DisplacementPlayback(),
                displacementX: Double = 0, displacementY: Double = 0, displacementZ: Double = 0,
                scaleAmount: Double = 0, scaleAspect: Double = 0,
                rotationAmount: Double = 0, x: Double = NumericalMapPlacement().x, y: Double = NumericalMapPlacement().y,
                rotationDegrees: Double = NumericalMapPlacement().rotationDegrees, size: Double = NumericalMapPlacement().size,
                aspect: Double = NumericalMapPlacement().aspect, blurRadius: Double = 5,
                fitsObjectBounds: Bool = NumericalMapPlacement().fitsObjectBounds) {
        self.method = method
        self.source = source
        self.playback = playback
        self.displacementX = displacementX
        self.displacementY = displacementY
        self.displacementZ = displacementZ
        self.scaleAmount = scaleAmount
        self.scaleAspect = scaleAspect
        self.rotationAmount = rotationAmount
        self.x = x
        self.y = y
        self.rotationDegrees = rotationDegrees
        self.size = size
        self.aspect = aspect
        self.blurRadius = Self.constrainedBlurRadius(blurRadius)
        self.fitsObjectBounds = fitsObjectBounds
    }
}

/// Stable numeric keys shared by persistence, animation and native inspector fields.
public enum DisplacementParameter: String, CaseIterable, Sendable {
    case displacementX
    case displacementY
    case displacementZ
    case scaleAmount
    case scaleAspect
    case rotationAmount
    case x
    case y
    case rotationDegrees
    case size
    case aspect
    case blurRadius
    case sourceOffsetSeconds
    case speedPercent
    public func animationKey(_ id: UUID) -> String {
        EffectAnimationKey.prefix(id) + "displacement." + rawValue
    }
    public var keyPath: WritableKeyPath<DisplacementMapSettings, Double> {
        switch self {
        case .displacementX: \.displacementX
        case .displacementY: \.displacementY
        case .displacementZ: \.displacementZ
        case .scaleAmount: \.scaleAmount
        case .scaleAspect: \.scaleAspect
        case .rotationAmount: \.rotationAmount
        case .x: \.x
        case .y: \.y
        case .rotationDegrees: \.rotationDegrees
        case .size: \.size
        case .aspect: \.aspect
        case .blurRadius: \.blurRadius
        case .sourceOffsetSeconds: \.playback.sourceOffsetSeconds
        case .speedPercent: \.playback.speedPercent
        }
    }
}

public extension DisplacementMapSettings {
    func canContribute(in timeline: ObjectAnimationTimeline?, effectID: UUID) -> Bool {
        let amounts: [DisplacementParameter]
        switch method {
        case .translation: amounts = [.displacementX, .displacementY, .displacementZ]
        case .scale: amounts = [.scaleAmount]
        case .rotation: amounts = [.rotationAmount]
        }
        return amounts.contains { parameter in
            if let track = timeline?.properties[parameter.animationKey(effectID)] {
                return track.constantValue != 0
            }
            return self[keyPath: parameter.keyPath] != 0
        }
    }

    var isIdentity: Bool {
        switch method {
        case .translation: displacementX == 0 && displacementY == 0 && displacementZ == 0
        case .scale: scaleAmount == 0
        case .rotation: rotationAmount == 0
        }
    }
}

public extension Object {
    var referencedSpaceIDs: [UUID] {
        renderSourceReferences.map(\.spaceID)
    }
    var mediaReferences: [MediaRef] {
        contentMediaReferences + impulseResponseMediaReferences
    }
    /// Media that contributes content, independently of the response processing it.
    var contentMediaReferences: [MediaRef] {
        var primary = [media, shape?.svgFile, partialEffect?.shape.svgFile].compactMap { $0 }
        for effect in allVideoEffects {
            let declaration = effect.settings.declaration
            if let file = declaration.ownedShape?.svgFile { primary.append(file) }
            primary.append(contentsOf: declaration.imageInputs.compactMap(\.source.media))
        }
        for part in colorParts { primary.append(contentsOf: part.content.mediaReferences) }
        if case let .media(reference?) = variableValue { primary.append(reference) }
        for key in calculation?.inputs.keys.sorted() ?? [] {
            primary.append(contentsOf: calculation?.inputs[key]?.mediaReferences ?? [])
        }
        return primary
    }
    var impulseResponseMediaReferences: [MediaRef] {
        audioEffects.compactMap { effect in
            guard case let .spatial(settings) = effect.settings else { return nil }
            return settings.response?.media
        }
    }
    mutating func mutateMediaReferences(_ body: (inout MediaRef) throws -> Void) rethrows {
        if var value = media { try body(&value); media = value }
        if var value=shape?.svgFile {try body(&value);shape?.svgFile=value}
        if var value=partialEffect?.shape.svgFile {try body(&value);partialEffect?.shape.svgFile=value}

        // Keep the visit order for callers that resolve each reference before writing it back.
        func updateColor(_ effect: VideoEffect) throws -> VideoEffect? {
            guard var color = effect.settings.colorContent, !color.mediaReferences.isEmpty else { return nil }
            try color.mutateMediaReferences(body)
            var updated = effect
            updated.settings.colorContent = color
            return updated
        }
        for index in effects.indices {
            if let effect = effects[index].video, let updated = try updateColor(effect) {
                effects[index] = .video(updated)
            }
        }
        for index in regionEffects.indices {
            if let effect = regionEffects[index].video, let updated = try updateColor(effect) {
                regionEffects[index] = .video(updated)
            }
        }
        if var text {
            for part in text.partCustomizations.indices {
                for index in text.partCustomizations[part].effects.indices {
                    if let updated = try updateColor(text.partCustomizations[part].effects[index]) {
                        text.partCustomizations[part].effects[index] = updated
                    }
                }
            }
            self.text = text
        }
        if var value = variableValue {
            try value.mutateMediaReferences(body)
            variableValue = value
        }
        if var settings = calculation {
            for key in settings.inputs.keys.sorted() {
                try settings.inputs[key]?.mutateMediaReferences(body)
            }
            calculation = settings
        }

        for scope in effectScopes {
            var list = self[effects: scope]
            for index in list.indices {
                guard case var .video(effect) = list[index] else { continue }
                try effect.settings.mutateOwnedShapeFile(body)
                try effect.settings.mutateImageInputs { _, source in
                    if var ref = source.media { try body(&ref); source.media = ref }
                }
                list[index] = .video(effect)
            }
            self[effects: scope] = list
        }
        for index in effects.indices {
            guard case var .audio(effect) = effects[index], case var .spatial(settings) = effect.settings,
                  var value = settings.response?.media else { continue }
            try body(&value)
            settings.response?.media = value
            effect.settings = .spatial(settings)
            effects[index] = .audio(effect)
        }
    }
    mutating func remapSpaceReferences(_ mapping: [UUID: UUID], layerMapping: [UUID: UUID] = [:]) {
        if let id = spaceID { spaceID = mapping[id] ?? id }
        func remapLayer(_ id: UUID?) -> UUID? { id.map { layerMapping[$0] ?? $0 } }
        if var value = camera {
            value.targetLayerID = remapLayer(value.targetLayerID)
            value.focusLayerID = remapLayer(value.focusLayerID)
            value.lastLayerID = remapLayer(value.lastLayerID)
            camera = value
        }
        if var value = parallelLight { value.lastLayerID = remapLayer(value.lastLayerID); parallelLight = value }
        mapEnclosureLayers { layerMapping[$0] ?? $0 }
        for part in colorParts {
            guard var content = colorContent(for: part.target) else { continue }
            content.material.fluent.source = content.material.fluent.source.remapped(mapping, layerMapping: layerMapping)
            setColorContent(content, for: part.target)
        }
        if var settings = calculation {
            for (key, value) in settings.inputs {
                guard case var .color(content) = value else { continue }
                content.material.fluent.source = content.material.fluent.source.remapped(mapping, layerMapping: layerMapping)
                settings.inputs[key] = .color(content)
            }
            calculation = settings
        }
        updateVideoEffectValues { effect in
            effect.settings.mutateImageInputs { _, source in
                source = source.remapped(mapping, layerMapping: layerMapping)
            }
        }
    }
}

/// A referenced numerical image and the fields controlling its playback.
public struct TimedImageInput: Sendable, Equatable {
    public var source: DisplacementMapSource
    public var playback: DisplacementPlayback
    public let offsetKey: String
    public let speedKey: String
    public let isActive: Bool

    public var timing: ReferenceTiming {
        ReferenceTiming(.followsObject(offsetKey: offsetKey, speedKey: speedKey, minimumSpeedPercent: 0.001))
    }
}

public extension VideoEffect {
    var timedImageInput: TimedImageInput? {
        get {
            switch settings {
            case let .displacementMap(map):
                guard let source = map.source else { return nil }
                return TimedImageInput(source: source, playback: map.playback,
                    offsetKey: DisplacementParameter.sourceOffsetSeconds.animationKey(id),
                    speedKey: DisplacementParameter.speedPercent.animationKey(id), isActive: !map.isIdentity)
            case let .adhesion(adhesion):
                guard case let .map(source, playback, _) = adhesion.contact else { return nil }
                return TimedImageInput(source: source, playback: playback,
                    offsetKey: EffectAnimationKey.prefix(id) + "adhesion.sourceOffsetSeconds",
                    speedKey: EffectAnimationKey.prefix(id) + "adhesion.speedPercent", isActive: true)
            default:
                return nil
            }
        }
        set {
            guard let input = newValue else { return }
            switch settings {
            case var .displacementMap(map):
                guard map.source != nil else { return }
                map.source = input.source
                map.playback = input.playback
                settings = .displacementMap(map)
            case var .adhesion(adhesion):
                guard case let .map(_, _, placement) = adhesion.contact else { return }
                adhesion.contact = .map(input.source, playback: input.playback, placement: placement)
                settings = .adhesion(adhesion)
            default:
                break
            }
        }
    }

    func timedImageCanContribute(in timeline: ObjectAnimationTimeline?) -> Bool {
        switch settings {
        case let .displacementMap(map): map.canContribute(in: timeline, effectID: id)
        case .adhesion: timedImageInput != nil
        default: false
        }
    }
}
