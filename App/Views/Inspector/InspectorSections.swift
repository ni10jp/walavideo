import SwiftUI
import UniformTypeIdentifiers
import WalavideoCore

// 種別ごとに動的合成するインスペクタのセクション群。

struct GeneralSection: View, Equatable {
    let object: Object
    let model: EditorModel
    let targetIDs: [UUID]

    private let currentLayerNumber: Int
    /// A magic layer or a voice layer owns the color of its objects, so the object has none of its own.
    private let layerOwnsColor: Bool
    private let isSingleSelection: Bool
    private let origin: String
    private let rights: String
    private let usageTerms: String
    private let contributedOrigin: String
    private let contributedRights: String
    private let contributedUsageTerms: String
    private let boundary: SpatialObjectBoundary?
    private let possibleAIOutput: Bool
    private let refusals: [Bool]

    init(object: Object, model: EditorModel, isSingleSelection: Bool, targetIDs: [UUID]) {
        self.object = object
        self.model = model
        self.targetIDs = targetIDs
        currentLayerNumber = model.layerNumber(containingObjectID: object.id) ?? 1
        layerOwnsColor = model.editingTimeline.layers.first { $0.objects.contains { $0.id == object.id } }?.magicParentID != nil
        self.isSingleSelection = isSingleSelection
        origin = model.rightsText(for: object.id, key: ProjectAssertionGraph.originKey)
        rights = model.rightsText(for: object.id, key: ProjectAssertionGraph.rightsKey)
        usageTerms = model.rightsText(for: object.id, key: ProjectAssertionGraph.usageTermsKey)
        contributedOrigin = model.project.effectRightsText(for: ProjectAssertionGraph.originKey, effects: object.allEffects)
        contributedRights = model.project.effectRightsText(for: ProjectAssertionGraph.rightsKey, effects: object.allEffects)
        contributedUsageTerms = model.project.effectRightsText(for: ProjectAssertionGraph.usageTermsKey, effects: object.allEffects)
        boundary = model.objectBoundary(for: object)
        possibleAIOutput = model.hasPossibleAIOutput(for: object.id)
        refusals = targetIDs.map { !model.project.allowsAIReading(objectID: $0) }
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.targetIDs == rhs.targetIDs
            && lhs.object.id == rhs.object.id && lhs.object.name == rhs.object.name
            && lhs.object.color == rhs.object.color && lhs.object.memo == rhs.object.memo
            && lhs.object.startFrame == rhs.object.startFrame && lhs.object.durationFrame == rhs.object.durationFrame
            && lhs.currentLayerNumber == rhs.currentLayerNumber && lhs.layerOwnsColor == rhs.layerOwnsColor
            && lhs.isSingleSelection == rhs.isSingleSelection
            && lhs.origin == rhs.origin && lhs.rights == rhs.rights && lhs.usageTerms == rhs.usageTerms
            && lhs.contributedOrigin == rhs.contributedOrigin && lhs.contributedRights == rhs.contributedRights
            && lhs.contributedUsageTerms == rhs.contributedUsageTerms
            && lhs.possibleAIOutput == rhs.possibleAIOutput
            && lhs.refusals == rhs.refusals
            && lhs.boundary == rhs.boundary
    }

    // Read only the fields shown here. On edit, apply that field to the current
    // object so a retained control cannot overwrite newer effect/animation values.
    private var editing: WalavideoObjectEditing {
        WalavideoObjectEditing(model: model, object: object, targetIDs: targetIDs)
    }

    private var layerNumber: Binding<Int> {
        Binding(
            get: { currentLayerNumber },
            set: { newValue in
                model.setLayerNumbers(
                    primaryID: object.id, targetIDs: targetIDs,
                    requestedNumber: max(1, newValue)
                )
            }
        )
    }

    var body: some View {
        WalavideoInspectorGroup(WStrings.general) {
            WLabeledText(title: WStrings.name, text: editing.value(WalavideoAPI.objectName, fallback: \.name),
                         field: GraphPort(owner: editing.object.id, key: GraphFieldKey.objectName))
            if !layerOwnsColor {
                WOKLCHColorField(
                    title: WStrings.objectColor,
                    color: editing.value(WalavideoAPI.objectColor, fallback: \.color)
                )
            }
            WalavideoNumericGroup {
                WNumericRow(
                    title: ApprovedUIStrings.layerNumber,
                    intValue: layerNumber
                )
                WNumericRow(title: WStrings.start, intValue: editing.value(WalavideoAPI.objectStartFrame, fallback: \.startFrame))
                WNumericRow(title: WStrings.duration, intValue: editing.durationFrame)
            }
            ObjectBoundaryProperties(editing: editing, boundary: boundary)
            WLabeledText(title: WStrings.notes, text: editing.value(WalavideoAPI.objectMemo, fallback: \.memo),
                         field: GraphPort(owner: editing.object.id, key: GraphFieldKey.objectMemo))
            // A calculation has no content of its own: its values come from its inputs, which keep their own
            // records and AI reading choice.
            if isSingleSelection, object.calculation == nil {
                WCommittedText(
                    title: WStrings.origin2,
                    value: origin,
                    contributedText: contributedOrigin
                ) { value in
                    model.recordRightsText(
                        value,
                        for: object.id,
                        key: ProjectAssertionGraph.originKey,
                        actionName: WStrings.changeOrigin
                    )
                }
                WCommittedText(
                    title: WStrings.rights,
                    value: rights,
                    contributedText: contributedRights
                ) { value in
                    model.recordRightsText(
                        value,
                        for: object.id,
                        key: ProjectAssertionGraph.rightsKey,
                        actionName: WStrings.changeRights
                    )
                }
                WCommittedText(
                    title: WStrings.usageTerms,
                    value: usageTerms,
                    contributedText: contributedUsageTerms
                ) { value in
                    model.recordRightsText(
                        value,
                        for: object.id,
                        key: ProjectAssertionGraph.usageTermsKey,
                        actionName: WStrings.changeUsageTerms
                    )
                }
                WalavideoInspectorRow(WStrings.ai) {
                    Picker(WStrings.ai, selection: aiOutputBinding) {
                        Text(WStrings.unverified).tag(false)
                        Text(WStrings.possibleAIOutput).tag(true)
                    }
                    .labelsHidden()
                    .disabled(possibleAIOutput)
                }
            }
            if object.calculation == nil {
                WalavideoInspectorToggle(WStrings.refuseAIReading, sources: targetIDs.map { id in
                    Binding(
                        get: { !model.project.allowsAIReading(objectID: id) },
                        set: { value in model.edit([WalavideoAPI.aiReadingRefusal(objectID: id)]) { $0 = value } }
                    )
                })
            }
        }
    }

    private var aiOutputBinding: Binding<Bool> {
        Binding(
            get: { possibleAIOutput },
            set: { selected in
                // `false` を記録する経路を作らない。陽性主張は取り消し・弱化できない。
                if selected { model.recordPossibleAIOutput(for: object.id) }
            }
        )
    }
}

struct DrawingSection: View {
    let editing: WalavideoObjectEditing
    let model: EditorModel

    var body: some View {
        if editing.current.hasSourceBlendMode {
            WalavideoInspectorGroup(WStrings.rendering) {
                WEnumPicker(title: WStrings.blendMode, selection: editing.value(WalavideoAPI.objectBlendMode, fallback: \.blendMode))
            }
        }
    }
}

struct ShapeSection: View {
    @Binding var object: Object
    @Environment(EditorModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let editing = WalavideoObjectEditing(model: model, object: object)
        let shape = editing.value(WalavideoAPI.objectShape, fallback: \.shape)
        WalavideoInspectorGroup(WStrings.shape) {
            WalavideoNumericGroup {
                ShapeProperties(shape: Binding(get: { shape.wrappedValue ?? ShapeSpec() }, set: { shape.wrappedValue = $0 }),
                                pathEditAddress: .object(object.id)) { property, title in
                    WalavideoObjectNumericProperty(object: $object, property: property.objectProperty, title: title)
                }

            }
        }
    }
}

struct PartialEffectSection: View {
    @Binding var object: Object
    @Binding var settings: PartialEffectSettings
    let model: EditorModel

    var body: some View {
        WalavideoInspectorGroup(WStrings.effectRegion) {
            WalavideoNumericGroup {
                ShapeProperties(shape: $settings.shape, allowsPath: false) { property, title in
                    WalavideoObjectNumericProperty(object: $object, property: property.objectProperty, title: title)
                }
                WalavideoObjectNumericProperty(object: $object, property: .partialEffectX)
                WalavideoObjectNumericProperty(object: $object, property: .partialEffectY)
            }
            EffectsInspectorSection(object: $object, model: model, scope: .region)
            VideoEffectPropertiesInspectorSection(object: $object, model: model, scope: .region)
        }
    }
}

enum ShapeNumericField {
    case width, height, aspectRatio, cornerRadius
    case cornerRadiusTopLeft, cornerRadiusTopRight, cornerRadiusBottomLeft, cornerRadiusBottomRight
    case polygonSides

    var objectProperty: AnimatedProperty {
        switch self {
        case .width: .shapeWidth
        case .height: .shapeHeight
        case .aspectRatio: .shapeAspectRatio
        case .cornerRadius: .cornerRadius
        case .cornerRadiusTopLeft: .cornerRadiusTopLeft
        case .cornerRadiusTopRight: .cornerRadiusTopRight
        case .cornerRadiusBottomLeft: .cornerRadiusBottomLeft
        case .cornerRadiusBottomRight: .cornerRadiusBottomRight
        case .polygonSides: .polygonSides
        }
    }

    var cutoutParameter: ShapeCutoutParameter {
        switch self {
        case .width: .width
        case .height: .height
        case .aspectRatio: .aspectRatio
        case .cornerRadius: .cornerRadius
        case .cornerRadiusTopLeft: .cornerRadiusTopLeft
        case .cornerRadiusTopRight: .cornerRadiusTopRight
        case .cornerRadiusBottomLeft: .cornerRadiusBottomLeft
        case .cornerRadiusBottomRight: .cornerRadiusBottomRight
        case .polygonSides: .polygonSides
        }
    }
}

struct ShapeProperties<Numeric: View>: View {
    @Binding var shape: ShapeSpec
    /// A shape owner supplies its address to the shared path view.
    var allowsPath = true
    var showsKind = true
    var pathEditAddress:ShapeEditAddress? = nil
    @Environment(\.openWindow) private var openWindow
    @ViewBuilder var numeric: (ShapeNumericField, String?) -> Numeric
    @Environment(EditorModel.self) private var model

    @Environment(\.walavideoInsightEditing) private var insightEditing

    var body: some View {
        if showsKind {
        WalavideoInspectorRow(WStrings.typeLabel) {
            Picker(WStrings.typeLabel, selection: Binding(
                get: { shape.kind },
                set: { kind in
                    let owner = pathEditAddress.flatMap {
                        WalavideoAPI.space(containingObject: $0.objectID, in: model.project)
                    }
                    shape.setKind(kind, canvasSize: (owner ?? model.editingSpace).pixelSize)
                }
            )) {
                ForEach(ShapeKind.allCases.filter { allowsPath || $0 != .path }, id: \.self) { Text($0.displayName).tag($0) }
            }
            .labelsHidden()
        }
        }
        if shape.kind == .path,let pathEditAddress {
            Button(WStrings.pathView) {
                if insightEditing {
                    model.insight.showPreviewControls(.path(pathEditAddress), in: model)
                } else {
                    model.pathViewTarget = pathEditAddress
                    openWindow(id: WalavideoWindowID.pathView, value: model.documentID)
                }
            }
            .frame(maxWidth:.infinity,alignment:.trailing)
            .modifier(WalavideoFieldPorts(field: nil, name: WStrings.pathView))
        }
        if shape.kind.hasEditableSize {
            WEnumPicker(title: WStrings.sizeMode, selection: $shape.sizeSpec)
            switch shape.sizeSpec {
            case .aspectRatio:
                numeric(.width, WStrings.size)
                numeric(.aspectRatio, nil)
            case .widthHeight:
                numeric(.width, nil)
                numeric(.height, nil)
            }
        }
        if shape.kind == .rectangle {
            WalavideoInspectorToggle(WStrings.individualCornerRadii, isOn: $shape.usesIndividualCornerRadii)
            if shape.usesIndividualCornerRadii {
                numeric(.cornerRadiusTopLeft, nil)
                numeric(.cornerRadiusTopRight, nil)
                numeric(.cornerRadiusBottomLeft, nil)
                numeric(.cornerRadiusBottomRight, nil)
            } else {
                numeric(.cornerRadius, nil)
            }
            WalavideoInspectorToggle(WStrings.legacyCorners, isOn: $shape.legacyCorner)
        }
        if shape.kind == .polygon { numeric(.polygonSides, nil) }
        if shape.kind == .svg {
            WMediaFileField(title: WStrings.file, objectID: nil, media: shape.svgFile, model: model,
                            allowedContentTypes: [.svg]) { url in
                do {
                    let file = try model.registerMedia(url: url)
                    shape.svgRegions = SVGShapeImporter.mask(from: try Data(contentsOf: url)).svgRegions
                    shape.svgFile = file
                } catch {
                    model.presentError(error)
                }
            }
        }
    }
}

/// A variable's one value, named by its object, in the same row parts as the fields of its type.
struct VariableSection: View {
    @Binding var object: Object
    let model: EditorModel

    var body: some View {
        let field = GraphPort(owner: object.id, key: GraphFieldKey.variableValue)
        let target = WalavideoAPI.objectField(field.key, in: field.owner)
        if let value = target.value(in: model.project) {
            WalavideoGraphValueRow(
                title: WalavideoObjectDisplayName.displayName(for: object),
                value: Binding(get: { target.value(in: model.project) ?? value },
                               set: { value in model.edit([target]) { $0 = value } }),
                field: field, animatedObject: $object, model: model)
        } else {
            // Empty until a field is linked to it; in the link diagram its connection points are still there.
            WalavideoInspectorRow(WalavideoObjectDisplayName.displayName(for: object), field: field) {}
        }
    }
}

/// A table, read only: its cells in the standard table, each column headed by its number from 1 as
/// a table cell is addressed (HIG Lists and tables).
struct WalavideoTableValue: View {
    let rows: [[String]]
    @Environment(\.defaultMinListRowHeight) private var defaultMinListRowHeight

    private struct Row: Identifiable {
        let id: Int
        let cells: [String]
    }

    var body: some View {
        Table(rows.enumerated().map { Row(id: $0.offset, cells: $0.element) }) {
            TableColumnForEach(Array(0..<(rows.map(\.count).max() ?? 0)), id: \.self) { column in
                TableColumn(Text(column + 1, format: .number)) { row in
                    // Rows can have fewer cells than the widest one.
                    Text(row.cells.indices.contains(column) ? row.cells[column] : "")
                }
            }
        }
        .tableStyle(.bordered)
        .alternatingRowBackgrounds(.enabled)
        .frame(height: max(1, Double(defaultMinListRowHeight)) * 8)
    }
}

/// One graph value in the row part that fields of its type use. With `animatedObject`, numbers and
/// colours carry that object's keyframes under the field's key.
struct WalavideoGraphValueRow: View {
    let title: String
    @Binding var value: GraphValue
    var field: GraphPort? = nil
    var animatedObject: Binding<Object>? = nil
    let model: EditorModel
    var showsTitle = true
    @State private var selection = TextUTF16Range(location: 0, length: 0)

    var body: some View {
        switch value {
        case let .number(number):
            let binding = Binding<Double>(get: { number }, set: { value = .number($0) })
            WNumericRow(title: title, value: binding, animatable: animation(binding) != nil,
                        animation: animation(binding), graphField: field, showsTitle: showsTitle)
        case let .color(content):
            // A colour is one part with its kind and contents, edited where the object keeps it
            // or shown as the value it has.
            let owner = animatedObject ?? .constant(Object(kind: .variable, variableValue: value))
            WalavideoInspectorGroup(title) {
                ColorContentProperties(
                    bindings: ColorContentBindings(object: owner, target: AnimatedColorTarget(rawValue: GraphFieldKey.variableValue),
                                                   model: model, displayedContent: animatedObject == nil ? content : nil),
                    title: title, isField: animatedObject != nil)
            }
        case let .text(content):
            WalavideoInspectorRow(title, field: field) {
                TextInspectorEditor(
                    text: content,
                    selection: $selection,
                    onReplace: { range, replacement in
                        guard case let .text(current) = value else { return }
                        value = .text((current as NSString).replacingCharacters(
                            in: NSRange(location: range.location, length: range.length), with: replacement))
                    },
                    onEditingBegan: { model.beginEditGesture() },
                    onEditingEnded: { model.endEditGesture(actionName: WStrings.changeText) }
                )
                .id(field)
            }
        case let .media(ref):
            if let object = animatedObject {
                WMediaFileField(title: title, objectID: object.wrappedValue.id, media: ref, model: model,
                                allowedContentTypes: [.image, .movie], field: field, onSelect: { url in
                    do { value = .media(try model.registerMedia(url: url)) }
                    catch { model.presentError(error) }
                })
            } else {
                WalavideoInspectorRow(title) {
                    Text(ref?.displayName ?? WStrings.notSelected).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        case let .font(font):
            WalavideoInspectorRow(title, field: field) {
                InstalledFontPickerButton(title: InstalledFontCatalog.familyDisplayName(for: font),
                                          current: font) { family in
                    guard InstalledFontCatalog.familyID(for: font) != family.id,
                          let preset = family.defaultPreset else { return }
                    value = .font(preset.reference)
                }
            }
        case let .table(rows):
            VStack(alignment: .leading) {
                WalavideoInspectorRow(title, field: field) {}
                // A linked field shows its link's value in place of its own, as the row does.
                if field.flatMap(model.graphSource(of:)) == nil {
                    WalavideoTableValue(rows: rows)
                }
            }
        }
    }

    private func animation(_ fallback: Binding<Double>) -> WObjectAnimationBinding? {
        zip(animatedObject, field).map { object, field in
            WObjectAnimationBinding(objectID: object.wrappedValue.id, propertyKey: field.key, fallback: fallback,
                                  displayValue: { $0 }, storageValue: { $0 })
        }
    }
}

/// Both values, or nil.
private func zip<A, B>(_ a: A?, _ b: B?) -> (A, B)? {
    guard let a, let b else { return nil }
    return (a, b)
}

struct VideoLeafSection: View {
    @Binding var object: Object
    let model: EditorModel

    var body: some View {
        let editing = WalavideoObjectEditing(model: model, object: object)
        WalavideoInspectorGroup(WStrings.video) {
            WMediaFileField(title: WStrings.file, objectID: object.id, media: object.media,
                            model: model, allowedContentTypes: [.movie])
            WEnumPicker(title: WStrings.mediaEnd, selection: editing.value(WalavideoAPI.objectMediaTailMode, fallback: \.mediaParamsValue.tailMode))
        }
        WalavideoSubtitleSection(object: $object, model: model)
    }
}

struct AudioSection: View {
    @Binding var object: Object
    let model: EditorModel

    var body: some View {
        let editing = WalavideoObjectEditing(model: model, object: object)
        WalavideoInspectorGroup(WStrings.audio) {
            WMediaFileField(title: WStrings.file, objectID: object.id, media: object.media,
                            model: model, allowedContentTypes: [.audio])
            WEnumPicker(title: WStrings.mediaEnd, selection: editing.value(WalavideoAPI.objectMediaTailMode, fallback: \.mediaParamsValue.tailMode))
        }
        WalavideoSubtitleSection(object: $object, model: model)
    }
}

/// An audio or video object's subtitle as its own group: the file to read it from, and the subtitle
/// itself across the whole width.
struct WalavideoSubtitleSection: View {
    @Binding var object: Object
    let model: EditorModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.walavideoInsightEditing) private var insightEditing

    var body: some View {
        let field = WalavideoAPI.subtitle(in: object.id)
        let subtitle = Binding(
            get: { field.value(in: model.project) ?? object.mediaParamsValue.subtitle },
            set: { value in model.edit([field]) { $0 = value } }
        )
        WalavideoInspectorGroup(WStrings.subtitle) {
            Button(WStrings.editSubtitle) {
                if insightEditing {
                    model.insight.showPreviewControls(.subtitle(object.id), in: model)
                } else {
                    model.select(object.id)
                    openWindow(id: WalavideoWindowID.subtitlePanel)
                }
            }
            .modifier(WalavideoFieldPorts(field: nil, name: WStrings.editSubtitle))
            WalavideoInspectorRow(WStrings.file) {
                WalavideoSubtitleFileButton { content, _ in subtitle.wrappedValue = content }
            }
            WalavideoSubtitleTextEditor(title: WStrings.subtitle, text: subtitle,
                                        field: GraphPort(owner: object.id, key: GraphFieldKey.subtitle), model: model)
                .padding(.trailing)
        }
    }
}

/// The subtitle's text, as written. Typing until the editor is left is one change to undo.
struct WalavideoSubtitleTextEditor: View {
    let title: String
    @Binding var text: String
    var field: GraphPort? = nil
    let model: EditorModel
    @State private var selection = TextUTF16Range(location: 0, length: 0)

    var body: some View {
        // The item's row with its link, as every item has; a linked item shows its link in place of the editor.
        WalavideoInspectorRow(title, field: field) {}
        if field.flatMap(model.graphSource(of:)) == nil {
            // The same native field as the text body.
            TextInspectorNativeField(text: text, selection: $selection,
                                     onTextChange: { value, isComposing in if !isComposing { text = value } },
                                     onEditingBegan: { model.beginEditGesture() },
                                     onEditingEnded: { model.endEditGesture(actionName: WStrings.changeText) })
                .frame(maxWidth: .infinity)
                .accessibilityLabel(title)
        }
    }
}

/// The same file selection and reader serve ordinary text and subtitle fields.
struct WalavideoSubtitleFileButton: View {
    let replace: (String, URL) throws -> Void
    @Environment(EditorModel.self) private var model
    @State private var importing = false

    var body: some View {
        Button { importing = true } label: { Image(systemName: "folder") }
            .accessibilityLabel(ApprovedUIStrings.chooseFile)
            .help(ApprovedUIStrings.chooseFile)
        .fileImporter(isPresented: $importing, allowedContentTypes: Self.contentTypes,
                      allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            Task {
                do {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let content = try await SubtitleFileReader.subtitle(at: url)
                    model.beginEditGesture()
                    defer { model.endEditGesture(actionName: WStrings.changeText) }
                    try replace(content, url)
                }
                catch { model.presentError(error) }
            }
        }
    }

    private static let contentTypes: [UTType] = [
        UTType(filenameExtension: "srt"), UTType(filenameExtension: "itt"), .plainText, .movie
    ].compactMap { $0 }
}

struct ImageLeafSection: View {
    @Binding var object: Object
    let model: EditorModel

    var body: some View {
        WalavideoInspectorGroup(WStrings.image) {
            WMediaFileField(title: WStrings.file, objectID: object.id, media: object.media,
                            model: model, allowedContentTypes: [.image])
        }
    }
}

struct VectorImageLeafSection: View {
    @Binding var object: Object
    let model: EditorModel

    var body: some View {
        WalavideoInspectorGroup(WStrings.vectorImage) {
            WMediaFileField(title: WStrings.file, objectID: object.id, media: object.media,
                            model: model, allowedContentTypes: [.svg])
        }
    }
}

struct SpaceReferenceSection: View {
    @Binding var object: Object
    let model: EditorModel

    var body: some View {
        let editing = WalavideoObjectEditing(model: model, object: object)
        let savedPlayback = editing.value(WalavideoAPI.objectSpacePlayback, fallback: \.spacePlayback)
        let playback = Binding(get: { savedPlayback.wrappedValue ?? SpacePlayback() },
                               set: { savedPlayback.wrappedValue = $0 })
        WalavideoInspectorGroup(WStrings.spaceReference) {
            WalavideoInspectorRow(WStrings.space) {
                Picker(WStrings.space, selection: editing.value(WalavideoAPI.objectSpaceID, fallback: \.spaceID)) {
                    Text("").tag(UUID?.none)
                    ForEach(model.referenceableSpaces(for: object.id)) { Text($0.name).tag(Optional($0.id)) }
                }
                .labelsHidden()
            }
            WalavideoNumericGroup {
                WNumericRow(title: WStrings.startPosition, value: playback.sourceOffsetSeconds, suffix: WStrings.sec)
            }
            WEnumPicker(title: WStrings.mediaEnd, selection: playback.tailMode)
        }
    }
}

struct ObjectBoundaryProperties: View {
    let editing: WalavideoObjectEditing
    let boundary: SpatialObjectBoundary?

    var body: some View {
        if let boundary {
            ForEach(ObjectBoundaryComponent.allCases, id: \.self) { component in
                if component == .cornerRadius && !editing.current.measuresObjectBoundary {
                    let key = GraphFieldKey.objectBoundaryCornerRadius
                    let value = Binding(get: { editing.current.boundaryCornerRadius ?? 0 }, set: { radius in
                        editing.model.edit(editing.targetIDs.map { WalavideoAPI.objectField(key, in: $0) }) {
                            $0 = .number(radius)
                        }
                    })
                    WalavideoNumericGroup {
                        WNumericRow(title: component.displayName, value: value, suffix: "px",
                            graphField: GraphPort(owner: editing.object.id, key: key))
                    }
                } else {
                    WalavideoInspectorRow(component.displayName,
                        field: GraphPort(owner: editing.object.id, key: component.rawValue)) {
                        Text(component.value(in: boundary), format: .number.precision(.fractionLength(0...3)))
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }
}
