import CoreGraphics
import Foundation

public extension VideoEffectSettings {
    /// Curves are edited through the same typed address regardless of their owner.
    var editableCurves: [String: MotionCurve] {
        switch self {
        case let .lensBlur(settings): ["distribution": settings.curve]
        case let .contourMorph(settings): ["distribution": settings.distribution]
        case let .fold(settings): ["opacity.curve": settings.opacity.curve, "blur.curve": settings.lensBlur.curve]
        case let .adhesion(settings): ["opacity.curve": settings.opacity.curve, "blur.curve": settings.lensBlur.curve]
        default: [:]
        }
    }

    @discardableResult
    mutating func setEditableCurve(_ curve: MotionCurve, for key: String) -> Bool {
        guard MotionCurve(validating: curve.points) != nil else { return false }
        switch self {
        case var .lensBlur(settings) where key == "distribution":
            settings.curve = curve; self = .lensBlur(settings)
        case var .contourMorph(settings) where key == "distribution":
            settings.distribution = curve; self = .contourMorph(settings)
        case var .fold(settings):
            switch key {
            case "opacity.curve": settings.opacity.curve = curve
            case "blur.curve": settings.lensBlur.curve = curve
            default: return false
            }
            self = .fold(settings)
        case var .adhesion(settings):
            switch key {
            case "opacity.curve": settings.opacity.curve = curve
            case "blur.curve": settings.lensBlur.curve = curve
            default: return false
            }
            self = .adhesion(settings)
        default:
            return false
        }
        return true
    }
}

private extension FlipEffectSettings {
    static var editableNumberPaths: [String: WritableKeyPath<FlipEffectSettings, CGFloat>] {
        ["flip.centerX": \.center.x, "flip.centerY": \.center.y]
    }
}

struct EffectChoiceDefinition<Settings> {
    let key: String
    let choices: [String]
    private let read: (Settings) -> String
    private let write: (inout Settings, String) -> Bool

    init<Value: RawRepresentable & CaseIterable>(_ key: String, _ path: WritableKeyPath<Settings, Value>)
    where Value.RawValue == String {
        self.key = key
        choices = Value.allCases.map(\.rawValue)
        read = { $0[keyPath: path].rawValue }
        write = { settings, raw in
            guard let value = Value(rawValue: raw) else { return false }
            settings[keyPath: path] = value
            return true
        }
    }

    func value(in settings: Settings) -> String { read(settings) }

    @discardableResult
    func set(_ value: String, in settings: inout Settings) -> Bool { write(&settings, value) }
}

private struct EffectBooleanAccess {
    var values: [String: Bool] = [:]
    var write: (key: String, value: Bool)?
    var assigned = false

    mutating func value(_ key: String, _ value: inout Bool) {
        if let write {
            guard key == write.key else { return }
            value = write.value
            assigned = true
        } else {
            values[key] = value
        }
    }
}

public extension ObjectEffect {
    func normalizedEditableField(_ value: WalavideoAPI.EditFieldValue, for key: String) -> WalavideoAPI.EditFieldValue? {
        var copy = self
        guard copy.setEditableField(value, for: key) else { return nil }
        return copy.editableFields[key]
    }

    var editableChoiceOptions: [String: [String]] {
        editableChoices.mapValues { $0.options }
    }

    var editableFields: [String: WalavideoAPI.EditFieldValue] {
        var fields = editableBooleanFields.mapValues(WalavideoAPI.EditFieldValue.boolean)
        fields.merge(editableChoiceFields.mapValues(WalavideoAPI.EditFieldValue.text)) { current, _ in current }
        if case let .video(effect) = self {
            fields.merge(effect.settings.editableCurves.mapValues(WalavideoAPI.EditFieldValue.curve)) { current, _ in current }
        }
        if case let .video(effect) = self, case let .flip(settings) = effect.settings {
            for (key, path) in FlipEffectSettings.editableNumberPaths {
                fields[key] = .number(Double(settings[keyPath: path]))
            }
        }
        if case let .video(effect) = self, case let .enclosure(settings) = effect.settings {
            fields[EnclosureEffectSettings.layersKey] = .layers(settings.layerIDs)
        }
        return fields
    }

    @discardableResult
    mutating func setEditableField(_ value: WalavideoAPI.EditFieldValue, for key: String) -> Bool {
        switch value {
        case let .boolean(value):
            return setEditableBoolean(value, for: key)
        case let .text(value):
            return setEditableChoice(value, for: key)
        case let .curve(value):
            guard case var .video(effect) = self, effect.settings.setEditableCurve(value, for: key) else { return false }
            self = .video(effect)
            return true
        case let .layers(value):
            // Each layer is referenced once; the project's validation rejects unknown layers and cycles.
            guard Set(value).count == value.count, case var .video(effect) = self,
                  case var .enclosure(settings) = effect.settings, key == EnclosureEffectSettings.layersKey else { return false }
            settings.layerIDs = value
            effect.settings = .enclosure(settings)
            self = .video(effect)
            return true
        case .color, .shape, .imageInput:
            return false
        case let .number(value):
            guard value.isFinite, case var .video(effect) = self, case var .flip(settings) = effect.settings,
                  let path = FlipEffectSettings.editableNumberPaths[key] else { return false }
            settings[keyPath: path] = CGFloat(value)
            effect.settings = .flip(settings)
            self = .video(effect)
            return true
        }
    }

    private var editableChoiceFields: [String: String] {
        editableChoices.mapValues { $0.value }
    }

    private var editableChoices: [String: (value: String, options: [String])] {
        func values<Settings>(_ definitions: [EffectChoiceDefinition<Settings>], _ settings: Settings)
            -> [String: (value: String, options: [String])] {
            Dictionary(uniqueKeysWithValues: definitions.map { ($0.key, ($0.value(in: settings), $0.choices)) })
        }
        guard case let .video(effect) = self else { return [:] }
        switch effect.settings {
        case let .mosaic(settings): return values(MosaicSettings.editableChoiceDefinitions, settings)
        case let .fold(settings): return values(FoldEffectSettings.editableChoiceDefinitions, settings)
        case let .adhesion(settings): return values(AdhesionEffectSettings.editableChoiceDefinitions, settings)
        case let .enclosure(settings): return values(EnclosureEffectSettings.editableChoiceDefinitions, settings)
        default: return [:]
        }
    }

    @discardableResult
    private mutating func setEditableChoice(_ value: String, for key: String) -> Bool {
        func set<Settings>(_ definitions: [EffectChoiceDefinition<Settings>], _ settings: inout Settings) -> Bool {
            guard let definition = definitions.first(where: { $0.key == key }) else { return false }
            return definition.set(value, in: &settings)
        }
        guard case var .video(effect) = self else { return false }
        switch effect.settings {
        case var .mosaic(settings):
            guard set(MosaicSettings.editableChoiceDefinitions, &settings) else { return false }
            effect.settings = .mosaic(settings)
        case var .fold(settings):
            guard set(FoldEffectSettings.editableChoiceDefinitions, &settings) else { return false }
            effect.settings = .fold(settings)
        case var .adhesion(settings):
            guard set(AdhesionEffectSettings.editableChoiceDefinitions, &settings) else { return false }
            effect.settings = .adhesion(settings)
        case var .enclosure(settings):
            guard set(EnclosureEffectSettings.editableChoiceDefinitions, &settings) else { return false }
            effect.settings = .enclosure(settings)
        default: return false
        }
        self = .video(effect)
        return true
    }

    private var editableBooleanFields: [String: Bool] {
        var copy = self
        var access = EffectBooleanAccess()
        copy.visitEditableBooleans(&access)
        return access.values
    }

    @discardableResult
    private mutating func setEditableBoolean(_ value: Bool, for key: String) -> Bool {
        var access = EffectBooleanAccess(write: (key, value))
        visitEditableBooleans(&access)
        return access.assigned
    }

    private mutating func visitEditableBooleans(_ access: inout EffectBooleanAccess) {
        switch self {
        case var .speed(effect):
            access.value("speed.preservesPitch", &effect.preservesPitch)
            self = .speed(effect)
        case var .video(effect):
            switch effect.settings {
            case var .mosaic(settings):
                access.value("mosaic.fixesDrawingBounds", &settings.fixesDrawingBounds)
                effect.settings = .mosaic(settings)
            case var .position(settings):
                access.value("position.boundaryFollowsMovement", &settings.boundaryFollowsMovement)
                access.value("position.boundaryFollowsScale", &settings.boundaryFollowsScale)
                access.value("position.boundaryFollowsRotation", &settings.boundaryFollowsRotation)
                effect.settings = .position(settings)
            case var .flip(settings):
                access.value("flip.horizontal", &settings.flipHorizontal)
                access.value("flip.vertical", &settings.flipVertical)
                effect.settings = .flip(settings)
            case var .contourBoundary(settings):
                access.value("contourBoundary.usesVisualSize", &settings.usesVisualSize)
                effect.settings = .contourBoundary(settings)
            case var .clipping(settings):
                access.value("clipping.extendsEdges", &settings.extendsEdges)
                effect.settings = .clipping(settings)
            case var .enclosure(settings):
                settings.visitEditableBooleans { access.value($0, &$1) }
                effect.settings = .enclosure(settings)
            case var .blur(settings):
                access.value("blur.extendsEdges", &settings.extendsEdges)
                effect.settings = .blur(settings)
            case var .vectorFieldWarp(settings):
                access.value("vectorFieldWarp.includesInObjectBounds", &settings.includesInObjectBounds)
                effect.settings = .vectorFieldWarp(settings)
            case var .meshWarp(settings):
                access.value("meshWarp.includesInObjectBounds", &settings.includesInObjectBounds)
                effect.settings = .meshWarp(settings)
            case var .fold(settings):
                access.value("fold.blur.enabled", &settings.lensBlur.isEnabled)
                effect.settings = .fold(settings)
            case var .adhesion(settings):
                access.value("adhesion.blur.enabled", &settings.lensBlur.isEnabled)
                if case let .map(source, playback, storedPlacement) = settings.contact {
                    var placement = storedPlacement
                    access.value("adhesion.mapFitsObjectBounds", &placement.fitsObjectBounds)
                    settings.contact = .map(source, playback: playback, placement: placement)
                }
                effect.settings = .adhesion(settings)
            default:
                break
            }
            self = .video(effect)
        case .audio:
            break
        }
    }
}
