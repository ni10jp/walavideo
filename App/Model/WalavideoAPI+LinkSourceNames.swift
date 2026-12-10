import Foundation
import WalavideoCore

@MainActor
extension WalavideoAPI {
    static func linkSourceName(of port: GraphPort, in space: Space) -> String? {
        switch port.key {
        case SpaceDimension.width.rawValue: return WStrings.width
        case SpaceDimension.height.rawValue: return WStrings.height
        case SpaceOutputMeasurement.volume.rawValue, GraphFieldKey.layerVolume: return WStrings.volume
        case SpaceOutputMeasurement.brightness.rawValue: return WStrings.lightBrightness
        case GraphFieldKey.spaceBackgroundOpacity, GraphFieldKey.layerOpacity: return WStrings.opacity
        case GraphCalculation.resultKey: return WStrings.graphResult
        case GraphFieldKey.objectBoundaryCornerRadius: return WStrings.objectBoundaryCornerRadius
        case GraphFieldKey.spaceSpeakers: return WStrings.speakingCharacters
        default: break
        }
        // A layer gives the boundary of its visible object under the same names as the object.
        if let boundary = ObjectBoundaryComponent(rawValue: port.key) { return boundary.displayName }
        guard let object = space.timeline.find(port.owner) else { return nil }
        if port.key == GraphFieldKey.variableValue { return WalavideoObjectDisplayName.displayName(for: object) }
        // The names the inspector shows for these fields (2026-12-05, the design lead: use them as they are).
        switch port.key {
        case GraphFieldKey.objectName: return WStrings.name
        case GraphFieldKey.objectMemo: return WStrings.notes
        case GraphFieldKey.subtitle: return WStrings.subtitle
        case GraphFieldKey.textContent: return WStrings.text
        default: break
        }
        if let text = object.text,
           text.spans.contains(where: { GraphFieldKey.textSpanFont($0.id) == port.key })
            || text.characterGroups.contains(where: { GraphFieldKey.textCharacterGroupFont($0.id) == port.key }) {
            return WStrings.font
        }
        // A warp point's numbers are named by their Core definition under the point's own name.
        if let id = EffectAnimationKey.referencedEffectID(in: port.key),
           let effect = object.allEffects.first(where: { $0.id == id }),
           case let parts = port.key.dropFirst(EffectAnimationKey.prefix(id).count).split(separator: "."),
           parts.count == 4, parts[1] == "point", let pointID = UUID(uuidString: String(parts[2])),
           let name = WalavideoAPI.numericPresentation(of: object, key: port.key)?.name {
            switch effect.video?.settings {
            case let .meshWarp(settings):
                return settings.points.firstIndex(where: { $0.id == pointID })
                    .map { [WStrings.meshWarpPoint(($0 + 1).formatted()), name].joined(separator: " / ") }
            case let .vectorFieldWarp(settings):
                return settings.points.firstIndex(where: { $0.id == pointID })
                    .map { [WStrings.vectorWarpPoint(($0 + 1).formatted()), name].joined(separator: " / ") }
            default: break
            }
        }
        if let name = WalavideoAPI.numericPresentation(of: object, key: port.key)?.name { return name }
        // A variable font's axes are named by the font itself.
        if let text = object.text, let span = text.spans.first(where: { port.key.hasPrefix(TextAnimationKey.prefix($0.id)) }),
           let axis = TextFontCatalog.axes(for: span.style.font).first(where: { TextAnimationKey.axis($0.identifier, spanID: span.id) == port.key }) {
            return axis.name
        }
        let components = port.key.split(separator: ".")
        if let channel = components.last {
            let colorName: String?
            switch channel {
            case "alpha": colorName = WStrings.opacity
            case "lightness": colorName = WStrings.lightness
            case "chroma": colorName = WStrings.chroma
            case "hue": colorName = WStrings.hue
            case "brightness": colorName = WStrings.brightness
            case "saturation": colorName = WStrings.saturation
            case "red": colorName = WStrings.red
            case "green": colorName = WStrings.green
            case "blue": colorName = WStrings.blue
            default: colorName = nil
            }
            if let colorName, components.contains("color") || components.contains("darkColor") {
                let model = components.dropLast().last
                let family: String? = ["oklch", "rgb", "hsb"].contains(model ?? "") ? model?.uppercased() : nil
                let part: String? = object.allEffects.first(where: { $0.id == EffectAnimationKey.referencedEffectID(in: port.key) })?.typeID == .binarize
                    ? (components.contains("darkColor") ? WStrings.binarizeDarkColor : WStrings.binarizeBrightColor) : nil
                return [part, family, colorName].compactMap { $0 }.joined(separator: " / ")
            }
        }
        for part in object.colorParts {
            switch port.key {
            case part.target.rawValue: return WStrings.typeLabel
            case part.target.mediaKey: return WStrings.file
            case part.target.alphaPropertyKey: return WStrings.opacity
            case part.target.gradientCenterX: return WStrings.centreX
            case part.target.gradientCenterY: return WStrings.centreY
            case part.target.gradientAngle: return WStrings.angle
            default: break
            }
        }
        guard let id = EffectAnimationKey.referencedEffectID(in: port.key),
              let effect = object.allEffects.first(where: { $0.id == id }) else { return nil }
        let key = String(port.key.dropFirst(EffectAnimationKey.prefix(id).count))
        if let name = WalavideoAPI.effectCreationDefinition(effect.typeID)?.fields.first(where: { $0.key == key })?.name {
            return name
        }
        return effectFieldName(key, effect: effect)
    }


    /// The effects' fields that are not numbers, which have no number definition to name them.
    private static func effectFieldName(_ key: String, effect: ObjectEffect) -> String? {
        switch key {
        case "vectorFieldWarp.iterations": return WStrings.warpIterations
        // The displacement map's inspector names its image "ファイル"; other effects show no row for it.
        case "input.media": return effect.typeID == .displacementMap ? WStrings.file : nil
        default: return nil
        }
    }
}
