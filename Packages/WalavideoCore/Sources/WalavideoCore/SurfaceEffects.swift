import CoreGraphics
import Foundation

/// Controls the change in opacity with distance from the original plane.
public struct SurfaceDistanceOpacity: Codable, Sendable, Equatable, Hashable {
    public var strengthPercent: Double
    public var startDistance: Double
    public var endDistance: Double
    public var curve: MotionCurve

    public init(strengthPercent: Double, startDistance: Double, endDistance: Double, curve: MotionCurve) {
        self.strengthPercent = strengthPercent
        self.startDistance = startDistance
        self.endDistance = endDistance
        self.curve = curve
    }
}

/// Controls lens blur caused by distance from the original plane.
public struct SurfaceDistanceBlur: Codable, Sendable, Equatable, Hashable {
    public var isEnabled: Bool
    public var strengthPercent: Double
    public var startDistance: Double
    public var maximumDistance: Double
    public var curve: MotionCurve

    public var maximumRadius: Double {
        max(0, strengthPercent) / 100 * max(0, maximumDistance - startDistance)
    }

    public init(isEnabled: Bool, strengthPercent: Double, startDistance: Double, maximumDistance: Double, curve: MotionCurve) {
        self.isEnabled = isEnabled
        self.strengthPercent = strengthPercent
        self.startDistance = startDistance
        self.maximumDistance = maximumDistance
        self.curve = curve
    }
}

public enum FoldSide: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case right, left, both

    var displayName: String {
        switch self {
        case .right: WStrings.right
        case .left: WStrings.left
        case .both: WStrings.foldBothSides
        }
    }
}

/// Content for the reverse side; the common input resolver obtains external media and spaces.
public enum FoldBackContent: Codable, Sendable, Equatable, Hashable {
    case same
    case mirrored
    case color(ColorContent)
    case space(UUID)

}

public struct FoldEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var amountPercent: Double
    public var creaseX: Double
    public var creaseY: Double
    public var creaseAngleDegrees: Double
    public var side: FoldSide
    public var curvatureWidth: Double
    public var perspective: Double
    public var backBrightnessPercent: Double
    public var backContent: FoldBackContent
    public var backPositionX: Double
    public var backPositionY: Double
    public var backSizePercent: Double
    public var opacity: SurfaceDistanceOpacity
    public var lensBlur: SurfaceDistanceBlur

    public init(amountPercent: Double, creaseX: Double, creaseY: Double, creaseAngleDegrees: Double,
                side: FoldSide, curvatureWidth: Double, perspective: Double, backBrightnessPercent: Double,
                backContent: FoldBackContent, backPositionX: Double, backPositionY: Double, backSizePercent: Double,
                opacity: SurfaceDistanceOpacity, lensBlur: SurfaceDistanceBlur) {
        self.amountPercent = amountPercent
        self.creaseX = creaseX
        self.creaseY = creaseY
        self.creaseAngleDegrees = creaseAngleDegrees
        self.side = side
        self.curvatureWidth = curvatureWidth
        self.perspective = perspective
        self.backBrightnessPercent = backBrightnessPercent
        self.backContent = backContent
        self.backPositionX = backPositionX
        self.backPositionY = backPositionY
        self.backSizePercent = backSizePercent
        self.opacity = opacity
        self.lensBlur = lensBlur
    }
}

extension FoldEffectSettings {
    static var editableChoiceDefinitions: [EffectChoiceDefinition<Self>] {
        [EffectChoiceDefinition("fold.side", \FoldEffectSettings.side)]
    }

    private static var backInput: (fields: [WalavideoAPI.EffectCreationField], decode: ([String: WalavideoAPI.EditFieldValue]) -> FoldBackContent?) {
        let kind = EffectInput<String>.text("fold.backType", name: WStrings.foldBackKind,
            choices: ["same", "mirrored", "media", "space"],
            choiceNames: ["same": WStrings.surfaceUnchanged, "mirrored": WStrings.invert,
                          "media": WStrings.imageVideo, "space": WStrings.space], isConstructionOnly: true)
        let media = EffectInput<ColorContent>.color("fold.backMedia", requiredWhen: .init(key: "fold.backType", value: "media"))
        let space = EffectInput<String>.space("fold.backSpace", requiredWhen: .init(key: "fold.backType", value: "space"))
        return ([kind.field, media.field, space.field], { values in
            switch kind.read(values) {
            case "same": return .same
            case "mirrored": return .mirrored
            case "media":
                guard let content = media.read(values), content.kind == .media,
                      let ref = content.media.media, [.image, .vectorImage, .video].contains(ref.kind) else { return nil }
                return .color(content)
            case "space":
                guard let value = space.read(values), let id = UUID(uuidString: value) else { return nil }
                return .space(id)
            default: return nil
            }
        })
    }

    static var backDefinition: WalavideoAPI.EffectVariantDefinition {
        let input = backInput
        return .init(key: "fold.backType", fields: input.fields, read: { effect in
            guard case let .video(video) = effect, case let .fold(settings) = video.settings else { return nil }
            switch settings.backContent {
            case .same: return ["fold.backType": .text("same")]
            case .mirrored: return ["fold.backType": .text("mirrored")]
            case let .color(content): return ["fold.backType": .text("media"), "fold.backMedia": .color(content)]
            case let .space(id): return ["fold.backType": .text("space"), "fold.backSpace": .text(id.uuidString)]
            }
        }, write: { effect, values in
            guard let content = input.decode(values), case var .video(video) = effect,
                  case var .fold(settings) = video.settings else { return false }
            settings.backContent = content
            video.settings = .fold(settings)
            effect = .video(video)
            return true
        }, select: { _, choice, supplied in
            switch choice {
            case "same", "mirrored": return ["fold.backType": .text(choice)]
            case "media":
                guard let supplied, case .color = supplied else { return nil }
                return ["fold.backType": .text(choice), "fold.backMedia": supplied]
            case "space":
                guard let supplied, case .text = supplied else { return nil }
                return ["fold.backType": .text(choice), "fold.backSpace": supplied]
            default: return nil
            }
        })
    }

    static var creationDefinition: WalavideoAPI.EffectCreationDefinition {
        let enabled = EffectEnabledInput()
        let amount = EffectInput<Double>.number("fold.amount", name: WStrings.foldOpening, guidance: "Percent; positive folds toward the front, negative toward the back. Range: -100 through 100.")
        let x = EffectInput<Double>.number("fold.creaseX", name: WStrings.foldCreaseX, group: WStrings.foldCrease)
        let y = EffectInput<Double>.number("fold.creaseY", name: WStrings.foldCreaseY, group: WStrings.foldCrease)
        let angle = EffectInput<Double>.number("fold.creaseAngle", name: WStrings.angle, group: WStrings.foldCrease)
        let side = EffectInput<FoldSide>.choice("fold.side", name: WStrings.foldDirection,
                                               choiceName: { $0.displayName })
        let width = EffectInput<Double>.number("fold.curvatureWidth", name: WStrings.foldCurvature, group: WStrings.foldCrease)
        let perspective = EffectInput<Double>.number("fold.perspective", name: WStrings.foldPerspective)
        let back = backInput
        let brightness = EffectInput<Double>.number("fold.backBrightness", name: WStrings.foldBackBrightness)
        let backX = EffectInput<Double>.number("fold.backPositionX", name: WStrings.foldCreaseX)
        let backY = EffectInput<Double>.number("fold.backPositionY", name: WStrings.foldCreaseY)
        let backSize = EffectInput<Double>.number("fold.backSize", name: WStrings.size)
        let opacityStrength = EffectInput<Double>.number("fold.opacityStrength", name: WStrings.depthFadeStrength, guidance: "Opacity-change strength in percent; zero preserves the input opacity.")
        let opacityStart = EffectInput<Double>.number("fold.opacityStart", name: WStrings.depthFadeStart)
        let opacityEnd = EffectInput<Double>.number("fold.opacityEnd", name: WStrings.depthFadeEnd)
        let opacityCurve = EffectInput<MotionCurve>.curve("opacity.curve", name: WStrings.depthFadeCurve)
        let blurEnabled = EffectInput<Bool>.boolean("fold.blur.enabled")
        let blurStrength = EffectInput<Double>.number("fold.blurStrength", name: WStrings.surfaceLensStrength)
        let blurStart = EffectInput<Double>.number("fold.blurStart", name: WStrings.surfaceLensStart)
        let blurMaximum = EffectInput<Double>.number("fold.blurMaximum", name: WStrings.surfaceLensMaximum)
        let blurCurve = EffectInput<MotionCurve>.curve("blur.curve", name: WStrings.surfaceLensCurve)
        return .init([amount.field, x.field, y.field, angle.field, side.field, width.field,
            perspective.field] + back.fields + [brightness.field,
            backX.field, backY.field, backSize.field, opacityStrength.field,
            opacityStart.field, opacityEnd.field, opacityCurve.field, blurEnabled.field, blurStrength.field, blurStart.field, blurMaximum.field,
            blurCurve.field]) { values in
            guard let enabled = enabled.read(values), let amount = amount.read(values), let x = x.read(values),
                  let y = y.read(values), let angle = angle.read(values), let side = side.read(values),
                  let width = width.read(values), let perspective = perspective.read(values),
                  let backContent = back.decode(values), let brightness = brightness.read(values), let backX = backX.read(values),
                  let backY = backY.read(values), let backSize = backSize.read(values),
                  let opacityStrength = opacityStrength.read(values),
                  let opacityStart = opacityStart.read(values), let opacityEnd = opacityEnd.read(values),
                  opacityStart.isFinite, opacityEnd.isFinite, (opacityStrength == 0 || opacityEnd > opacityStart),
                  let opacityCurve = opacityCurve.read(values),
                  let blurEnabled = blurEnabled.read(values), let blurStrength = blurStrength.read(values),
                  let blurStart = blurStart.read(values), let blurMaximum = blurMaximum.read(values),
                  blurStart.isFinite, blurMaximum.isFinite, (!blurEnabled || blurStrength == 0 || blurMaximum > blurStart),
                  let blurCurve = blurCurve.read(values) else { return nil }
            let opacity = SurfaceDistanceOpacity(strengthPercent: opacityStrength,
                                                 startDistance: opacityStart, endDistance: opacityEnd, curve: opacityCurve)
            let blur = SurfaceDistanceBlur(isEnabled: blurEnabled, strengthPercent: blurStrength,
                                           startDistance: blurStart, maximumDistance: blurMaximum, curve: blurCurve)
            return .video(VideoEffect(isEnabled: enabled, settings: .fold(.init(amountPercent: amount,
                creaseX: x, creaseY: y, creaseAngleDegrees: angle, side: side, curvatureWidth: width,
                perspective: perspective, backBrightnessPercent: brightness, backContent: backContent,
                backPositionX: backX, backPositionY: backY, backSizePercent: backSize, opacity: opacity, lensBlur: blur))))
        }
    }
}

public enum AdhesionSide: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case front, back

    var displayName: String {
        switch self {
        case .front: WStrings.surfaceNear
        case .back: WStrings.surfaceFar
        }
    }
}

public enum AdhesionContact: Codable, Sendable, Equatable, Hashable {
    case shape(ShapeSpec, positionX: Double, positionY: Double, rotationDegrees: Double)
    case map(DisplacementMapSource, playback: DisplacementPlayback, placement: NumericalMapPlacement)
}

public struct AdhesionEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var amountPercent: Double
    public var side: AdhesionSide
    public var strength: Double
    public var contact: AdhesionContact
    public var opacity: SurfaceDistanceOpacity
    public var lensBlur: SurfaceDistanceBlur

    public init(amountPercent: Double, side: AdhesionSide, strength: Double, contact: AdhesionContact,
                opacity: SurfaceDistanceOpacity, lensBlur: SurfaceDistanceBlur) {
        self.amountPercent = amountPercent
        self.side = side
        self.strength = strength
        self.contact = contact
        self.opacity = opacity
        self.lensBlur = lensBlur
    }
}

extension AdhesionEffectSettings {
    static var editableChoiceDefinitions: [EffectChoiceDefinition<Self>] {
        [EffectChoiceDefinition("adhesion.side", \AdhesionEffectSettings.side)]
    }

    private static var contactInput: (fields: [WalavideoAPI.EffectCreationField], decode: ([String: WalavideoAPI.EditFieldValue]) -> AdhesionContact?) {
        let contact = EffectInput<String>.text("adhesion.contact", name: WStrings.adhesionOriginKind,
            choices: ["shape", "map", "space"], choiceNames: ["shape": WStrings.shape, "map": WStrings.imageVideo, "space": WStrings.space], isConstructionOnly: true)
        let shapeCondition = WalavideoAPI.EffectCreationField.Condition(key: "adhesion.contact", value: "shape")
        let inputCondition = WalavideoAPI.EffectCreationField.Condition(key: "adhesion.contact", value: "map")
        let spaceCondition = WalavideoAPI.EffectCreationField.Condition(key: "adhesion.contact", value: "space")
        let mapCondition = WalavideoAPI.EffectCreationField.Condition(key: "adhesion.contact", values: ["map", "space"])
        let shape = EffectInput<ShapeSpec>.shape("adhesion.shape", requiredWhen: shapeCondition)
        let x = EffectInput<Double>.number("adhesion.contactX", name: WStrings.adhesionOriginX, requiredWhen: shapeCondition)
        let y = EffectInput<Double>.number("adhesion.contactY", name: WStrings.adhesionOriginY, requiredWhen: shapeCondition)
        let angle = EffectInput<Double>.number("adhesion.contactAngle", name: WStrings.adhesionOriginRotation, requiredWhen: shapeCondition)
        let input = EffectInput<(DisplacementMapSource, DisplacementPlayback)>.imageInput("adhesion.input", requiredWhen: inputCondition)
        let space = EffectInput<String>.space("adhesion.space", requiredWhen: spaceCondition)
        let offset = EffectInput<Double>.number("adhesion.sourceOffsetSeconds", requiredWhen: spaceCondition)
        let speed = EffectInput<Double>.number("adhesion.speedPercent", requiredWhen: spaceCondition)
        let tail = EffectInput<MediaTailMode>.choice("adhesion.tailMode", isConstructionOnly: true, requiredWhen: spaceCondition)
        let mapX = EffectInput<Double>.number("adhesion.mapX", name: WStrings.adhesionOriginX, requiredWhen: mapCondition)
        let mapY = EffectInput<Double>.number("adhesion.mapY", name: WStrings.adhesionOriginY, requiredWhen: mapCondition)
        let mapAngle = EffectInput<Double>.number("adhesion.mapAngle", name: WStrings.adhesionOriginRotation, requiredWhen: mapCondition)
        let mapSize = EffectInput<Double>.number("adhesion.mapSize", requiredWhen: mapCondition)
        let mapAspect = EffectInput<Double>.number("adhesion.mapAspect", requiredWhen: mapCondition)
        let mapFits = EffectInput<Bool>.boolean("adhesion.mapFitsObjectBounds", requiredWhen: mapCondition)
        let fields = [contact.field, shape.field, x.field, y.field, angle.field, input.field, space.field, offset.field, speed.field,
                      tail.field, mapX.field, mapY.field, mapAngle.field, mapSize.field, mapAspect.field, mapFits.field]
        return (fields, { values in
            guard let contactValue = contact.read(values) else { return nil }
            let result: AdhesionContact
            switch contactValue {
            case "shape":
                guard let shape = shape.read(values), let x = x.read(values), let y = y.read(values),
                      let angle = angle.read(values) else { return nil }
                result = .shape(shape, positionX: x, positionY: y, rotationDegrees: angle)
            case "map", "space":
                let source: DisplacementMapSource
                let playback: DisplacementPlayback
                if contactValue == "map" {
                    guard let input = input.read(values) else { return nil }
                    (source, playback) = input
                } else {
                    guard let value = space.read(values), let id = UUID(uuidString: value),
                          let offset = offset.read(values), let speed = speed.read(values), let tail = tail.read(values) else { return nil }
                    source = .space(id)
                    playback = .init(sourceOffsetSeconds: offset, speedPercent: speed, tailMode: tail)
                }
                guard let x = mapX.read(values), let y = mapY.read(values),
                      let angle = mapAngle.read(values), let size = mapSize.read(values),
                      let aspect = mapAspect.read(values), let fits = mapFits.read(values) else { return nil }
                result = .map(source, playback: playback,
                               placement: .init(x: x, y: y, rotationDegrees: angle, size: size,
                                                aspect: aspect, fitsObjectBounds: fits))
            default: return nil
            }
            return result
        })
    }

    static var contactDefinition: WalavideoAPI.EffectVariantDefinition {
        let input = contactInput
        return .init(key: "adhesion.contact", fields: input.fields, read: { effect in
            guard case let .video(video) = effect, case let .adhesion(settings) = video.settings else { return nil }
            switch settings.contact {
            case let .shape(shape, x, y, angle):
                return ["adhesion.contact": .text("shape"), "adhesion.shape": .shape(shape),
                        "adhesion.contactX": .number(x), "adhesion.contactY": .number(y),
                        "adhesion.contactAngle": .number(angle)]
            case let .map(source, playback, placement):
                var values: [String: WalavideoAPI.EditFieldValue] = [
                    "adhesion.mapX": .number(placement.x), "adhesion.mapY": .number(placement.y),
                    "adhesion.mapAngle": .number(placement.rotationDegrees), "adhesion.mapSize": .number(placement.size),
                    "adhesion.mapAspect": .number(placement.aspect), "adhesion.mapFitsObjectBounds": .boolean(placement.fitsObjectBounds)]
                switch source {
                case .image:
                    values["adhesion.contact"] = .text("map")
                    values["adhesion.input"] = .imageInput(source, playback)
                case let .space(id):
                    guard let id else { return nil }
                    values["adhesion.contact"] = .text("space")
                    values["adhesion.space"] = .text(id.uuidString)
                    values["adhesion.sourceOffsetSeconds"] = .number(playback.sourceOffsetSeconds)
                    values["adhesion.speedPercent"] = .number(playback.speedPercent)
                    values["adhesion.tailMode"] = .text(playback.tailMode.rawValue)
                }
                return values
            }
        }, write: { effect, values in
            guard let contact = input.decode(values), case var .video(video) = effect,
                  case var .adhesion(settings) = video.settings else { return false }
            settings.contact = contact
            video.settings = .adhesion(settings)
            effect = .video(video)
            return true
        }, select: { effect, choice, supplied in
            guard case let .video(video) = effect, case let .adhesion(settings) = video.settings else { return nil }
            var placement = NumericalMapPlacement()
            var playback = DisplacementPlayback()
            var shape = ShapeSpec()
            switch settings.contact {
            case let .shape(current, x, y, angle):
                shape = current
                placement.x = x; placement.y = y; placement.rotationDegrees = angle
            case let .map(_, currentPlayback, currentPlacement):
                playback = currentPlayback; placement = currentPlacement
            }
            switch choice {
            case "shape":
                return ["adhesion.contact": .text(choice), "adhesion.shape": .shape(shape),
                        "adhesion.contactX": .number(placement.x), "adhesion.contactY": .number(placement.y),
                        "adhesion.contactAngle": .number(placement.rotationDegrees)]
            case "map", "space":
                var values: [String: WalavideoAPI.EditFieldValue] = [
                    "adhesion.contact": .text(choice), "adhesion.mapX": .number(placement.x),
                    "adhesion.mapY": .number(placement.y), "adhesion.mapAngle": .number(placement.rotationDegrees),
                    "adhesion.mapSize": .number(placement.size), "adhesion.mapAspect": .number(placement.aspect),
                    "adhesion.mapFitsObjectBounds": .boolean(placement.fitsObjectBounds)]
                if choice == "map", case let .imageInput(source, _)? = supplied {
                    values["adhesion.input"] = .imageInput(source, playback)
                } else if choice == "space", case let .text(id)? = supplied {
                    values["adhesion.space"] = .text(id)
                    values["adhesion.sourceOffsetSeconds"] = .number(playback.sourceOffsetSeconds)
                    values["adhesion.speedPercent"] = .number(playback.speedPercent)
                    values["adhesion.tailMode"] = .text(playback.tailMode.rawValue)
                } else { return nil }
                return values
            default: return nil
            }
        })
    }

    static var creationDefinition: WalavideoAPI.EffectCreationDefinition {
        let enabled = EffectEnabledInput()
        let amount = EffectInput<Double>.number("adhesion.amount", name: WStrings.adhesionAmount, guidance: "Percent; at 100 the surface is flat against the plane. Range: 0 through 100.")
        let side = EffectInput<AdhesionSide>.choice("adhesion.side", name: WStrings.adhesionPeelDirection,
            guidance: "front is Z-; back is Z+.", choiceName: { $0.displayName })
        let strength = EffectInput<Double>.number("adhesion.strength", name: WStrings.effectStrength)
        let contact = contactInput
        let opacityStrength = EffectInput<Double>.number("adhesion.opacityStrength", name: WStrings.depthFadeStrength, guidance: "Opacity-change strength in percent; zero preserves the input opacity.")
        let opacityStart = EffectInput<Double>.number("adhesion.opacityStart", name: WStrings.depthFadeStart)
        let opacityEnd = EffectInput<Double>.number("adhesion.opacityEnd", name: WStrings.depthFadeEnd)
        let opacityCurve = EffectInput<MotionCurve>.curve("opacity.curve", name: WStrings.depthFadeCurve)
        let blurEnabled = EffectInput<Bool>.boolean("adhesion.blur.enabled")
        let blurStrength = EffectInput<Double>.number("adhesion.blurStrength", name: WStrings.surfaceLensStrength)
        let blurStart = EffectInput<Double>.number("adhesion.blurStart", name: WStrings.surfaceLensStart)
        let blurMaximum = EffectInput<Double>.number("adhesion.blurMaximum", name: WStrings.surfaceLensMaximum)
        let blurCurve = EffectInput<MotionCurve>.curve("blur.curve", name: WStrings.surfaceLensCurve)
        return .init([amount.field, side.field, strength.field] + contact.fields +
            [opacityStrength.field, opacityStart.field, opacityEnd.field, opacityCurve.field, blurEnabled.field,
             blurStrength.field, blurStart.field, blurMaximum.field, blurCurve.field]) { values in
            guard let enabled = enabled.read(values), let amount = amount.read(values), let side = side.read(values),
                  let strength = strength.read(values), let contact = contact.decode(values),
                  let opacityStrength = opacityStrength.read(values),
                  let opacityStart = opacityStart.read(values), let opacityEnd = opacityEnd.read(values),
                  opacityStart.isFinite, opacityEnd.isFinite, (opacityStrength == 0 || opacityEnd > opacityStart),
                  let opacityCurve = opacityCurve.read(values),
                  let blurEnabled = blurEnabled.read(values), let blurStrength = blurStrength.read(values),
                  let blurStart = blurStart.read(values), let blurMaximum = blurMaximum.read(values),
                  blurStart.isFinite, blurMaximum.isFinite, (!blurEnabled || blurStrength == 0 || blurMaximum > blurStart),
                  let blurCurve = blurCurve.read(values) else { return nil }
            let opacity = SurfaceDistanceOpacity(strengthPercent: opacityStrength,
                                                 startDistance: opacityStart, endDistance: opacityEnd, curve: opacityCurve)
            let blur = SurfaceDistanceBlur(isEnabled: blurEnabled, strengthPercent: blurStrength,
                                           startDistance: blurStart, maximumDistance: blurMaximum, curve: blurCurve)
            return .video(VideoEffect(isEnabled: enabled, settings: .adhesion(.init(amountPercent: amount, side: side,
                strength: strength, contact: contact, opacity: opacity, lensBlur: blur))))
        }
    }
}

extension VideoEffectSettings {
    var surfaceDistanceBlur: SurfaceDistanceBlur? {
        switch self {
        case let .fold(settings): settings.lensBlur
        case let .adhesion(settings): settings.lensBlur
        default: nil
        }
    }
}

