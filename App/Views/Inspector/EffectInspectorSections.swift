import AppKit
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import WalavideoCore
import WalavideoUI

extension UTType {
    static let walavideoEffects = UTType(exportedAs: "dev.walavideo.effects", conformingTo: .data)
}

extension ObjectEffect: @retroactive Transferable {
    public static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .walavideoEffects)
    }
}

extension EffectTransfer: @retroactive Transferable {
    public static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .walavideoEffects)
    }
}

struct EffectCatalogRequest: Identifiable, Equatable {
    let id = UUID()
    let primaryObjectID: UUID?
    let insertionAfterEffectID: UUID?
    let scope: EffectScope
}

enum CockpitModeEffectInitialValues {
    static let values: [EffectTypeID: [String: WalavideoAPI.EditFieldValue]] = [
        .fold: ["isEnabled": .boolean(true), "fold.amount": .number(0), "fold.creaseX": .number(0),
                "fold.creaseY": .number(0), "fold.creaseAngle": .number(0), "fold.side": .text("right"),
                "fold.curvatureWidth": .number(0), "fold.perspective": .number(1), "fold.backType": .text("same"),
                "fold.backBrightness": .number(100), "fold.backPositionX": .number(0), "fold.backPositionY": .number(0),
                "fold.backSize": .number(100), "fold.opacityStrength": .number(0), "fold.opacityStart": .number(0),
                "fold.opacityEnd": .number(100), "opacity.curve": .curve(.linear), "fold.blur.enabled": .boolean(true),
                "fold.blurStrength": .number(0), "fold.blurStart": .number(0), "fold.blurMaximum": .number(100),
                "blur.curve": .curve(.linear)],
        .adhesion: ["isEnabled": .boolean(true), "adhesion.amount": .number(100), "adhesion.side": .text("front"),
                    "adhesion.strength": .number(100), "adhesion.contact": .text("shape"), "adhesion.shape": .shape(ShapeSpec()),
                    "adhesion.contactX": .number(0), "adhesion.contactY": .number(0), "adhesion.contactAngle": .number(0),
                    "adhesion.opacityStrength": .number(0), "adhesion.opacityStart": .number(0), "adhesion.opacityEnd": .number(100),
                    "opacity.curve": .curve(.linear), "adhesion.blur.enabled": .boolean(true), "adhesion.blurStrength": .number(0),
                    "adhesion.blurStart": .number(0), "adhesion.blurMaximum": .number(100), "blur.curve": .curve(.linear)],
        .enclosure: ["isEnabled": .boolean(true), "enclosure.shape": .text("roundedRectangle"),
                     "enclosure.usesUniformPadding": .boolean(true), "enclosure.padding": .number(0),
                     "enclosure.cornerTopLeft.mode": .text("automatic"), "enclosure.cornerTopRight.mode": .text("automatic"),
                     "enclosure.cornerBottomLeft.mode": .text("automatic"), "enclosure.cornerBottomRight.mode": .text("automatic"),
                     "enclosure.usesManualWidth": .boolean(false), "enclosure.usesManualHeight": .boolean(false),
                     "enclosure.usesManualAngle": .boolean(false), "enclosure.usesLegacyCorners": .boolean(false)]
    ]

    /// A required list of layers has no default: Cockpit Mode picks one of `otherLayers`, the space's layers
    /// other than the object's own. Without such a layer the creation fails.
    static func makeEffect(_ typeID: EffectTypeID, otherLayers: [UUID] = []) -> ObjectEffect? {
        var initial = values[typeID]
        let layerFields = WalavideoAPI.effectCreationFields(for: typeID)?.filter { $0.kind == .layers } ?? []
        if !layerFields.isEmpty {
            guard let layer = otherLayers.first else { return nil }
            var filled = initial ?? ["isEnabled": .boolean(true)]
            for field in layerFields { filled[field.key] = .layers([layer]) }
            initial = filled
        }
        return WalavideoAPI.makeEffect(typeID, from: initial)
    }

    /// The layers of the space that holds the object, except the layer holding the object itself.
    @MainActor
    static func otherLayers(of objectID: UUID?, in project: Project) -> [UUID] {
        guard let objectID, let space = WalavideoAPI.space(containingObject: objectID, in: project) else { return [] }
        return space.timeline.layers.filter { layer in !layer.objects.contains { $0.id == objectID } }.map(\.id)
    }
}

enum EffectPasteboard {
    static func write(_ transfer: EffectTransfer, to pasteboard: NSPasteboard = .general) -> Bool {
        guard let data = try? JSONEncoder().encode(transfer) else { return false }
        pasteboard.clearContents()
        return pasteboard.setData(data, forType: .init(UTType.walavideoEffects.identifier))
    }

    static func read(from pasteboard: NSPasteboard = .general) -> EffectTransfer? {
        guard let data = pasteboard.data(forType: .init(UTType.walavideoEffects.identifier)) else { return nil }
        return try? JSONDecoder().decode(EffectTransfer.self, from: data)
    }
}

func effectInspectorDisplayName(_ effect: VideoEffect, in object: Object) -> String {
    guard case let .outline(settings) = effect.settings else { return effect.displayName }
    let key = EffectAnimationKey.width(effect.id)
    guard object.animationTimeline?.properties[key] == nil else { return WStrings.outline }
    return WStrings.outlineValuePx(String(describing: settings.width.formatted(.number.precision(.fractionLength(0...2)))))
}

struct EffectsInspectorSection: View {
    @Binding var object: Object
    @Bindable var model: EditorModel
    var scope: EffectScope = .image

    private var selectionOrder: [UUID] {
        model.selectedEffectIDs(in: object, scope: scope)
    }
    private var selectionIDs: Set<UUID> { Set(selectionOrder) }

    @Environment(\.walavideoLinkDiagramFields) private var diagramFields
    @Environment(\.walavideoInsightEditing) private var insightEditing
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs

    /// The objects presented together; the list operations reach the same positions of all of them.
    private var alongside: [UUID] { targetIDs ?? [] }

    /// Effects are objects of their own in the link diagram, so the list is the inspector's only.
    @ViewBuilder
    var body: some View {
        if diagramFields == nil {
            effectList
                .focusedValue(\.walavideoEffectScope, scope)
            effectActions
        }
    }

    private var effectList: some View {
        WalavideoEditableList(elements: object[effects: scope], selection: Binding<Set<UUID>>(
            get: { selectionIDs },
            set: { model.selectEffects($0, in: object) }
        ), onMove: { sources, destination in
            let effects = object[effects: scope]
            let ids = Set(sources.compactMap { effects.indices.contains($0) ? effects[$0].id : nil })
            model.moveEffects(ids, in: object.id, alongside: alongside, to: destination, scope: scope)
        }) { effect in
            row(effect)
                .draggable(containerItemID: effect.id)
        }
        .dragContainer(for: ObjectEffect.self) { draggedEffectID in
            let ids = selectionIDs.contains(draggedEffectID)
                ? selectionIDs
                : [draggedEffectID]
            return object[effects: scope].filter { ids.contains($0.id) }
        }
        .onDeleteCommand(perform: handleDeleteCommand)
        .onKeyPress(.deleteForward, phases: .down) { press in
            handleForwardObjectDelete(press)
        }
        .copyable(copyTransferables)
        .cuttable(for: EffectTransfer.self, action: cutTransferables)
        .pasteDestination(for: EffectTransfer.self) { transfers in
            guard let transfer = transfers.last else { return }
            paste(transfer)
        }
    }

    private var effectActions: some View {
        WalavideoEditableListBar {
            WalavideoEditableListButton(systemName: "plus", name: WStrings.addEffect, action: presentCatalog)
            WalavideoEditableListButton(systemName: "minus", name: WStrings.deleteEffects,
                                        disabled: selectionIDs.isEmpty, action: deleteSelection)
            WalavideoEditableListButton(systemName: "doc.on.doc", name: WStrings.copyEffects,
                                        disabled: selectionIDs.isEmpty, action: copySelection)
            WalavideoEditableListButton(systemName: "clipboard", name: WStrings.pasteEffects,
                                        disabled: EffectPasteboard.read() == nil, action: paste)
        }
    }

    private func row(_ effect: ObjectEffect) -> some View {
        HStack(spacing: 8) {
            Toggle(sources: visibilities(of: effect), isOn: \.self) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .help(effect.isEnabled ? WStrings.hideEffect : WStrings.showEffect)
            .accessibilityLabel(WStrings.showValue(String(describing: rowName(effect))))
            Text(rowName(effect))
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private func rowName(_ effect: ObjectEffect) -> String {
        effect.video.map { effectInspectorDisplayName($0, in: object) } ?? effect.displayName
    }


    private func presentCatalog() {
        if insightEditing {
            model.insight.showPreviewControls(.effectCatalog(.init(primaryObjectID: object.id,
                insertionAfterEffectID: selectionOrder.last, scope: scope)), in: model)
        } else {
            model.presentEffectCatalog(primaryObjectID: object.id, scope: scope)
        }
    }

    /// The visibility of the effect on each object it stands on; the checkbox is mixed where they differ.
    private func visibilities(of effect: ObjectEffect) -> [Binding<Bool>] {
        let effects = WalavideoAPI.correspondingEffect(
            of: effect.id, in: object.id, among: alongside, in: model.project) ?? [:]
        return effects.map { objectID, effectID in
            Binding(
                get: { WalavideoAPI.effect(effectID, in: objectID).value(in: model.project)?.isEnabled ?? false },
                set: { model.setEffectEnabled($0, effectID: effectID, in: objectID) }
            )
        }
    }

    private func deleteSelection() {
        guard !selectionIDs.isEmpty, !EditorModel.isEditingTextInput else { return }
        if model.removeEffects(selectionIDs, from: object.id, alongside: alongside) {
            model.effectSelectionByObjectID[object.id] = nil
        }
    }

    private func copySelection() {
        guard !selectionIDs.isEmpty, !EditorModel.isEditingTextInput else { return }
        _ = EffectPasteboard.write(object.effectTransfer(effectIDs: selectionIDs))
    }

    private func handleDeleteCommand() {
        guard !EditorModel.isEditingTextInput else { return }
        if NSEvent.modifierFlags.contains(.command) {
            deleteObject()
        } else {
            deleteSelection()
        }
    }

    private func handleForwardObjectDelete(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers == .command,
              !EditorModel.isEditingTextInput else { return .ignored }
        deleteObject()
        return .handled
    }

    private func deleteObject() {
        if insightEditing { model.deleteObjects([object.id]) }
        else { model.deleteSelectedObject() }
    }

    private var copyTransferables: [EffectTransfer] {
        guard !selectionIDs.isEmpty, !EditorModel.isEditingTextInput else { return [] }
        return [object.effectTransfer(effectIDs: selectionIDs)]
    }

    private func cutTransferables() -> [EffectTransfer] {
        guard !selectionIDs.isEmpty, !EditorModel.isEditingTextInput else { return [] }
        let transfer = object.effectTransfer(effectIDs: selectionIDs)
        guard model.removeEffects(selectionIDs, from: object.id, alongside: alongside,
                                  actionName: WStrings.cutEffects) else { return [] }
        model.effectSelectionByObjectID[object.id] = nil
        return [transfer]
    }

    private func paste() {
        guard !EditorModel.isEditingTextInput,
              let transfer = EffectPasteboard.read() else { return }
        paste(transfer)
    }

    private func paste(_ transfer: EffectTransfer) {
        guard !EditorModel.isEditingTextInput else { return }
        if insightEditing {
            if let added = model.pasteEffectTransfer(transfer, targetObjectIDs: [object.id],
                primaryObjectID: object.id, insertionAfterEffectID: selectionOrder.last, scope: scope)[object.id] {
                model.selectEffects(Set(added), in: object)
            }
            return
        }
        model.pasteEffectTransfer(
            transfer,
            primaryObjectID: object.id,
            insertionAfterEffectID: selectionOrder.last,
            scope: scope
        )
    }

}

/// エフェクト一覧とは別のFormセクションとして置く。
/// Listの行コンテナにプロパティを入れないことで、List自身のスクロールと
/// 選択を標準のまま保つ。
struct VideoEffectPropertiesInspectorSection: View {
    @Binding var object: Object
    let model: EditorModel
    var scope: EffectScope = .image

    private var firstSelectedID: UUID? {
        model.selectedEffectIDs(in: object, scope: scope).first
    }

    @Environment(\.walavideoLinkDiagramFields) private var diagramFields

    /// Each effect is an object of its own in the link diagram.
    @ViewBuilder
    var body: some View {
        if diagramFields == nil, let firstSelectedID {
            WalavideoEffectProperties(object: $object, effectID: firstSelectedID, model: model)
                .focusedValue(\.walavideoEffectScope, scope)
        }
    }
}

/// The caller supplies an effect UUID; no list selection is required.
struct WalavideoEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    @Binding var object: Object
    let effectID: UUID
    let model: EditorModel

    /// Pairs, band boundaries and a response file belong to one object and have no counterpart on
    /// another, so these effects are edited on one object at a time.
    private func editsOneObjectOnly(_ typeID: EffectTypeID) -> Bool {
        (targetIDs?.count ?? 1) > 1 && [.contourMorph, .equalizer, .spatialAudio].contains(typeID)
    }

    var body: some View {
        if let effect = object.allVideoEffects.first(where: { $0.id == effectID }),
           let makeProperties = VideoEffectPropertiesRegistry.makeProperties[effect.typeID] {
            if !editsOneObjectOnly(effect.typeID) {
                WalavideoInspectorGroup(effectInspectorDisplayName(effect, in: object)) {
                    makeProperties($object, effect.id, model)
                }
                .id(effect.id)
            }
        } else if let effect = object.allVideoEffects.first(where: { $0.id == effectID }),
                  let creation = WalavideoAPI.effectCreationDefinition(effect.typeID) {
            WalavideoInspectorGroup(effectInspectorDisplayName(effect, in: object)) {
                WalavideoSharedEffectProperties(object: $object, effectID: effectID, fields: creation.fields, model: model)
            }
            .id(effect.id)
        } else if let effect = object.audioEffects.first(where: { $0.id == effectID }) {
            if !editsOneObjectOnly(effect.typeID) {
                WalavideoInspectorGroup(effect.displayName) {
                    AudioEffectProperties(object: $object, effect: effect, model: model)
                }
                .id(effect.id)
                if case .equalizer = effect.settings {
                    AudioEqualizerBoundaries(object: $object, effectID: effect.id, model: model)
                        .id(effect.id)
                }
            }
        } else if let effect = object.speedEffects.first(where: { $0.id == effectID }) {
            WalavideoInspectorGroup(effect.displayName) {
                SpeedEffectProperties(object: $object, effect: effect, model: model)
            }
            .id(effect.id)
        }
    }
}

private struct WalavideoSharedEffectProperties: View {
    @Binding var object: Object
    let effectID: UUID
    let fields: [WalavideoAPI.EffectCreationField]
    let model: EditorModel

    private struct Section: Identifiable {
        let id: Int
        let group: String?
        var fields: [WalavideoAPI.EffectCreationField]
    }

    private var sections: [Section] {
        var sections: [Section] = []
        for field in fields where field.name != nil {
            if let group = field.group, let index = sections.firstIndex(where: { $0.group == group }) {
                sections[index].fields.append(field)
            } else if field.group == nil, let last = sections.last, last.group == nil {
                sections[sections.count - 1].fields.append(field)
            } else {
                sections.append(Section(id: sections.count, group: field.group, fields: [field]))
            }
        }
        return sections
    }

    /// A field is operable while the field its condition names holds the required value, and that field is operable.
    private func isOperable(_ field: WalavideoAPI.EffectCreationField) -> Bool {
        guard let condition = field.requiredWhen else { return true }
        guard let value = WalavideoAPI.effectField(condition.key, effectID: effectID, objectID: object.id).value(in: model.project),
              field.isRequired(in: [condition.key: value]) else { return false }
        return fields.first { $0.key == condition.key }.map(isOperable) ?? true
    }

    private func rows(_ fields: [WalavideoAPI.EffectCreationField]) -> some View {
        ForEach(fields, id: \.key) { field in
            Group {
                if field.kind == .number || field.kind == .staticNumber {
                    WalavideoObjectNumericProperty(object: $object, key: EffectAnimationKey.prefix(effectID) + field.key)
                } else {
                    WalavideoEffectFieldControls(model: model,
                        properties: [.init(objectID: object.id, effectID: effectID, key: field.key)])
                }
            }
            .disabled(!isOperable(field))
        }
    }

    var body: some View {
        ForEach(sections) { section in
            if let group = section.group {
                WalavideoInspectorGroup(group) { rows(section.fields) }
            } else {
                rows(section.fields)
            }
        }
    }
}

struct AudioEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    @Binding var object: Object
    let effect: AudioEffect
    let model: EditorModel

    private func value(key: String, fallback: Double) -> Binding<Double> {
        let target = WalavideoAPI.objectNumber(key, in: object.id)
        return Binding(get: { target.value(in: model.project) ?? fallback },
                       set: { value in
                           let effects = WalavideoAPI.correspondingEffect(
                               of: effect.id, in: object.id, among: targetIDs ?? [], in: model.project) ?? [:]
                           model.edit(effects.map {
                               WalavideoAPI.objectNumber(EffectAnimationKey.key(key, of: effect.id, movedTo: $0.value), in: $0.key)
                           }) { $0 = value }
                       })
    }

    /// A number named, united and ranged by its Core definition. `scale` and `unit` show a stored unit in
    /// another, as seconds in ms. A tracking slider widens from its initial range with the value.
    @ViewBuilder
    private func row(key: String, fallback: Double, scale: Double = 1, unit: String? = nil,
                     sliderFormat: FloatingPointFormatStyle<Double>? = nil,
                     requiresPositive: Bool = false, minimumExclusive: Double? = nil,
                     maximumExclusive: Double? = nil) -> some View {
        if let presentation = WalavideoAPI.numericPresentation(of: object, key: key) {
            let stored = value(key: key, fallback: fallback)
            let shown = Binding(get: { stored.wrappedValue * scale }, set: { stored.wrappedValue = $0 / scale })
            WNumericRow(
                title: presentation.name, value: shown, suffix: unit ?? presentation.unit, animatable: true,
                sliderFormat: sliderFormat,
                animation: WObjectAnimationBinding(
                    objectID: object.id, propertyKey: key, fallback: stored,
                    displayValue: { $0 * scale }, storageValue: { $0 / scale }
                ),
                sliderRange: presentation.sliderRange.map { $0.lowerBound * scale...$0.upperBound * scale },
                sliderTracksValue: presentation.sliderTracksValue,
                requiresPositive: requiresPositive, minimumExclusive: minimumExclusive, maximumExclusive: maximumExclusive
            )
        }
    }

    var body: some View {
        switch effect.settings {
        case let .volume(settings):
            WalavideoNumericGroup {
                row(key: EffectAnimationKey.volume(effect.id), fallback: settings.volumePercent)
            }
        case let .echo(settings):
            WalavideoNumericGroup {
                row(key: EffectAnimationKey.interval(effect.id), fallback: settings.intervalSeconds, scale: 1000, unit: "ms")
                row(key: EffectAnimationKey.echoFeedback(effect.id), fallback: settings.feedbackPercent)
                row(key: EffectAnimationKey.echoVolume(effect.id), fallback: settings.volumePercent)
            }
        case .sourceSeparation:
            AudioSourceSeparationProperties(objectID: object.id, effectID: effect.id)
        case let .equalizer(settings):
            WalavideoNumericGroup {
                row(key: EffectAnimationKey.equalizerGain(effect.id, boundaryID: nil), fallback: settings.lowestGainDB)
                ForEach(settings.boundaries) { boundary in
                    row(key: EffectAnimationKey.equalizerGain(effect.id, boundaryID: boundary.id), fallback: boundary.upperGainDB)
                }
            }
        case let .pitchShift(settings):
            WalavideoNumericGroup {
                row(key: EffectAnimationKey.pitchShift(effect.id), fallback: settings.cents)
            }
        case let .vibrato(settings):
            WalavideoNumericGroup {
                row(key: EffectAnimationKey.vibratoIntensity(effect.id), fallback: settings.intensityPercent)
                row(key: EffectAnimationKey.vibratoWidth(effect.id), fallback: settings.widthMilliseconds)
                row(key: EffectAnimationKey.vibratoRate(effect.id), fallback: settings.rateHz)
            }
        case let .frequencyFilter(settings):
            WalavideoNumericGroup {
                row(key: EffectAnimationKey.frequency(effect.id), fallback: settings.frequency,
                    sliderFormat: .number.precision(.significantDigits(1...8)),
                    minimumExclusive: Double(Float.leastNonzeroMagnitude) / 2,
                    maximumExclusive: (Double(Float(24000).nextDown) + 24000) / 2)
                row(key: EffectAnimationKey.filterQ(effect.id), fallback: settings.q,
                    sliderFormat: .number.precision(.significantDigits(1...8)),
                    minimumExclusive: Double(Float.leastNonzeroMagnitude) / 2)
                if let gain = settings.gain {
                    row(key: EffectAnimationKey.filterGain(effect.id), fallback: gain)
                }
            }
        case let .spatial(settings):
            SpatialAudioResponseField(object: $object, effectID: effect.id, response: settings.response)
            WalavideoNumericGroup {
                let key = { (parameter: SpatialAudioParameter) in parameter.animationKey(effect.id) }
                // Amount and delay act only on a response; without one they are dimmed (HIG).
                Group {
                    row(key: key(.amount), fallback: settings.amountPercent)
                    row(key: key(.delay), fallback: settings.delaySeconds, scale: 1000, unit: "ms")
                }
                .disabled(settings.response == nil)
                row(key: key(.azimuth), fallback: settings.azimuthDegrees)
                row(key: key(.elevation), fallback: settings.elevationDegrees)
                row(key: key(.roll), fallback: settings.rollDegrees)
                row(key: key(.spread), fallback: settings.spreadDegrees)
            }
        }
    }
}

struct AudioEqualizerBoundaries: View {
    @Binding var object: Object
    let effectID: UUID
    let model: EditorModel
    @Environment(\.defaultMinListRowHeight) private var defaultMinListRowHeight

    private var settings: AudioEqualizerSettings? {
        guard let effect = object.audioEffects.first(where: { $0.id == effectID }),
              case let .equalizer(settings) = effect.settings else { return nil }
        return settings
    }

    private func change(_ change: WalavideoAPI.EqualizerBoundaryChange) {
        model.edit(mutations: [WalavideoAPI.changeEqualizerBoundary(change, effectID: effectID, in: object.id)])
    }

    var body: some View {
        if let settings {
            WalavideoInspectorGroup(WStrings.audioBandBoundaries) {
                Table(settings.boundaries) {
                    TableColumn(WStrings.audioFrequency) { boundary in
                        HStack {
                            WalavideoNumberField(WStrings.audioFrequency, value: Binding(
                                get: { self.settings?.boundaries.first(where: { $0.id == boundary.id })?.frequency ?? boundary.frequency },
                                set: { value in change(.changeFrequency(boundary.id, value)) }
                            ), format: .init(number: .number.precision(.significantDigits(1...16))),
                               isLeading: true, suffix: "Hz", requiresPositive: true, maximumExclusive: 24000)
                            Spacer()
                            Button {
                                change(.remove(boundary.id))
                            } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .disabled(settings.boundaries.count == 1)
                                .accessibilityLabel(WStrings.delete)
                                .accessibilityValue(Measurement(value: boundary.frequency, unit: UnitFrequency.hertz)
                                    .formatted(.measurement(width: .abbreviated, usage: .asProvided)))
                                .help(WStrings.delete)
                        }
                    }
                }
                .tableStyle(.bordered)
                .tableColumnHeaders(.hidden)
                .frame(height: max(1, Double(defaultMinListRowHeight)) * 8)
                Button {
                    guard let first = settings.boundaries.first else { return }
                    change(.insert(frequency: first.frequency / 2))
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(WStrings.audioAddBandBoundary)
            }
        }
    }
}

/// The stage's response: a stored asset, or a file chosen like other effects' files.
struct SpatialAudioResponseField: View {
    private enum Source: Hashable { case asset, file }

    @Binding var object: Object
    let effectID: UUID
    let response: ImpulseResponseRef?
    @Environment(EditorModel.self) private var model
    @Environment(\.defaultMinListRowHeight) private var defaultMinListRowHeight
    @State private var source: Source?
    @State private var assets: [ImpulseResponseAsset] = []
    @State private var isCreating = false
    /// A chosen file whose channel count has several meanings, until one is declared.
    @State private var pendingFile: PendingFile?
    private let store = ImpulseResponseAssetStore()

    private struct PendingFile: Identifiable {
        let url: URL
        let layouts: [ImpulseResponseFileLayout]
        var id: URL { url }
    }

    private func set(_ response: ImpulseResponseRef?) {
        model.edit([WalavideoAPI.spatialAudioResponse(effectID: effectID, in: object.id)]) { $0 = response }
    }

    private var selectedAsset: ImpulseResponseAsset? {
        guard let url = response.flatMap({ model.resolvedURL(for: $0.media) })?.standardizedFileURL else { return nil }
        return assets.first { store.responseURL(for: $0).standardizedFileURL == url }
    }

    private var selection: Binding<UUID?> {
        Binding {
            selectedAsset?.id
        } set: { id in
            guard let asset = assets.first(where: { $0.id == id }) else { return set(nil) }
            do {
                set(try model.registerImpulseResponseAsset(asset, store: store))
            } catch { model.presentError(error) }
        }
    }

    var body: some View {
        let source = source ?? (response == nil || selectedAsset != nil ? .asset : .file)
        WalavideoNumericGroup {
            WalavideoInspectorRow(WStrings.typeLabel) {
                Picker(WStrings.typeLabel, selection: Binding(get: { source }, set: { self.source = $0 })) {
                    Text(WStrings.impulseResponseAsset).tag(Source.asset)
                    Text(WStrings.file).tag(Source.file)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            switch source {
            case .asset:
                Table(assets, selection: selection) {
                    TableColumn(WStrings.impulseResponseAsset) { Text($0.displayName) }
                }
                .tableColumnHeaders(.hidden)
                .frame(height: max(1, Double(defaultMinListRowHeight)) * 8)
                if ImpulseResponseFromPrompt.isAvailable {
                    Button { isCreating = true } label: {
                        Image(systemName: "plus").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .accessibilityLabel(WStrings.newImpulseResponseEllipsis)
                    .help(WStrings.newImpulseResponseEllipsis)
                }
            case .file:
                WMediaFileField(title: WStrings.file, objectID: object.id,
                                media: selectedAsset == nil ? response?.media : nil, model: model,
                                allowedContentTypes: [.wav, .aiff, UTType("com.apple.coreaudio-format")!],
                                onSelect: { url in
                    do {
                        let layouts = try model.impulseResponseFileLayouts(url: url)
                        if layouts.count == 1 {
                            set(try model.registerImpulseResponseFile(url: url, layout: layouts[0]))
                        } else {
                            pendingFile = PendingFile(url: url, layouts: layouts)
                        }
                    } catch { model.presentError(error) }
                })
            }
        }
        .task { reload() }
        .sheet(item: $pendingFile) { file in
            ImpulseResponseFormatSheet(layouts: file.layouts) { layout in
                do { set(try model.registerImpulseResponseFile(url: file.url, layout: layout)) }
                catch { model.presentError(error) }
            }
        }
        .sheet(isPresented: $isCreating, onDismiss: reload) {
            ImpulseResponseCreationSheet(store: store) { asset in
                // The edit applies only if this stage still exists when creation completes.
                guard WalavideoAPI.effect(effectID, in: object.id).value(in: model.project)?.audio != nil
                else { return }
                assets.insert(asset, at: 0)
                selection.wrappedValue = asset.id
            }
        }
    }

    private func reload() {
        do { assets = try store.assets() } catch { model.presentError(error) }
    }
}

/// Declares the meaning of a file whose channel count has several. The first is the
/// default (HIG, Pop-up buttons); nothing is applied until the person confirms.
struct ImpulseResponseFormatSheet: View {
    let layouts: [ImpulseResponseFileLayout]
    let apply: (ImpulseResponseFileLayout) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: ImpulseResponseFileLayout?

    private func name(_ layout: ImpulseResponseFileLayout) -> String {
        switch layout {
        case .monoToStereo: WStrings.irLayoutMonoToStereo
        case .stereo: WStrings.irLayoutStereo
        case .trueStereo: WStrings.irLayoutTrueStereo
        case .firstOrder: WStrings.irLayoutFirstOrder
        // Counts with one meaning never present this sheet.
        case .mono, .secondOrder, .thirdOrder, .stereoToThirdOrder: preconditionFailure("A single-meaning layout.")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(WStrings.impulseResponseFormatTitle).font(.headline)
            Picker(WStrings.impulseResponseFormat, selection: Binding(get: { selection ?? layouts[0] },
                                                                     set: { selection = $0 })) {
                ForEach(layouts, id: \.self) { Text(name($0)).tag($0) }
            }
            .pickerStyle(.menu)
            HStack {
                Spacer()
                Button(WStrings.cancel, role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(WStrings.applyImpulseResponseFormat) {
                    apply(selection ?? layouts[0])
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

/// One sheet: the prompt, then the same sheet's progress while the response is created.
struct ImpulseResponseCreationSheet: View {
    let store: ImpulseResponseAssetStore
    let completion: (ImpulseResponseAsset) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(EditorModel.self) private var model
    @State private var prompt = ""
    @State private var aiModel = WalavideoAIModel.cloud
    @State private var selection = TextUTF16Range(location: 0, length: 0)
    @State private var progress: Progress?
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let progress {
                Text(WStrings.creatingImpulseResponse).font(.headline)
                ProgressView(progress).progressViewStyle(.linear).labelsHidden()
            } else {
                Text(WStrings.newImpulseResponseTitle).font(.headline)
                Text(WStrings.usesAI).foregroundStyle(.secondary)
                // The same native prompt field as the other AI outputs. No visible label;
                // its spoken name is the prompt. Marked text is kept once the input method commits it.
                TextInspectorNativeField(text: prompt, selection: $selection,
                                         onTextChange: { value, isComposing in if !isComposing { prompt = value } },
                                         onEditingBegan: {}, onEditingEnded: {})
                    .accessibilityLabel(WStrings.impulseResponsePrompt)
                // Every model that can answer, chosen at the input itself (2026-10-26).
                Picker(WStrings.modelToUse, selection: $aiModel) {
                    ForEach(WalavideoLanguageModels.usable) { model in
                        Text(verbatim: model.pickerName).tag(model)
                            .disabled(!WalavideoLanguageModels.isAvailable(model))
                    }
                }
            }
            HStack {
                Spacer()
                Button(WStrings.cancel, role: .cancel) {
                    task?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                if progress == nil {
                    Button(WStrings.createImpulseResponse, action: create)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || !WalavideoLanguageModels.isAvailable(aiModel))
                }
            }
        }
        .padding(20)
        .frame(width: 420)
        .walavideoExternalSendingConfirmation(model)
    }

    private func create() {
        let progress = Progress(totalUnitCount: -1)
        self.progress = progress
        let prompt = prompt
        let aiModel = aiModel
        task = Task {
            do {
                let asset = try await ImpulseResponseFromPrompt.create(
                    prompt: prompt, model: aiModel, inputLayout: .stereo, order: 3, seed: .random(in: .min ... .max),
                    store: store, progress: progress, confirmSending: model.confirmExternalSending)
                completion(asset)
                dismiss()
            } catch is CancellationError {
            } catch {
                model.presentError(error)
                dismiss()
            }
        }
    }
}

struct SpeedEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    @Binding var object: Object
    let effect: SpeedEffect
    let model: EditorModel

    private func member<Value>(_ path: WritableKeyPath<SpeedEffect, Value>) -> Binding<Value> {
        Binding(
            get: { (object.speedEffects.first(where: { $0.id == effect.id }) ?? effect)[keyPath: path] },
            set: { value in
                let effects = WalavideoAPI.correspondingEffect(
                    of: effect.id, in: object.id, among: targetIDs ?? [], in: model.project) ?? [:]
                model.edit(effects.map { WalavideoAPI.speed(effectID: $0.value, objectID: $0.key).member(path) }) {
                    $0 = value
                }
            }
        )
    }

    /// The setting of the speed effect on each object, one source each.
    private var preservesPitch: [Binding<Bool>] {
        let effects = WalavideoAPI.correspondingEffect(
            of: effect.id, in: object.id, among: targetIDs ?? [], in: model.project) ?? [:]
        return effects.map { objectID, effectID in
            Binding(
                get: { WalavideoAPI.speed(effectID: effectID, objectID: objectID).member(\.preservesPitch).value(in: model.project) ?? false },
                set: { value in
                    model.edit([WalavideoAPI.speed(effectID: effectID, objectID: objectID).member(\.preservesPitch)]) {
                        $0 = value
                    }
                }
            )
        }
    }

    var body: some View {
        let range = SpeedEffect.speedPercentRange
        let speed = member(\.speedPercent)
        let limited = Binding(get: { speed.wrappedValue },
                              set: { speed.wrappedValue = min(max($0, range.lowerBound), range.upperBound) })
        WalavideoNumericGroup {
            WNumericRow(
                title: effect.displayName, value: limited, suffix: "%", animatable: true,
                animation: WObjectAnimationBinding(
                    objectID: object.id, propertyKey: EffectAnimationKey.speed(effect.id), fallback: limited,
                    displayValue: { $0 }, storageValue: { min(max($0, range.lowerBound), range.upperBound) }
                ),
                sliderRange: range, sliderIsLogarithmic: true
            )
        }
        WalavideoInspectorToggle(WStrings.preservePitch, sources: preservesPitch)
    }
}

struct DisplacementMapProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    @Binding var object: Object
    let effectID: UUID
    let model: EditorModel

    private var bindings: VideoEffectPropertyBindings {
        VideoEffectPropertyBindings(object: $object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
    }
    private var settings: DisplacementMapSettings {
        bindings.displacementBinding(\.self).wrappedValue
    }
    private var source: Binding<DisplacementMapSource?> { bindings.displacementBinding(\.source) }
    private var media: MediaRef? {
        if case let .image(value) = settings.source { value } else { nil }
    }
    private var sourceKind: Binding<DisplacementMapSource.Kind> {
        Binding(get: { settings.source?.kind ?? .space }, set: { kind in
            if kind != settings.source?.kind {
                source.wrappedValue = kind == .space ? .space(nil) : .image(nil)
            }
        })
    }
    private var spaceID: Binding<UUID?> {
        Binding(get: {
            if case let .space(id) = settings.source { id } else { nil }
        }, set: { source.wrappedValue = .space($0) })
    }
    var body: some View {
        WalavideoNumericGroup {
            WalavideoInspectorRow(WStrings.displacementMethod) {
                Picker(WStrings.displacementMethod, selection: bindings.displacementBinding(\.method)) {
                    Text(WStrings.displacementTranslation).tag(DisplacementMethod.translation)
                    Text(WStrings.displacementScale).tag(DisplacementMethod.scale)
                    Text(WStrings.displacementRotation).tag(DisplacementMethod.rotation)
                }
                .labelsHidden()
            }
            switch settings.method {
            case .translation:
                WalavideoDisplacementNumericProperty(bindings: bindings, parameter: .displacementX)
                WalavideoDisplacementNumericProperty(bindings: bindings, parameter: .displacementY)
                WalavideoDisplacementNumericProperty(bindings: bindings, parameter: .displacementZ)
            case .scale:
                WalavideoDisplacementNumericProperty(bindings: bindings, parameter: .scaleAmount)
                WalavideoDisplacementNumericProperty(bindings: bindings, parameter: .scaleAspect)
            case .rotation:
                WalavideoDisplacementNumericProperty(bindings: bindings, parameter: .rotationAmount)
            }
        }
        WalavideoInspectorGroup(WStrings.displacementPattern) {
            WalavideoNumericGroup {
                WalavideoInspectorRow(WStrings.typeLabel) {
                    Picker(WStrings.typeLabel, selection: sourceKind) {
                        Text(WStrings.space).tag(DisplacementMapSource.Kind.space)
                        Text(WStrings.displacementChooseFile).tag(DisplacementMapSource.Kind.image)
                    }
                    .labelsHidden()
                }
                switch sourceKind.wrappedValue {
                case .space:
                    WalavideoInspectorRow(WStrings.displacementSpaceList) {
                        Picker(WStrings.displacementSpaceList, selection: spaceID) {
                            Text(WStrings.notSelected).tag(UUID?.none)
                            ForEach(model.referenceableSpaces(for: object.id)) { space in
                                Text(space.name).tag(Optional(space.id))
                            }
                        }
                        .labelsHidden()
                    }
                    WalavideoDisplacementNumericProperty(bindings: bindings, parameter: .sourceOffsetSeconds)
                    WalavideoDisplacementNumericProperty(bindings: bindings, parameter: .speedPercent)
                    WEnumPicker(title: WStrings.mediaEnd, selection: bindings.displacementBinding(\.playback.tailMode))
                case .image:
                    WMediaFileField(title: WStrings.file, objectID: object.id, media: media, model: model,
                                    allowedContentTypes: [.image],
                                    field: GraphPort(owner: object.id, key: EffectAnimationKey.prefix(effectID) + "input.media"),
                                    onSelect: { url in
                        do { source.wrappedValue = .image(try model.registerDisplacementImage(url: url)) }
                        catch { model.presentError(error) }
                    })
                }
                WalavideoDisplacementNumericProperty(bindings: bindings, parameter: .x)
                WalavideoDisplacementNumericProperty(bindings: bindings, parameter: .y)
                WalavideoDisplacementNumericProperty(bindings: bindings, parameter: .size)
                WalavideoDisplacementNumericProperty(bindings: bindings, parameter: .aspect)
                WalavideoDisplacementNumericProperty(bindings: bindings, parameter: .rotationDegrees)
                WalavideoDisplacementNumericProperty(bindings: bindings, parameter: .blurRadius)
                WalavideoInspectorToggle(WStrings.displacementFitsBounds, sources: bindings.sources { $0.displacementBinding(\.fitsObjectBounds) })
            }
        }
    }
}

struct ShadowEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoInspectorGroup(WStrings.colour) {
            ColorContentProperties(bindings: bindings.colorContent)
        }
        WalavideoInspectorGroup(WStrings.style) {
            WalavideoNumericGroup {
                WEnumPicker(title: WStrings.typeLabel, selection: bindings.shadowBinding(\.kind))
                WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.positionX)
                WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.positionY)
                WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.radius)
                WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.spread)
                WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.strength)
                WEnumPicker(title: WStrings.blendMode, selection: bindings.shadowBinding(\.blendMode))
                WalavideoInspectorToggle(WStrings.lockAlpha, sources: bindings.sources { $0.shadowBinding(\.locksAlpha) })
                WalavideoInspectorToggle(WStrings.includeInBounds, sources: bindings.sources { $0.shadowBinding(\.includesInObjectBounds) })
            }
        }
    }
}

struct GlowEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            WalavideoGlowNumericProperty(bindings: bindings, parameter: .intensityPercent)
            WalavideoGlowNumericProperty(bindings: bindings, parameter: .radius)
            WalavideoGlowNumericProperty(bindings: bindings, parameter: .threshold)
            WalavideoGlowColorProperty(bindings: bindings)
        }
    }
}

struct WalavideoGlowNumericProperty: View {
    let bindings: VideoEffectPropertyBindings
    let parameter: GlowParameter

    var body: some View {
        WalavideoEffectNumericProperty(bindings: bindings, key: parameter.animationKey)
    }
}

struct WalavideoGlowColorProperty: View {
    let bindings: VideoEffectPropertyBindings
    var body: some View {
        WOKLCHColorField(title: WStrings.glowColor, color: bindings.glowBinding(\.color),
                         animation: bindings.colorAnimation)
    }
}

struct BlurEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.radius)
        }
        WalavideoInspectorToggle(WStrings.extendEdges, sources: bindings.sources { $0.blurExtendsEdges })
    }
}

struct BlendWithBackgroundEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.radius)
            WEnumPicker(title: WStrings.blendMode, selection: bindings.blendWithBackgroundBinding(\.blendMode))
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.strength)
        }
    }
}

struct ColorAdjustmentEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.exposure)
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.contrast)
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.saturation)
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.hue)
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.temperature)
        }
    }
}

struct LuminanceKeyProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            WalavideoLuminanceKeyNumericProperty(bindings: bindings, parameter: .reference)
            WalavideoLuminanceKeyNumericProperty(bindings: bindings, parameter: .range)
            WalavideoLuminanceKeyModeProperty(bindings: bindings)
        }
    }
}

struct WalavideoLuminanceKeyNumericProperty: View {
    let bindings: VideoEffectPropertyBindings
    let parameter: LuminanceKeyParameter
    var body: some View {
        WalavideoEffectNumericProperty(bindings: bindings, key: parameter.animationKey)
    }
}

struct WalavideoLuminanceKeyModeProperty: View {
    let bindings: VideoEffectPropertyBindings
    var body: some View {
        WalavideoInspectorRow(WStrings.luminanceKeyMode) {
            Picker(WStrings.luminanceKeyMode, selection: bindings.luminanceKeyBinding(\.mode)) {
                Text(WStrings.luminanceKeyDark).tag(LuminanceKeyMode.dark)
                Text(WStrings.luminanceKeyBright).tag(LuminanceKeyMode.bright)
                Text(WStrings.luminanceKeyExtremes).tag(LuminanceKeyMode.extremes)
                Text(WStrings.luminanceKeyExtremesHard).tag(LuminanceKeyMode.extremesHard)
                Text(WStrings.luminanceKeyReferenceMode).tag(LuminanceKeyMode.reference)
                Text(WStrings.luminanceKeyReferenceHard).tag(LuminanceKeyMode.referenceHard)
            }.labelsHidden()
        }
    }
}

struct BinarizeProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            WalavideoEffectNumericProperty(bindings: bindings, key: BinarizeParameter.threshold.animationKey)
            WalavideoInspectorRow(WStrings.binarizeBasis) {
                Picker(WStrings.binarizeBasis, selection: bindings.binarizeBinding(\.basis)) {
                    Text(WStrings.binarizeBasisLuminance).tag(BinarizeBasis.luminance)
                    Text(WStrings.binarizeBasisRed).tag(BinarizeBasis.red)
                    Text(WStrings.binarizeBasisGreen).tag(BinarizeBasis.green)
                    Text(WStrings.binarizeBasisBlue).tag(BinarizeBasis.blue)
                }.labelsHidden()
            }
            WOKLCHColorField(title: WStrings.binarizeBrightColor, color: bindings.binarizeBinding(\.brightColor),
                             animation: bindings.colorAnimation)
            WOKLCHColorField(title: WStrings.binarizeDarkColor, color: bindings.binarizeBinding(\.darkColor),
                             animation: WColorAnimationBinding(object: object,
                                 target: EffectAnimationKey.darkColorTarget(effectID), model: model))
        }
    }
}

struct ChromaKeyEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            WOKLCHColorField(title: WStrings.chromaKeyColor, color: bindings.chromaKeyBinding(\.color),
                             animation: bindings.colorAnimation)
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.hueTolerance)
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.saturationTolerance)
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.softness)
        }
    }
}

struct PixelScaleProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            WalavideoPixelScaleNumericProperty(bindings: bindings, parameter: .width)
            WalavideoPixelScaleNumericProperty(bindings: bindings, parameter: .height)
            WalavideoPixelScaleFitProperty(bindings: bindings)
            WalavideoPixelScaleAnchorProperty(bindings: bindings)
            WalavideoPixelScaleCropProperty(bindings: bindings)
        }
    }
}

struct WalavideoPixelScaleNumericProperty: View {
    let bindings: VideoEffectPropertyBindings
    let parameter: PixelScaleParameter

    var body: some View {
        WalavideoEffectNumericProperty(bindings: bindings, key: parameter.animationKey)
    }
}

struct WalavideoPixelScaleFitProperty: View {
    let bindings: VideoEffectPropertyBindings
    var body: some View {
        WalavideoInspectorRow(WStrings.pixelScaleFit) {
            Picker(WStrings.pixelScaleFit, selection: bindings.pixelScaleBinding(\.fit)) {
                Text(WStrings.pixelScaleFill).tag(PixelScaleFit.fill)
                Text(WStrings.pixelScaleContain).tag(PixelScaleFit.fit)
                Text(WStrings.pixelScaleMatchWidth).tag(PixelScaleFit.width)
                Text(WStrings.pixelScaleMatchHeight).tag(PixelScaleFit.height)
                Text(WStrings.pixelScaleStretch).tag(PixelScaleFit.stretch)
            }.labelsHidden()
        }
    }
}

struct WalavideoPixelScaleAnchorProperty: View {
    let bindings: VideoEffectPropertyBindings
    var body: some View {
        WAnchorButton(title: WStrings.pixelScaleAnchor, anchor: bindings.pixelScaleBinding(\.anchor))
    }
}

struct WalavideoPixelScaleCropProperty: View {
    let bindings: VideoEffectPropertyBindings
    var body: some View {
        Toggle(WStrings.pixelScaleCrop, isOn: bindings.pixelScaleBinding(\.clipsOverflow))
            .toggleStyle(.checkbox)
    }
}

struct DirectionalBlurProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel
    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            ForEach(DirectionalBlurParameter.allCases, id: \.self) { parameter in
                WalavideoDirectionalBlurProperty(bindings: bindings, parameter: parameter)
            }
        }
        DirectionMapProperties(object:object,effectID:effectID,model:model)
        WalavideoDirectionalBlurBoundsProperty(bindings: bindings)
    }
}

struct WalavideoDirectionalBlurProperty: View {
    let bindings: VideoEffectPropertyBindings
    let parameter: DirectionalBlurParameter
    var body: some View {
        WalavideoEffectNumericProperty(bindings: bindings, key: parameter.animationKey)
    }
}

struct WalavideoDirectionalBlurBoundsProperty: View {
    let bindings: VideoEffectPropertyBindings
    var body: some View {
        WalavideoInspectorToggle(WStrings.blurFixDrawingBounds, sources: bindings.sources { $0.directionalBlurBinding(\.fixesDrawingBounds) })
    }
}

struct RadialBlurProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel
    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoRadialBlurProperty(bindings: bindings, parameter: .intensity)
        BlurOriginProperties(object: object, effectID: effectID, model: model)
        WalavideoRadialBlurBoundsProperty(bindings: bindings)
    }
}

struct WalavideoRadialBlurBoundsProperty: View {
    let bindings: VideoEffectPropertyBindings
    var body: some View {
        WalavideoInspectorToggle(WStrings.blurFixDrawingBounds, sources: bindings.sources { $0.radialBlurBinding(\.fixesDrawingBounds) })
    }
}

struct WalavideoRadialBlurProperty: View {
    let bindings: VideoEffectPropertyBindings
    let parameter: RadialBlurParameter
    var body: some View {
        WalavideoEffectNumericProperty(bindings: bindings, key: parameter.animationKey)
    }
}

struct MosaicProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel
    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoMosaicProperty(bindings: bindings, parameter: .size)
        WalavideoMosaicUnitPicker(selection: bindings.mosaicSizeUnit)
        if bindings.mosaicBinding(\.sizeUnit).wrappedValue == .percentage {
            WalavideoMosaicBasisProperty(bindings: bindings)
        }
        WalavideoMosaicProperty(bindings: bindings, parameter: .ratio)
        WalavideoInspectorRow(WStrings.mosaicShape) {
            Picker(WStrings.mosaicShape, selection: bindings.mosaicBinding(\.shape)) {
                Text(WStrings.mosaicShapeSquare).tag(MosaicShape.square)
                Text(WStrings.mosaicShapeHexagon).tag(MosaicShape.hexagon)
            }
            .labelsHidden()
        }
        WalavideoMosaicUnitPicker(selection: bindings.mosaicCenterUnit)
        WalavideoNumericGroup {
            WalavideoMosaicProperty(bindings: bindings, parameter: .centerX)
            WalavideoMosaicProperty(bindings: bindings, parameter: .centerY)
        }
        WalavideoInspectorToggle(WStrings.blurFixDrawingBounds, sources: bindings.sources { $0.mosaicBinding(\.fixesDrawingBounds) })
    }
}

struct WalavideoMosaicUnitPicker: View {
    let selection: Binding<MosaicUnit>
    var body: some View {
        Picker(selection: selection) {
            Text(WStrings.mosaicPercentUnit).tag(MosaicUnit.percentage)
            Text(WStrings.mosaicPixelUnit).tag(MosaicUnit.pixels)
        } label: { EmptyView() }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}

struct WalavideoMosaicBasisProperty: View {
    let bindings: VideoEffectPropertyBindings
    var body: some View {
        Picker(WStrings.mosaicSize, selection: bindings.mosaicBinding(\.sizeBasis)) {
            Text(WStrings.mosaicBasisWidth).tag(MosaicSizeBasis.width)
            Text(WStrings.mosaicBasisHeight).tag(MosaicSizeBasis.height)
            Text(WStrings.mosaicBasisShortSide).tag(MosaicSizeBasis.shortSide)
            Text(WStrings.mosaicBasisLongSide).tag(MosaicSizeBasis.longSide)
            Text(WStrings.mosaicBasisBothSides).tag(MosaicSizeBasis.bothSides)
        }
        .labelsHidden()
    }
}

struct WalavideoMosaicProperty: View {
    let bindings: VideoEffectPropertyBindings
    let parameter: MosaicParameter
    var body: some View {
        WalavideoEffectNumericProperty(bindings: bindings, key: parameter.animationKey)
    }
}

struct NoiseProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel
    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            WEnumPicker(title: WStrings.typeLabel, selection: bindings.noiseBinding(\.kind))
            WalavideoEffectNumericProperty(bindings: bindings, key: NoiseParameter.grainSize.animationKey)
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.strength)
            WEnumPicker(title: WStrings.blendMode, selection: bindings.noiseBinding(\.blendMode))
        }
        Picker(selection: bindings.noiseCenterUnit) {
            Text(WStrings.noisePercentUnit).tag(NoiseCenterUnit.percentage)
            Text(WStrings.noisePixelUnit).tag(NoiseCenterUnit.pixels)
        } label: { EmptyView() }
        .pickerStyle(.segmented)
        .labelsHidden()
        WalavideoNumericGroup {
            WalavideoEffectNumericProperty(bindings: bindings, key: NoiseParameter.switchInterval.animationKey)
            WalavideoEffectNumericProperty(bindings: bindings, key: NoiseParameter.centerX.animationKey)
            WalavideoEffectNumericProperty(bindings: bindings, key: NoiseParameter.centerY.animationKey)
        }
        WalavideoInspectorGroup(WStrings.colour, isOn: bindings.noiseBinding(\.isColored)) {
            ColorContentProperties(bindings: bindings.colorContent)
        }
    }
}

struct ChromaticAberrationProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoInspectorGroup(WStrings.red) {
            WalavideoNumericGroup {
                WalavideoChromaticAberrationProperty(bindings: bindings, parameter: .redX)
                WalavideoChromaticAberrationProperty(bindings: bindings, parameter: .redY)
                WalavideoChromaticAberrationProperty(bindings: bindings, parameter: .redScale)
            }
        }
        WalavideoInspectorGroup(WStrings.blue) {
            WalavideoNumericGroup {
                WalavideoChromaticAberrationProperty(bindings: bindings, parameter: .blueX)
                WalavideoChromaticAberrationProperty(bindings: bindings, parameter: .blueY)
                WalavideoChromaticAberrationProperty(bindings: bindings, parameter: .blueScale)
            }
        }
        WalavideoInspectorGroup(WStrings.green) {
            WalavideoNumericGroup {
                WalavideoChromaticAberrationProperty(bindings: bindings, parameter: .greenX)
                WalavideoChromaticAberrationProperty(bindings: bindings, parameter: .greenY)
                WalavideoChromaticAberrationProperty(bindings: bindings, parameter: .greenScale)
            }
        }
        WalavideoInspectorGroup(WStrings.chromaticOffsetCenter) {
            WalavideoChromaticCenterUnitProperty(bindings: bindings)
            WalavideoNumericGroup {
                WalavideoChromaticAberrationProperty(bindings: bindings, parameter: .centerX)
                WalavideoChromaticAberrationProperty(bindings: bindings, parameter: .centerY)
            }
        }
    }
}

/// The same unit control can accompany independently presented center fields.
struct WalavideoChromaticCenterUnitProperty: View {
    let bindings: VideoEffectPropertyBindings

    var body: some View {
        Picker(WStrings.chromaticOffsetCenter, selection: bindings.chromaticCenterUnit) {
            Text(WStrings.chromaticPercentUnit).tag(ChromaticCenterUnit.percentage)
            Text(WStrings.chromaticPixelUnit).tag(ChromaticCenterUnit.pixels)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}

/// A single field can also be presented independently by Insight.
struct WalavideoChromaticAberrationProperty: View {
    let bindings: VideoEffectPropertyBindings
    let parameter: ChromaticAberrationParameter

    var body: some View {
        WalavideoEffectNumericProperty(bindings: bindings, key: parameter.animationKey)
    }
}

struct SpillSuppressionEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            WOKLCHColorField(title: WStrings.spillColor, color: bindings.spillSuppressionBinding(\.color),
                             animation: bindings.colorAnimation)
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.strength)
        }
    }
}

struct PositionEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoInspectorGroup(WStrings.positionMovement) {
            ForEach([PositionParameter.x, .y, .z], id: \.self) {
                WalavideoPositionNumericProperty(bindings: bindings, parameter: $0)
            }
        }
        WalavideoInspectorGroup(WStrings.positionScale) {
            ForEach([PositionParameter.scale, .scaleX, .scaleY, .scaleZ], id: \.self) {
                WalavideoPositionNumericProperty(bindings: bindings, parameter: $0)
            }
        }
        WalavideoInspectorGroup(WStrings.rotation) {
            ForEach([PositionParameter.rotationX, .rotationY, .rotationZ], id: \.self) {
                WalavideoPositionNumericProperty(bindings: bindings, parameter: $0)
            }
            PositionCenterProperty(bindings: bindings)
        }
        WalavideoInspectorGroup(WStrings.objectBounds) {
            WalavideoInspectorToggle(WStrings.positionMovement, sources: bindings.sources { $0.boundaryFollowsMovement })
            WalavideoInspectorToggle(WStrings.positionScale, sources: bindings.sources { $0.boundaryFollowsScale })
            WalavideoInspectorToggle(WStrings.rotation, sources: bindings.sources { $0.boundaryFollowsRotation })
        }
    }
}

struct RandomMoveEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.amplitudeX)
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.amplitudeY)
            WalavideoEffectNumericProperty(bindings: bindings, key: { EffectAnimationKey.prefix($0) + "amplitude.z" })
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.period)
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.amplitudeToleranceX)
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.amplitudeToleranceY)
            WalavideoEffectNumericProperty(bindings: bindings, key: { EffectAnimationKey.prefix($0) + "amplitudeTolerance.z" })
            WalavideoInspectorToggle(WStrings.randomMoveFollowsObjectBounds,
                                     sources: bindings.sources { $0.randomMoveBinding(\.followsObjectBounds) })
            WalavideoInspectorToggle(WStrings.randomMoveComplex, sources: bindings.sources { $0.randomMoveBinding(\.isComplex) })
        }
    }
}

struct OpacityEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.opacity)
        }
    }
}

struct FlipEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        Group {
            WalavideoInspectorToggle(WStrings.flipHorizontal, sources: bindings.sources { $0.flipHorizontal })
            WalavideoInspectorToggle(WStrings.flipVertical, sources: bindings.sources { $0.flipVertical })
            WAnchorButton(title: WStrings.flipCentre, anchor: bindings.flipCenter)
        }
    }
}

struct FillEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoInspectorGroup(WStrings.colour) {
            ColorContentProperties(bindings: bindings.colorContent)
        }
        WalavideoInspectorGroup(WStrings.paintMethod) {
            WalavideoNumericGroup {
                WalavideoInspectorToggle(WStrings.invert, sources: bindings.sources { $0.isInverted })
                WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.strength)
                WEnumPicker(title: WStrings.blendMode, selection: bindings.fillBlendMode)
            }
        }
    }
}

/// The colour part whose stops the window edits, named by its keyframe target.
struct GradientStopsEditorTarget: Codable, Hashable {
    let documentID: UUID
    let objectID: UUID
    let target: String
}

struct PropertyCurveEditorTarget: Codable, Hashable {
    let documentID: UUID
    let objectID: UUID
    enum Source: Codable, Hashable { case gradient(String), effect(id: UUID, key: String, title: String) }
    let source: Source
    var title: String {
        switch source { case .gradient: WStrings.colourCurve; case let .effect(_, _, title): title
        }
    }
    var editTarget: WalavideoAPI.Field<MotionCurve> {
        switch source {
        case let .gradient(raw):
            WalavideoAPI.color(AnimatedColorTarget(rawValue:raw),in:objectID)
                .field(get: { $0.gradient.colorCurve.kind == .custom ? ($0.gradient.colorCurve.customCurve ?? .linear) : nil },
                       set: { $0.gradient.colorCurve.customCurve = $1 })
        case let .effect(id, key, _):
            WalavideoAPI.effectCurve(key, effectID: id, objectID: objectID)
        }
    }
}

struct PropertyCurveEditorWindow: View {
    let target: PropertyCurveEditorTarget
    @Bindable var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var dragPointID: UUID?
    @State private var isEditing = false

    private var curve: MotionCurve { target.editTarget.value(in:model.project) ?? .linear }
    private var isValid: Bool { target.editTarget.value(in:model.project) != nil }

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let rect = CGRect(
                x: (proxy.size.width - side) / 2,
                y: (proxy.size.height - side) / 2,
                width: side,
                height: side
            )
            Canvas { context, _ in
                var path = Path()
                for index in 0...128 {
                    let x = Double(index) / 128
                    let y = min(max(curve.value(at: x), 0), 1)
                    let point = CGPoint(x: rect.minX + rect.width * x, y: rect.maxY - rect.height * y)
                    if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                context.stroke(path, with: .color(.primary), lineWidth: 1.5)
                for point in curve.points {
                    let location = CGPoint(
                        x: rect.minX + rect.width * point.anchor.x,
                        y: rect.maxY - rect.height * point.anchor.y
                    )
                    context.fill(Path(ellipseIn: CGRect(x: location.x - 4, y: location.y - 4, width: 8, height: 8)), with: .color(.primary))
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isEditing { model.beginEditGesture(); isEditing=true }
                        if dragPointID == nil {
                            dragPointID = nearestEditablePoint(to: value.startLocation, in: rect)
                            if dragPointID == nil { addPoint(at: value.startLocation, in: rect); dragPointID = nearestEditablePoint(to: value.startLocation, in: rect) }
                        }
                        guard let id = dragPointID else { return }
                        movePoint(id, to: value.location, in: rect)
                    }
                    .onEnded { _ in dragPointID = nil; if isEditing { model.endEditGesture(actionName:target.title); isEditing=false } }
            )
        }
        .accessibilityRepresentation {
            VStack {
                ForEach(curve.points) {point in
                    WNumericRow(title:WStrings.coordinateX,value:coordinateBinding(point.id,x:true))
                        .disabled(point.id == curve.points.first?.id || point.id == curve.points.last?.id)
                    WNumericRow(title:WStrings.coordinateY,value:coordinateBinding(point.id,x:false))
                        .disabled(point.id == curve.points.first?.id || point.id == curve.points.last?.id)
                }
                Button(WStrings.add) {
                    updateCurve {$0.points.append(MotionCurvePoint(anchor:MotionCoordinate(x:0.5,y:0.5)));$0.ensureEndpoints()}
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onDisappear { if isEditing { model.endEditGesture(actionName:target.title); isEditing=false } }
        .onChange(of: isValid) { _, valid in if !valid { dismiss() } }
    }

    private func coordinateBinding(_ id:UUID,x:Bool) -> Binding<Double> {
        Binding(get:{
            guard let point=curve.points.first(where:{$0.id==id}) else {return 0}
            return x ? point.anchor.x:point.anchor.y
        },set:{value in
            updateCurve {curve in
                guard let i=curve.points.firstIndex(where:{$0.id==id}) else {return}
                if x {curve.points[i].anchor.x=min(max(value,0),1)} else {curve.points[i].anchor.y=min(max(value,0),1)}
                curve.ensureEndpoints()
            }
        })
    }

    private func nearestEditablePoint(to location: CGPoint, in rect: CGRect) -> UUID? {
        curve.points.dropFirst().dropLast().min { lhs, rhs in
            distance(lhs.anchor, location, rect) < distance(rhs.anchor, location, rect)
        }.flatMap { point in distance(point.anchor, location, rect) <= 12 ? point.id : nil }
    }

    private func distance(_ anchor: MotionCoordinate, _ location: CGPoint, _ rect: CGRect) -> CGFloat {
        hypot(rect.minX + rect.width * anchor.x - location.x, rect.maxY - rect.height * anchor.y - location.y)
    }

    private func addPoint(at location: CGPoint, in rect: CGRect) {
        updateCurve { curve in
            let x = min(max(Double((location.x - rect.minX) / rect.width), 0), 1)
            let y = min(max(Double((rect.maxY - location.y) / rect.height), 0), 1)
            curve.points.append(MotionCurvePoint(anchor: MotionCoordinate(x: x, y: y)))
            curve.ensureEndpoints()
        }
    }

    private func movePoint(_ id: UUID, to location: CGPoint, in rect: CGRect) {
        updateCurve { curve in
            guard let index = curve.points.firstIndex(where: { $0.id == id }), index > 0, index < curve.points.count - 1 else { return }
            curve.points[index].anchor = MotionCoordinate(
                x: min(max(Double((location.x - rect.minX) / rect.width), 0), 1),
                y: min(max(Double((rect.maxY - location.y) / rect.height), 0), 1)
            )
            curve.ensureEndpoints()
        }
    }

    private func updateCurve(_ edit: (inout MotionCurve) -> Void) {
        model.edit([target.editTarget]) { edit(&$0) }
    }
}

struct GradientStopsEditorWindow: View {
    let target: GradientStopsEditorTarget
    @Bindable var model: EditorModel

    var body: some View {
        if let object = WalavideoAPI.object(target.objectID).value(in: model.project),
           WalavideoAPI.color(AnimatedColorTarget(rawValue: target.target), in: target.objectID).value(in: model.project) != nil {
            let bindings = ColorContentBindings(
                object: WalavideoObjectEditing(model: model, object: object).binding,
                target: AnimatedColorTarget(rawValue: target.target),
                model: model
            )
            // Array order remains the tie-breaker for coincident stops; the editor is
            // simply presented in position order.
            let displayedStops = bindings.gradient.wrappedValue.stops.enumerated()
                .sorted { left, right in
                    left.element.positionPercent == right.element.positionPercent
                        ? left.offset < right.offset
                        : left.element.positionPercent < right.element.positionPercent
                }
                .map { $0.element }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        ControlGroup {
                            Button {
                                bindings.gradientAngle.wrappedValue += 180
                            } label: {
                                Image(systemName: "arrow.left.and.right")
                            }
                            .help(WStrings.invert)
                            .accessibilityLabel(WStrings.invert)

                            Button {
                                bindings.gradientAngle.wrappedValue += 90
                            } label: {
                                Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90")
                            }
                            .help(WStrings.rotate90)
                            .accessibilityLabel(WStrings.rotate90)
                        }
                        Spacer()
                    }

                    GradientStopBar(
                        settings: bindings.gradient.wrappedValue,
                        add: { position in addStop(at: position, bindings: bindings) },
                        move: { id, position in
                            bindings.gradientStopPosition(id).wrappedValue = position
                        }
                    )
                    .frame(height: 34)

                    WalavideoNumericGroup {
                        ForEach(displayedStops) { stop in
                            GradientStopEditorRow(
                                bindings: bindings,
                                stop: stop,
                                remove: { removeStop(stop.id) }
                            )
                        }
                    }
                }
                .padding(16)
            }
        }
    }

    private func addStop(at position: Double, bindings: ColorContentBindings) {
        var gradient = bindings.gradient.wrappedValue
        let color = FillGradientRenderer.stopColor(at: position, settings: gradient)
            ?? gradient.stops
            .last(where: { $0.positionPercent <= position })?.color
            ?? gradient.stops.first?.color
            ?? .white
        gradient.stops.append(FillGradientStop(positionPercent: position, color: color))
        bindings.gradient.wrappedValue = gradient
    }

    private func removeStop(_ id: UUID) {
        model.edit(mutations: [WalavideoAPI.removeGradientStop(id,
            target: AnimatedColorTarget(rawValue: target.target), objectID: target.objectID)])
    }
}

private struct GradientStopEditorRow: View {
    let bindings: ColorContentBindings
    let stop: FillGradientStop
    let remove: () -> Void

    var body: some View {
        WNumericRow(
            title: "",
            value: bindings.gradientStopPosition(stop.id),
            suffix: "%",
            animatable: true,
            animation: bindings.numericAnimation(
                key: bindings.target.gradientStopPosition(stop.id),
                fallback: bindings.gradientStopPosition(stop.id)
            ),
            accessory: AnyView(HStack {
                OKLCHColorPicker(
                    color: bindings.gradientStopColor(stop.id),
                    animation: bindings.gradientStopAnimation(stop.id),
                    showsOpacity: true
                )
                Button(WStrings.delete, role: .destructive, action: remove)
                    .disabled(bindings.gradient.wrappedValue.stops.count <= 1)
            })
        )
        .accessibilityLabel(WStrings.position)
    }
}

private struct GradientStopBar: View {
    let settings: FillGradientSettings
    @Environment(EditorModel.self) private var model
    let add: (Double) -> Void
    let move: (UUID, Double) -> Void
    @State private var draggedStopID: UUID?
    @State private var renderedImage: CGImage?

    private var stops: [FillGradientStop] { settings.stops }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                TransparencyCheckerboard()
                if let renderedImage {
                    Image(decorative: renderedImage, scale: 1)
                        .resizable()
                        .interpolation(.none)
                }
                Canvas { context, size in
                    for stop in stops {
                        let x = size.width * stop.positionPercent / 100
                        let marker = Path(CGRect(x: x - 2, y: 0, width: 4, height: size.height))
                        context.stroke(marker, with: .color(.primary), lineWidth: 1)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let position = percent(value.startLocation.x, width: proxy.size.width)
                        if draggedStopID == nil {
                            draggedStopID = stops.min(by: {
                                abs($0.positionPercent - position) < abs($1.positionPercent - position)
                            }).flatMap { candidate in
                                abs(candidate.positionPercent - position) <= 5 ? candidate.id : nil
                            }
                            if draggedStopID != nil { model.beginEditGesture() }
                        }
                        if let id = draggedStopID {
                            move(id, percent(value.location.x, width: proxy.size.width))
                        }
                    }
                    .onEnded { value in
                        if draggedStopID == nil {
                            add(percent(value.location.x, width: proxy.size.width))
                        }
                        finishDrag()
                    }
            )
        }
        .accessibilityLabel(WStrings.colourBar)
        .onAppear(perform: refreshImage)
        .onDisappear { finishDrag() }
        .onChange(of: settings) { _, _ in refreshImage() }
    }

    private func finishDrag() {
        guard draggedStopID != nil else { return }
        draggedStopID = nil
        model.endEditGesture(actionName: WStrings.edit)
    }

    private func refreshImage() {
        renderedImage = FillGradientRenderer.stopBarCGImage(settings: settings)
    }

    private func percent(_ x: CGFloat, width: CGFloat) -> Double {
        guard width > 0 else { return 0 }
        return min(max(Double(x / width * 100), 0), 100)
    }
}

struct ShapeCutoutProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            ShapeProperties(shape: bindings.shapeCutoutBinding(\.shape), pathEditAddress:.effect(objectID:object.wrappedValue.id,effectID:effectID)) { field, _ in
                cutoutRow(field.cutoutParameter, bindings: bindings)
            }
            cutoutRow(.x, bindings: bindings)
            cutoutRow(.y, bindings: bindings)
            WalavideoInspectorToggle(WStrings.invert, sources: bindings.sources { $0.shapeCutoutBinding(\.isInverted) })
        }
    }

    private func cutoutRow(_ parameter: ShapeCutoutParameter,
                           bindings: VideoEffectPropertyBindings) -> some View {
        WalavideoEffectNumericProperty(bindings: bindings, key: parameter.animationKey)
    }
}

struct ClippingProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoNumericGroup {
            ForEach(ClippingParameter.allCases, id: \.self) { parameter in
                WalavideoEffectNumericProperty(bindings: bindings, key: parameter.animationKey)
            }
        }
        WalavideoInspectorToggle(WStrings.expandEdges, sources: bindings.sources { $0.clippingBinding(\.extendsEdges) })
    }
}

struct ContourBoundaryEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoInspectorToggle(WStrings.contourBoundaryUsesVisualSize,
            sources: bindings.sources { $0.contourBoundaryUsesVisualSize })
    }
}

struct OutlineEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    var body: some View {
        let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
        WalavideoInspectorGroup(WStrings.colour) {
            ColorContentProperties(bindings: bindings.colorContent)
        }
        WalavideoInspectorGroup(WStrings.style) {
            WalavideoNumericGroup {
                WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.width)
                WEnumPicker(title: WStrings.position, selection: bindings.outlinePosition)
                WEnumPicker(title: WStrings.cornerShape, selection: bindings.outlineJoin)
                WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.miterLimitAngle)
                    .disabled(bindings.outlineJoin.wrappedValue != .miter)
                WalavideoEffectNumericProperty(bindings: bindings, key: EffectAnimationKey.strength)
                WEnumPicker(title: WStrings.blendMode, selection: bindings.outlineBlendMode)
                WalavideoInspectorToggle(WStrings.includeInBounds, sources: bindings.sources { $0.outlineIncludesInObjectBounds })
            }
        }
    }
}

struct WalavideoDisplacementNumericProperty: View {
    let bindings: VideoEffectPropertyBindings
    let parameter: DisplacementParameter

    var body: some View {
        WalavideoEffectNumericProperty(bindings: bindings, key: parameter.animationKey)
    }
}

/// One of an effect's numbers, named, united and ranged by its Core definition, which the field links and
/// Insight read too.
struct WalavideoEffectNumericProperty: View {
    let bindings: VideoEffectPropertyBindings
    let key: (UUID) -> String

    var body: some View {
        let key = key(bindings.effectID)
        if let shown = WalavideoAPI.numericPresentation(of: bindings.object.wrappedValue, key: key) {
            bindings.numericRow(title: shown.name, suffix: shown.unit, key: key, sliderRange: shown.sliderRange,
                                sliderTracksValue: shown.sliderTracksValue, requiresPositive: shown.requiresPositive,
                                inputRange: shown.inputRange)
        }
    }
}

@MainActor
struct VideoEffectPropertyBindings {
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel
    /// The objects presented together with `object`. A write reaches the effect standing at the
    /// same position on each of them.
    var targetIDs: [UUID] = []

    /// The effect standing where `effectID` stands, on each of the objects.
    var effects: [(objectID: UUID, effectID: UUID)] {
        WalavideoAPI.correspondingEffect(of: effectID, in: object.wrappedValue.id, among: targetIDs, in: model.project)?
            .map { (objectID: $0.key, effectID: $0.value) } ?? []
    }

    /// The effect's settings, as the typed `Settings` of its own view, on each object a write reaches.
    func settingsFields<Settings>(
        get: @escaping (VideoEffectSettings) -> Settings?,
        set: @escaping (inout VideoEffectSettings, Settings) -> Void
    ) -> [WalavideoAPI.Field<Settings>] {
        effects.map { WalavideoAPI.videoSettings(effectID: $0.effectID, objectID: $0.objectID).field(get: get, set: set) }
    }

    /// The same value of the effect on each object, one source each, so that a checkbox shows the
    /// standard mixed state where they differ.
    func sources(_ binding: (VideoEffectPropertyBindings) -> Binding<Bool>) -> [Binding<Bool>] {
        effects.map { effect in
            binding(VideoEffectPropertyBindings(
                object: Binding(get: { WalavideoAPI.object(effect.objectID).value(in: model.project) ?? object.wrappedValue }, set: { _ in }),
                effectID: effect.effectID, model: model))
        }
    }

    /// `sources` for a member of the typed settings of the effect.
    func settingSources<Settings, Value>(
        _ path: WritableKeyPath<Settings, Value>, fallback: Value,
        get: @escaping (VideoEffectSettings) -> Settings?,
        set: @escaping (inout VideoEffectSettings, Settings) -> Void
    ) -> [Binding<Value>] {
        settingsFields(get: get, set: set).map { field in
            let member = field.member(path)
            return Binding(get: { member.value(in: model.project) ?? fallback },
                           set: { value in model.edit([member]) { $0 = value } })
        }
    }

    func numberBinding(key: String) -> Binding<Double>? {
        let target = WalavideoAPI.objectNumber(key, in: object.wrappedValue.id)
        guard let current = target.value(in: model.project) else { return nil }
        return Binding(
            get: { target.value(in: model.project) ?? current },
            set: { value in
                let selected = effects
                let targets = selected.compactMap { effect in
                    WalavideoAPI.correspondingEffectFieldKey(key, in: object.wrappedValue.id,
                        on: effect.objectID, in: model.project).map {
                            WalavideoAPI.objectNumber($0, in: effect.objectID)
                        }
                }
                guard targets.count == selected.count else { return }
                model.edit(targets) { $0 = value }
            }
        )
    }

    @ViewBuilder
    func numericRow(
        title: String, suffix: String, key: String,
        sliderRange: ClosedRange<Double>? = nil, sliderTracksValue: Bool = false,
        requiresPositive: Bool = false, inputRange: ClosedRange<Double>? = nil
    ) -> some View {
        if let value = numberBinding(key: key) {
            WNumericRow(
                title: title,
                value: value,
                suffix: suffix, animatable: true,
                animation: numericAnimation(key: key, fallback: value),
                sliderRange: sliderRange, sliderTracksValue: sliderTracksValue, requiresPositive: requiresPositive,
                minimumExclusive: inputRange?.lowerBound.nextDown, maximumExclusive: inputRange?.upperBound.nextUp
            )
        }
    }

    var colorAnimation: WColorAnimationBinding {
        WColorAnimationBinding(
            object: object,
            target: EffectAnimationKey.colorTarget(effectID),
            model: model
        )
    }

    /// The effect's colour part, the one shared by fill, outline and shadow.
    var colorContent: ColorContentBindings {
        ColorContentBindings(object: object, target: EffectAnimationKey.colorTarget(effectID), model: model,
                             effectID: effectID, targetIDs: targetIDs)
    }

    var isInverted: Binding<Bool> {
        settingBinding(
            fallback: false,
            get: {
                guard case let .fill(value) = $0 else { return false }
                return value.isInverted
            },
            set: {
                guard case var .fill(value) = $0 else { return }
                value.isInverted = $1
                $0 = .fill(value)
            }
        )
    }

    var fillBlendMode: Binding<WalavideoCore.BlendMode> {
        settingBinding(
            fallback: .normal,
            get: {
                guard case let .fill(value) = $0 else { return .normal }
                return value.blendMode
            },
            set: {
                guard case var .fill(value) = $0 else { return }
                value.blendMode = $1
                $0 = .fill(value)
            }
        )
    }

    func blendWithBackgroundBinding<Value>(_ keyPath: WritableKeyPath<BlendWithBackgroundEffectSettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath, fallback: BlendWithBackgroundEffectSettings()[keyPath: keyPath],
            get: { if case let .blendWithBackground(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.blendWithBackground)
    }

    func shapeCutoutBinding<Value>(_ keyPath: WritableKeyPath<ShapeCutoutSettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath,
            fallback: ShapeCutoutSettings(shape: ShapeSpec(width: 0, height: 0))[keyPath: keyPath],
            get: { if case let .shapeCutout(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.shapeCutout)
    }

    var contourBoundaryUsesVisualSize: Binding<Bool> {
        typedSettingBinding(\.usesVisualSize, fallback: false,
            get: { if case let .contourBoundary(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.contourBoundary)
    }

    func clippingBinding<Value>(_ keyPath: WritableKeyPath<ClippingSettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath, fallback: ClippingSettings()[keyPath: keyPath],
            get: { if case let .clipping(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.clipping)
    }

    func displacementBinding<Value>(_ keyPath: WritableKeyPath<DisplacementMapSettings, Value>) -> Binding<Value> {
        return Binding(get: {
            guard let effect = object.wrappedValue.allVideoEffects.first(where: { $0.id == effectID }),
                  case let .displacementMap(settings) = effect.settings else {
                return DisplacementMapSettings()[keyPath: keyPath]
            }
            return settings[keyPath: keyPath]
        }, set: { value in
            model.edit(effects.map { WalavideoAPI.displacement(effectID: $0.effectID, objectID: $0.objectID).member(keyPath) }) {
                $0 = value
            }
        })
    }

    func shadowBinding<Value>(_ keyPath: WritableKeyPath<ShadowEffectSettings, Value>) -> Binding<Value> {
        settingBinding(
            fallback: ShadowEffectSettings()[keyPath: keyPath],
            get: { settings in
                guard case let .shadow(value) = settings else {
                    return ShadowEffectSettings()[keyPath: keyPath]
                }
                return value[keyPath: keyPath]
            },
            set: { settings, newValue in
                guard case var .shadow(value) = settings else { return }
                value[keyPath: keyPath] = newValue
                value.radius = max(0, value.radius)
                settings = .shadow(value)
            }
        )
    }
    var blurExtendsEdges: Binding<Bool> {
        typedSettingBinding(
            \BlurEffectSettings.extendsEdges,
            fallback: false,
            get: { if case let .blur(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.blur
        )
    }

    func glowBinding<Value>(_ keyPath: WritableKeyPath<GlowEffectSettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath, fallback: GlowEffectSettings()[keyPath: keyPath],
            get: { if case let .glow(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.glow)
    }

    func luminanceKeyBinding<Value>(_ keyPath: WritableKeyPath<LuminanceKeySettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath, fallback: LuminanceKeySettings()[keyPath: keyPath],
            get: { if case let .luminanceKey(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.luminanceKey)
    }

    func binarizeBinding<Value>(_ keyPath: WritableKeyPath<BinarizeSettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath, fallback: BinarizeSettings()[keyPath: keyPath],
            get: { if case let .binarize(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.binarize)
    }

    func chromaKeyBinding<Value>(_ keyPath: WritableKeyPath<ChromaKeyEffectSettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath, fallback: ChromaKeyEffectSettings()[keyPath: keyPath],
            get: { if case let .chromaKey(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.chromaKey)
    }

    func pixelScaleBinding<Value>(_ keyPath: WritableKeyPath<PixelScaleSettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath, fallback: PixelScaleSettings()[keyPath: keyPath],
            get: { if case let .pixelScale(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.pixelScale)
    }

    func directionalBlurBinding<Value>(_ keyPath: WritableKeyPath<DirectionalBlurSettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath, fallback: DirectionalBlurSettings()[keyPath: keyPath],
            get: { if case let .directionalBlur(value) = $0 { value } else { nil } }, set: VideoEffectSettings.directionalBlur)
    }

    func radialBlurBinding<Value>(_ keyPath: WritableKeyPath<RadialBlurSettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath, fallback: RadialBlurSettings()[keyPath: keyPath],
            get: { if case let .radialBlur(value) = $0 { value } else { nil } }, set: VideoEffectSettings.radialBlur)
    }

    var radialBlurCenterUnit: Binding<RadialBlurCenterUnit> {
        Binding(get: { radialBlurBinding(\.centerUnit).wrappedValue }, set: { unit in
            convertEachEffect { model.convertRadialBlurCenterUnit(objectID: $0, effectID: $1, to: unit, atFrame: $2) }
        })
    }

    func mosaicBinding<Value>(_ keyPath: WritableKeyPath<MosaicSettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath, fallback: MosaicSettings()[keyPath: keyPath],
            get: { if case let .mosaic(value) = $0 { value } else { nil } }, set: VideoEffectSettings.mosaic)
    }

    var mosaicSizeUnit: Binding<MosaicUnit> {
        Binding(get: { mosaicBinding(\.sizeUnit).wrappedValue }, set: { unit in
            convertEachEffect { model.convertMosaicSizeUnit(objectID: $0, effectID: $1, to: unit, atFrame: $2) }
        })
    }

    var mosaicCenterUnit: Binding<MosaicUnit> {
        Binding(get: { mosaicBinding(\.centerUnit).wrappedValue }, set: { unit in
            convertEachEffect { model.convertMosaicCenterUnit(objectID: $0, effectID: $1, to: unit, atFrame: $2) }
        })
    }

    func noiseBinding<Value>(_ keyPath: WritableKeyPath<NoiseSettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath, fallback: NoiseSettings()[keyPath: keyPath],
            get: { if case let .noise(value) = $0 { value } else { nil } }, set: VideoEffectSettings.noise)
    }

    var noiseCenterUnit: Binding<NoiseCenterUnit> {
        Binding(get: { noiseBinding(\.centerUnit).wrappedValue }, set: { unit in
            convertEachEffect { model.convertNoiseCenterUnit(objectID: $0, effectID: $1, to: unit, atFrame: $2) }
        })
    }

    func chromaticAberrationBinding<Value>(_ keyPath: WritableKeyPath<ChromaticAberrationSettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath, fallback: ChromaticAberrationSettings()[keyPath: keyPath],
            get: { if case let .chromaticAberration(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.chromaticAberration)
    }

    var chromaticCenterUnit: Binding<ChromaticCenterUnit> {
        Binding(
            get: { chromaticAberrationBinding(\.centerUnit).wrappedValue },
            set: { unit in
                convertEachEffect { model.convertChromaticCenterUnit(objectID: $0, effectID: $1, to: unit, atFrame: $2) }
            }
        )
    }

    func spillSuppressionBinding<Value>(_ keyPath: WritableKeyPath<SpillSuppressionEffectSettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath, fallback: SpillSuppressionEffectSettings()[keyPath: keyPath],
            get: { if case let .spillSuppression(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.spillSuppression)
    }

    func randomMoveBinding<Value>(_ keyPath: WritableKeyPath<RandomMoveEffectSettings, Value>) -> Binding<Value> {
        typedSettingBinding(keyPath, fallback: RandomMoveEffectSettings()[keyPath: keyPath],
            get: { if case let .randomMove(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.randomMove)
    }

    var boundaryFollowsMovement: Binding<Bool> {
        positionBinding(\.boundaryFollowsMovement, fallback: true)
    }
    var boundaryFollowsScale: Binding<Bool> {
        positionBinding(\.boundaryFollowsScale, fallback: true)
    }
    var boundaryFollowsRotation: Binding<Bool> {
        positionBinding(\.boundaryFollowsRotation, fallback: true)
    }
    var flipHorizontal: Binding<Bool> {
        flipBinding(\.flipHorizontal, fallback: false)
    }
    var flipVertical: Binding<Bool> {
        flipBinding(\.flipVertical, fallback: false)
    }
    var flipCenter: Binding<CGPoint> {
        flipBinding(\.center, fallback: CGPoint(x: 0.5, y: 0.5))
    }

    var outlinePosition: Binding<StrokePosition> {
        outlineBinding(\.position, fallback: .outside)
    }
    var outlineJoin: Binding<StrokeLineJoin> {
        outlineBinding(\.lineJoin, fallback: .miter)
    }

    var outlineIncludesInObjectBounds: Binding<Bool> {
        outlineBinding(\.includesInObjectBounds, fallback: false)
    }
    var outlineBlendMode: Binding<WalavideoCore.BlendMode> {
        outlineBinding(\.blendMode, fallback: .normal)
    }

    private func outlineBinding<Value>(
        _ keyPath: WritableKeyPath<OutlineEffectSettings, Value>,
        fallback: Value
    ) -> Binding<Value> {
        settingBinding(
            fallback: fallback,
            get: {
                guard case let .outline(value) = $0 else { return fallback }
                return value[keyPath: keyPath]
            },
            set: {
                guard case var .outline(value) = $0 else { return }
                value[keyPath: keyPath] = $1
                $0 = .outline(value)
            }
        )
    }

    func placementBinding<Value>(
        _ keyPath: WritableKeyPath<PlacementEffectSettings, Value>,
        fallback: Value
    ) -> Binding<Value> {
        let field = WalavideoAPI.placement(effectID: effectID, objectID: object.wrappedValue.id).member(keyPath)
        return Binding(
            get: { field.value(in: model.project) ?? fallback },
            set: { value in model.edit(placementFields.map { $0.member(keyPath) }) { $0 = value } }
        )
    }

    private var placementFields: [WalavideoAPI.Field<PlacementEffectSettings>] {
        effects.map { WalavideoAPI.placement(effectID: $0.effectID, objectID: $0.objectID) }
    }

    var placementReferenceCandidates: [Object] {
        let id = object.wrappedValue.id
        let project = model.project
        guard let space = WalavideoAPI.space(containingObject: id, in: project) else { return [] }
        let fields = placementFields.map { $0.member(\.targetObjectID) }
        guard !fields.isEmpty else { return [] }
        return space.timeline.placementCandidates(for: id).filter { candidate in
            (try? WalavideoAPI.editedProject(project, fields: fields) { $0 = candidate.id }) != nil
        }
    }

    func positionBinding<Value>(
        _ keyPath: WritableKeyPath<PositionEffectSettings, Value>,
        fallback: Value
    ) -> Binding<Value> {
        typedSettingBinding(
            keyPath,
            fallback: fallback,
            get: { if case let .position(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.position
        )
    }

    private func flipBinding<Value>(
        _ keyPath: WritableKeyPath<FlipEffectSettings, Value>,
        fallback: Value
    ) -> Binding<Value> {
        typedSettingBinding(
            keyPath,
            fallback: fallback,
            get: { if case let .flip(value) = $0 { value } else { nil } },
            set: VideoEffectSettings.flip
        )
    }

    private func typedSettingBinding<Settings, Value>(
        _ keyPath: WritableKeyPath<Settings, Value>,
        fallback: Value,
        get: @escaping (VideoEffectSettings) -> Settings?,
        set: @escaping (Settings) -> VideoEffectSettings
    ) -> Binding<Value> {
        settingBinding(
            fallback: fallback,
            get: { get($0)?[keyPath: keyPath] ?? fallback },
            set: { settings, newValue in
                guard var value = get(settings) else { return }
                value[keyPath: keyPath] = newValue
                settings = set(value)
            }
        )
    }

    private func settingBinding<Value>(
        fallback: Value,
        get: @escaping (VideoEffectSettings) -> Value,
        set: @escaping (inout VideoEffectSettings, Value) -> Void
    ) -> Binding<Value> {
        let field = WalavideoAPI.videoSettings(effectID: effectID, objectID: object.wrappedValue.id)
        return Binding(
            get: { field.value(in: model.project).map(get) ?? fallback },
            set: { newValue in
                let fields = effects.map { WalavideoAPI.videoSettings(effectID: $0.effectID, objectID: $0.objectID) }
                model.edit(fields) { set(&$0, newValue) }
            }
        )
    }

    /// A unit conversion of the effect of every object, as one undo step.
    private func convertEachEffect(_ convert: (_ objectID: UUID, _ effectID: UUID, _ frame: Int) -> Void) {
        model.beginEditGesture()
        for effect in effects {
            guard let frame = model.previewFrame(forObjectID: effect.objectID) else { continue }
            convert(effect.objectID, effect.effectID, frame)
        }
        model.endEditGesture(actionName: WStrings.edit)
    }

    func numericAnimation(
        key: String,
        fallback: Binding<Double>
    ) -> WObjectAnimationBinding {
        WObjectAnimationBinding(
            objectID: object.wrappedValue.id,
            propertyKey: key,
            fallback: fallback,
            displayValue: { $0 },
            storageValue: { $0 }
        )
    }
}

private enum EffectCatalogSidebarSelection: Hashable {
    case all
    case favorites
    case group(String)
}

enum EffectCatalogSearch {
    static func matches(_ definition: EffectDefinitionDescriptor, query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return ([definition.displayName, definition.group] + definition.searchTerms)
            .contains { $0.localizedStandardContains(query) }
    }
}

enum EffectCatalogOrdering {
    static func definitions(
        _ definitions: [EffectDefinitionDescriptor]
    ) -> [EffectDefinitionDescriptor] {
        definitions.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    static func groups(_ groups: Set<String>) -> [String] {
        groups.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

struct EffectCatalogSheet: View {
    @Bindable var model: EditorModel
    let request: EffectCatalogRequest
    var close: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var sidebarSelection: EffectCatalogSidebarSelection = .all
    @State private var search = ""
    @AppStorage("favoriteEffectTypeIDs") private var favoriteStorage = ""

    /// Only what the catalog can create, by the same creation that adding an effect uses.
    private var availableDefinitions: [EffectDefinitionDescriptor] {
        let available = if close != nil, let id = request.primaryObjectID {
            model.availableEffectDefinitions(targetObjectIDs: [id], scope: request.scope)
        } else {
            model.availableEffectDefinitions(primaryObjectID: request.primaryObjectID, scope: request.scope)
        }
        let layers = CockpitModeEffectInitialValues.otherLayers(of: request.primaryObjectID, in: model.project)
        return available.filter { CockpitModeEffectInitialValues.makeEffect($0.typeID, otherLayers: layers) != nil }
    }

    private var definitions: [EffectDefinitionDescriptor] {
        EffectCatalogOrdering.definitions(availableDefinitions.filter { definition in
            let matchesSidebar: Bool = switch sidebarSelection {
            case .all: true
            case .favorites: favorites.contains(definition.typeID)
            case let .group(group): definition.group == group
            }
            guard matchesSidebar else { return false }
            return EffectCatalogSearch.matches(definition, query: search)
        })
    }

    private var groups: [String] {
        EffectCatalogOrdering.groups(Set(availableDefinitions.map(\.group)))
    }

    private var favorites: Set<EffectTypeID> {
        Set(favoriteStorage.split(separator: "\n").map { EffectTypeID(rawValue: String($0)) })
    }

    var body: some View {
        if close == nil {
            catalog
                .frame(minWidth: 470, idealWidth: 470, minHeight: 400, idealHeight: 400)
                .presentationSizing(.fitted)
        } else {
            catalog
        }
    }

    private var catalog: some View {
        NavigationSplitView {
            List(selection: $sidebarSelection) {
                Text(WStrings.all).tag(EffectCatalogSidebarSelection.all)
                Text(WStrings.favourites).tag(EffectCatalogSidebarSelection.favorites)
                ForEach(groups, id: \.self) { group in
                    Text(group).tag(EffectCatalogSidebarSelection.group(group))
                }
            }
        } detail: {
            List {
                ForEach(definitions) { definition in
                    let isFavorite = favorites.contains(definition.typeID)
                    let favoriteLabel = isFavorite ? WStrings.removeFromFavourites : WStrings.addToFavourites
                    let favoriteButton = Button(favoriteLabel, systemImage: isFavorite ? "star.fill" : "star") {
                        toggleFavorite(definition.typeID)
                    }
                    HStack {
                        Button {
                            addAndDismiss(definition.typeID)
                        } label: {
                            Text(definition.displayName)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        favoriteButton
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help(favoriteLabel)
                            .accessibilityHidden(true)
                    }
                    .accessibilityActions { favoriteButton }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack {
                    Spacer()
                    Button(WStrings.cancel, role: .cancel, action: closeCatalog)
                        .keyboardShortcut(.cancelAction)
                }
                .padding()
            }
        }
        .searchable(text: $search, placement: .sidebar)
    }

    private func toggleFavorite(_ typeID: EffectTypeID) {
        var values = favorites
        if values.contains(typeID) { values.remove(typeID) } else { values.insert(typeID) }
        favoriteStorage = values.map(\.rawValue).sorted().joined(separator: "\n")
    }

    private func addAndDismiss(_ typeID: EffectTypeID) {
        let layers = CockpitModeEffectInitialValues.otherLayers(of: request.primaryObjectID, in: model.project)
        guard let effect = CockpitModeEffectInitialValues.makeEffect(typeID, otherLayers: layers) else {
            closeCatalog()
            return
        }
        if close != nil, let id = request.primaryObjectID {
            model.addEffect(effect, targetObjectIDs: [id], primaryObjectID: id,
                insertionAfterEffectID: request.insertionAfterEffectID, scope: request.scope,
                initializationFrame: model.previewFrame(forObjectID: id))
        } else {
            model.addEffect(effect, request: request)
        }
        closeCatalog()
    }

    private func closeCatalog() {
        if let close { close() } else { dismiss() }
    }
}

@MainActor
enum VideoEffectPropertiesRegistry {
    static let makeProperties: [EffectTypeID: (Binding<Object>, UUID, EditorModel) -> AnyView] = [
        .fill: { object, effectID, model in
                AnyView(FillEffectProperties(
                    object: object,
                    effectID: effectID,
                    model: model
                ))
            },
        .outline: { object, effectID, model in
                AnyView(OutlineEffectProperties(
                    object: object,
                    effectID: effectID,
                    model: model
                ))
            },
        .shadow: { object, effectID, model in
                AnyView(ShadowEffectProperties(object: object, effectID: effectID, model: model))
            },
        .glow: { object, effectID, model in
                AnyView(GlowEffectProperties(object: object, effectID: effectID, model: model))
            },
        .blur: { object, effectID, model in
                AnyView(BlurEffectProperties(object: object, effectID: effectID, model: model))
            },
        .directionalBlur: { object, effectID, model in
            AnyView(DirectionalBlurProperties(object: object, effectID: effectID, model: model))
        },
        .lensBlur: { object, effectID, model in
            AnyView(LensBlurProperties(object: object, effectID: effectID, model: model))
        },
        .radialBlur: { object, effectID, model in
            AnyView(RadialBlurProperties(object: object, effectID: effectID, model: model))
        },
        .mosaic: { object, effectID, model in
            AnyView(MosaicProperties(object: object, effectID: effectID, model: model))
        },
        .noise: { object, effectID, model in
            AnyView(NoiseProperties(object: object, effectID: effectID, model: model))
        },
        .blendWithBackground: { object, effectID, model in
                AnyView(BlendWithBackgroundEffectProperties(object: object, effectID: effectID, model: model))
            },
        .colorAdjustment: { object, effectID, model in
                AnyView(ColorAdjustmentEffectProperties(object: object, effectID: effectID, model: model))
            },
        .luminanceKey: { object, effectID, model in
                AnyView(LuminanceKeyProperties(object: object, effectID: effectID, model: model))
            },
        .binarize: { object, effectID, model in
                AnyView(BinarizeProperties(object: object, effectID: effectID, model: model))
            },
        .chromaKey: { object, effectID, model in
                AnyView(ChromaKeyEffectProperties(object: object, effectID: effectID, model: model))
            },
        .pixelScale: { object, effectID, model in
                AnyView(PixelScaleProperties(object: object, effectID: effectID, model: model))
            },
        .chromaticAberration: { object, effectID, model in
                AnyView(ChromaticAberrationProperties(object: object, effectID: effectID, model: model))
            },
        .spillSuppression: { object, effectID, model in
                AnyView(SpillSuppressionEffectProperties(object: object, effectID: effectID, model: model))
            },
        .contourMorph: { object, effectID, model in
            AnyView(ContourMorphProperties(object: object, effectID: effectID, model: model))
        },
        .vectorFieldWarp: { object, effectID, model in
            AnyView(VectorFieldWarpProperties(object: object, effectID: effectID, model: model))
        },
        .meshWarp: { object, effectID, model in
            AnyView(MeshWarpProperties(object: object, effectID: effectID, model: model))
        },
        .displacementMap: { object, effectID, model in
                AnyView(DisplacementMapProperties(object: object, effectID: effectID, model: model))
            },
        .shapeCutout: { object, effectID, model in
                AnyView(ShapeCutoutProperties(object: object, effectID: effectID, model: model))
            },
        .clipping: { object, effectID, model in
                AnyView(ClippingProperties(object: object, effectID: effectID, model: model))
            },
        .contourBoundary: { object, effectID, model in
            AnyView(ContourBoundaryEffectProperties(object: object, effectID: effectID, model: model))
        },
        .applyScale: { _, _, _ in AnyView(EmptyView()) },
        .placement: { object, effectID, model in
                AnyView(PlacementEffectProperties(object: object, effectID: effectID, model: model))
            },
        .position: { object, effectID, model in
                AnyView(PositionEffectProperties(object: object, effectID: effectID, model: model))
            },
        .randomMove: { object, effectID, model in
                AnyView(RandomMoveEffectProperties(object: object, effectID: effectID, model: model))
            },
        .opacity: { object, effectID, model in
                AnyView(OpacityEffectProperties(object: object, effectID: effectID, model: model))
            },
        .flip: { object, effectID, model in
                AnyView(FlipEffectProperties(object: object, effectID: effectID, model: model))
            },
    ]
}
