import SwiftUI
import UniformTypeIdentifiers
import WalavideoCore

struct WalavideoInsightControls: View {
    let model: EditorModel
    let target: WalavideoInsightPresentation
    let close: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        content
            .environment(\.walavideoInsightEditing, true)
            .background(WalavideoInspectorFocusMonitor().frame(width: 0, height: 0))
    }

    @ViewBuilder
    private var content: some View {
        switch target {
        case .numbers(let properties):
            numbers(properties)
        case .fields(let properties):
            ScrollView { WalavideoEffectFieldControls(model: model, properties: properties.filter { model.project.allowsAIReading(objectID: $0.objectID) }).padding() }
        case .space(let id):
            if let space = WalavideoAPI.space(id).value(in: model.project) {
                SpaceInspectorForm(model: model, snapshot: space)
                    .id(id)
            }
        case .object(let id):
            if let object = WalavideoAPI.object(id).value(in: model.project) {
                InspectorForm(model: model, object: object, targetIDs: [id])
                    .id(id)
            }
        case .effect(let objectID, let effectID):
            if let object = WalavideoAPI.object(objectID).value(in: model.project) {
                ScrollView {
                    WalavideoEffectProperties(object: WalavideoObjectEditing(model: model, object: object).binding,
                                              effectID: effectID, model: model)
                        .padding()
                }
                .environment(\.walavideoPropertyTargetIDs, [objectID])
                .id(effectID)
            }
        case .animation(let id):
            if let object = WalavideoAPI.object(id).value(in: model.project) {
                WalavideoAnimationTrackBar(model: model, object: object).id(id)
            }
        case .timeline:
            TimelinePane(model: model)
        case .manipulation(let target):
            WalavideoManipulationView(model: model, presentedTarget: target)
                .id(target.effectID)
        case .effectCatalog(let request):
            EffectCatalogSheet(model: model, request: request, close: close)
                .id(request.id)
        case .graph(let id):
            WalavideoLinkDiagramWindow(model: model).id(id)
        case .path(let target):
            WalavideoPathView(model: model, presentedTarget: target).id(target)
        case .projectSettings:
            ProjectSettingsView(model: model, close: close)
        case .export(.partial):
            PartialExportSheet(model: model, close: close)
        case .export(.still):
            StillExportSheet(model: model, close: close)
        case .layer(_, let id):
            if let index = model.editingTimeline.layers.firstIndex(where: { $0.id == id }) {
                LayerSettingsSheet(layerID: id, layerNumber: index + 1, model: model,
                                   close: close)
                    .id(id)
            }
        case .crop(let target):
            MediaCropSheet(target: target, model: model, close: close)
                .id(target)
        case .subtitle(let id):
            WalavideoSubtitlePanel(model: model, objectID: id).id(id)
        }
    }

    struct NumberSection: Identifiable {
        let id: Int
        let title: String?
        let effectID: UUID?
        let objectID: UUID
        var properties: [WalavideoInsightProperty]
    }

    func numberSections(_ properties: [WalavideoInsightProperty]) -> [NumberSection] {
        var sections: [NumberSection] = []
        for property in properties {
            guard let object = property.presentationObject(in: model) else { continue }
            let effectID = EffectAnimationKey.effectID(in: property.key)
            let group: String?
            if let effectID, let effect = object.allEffects.first(where: { $0.id == effectID }) {
                let prefix = EffectAnimationKey.prefix(effectID)
                let relative = String(property.key.dropFirst(prefix.count))
                group = WalavideoAPI.effectCreationDefinition(effect.typeID)?.fields.first { $0.key == relative }?.group
            } else {
                group = nil
            }
            if let last = sections.last, last.title == group, last.objectID == property.objectID,
               (group == nil || last.effectID == effectID) {
                sections[sections.count - 1].properties.append(property)
            } else {
                sections.append(NumberSection(id: sections.count, title: group, effectID: effectID,
                                              objectID: property.objectID, properties: [property]))
            }
        }
        return sections
    }

    private func numberRows(_ properties: [WalavideoInsightProperty]) -> some View {
        WalavideoNumericGroup {
            ForEach(properties) { property in
                if let object = property.presentationObject(in: model) {
                    WalavideoObjectNumericProperty(object: WalavideoObjectEditing(model: model, object: object).binding,
                                                  key: property.key) {
                        property.presentationObject(in: model) != nil
                    }
                }
            }
        }
    }

    private func numbers(_ properties: [WalavideoInsightProperty]) -> some View {
        ScrollView {
            VStack(alignment: .leading) {
                ForEach(numberSections(properties)) { section in
                    if let title = section.title {
                        WalavideoInspectorGroup(title) { numberRows(section.properties) }
                    } else {
                        numberRows(section.properties)
                    }
                }
            }
            .padding()
        }
    }
}

struct WalavideoEffectFieldPresentation: Sendable, Equatable, Identifiable {
    let objectID: UUID
    let effectID: UUID
    let key: String
    var id: String { "\(objectID.uuidString)/\(effectID.uuidString)/\(key)" }

    @MainActor
    func definition(in model: EditorModel) -> WalavideoAPI.EffectCreationField? {
        guard let effect = WalavideoAPI.effect(effectID, in: objectID).value(in: model.project),
              let value = effect.editableFields[key] ?? WalavideoAPI.effectVariantDefinitions(effect.typeID)
                .first(where: { $0.key == key })?.value(in: effect)?[key],
              let field = WalavideoAPI.effectCreationDefinition(effect.typeID)?.fields.first(where: { $0.key == key }),
              field.name != nil else { return nil }
        switch (field.kind, value) {
        case (.text, .text):
            return !field.choices.isEmpty && field.choices.allSatisfy { field.choiceNames[$0] != nil } ? field : nil
        case (.curve, .curve), (.boolean, .boolean), (.layers, .layers): return field
        default: return nil
        }
    }
}

struct WalavideoEffectFieldControls: View {
    let model: EditorModel
    let properties: [WalavideoEffectFieldPresentation]
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        WalavideoNumericGroup {
                    ForEach(properties) { property in
                        if let definition = property.definition(in: model), let title = definition.name {
                            let field = WalavideoAPI.effectField(property.key, effectID: property.effectID, objectID: property.objectID)
                            if let effect = WalavideoAPI.effect(property.effectID, in: property.objectID).value(in: model.project),
                               let variant = WalavideoAPI.effectVariantDefinitions(effect.typeID).first(where: { $0.key == property.key }) {
                                WalavideoVariantProperty(model: model, property: property, definition: definition, variant: variant)
                            } else if case let .text(current)? = field.value(in: model.project) {
                                WChoicePicker(title: title, selection: Binding(
                                    get: {
                                        if case let .text(value)? = field.value(in: model.project) { return value }
                                        return current
                                    },
                                    set: { value in model.edit([field]) { $0 = .text(value) } }
                                )) {
                                    ForEach(definition.choices, id: \.self) { value in
                                        if let name = definition.choiceNames[value] { Text(name).tag(value) }
                                    }
                                }
                            } else if case .boolean? = field.value(in: model.project) {
                                WalavideoInspectorToggle(title, isOn: Binding(
                                    get: {
                                        guard case let .boolean(value)? = field.value(in: model.project) else { return false }
                                        return value
                                    },
                                    set: { value in model.edit([field]) { $0 = .boolean(value) } }))
                            } else if case let .layers(selected)? = field.value(in: model.project) {
                                // One standard checkbox per layer of the space other than the object's own (2026-12-09, the design lead).
                                WalavideoInspectorGroup(title) {
                                    let layers = WalavideoAPI.space(containingObject: property.objectID, in: model.project)?.timeline.layers ?? []
                                    ForEach(Array(layers.enumerated()).filter { !$0.element.objects.contains { $0.id == property.objectID } },
                                            id: \.element.id) { index, layer in
                                        WalavideoInspectorToggle(layer.displayName(number: index + 1), isOn: Binding(
                                            get: { selected.contains(layer.id) },
                                            set: { isOn in
                                                model.edit([field]) { value in
                                                    guard case let .layers(current) = value else { return }
                                                    value = .layers(isOn ? current + [layer.id] : current.filter { $0 != layer.id })
                                                }
                                            }))
                                    }
                                }
                            } else if case .curve? = field.value(in: model.project) {
                                Button(title) {
                                    openWindow(id: WalavideoWindowID.propertyCurve,
                                        value: PropertyCurveEditorTarget(documentID: model.documentID,
                                            objectID: property.objectID,
                                            source: .effect(id: property.effectID, key: property.key, title: title)))
                                }
                            }
                        }
                    }
        }
    }
}

private struct WalavideoVariantProperty: View {
    let model: EditorModel
    let property: WalavideoEffectFieldPresentation
    let definition: WalavideoAPI.EffectCreationField
    let variant: WalavideoAPI.EffectVariantDefinition
    @State private var pendingChoice: String?
    @State private var importing = false

    private var effect: ObjectEffect? {
        WalavideoAPI.effect(property.effectID, in: property.objectID).value(in: model.project)
    }
    private var values: [String: WalavideoAPI.EditFieldValue]? { effect.flatMap(variant.value(in:)) }
    private var current: String? {
        guard case let .text(value)? = values?[property.key] else { return nil }
        return value
    }
    private func sourceField(for choice: String) -> WalavideoAPI.EffectCreationField? {
        variant.fields.first { field in
            guard let condition = field.requiredWhen, condition.key == property.key,
                  condition.values.contains(choice) else { return false }
            return [.shape, .space, .imageInput, .color].contains(field.kind)
        }
    }
    private func commit(_ choice: String, input: WalavideoAPI.EditFieldValue?) {
        guard let effect, let value = variant.selection(choice, input: input, in: effect) else { return }
        let target = WalavideoAPI.effectVariant(property.key, effectID: property.effectID, objectID: property.objectID)
        model.edit([target], onFailure: { model.presentError($0) }) { $0 = value }
        pendingChoice = nil
    }
    private func choose(_ choice: String) {
        guard choice != current else { pendingChoice = nil; return }
        switch sourceField(for: choice)?.kind {
        case .imageInput, .color:
            pendingChoice = choice
            importing = true
        case .space:
            pendingChoice = choice
        default:
            commit(choice, input: nil)
        }
    }
    private func selectedFile(_ url: URL) {
        guard let choice = pendingChoice ?? current, let source = sourceField(for: choice) else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let reference = try model.registerMedia(url: url)
            switch source.kind {
            case .imageInput: commit(choice, input: .imageInput(.image(reference), .init()))
            case .color:
                let content = ColorContent(kind: .media, color: .white, media: .init(media: reference))
                commit(choice, input: .color(content))
            default: break
            }
        } catch { pendingChoice = nil; model.presentError(error) }
    }
    var body: some View {
        if let current, let title = definition.name {
            let choice = pendingChoice ?? current
            WChoicePicker(title: title, selection: Binding(get: { pendingChoice ?? current }, set: choose)) {
                ForEach(definition.choices, id: \.self) { option in
                    if let name = definition.choiceNames[option] { Text(name).tag(option) }
                }
            }
            .modifier(WalavideoMediaImporter(isPresented: $importing, allowedContentTypes: [.image, .movie],
                                             onSelect: selectedFile, onFailure: { error in
                                                 pendingChoice = nil
                                                 model.presentError(error)
                                             }, onCancellation: { pendingChoice = nil }))
            if sourceField(for: choice)?.kind == .space {
                let selected: UUID? = {
                    guard pendingChoice == nil, let source = sourceField(for: choice),
                          case let .text(value)? = values?[source.key] else { return nil }
                    return UUID(uuidString: value)
                }()
                WalavideoInspectorRow(WStrings.space) {
                    Picker(WStrings.space, selection: Binding<UUID?>(get: { selected }, set: { id in
                        if let id { commit(choice, input: .text(id.uuidString)) }
                    })) {
                        Text(WStrings.notSelected).tag(UUID?.none)
                        ForEach(model.referenceableSpaces(for: property.objectID)) { space in
                            Text(space.name).tag(Optional(space.id))
                        }
                    }.labelsHidden()
                }
            } else if pendingChoice == nil, let source = sourceField(for: choice),
                      [.imageInput, .color].contains(source.kind) {
                let reference: MediaRef? = {
                    switch values?[source.key] {
                    case let .imageInput(.image(ref), _)?: ref
                    case let .color(content)?: content.media.media
                    default: nil
                    }
                }()
                WMediaFileField(title: WStrings.file, objectID: property.objectID, media: reference, model: model,
                                allowedContentTypes: [.image, .movie], onSelect: selectedFile)
            } else if pendingChoice == nil, sourceField(for: choice)?.kind == .shape {
                let address = ShapeEditAddress.effect(objectID: property.objectID, effectID: property.effectID)
                if let shape = address.target.value(in: model.project),
                   let object = WalavideoAPI.object(property.objectID).value(in: model.project) {
                    ShapeProperties(shape: Binding(get: { address.target.value(in: model.project) ?? shape }, set: { value in
                        model.edit([address.target]) { $0 = value }
                    }), pathEditAddress: address) { field, _ in
                        WalavideoObjectNumericProperty(object: WalavideoObjectEditing(model: model, object: object).binding,
                            key: address.animationKey(field.objectProperty.rawValue))
                    }
                }
            }
        }
    }
}

/// コックピットモードのインスペクタ。選択したオブジェクトの種類に応じてセクションを組み立てる
/// ([docs/design/inspector.md])。
///
/// 統一規則: 全般 +（描画可能なら）描画 + kind 固有欄
/// + エフェクト。
struct InspectorPane: View {
    @Bindable var model: EditorModel

    var body: some View {
        let object = model.selectedObjectID.flatMap {
            WalavideoAPI.object($0, in: model.editingSpaceID, project: model.project)
        }
        Group {
            if let object {
                InspectorForm(model: model, object: object, targetIDs: model.selectedObjectIDs)
            } else {
                // Selection-free editing targets the current space.
                SpaceInspectorForm(model: model, snapshot: model.editingSpace)
                    .id(model.editingSpaceID)
            }
        }
        .background(WalavideoInspectorFocusMonitor().frame(width: 0, height: 0))
        // スクロールに関係なく上端へ固定し、スクロールのエッジ効果をバーまで広げる。
        .safeAreaBar(edge: .top) {
            if let object {
                WalavideoAnimationTrackBar(model: model, object: object)
            }
        }
        .transaction { $0.scrollContentOffsetAdjustmentBehavior = .disabled }
    }
}

/// The current space, edited in the same inspector as its objects.
private struct SpaceInspectorForm: View {
    @Bindable var model: EditorModel

    let snapshot: Space

    private var space: Space {
        let target = WalavideoAPI.space(snapshot.id)
        return target.value(in: model.project) ?? snapshot
    }

    private var preset: Binding<String> {
        Binding(get: {
            ApprovedSpaceResolutionPreset.matching(width: space.width,
                                                   height: space.height)?.rawValue ?? "custom"
        }, set: { value in
            if let value = ApprovedSpaceResolutionPreset(rawValue: value) {
                if model.edit(mutations: [WalavideoAPI.spaceResolution(snapshot.id,
                    width: value.width, height: value.height)], actionName: "") {
                    model.invalidatePreview()
                    model.ensureTimelineClock()
                }
            }
        })
    }

    var body: some View {
        let background = WalavideoAPI.spaceBackground(snapshot.id)
        let backgroundColor = Binding(get: { background.value(in: model.project) ?? snapshot.backgroundColor },
            set: { value in
                if model.edit([background], { $0 = value }) { model.invalidatePreview() }
            })
        ScrollView {
            VStack(alignment: .leading) {
                WalavideoInspectorGroup(WStrings.space) {
                    WCommittedText(title: WStrings.name, value: space.name) { value in
                        model.edit([WalavideoAPI.spaceName(snapshot.id)]) { $0 = value }
                    }
                    // The same rows as the objects' pickers and pixel sizes.
                    WalavideoInspectorRow(WStrings.resolution) {
                        Picker(WStrings.resolution, selection: preset) {
                            ForEach(ApprovedSpaceResolutionPreset.allCases) { Text($0.title).tag($0.rawValue) }
                            Text(WStrings.custom).tag("custom")
                        }
                        .labelsHidden()
                    }
                    SpaceDimensionProperties(spaceID: snapshot.id, model: model)
                    WOKLCHColorField(title: WStrings.colour, color: backgroundColor)
                    WColorChannelRow(title: WStrings.opacity, color: backgroundColor, axis: .alpha)
                    WCommittedText(title: WStrings.notes, value: space.memo) { value in
                        model.edit([WalavideoAPI.spaceMemo(snapshot.id)]) { $0 = value }
                    }
                }
                RightsWatermarkSection(spaceID: snapshot.id, model: model)
                WatermarkPlacementPicker(placement: Binding(
                    get: { space.aiWatermarkPlacement },
                    set: { model.setAIWatermarkPlacement($0, for: snapshot.id) }
                ))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
    }
}

struct SpaceDimensionProperties: View {
    let spaceID: UUID
    @Bindable var model: EditorModel

    var body: some View {
        if let space = WalavideoAPI.space(spaceID).value(in: model.project) {
            WalavideoNumericGroup {
                ForEach(SpaceDimension.allCases, id: \.self) { dimension in
                    WNumericRow(title: dimension == .width ? WStrings.width : WStrings.height,
                        value: binding(dimension, snapshot: space), suffix: "px",
                        format: .number.precision(.fractionLength(0)),
                        sliderRange: 0...1000, sliderTracksValue: true,
                        graphField: GraphPort(owner: spaceID, key: dimension.rawValue))
                }
            }
        }
    }

    private func binding(_ dimension: SpaceDimension, snapshot: Space) -> Binding<Double> {
        let field = WalavideoAPI.spaceDimension(dimension, in: spaceID)
        return Binding(get: {
            Double(field.value(in: model.project) ?? snapshot[keyPath: dimension.keyPath])
        }, set: { value in
            guard let number = Int(exactly: value.rounded()) else { return }
            model.edit([field]) { $0 = max(16, number) }
            model.invalidatePreview()
            model.ensureTimelineClock()
        })
    }
}

struct InspectorForm: View {
    @Bindable var model: EditorModel
    let object: Object

    var targetIDs: [UUID]? = nil

    private var editing: WalavideoObjectEditing {
        WalavideoObjectEditing(model: model, object: object, targetIDs: targetIDs)
    }

    var objectBinding: Binding<Object> { editing.binding }

    var body: some View {
        let binding = objectBinding
        let selectedObjects = editing.targetIDs.compactMap { WalavideoAPI.object($0).value(in: model.project) }
        let isSingleSelection = selectedObjects.count == 1
        // Objects share the effects section where their effects stand in the same order.
        let showsEffects = selectedObjects.allSatisfy {
            $0.kind != .partialEffect && ($0.kind.supportsVideoEffects || $0.kind.supportsAudioEffects)
        } && WalavideoAPI.effectListsCorrespond(primary: object.id, among: editing.targetIDs, in: model.project)
        ScrollView {
            VStack(alignment: .leading) {
                GeneralSection(
                    object: object, model: model,
                    isSingleSelection: isSingleSelection, targetIDs: editing.targetIDs
                ).equatable()

                if selectedObjects.allSatisfy({ $0.supportsDrawing && $0.kind != .partialEffect }) {
                    DrawingSection(editing: editing, model: model)
                }

                if isSingleSelection {
                    InspectorObjectSections(object: binding, model: model)
                    if object.groupControl != nil {
                        WalavideoInspectorGroup(WStrings.effects) {
                            EffectsInspectorSection(object: binding, model: model, scope: .groupInterior)
                        }
                        VideoEffectPropertiesInspectorSection(object: binding, model: model, scope: .groupInterior)
                    }
                }

                if showsEffects {
                    WalavideoInspectorGroup(WStrings.effects) {
                        EffectsInspectorSection(object: binding, model: model)
                    }
                    VideoEffectPropertiesInspectorSection(
                        object: binding,
                        model: model
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .environment(\.walavideoPropertyTargetIDs, editing.targetIDs)
    }
}

/// The sections of one object's own fields, shared by the inspector and the link diagram.
struct InspectorObjectSections: View {
    @Binding var object: Object
    let model: EditorModel

    func tachieSettingsBinding(_ settings: TachiePlayback) -> Binding<TachiePlayback> {
        let field = WalavideoAPI.objectTachie(object.id)
        return Binding(get: { field.value(in: model.project).flatMap { $0 } ?? settings },
                       set: { value in model.edit([field]) { $0 = value } })
    }

    var body: some View {
        switch object.kind {
        case .shape:
            ShapeSection(object: $object)

        case .partialEffect:
            WalavideoInspectorGroup(WStrings.filter) {
                EffectsInspectorSection(object: $object, model: model)
                VideoEffectPropertiesInspectorSection(object: $object, model: model)
            }
            if let settings = Binding(WalavideoObjectEditing(model: model, object: object).value(WalavideoAPI.objectPartialEffect, fallback: \.partialEffect)) {
                PartialEffectSection(object: $object, settings: settings, model: model)
            }

        case .screenCopy:
            if let settings = Binding(WalavideoObjectEditing(model: model, object: object).value(WalavideoAPI.objectScreenCopy, fallback: \.screenCopy)) {
                WalavideoInspectorGroup(WStrings.screenCopy) {
                    WalavideoInspectorToggle(WStrings.preservesAlpha, isOn: settings.preservesAlpha)
                    WalavideoInspectorToggle(WStrings.hidesUnprocessedDrawing, isOn: settings.clearsSource)
                }
            }

        case .groupControl:
            WalavideoObjectNumericProperty(object: $object, key: WalavideoAPI.groupControlLayerCountKey)
            let field = WalavideoAPI.groupControlComposites(object.id)
            if let currentValue = field.value(in: model.project) {
                WalavideoInspectorToggle(
                    WStrings.groupControlComposites,
                    isOn: Binding(
                        get: { field.value(in: model.project) ?? currentValue },
                        set: { value in model.edit([field]) { $0 = value } }
                    )
                )
            }

        case .spaceReference:
            SpaceReferenceSection(object: $object, model: model)

        case .camera:
            if let settings = object.camera { CameraProperties(object: $object, model: model, settings: settings) }

        case .parallelLight:
            if let settings = object.parallelLight { ParallelLightProperties(object: $object, model: model, settings: settings) }

        case .video:
            VideoLeafSection(object: $object, model: model)

        case .image:
            if let settings = object.tachie {
                TachieMaterialView(object: object, settings: tachieSettingsBinding(settings), model: model)
            } else {
                ImageLeafSection(object: $object, model: model)
            }

        case .vectorImage:
            VectorImageLeafSection(object: $object, model: model)

        case .audio:
            AudioSection(object: $object, model: model)

        case .soundEffect:
            SoundEffectSection(object: $object, model: model)
                .id(object.id)
                .modifier(WalavideoFieldPorts(field: nil, name: WStrings.aiSoundEffect))

        case .computation, .random, .branch, .tableCell:
            if let calculation = object.graphCalculation, let space = WalavideoAPI.space(containingObject: object.id, in: model.project) {
                Group {
                switch calculation.kind {
                case let .computation(operation):
                    WalavideoComputationContent(calculation: calculation, operation: operation, spaceID: space.id, model: model)
                case let .random(maximum, minimum):
                    WalavideoRandomContent(calculation: calculation, usesMaximum: maximum, usesMinimum: minimum, spaceID: space.id, model: model)
                case let .branch(comparison, compared, output):
                    WalavideoBranchContent(calculation: calculation, comparison: comparison, compared: compared, output: output,
                                           spaceID: space.id, model: model)
                case .tableCell:
                    WalavideoTableCellContent(calculation: calculation, spaceID: space.id, model: model)
                }
                }
                // Names too long for the column end in an ellipsis instead of wrapping (the design lead, 2026-12-06),
                // in every language and for every calculation alike.
                .lineLimit(1)
                .truncationMode(.tail)
            }
        case .variable:
            VariableSection(object: $object, model: model)

        case .text:
            TextSection(object: $object, model: model)

        default:
            EmptyView()
        }
    }
}
