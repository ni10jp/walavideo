import AppKit
import CoreText
import SwiftUI
import WalavideoCore

struct TextTypographyTarget: Codable, Hashable {
    let documentID: UUID
    let objectID: UUID
    let objectIDs: [UUID]
    let range: TextUTF16Range
    let characterGroupID: UUID?
    let customizationID: UUID?

    init(documentID: UUID, objectID: UUID, objectIDs: [UUID]? = nil,
         range: TextUTF16Range, characterGroupID: UUID? = nil, customizationID: UUID? = nil) {
        self.documentID = documentID
        self.objectID = objectID
        self.objectIDs = objectIDs ?? [objectID]
        self.range = range
        self.characterGroupID = characterGroupID
        self.customizationID = customizationID
    }

    private enum CodingKeys: String, CodingKey { case documentID, objectID, objectIDs, range, characterGroupID, customizationID }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        documentID = try container.decode(UUID.self, forKey: .documentID)
        objectID = try container.decode(UUID.self, forKey: .objectID)
        objectIDs = try container.decodeIfPresent([UUID].self, forKey: .objectIDs) ?? [objectID]
        range = try container.decode(TextUTF16Range.self, forKey: .range)
        characterGroupID = try container.decodeIfPresent(UUID.self, forKey: .characterGroupID)
        customizationID = try container.decodeIfPresent(UUID.self, forKey: .customizationID)
    }
}

struct MissingFontUsage: Identifiable, Equatable {
    enum Target: String { case span, group }

    let objectID: UUID
    let targetID: UUID
    let target: Target
    let reference: TextFontReference
    let objectName: String
    let snippet: String

    var id: String {
        "\(objectID.uuidString).\(targetID.uuidString).\(target.rawValue)"
    }
}

enum TextInspectorLabels {
    static func wrapMode(_ mode: TextWrapMode, isVertical: Bool) -> String {
        mode.displayName(isVertical: isVertical)
    }

}

struct TextInspectorAutomaticDimensions: Equatable {
    var inline: Double
    var block: Double
}

/// 無効中の寸法欄も、保存済みの潜在値ではなく現在のCore Text組版寸法を示す。
enum TextInspectorMetrics {
    static func automaticDimensions(
        in text: TextSpec,
        range proposedRange: TextUTF16Range
    ) -> TextInspectorAutomaticDimensions {
        let range = proposedRange.length == 0
            ? text.fullRange
            : text.normalizedSelection(proposedRange)
        let result = TextLayoutEngine.layout(text)
        let matchingBoxes = result.boxes.filter { box in
            range.length == 0 || box.lines.contains { $0.sourceRange.intersects(range) }
        }
        let boxes = matchingBoxes.isEmpty ? result.boxes : matchingBoxes
        let logicalBounds = boxes.reduce(CGRect.null) { bounds, box in
            bounds.union(CGRect(origin: box.origin, size: box.size))
        }
        let size = logicalBounds.isNull ? result.size : logicalBounds.size
        if text.isVertical {
            return TextInspectorAutomaticDimensions(
                inline: Double(max(1, size.height)),
                block: Double(max(1, size.width))
            )
        }
        return TextInspectorAutomaticDimensions(
            inline: Double(max(1, size.width)),
            block: Double(max(1, size.height))
        )
    }
}

struct TextSection: View {
    @Binding var object: Object
    let model: EditorModel

    @State private var selection = TextUTF16Range(location: 0, length: 0)
    @State private var characterGroupSelection: TextCharacterGroupRow? = .other
    @State private var textPartRangeRequest: TextPartRangeSheet.Request?
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    @Environment(\.walavideoLinkDiagramFields) private var diagramFields
    @Environment(\.openWindow) private var openWindow

    private var text: TextSpec {
        object.text ?? .defaultValue(projectSize: model.editingSpace.pixelSize)
    }

    private var affectedSpans: [TextSpan] {
        let target = selection.length == 0 ? text.fullRange : text.normalizedSelection(selection)
        return text.spans.filter { target.length == 0 || $0.range.intersects(target) }
    }

    private var applicableObjectIDs: [UUID] {
        return (targetIDs ?? [object.id]).filter { id in
            guard let candidate = WalavideoAPI.object(id).value(in: model.project) else { return false }
            return candidate.kind == .text && candidate.text?.content == text.content
        }
    }

    private var primarySpan: TextSpan? {
        affectedSpans.first ?? text.spans.first
    }

    private var textPartCustomizationSelection: Binding<UUID?> {
        Binding(get: { model.textPartCustomizationSelectionByObjectID[object.id] },
                set: { model.textPartCustomizationSelectionByObjectID[object.id] = $0 })
    }

    private var selectedTextPartCustomization: TextPartCustomization? {
        text.partCustomizations.first { $0.id == textPartCustomizationSelection.wrappedValue }
    }

    private var selectedTextPartEffectScope: EffectScope? {
        selectedTextPartCustomization.map { .textPartCustomization($0.id) }
    }

    /// A range's font is one connection point only while the edit covers one range of one object.
    private func spanFont(_ key: (UUID) -> String) -> GraphPort? {
        guard affectedSpans.count == 1, let span = affectedSpans.first, applicableObjectIDs == [object.id] else { return nil }
        return GraphPort(owner: object.id, key: key(span.id))
    }

    var body: some View {
        Group {
            WalavideoInspectorGroup(WStrings.text) {
            WalavideoInspectorRow(WStrings.typeLabel) {
                Picker(WStrings.typeLabel, selection: monitorsVoice) {
                    Text(WStrings.text).tag(false)
                    Text(WStrings.subtitle).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            if text.voiceMonitorLayer != nil {
                // A subtitle follows the voice on a layer, and how it covers the gaps.
                WNumericRow(title: WStrings.voiceMonitorLayer,
                            value: Binding(get: { Double(text.voiceMonitorLayer ?? 1) },
                                           set: { if let number = Int(exactly: $0.rounded()) { voiceMonitorLayer.wrappedValue = number } }),
                            format: .number.precision(.fractionLength(0)))
                WalavideoInspectorToggle(WStrings.fillGaps, isOn: textBinding(\.fillsGaps))
                if text.fillsGaps {
                    WNumericRow(title: WStrings.maximumGapFill, value: textBinding(\.maximumGapFillSeconds), suffix: WStrings.sec)
                }
            } else {
                WalavideoInspectorRow(WStrings.file) {
                    WalavideoSubtitleFileButton { content, url in
                        let bookmark = try url.bookmarkData(options: .withSecurityScope,
                            includingResourceValuesForKeys: nil, relativeTo: nil)
                        model.replaceTextCharacters(primaryID: object.id, targetIDs: applicableObjectIDs,
                            range: text.fullRange, replacement: content,
                            sourceFile: (bookmark, SubtitleFileReader.isTimed(url)))
                    }
                }
                // The item's row with its link, as every item has; a linked body shows its link in place of the editor.
                let bodyField = GraphPort(owner: object.id, key: GraphFieldKey.textContent)
                WalavideoInspectorRow(WStrings.text, field: bodyField) {}
                if applicableObjectIDs != [object.id] || model.graphSource(of: bodyField) == nil {
                    TextInspectorEditor(
                        text: text.content,
                        selection: $selection,
                        onReplace: replaceText,
                        onEditingBegan: { model.beginEditGesture() },
                        onEditingEnded: { model.endEditGesture(actionName: WStrings.changeText) },
                        onAddTextPartCustomization: diagramFields == nil ? { addTextPartCustomization($0) } : nil,
                        onToggleBold: {
                            let value = styleBinding(\.syntheticBold)
                            value.wrappedValue.toggle()
                        }
                    )
                    .id(object.id)
                    .frame(maxWidth: .infinity)
                    .padding(.trailing)
                    .focusedValue(\.walavideoEffectScope,
                                  selectedTextPartCustomization?.range == text.normalizedSelection(selection)
                                    ? selectedTextPartEffectScope : nil)
                }
            }

            if diagramFields == nil {
                TextCharacterGroupTable(text: text, objectID: object.id, model: model,
                                        selection: $characterGroupSelection)
                WalavideoInspectorGroup(characterGroupSelection?.title(in: text) ?? WStrings.otherCharacterKinds) {
                    if let group = characterGroupSelection?.group(in: text) {
                        characterTypographyFields(group)
                    } else {
                        fallbackTypographyFields
                    }
                }
                textPartCustomizationSection
            } else {
                ForEach(text.characterGroups) { group in
                    WalavideoInspectorGroup(TextCharacterGroupRow.custom(group.id).title(in: text)) {
                        characterTypographyFields(group)
                    }
                }
                WalavideoInspectorGroup(WStrings.otherCharacterKinds) {
                    fallbackTypographyFields
                }
            }
            WalavideoNumericGroup {
                WalavideoInspectorToggle(WStrings.automaticLineSpacing, isOn: automaticLineHeightBinding)
                WNumericRow(
                    title: TextNumberField.lineHeight.presentation(isVertical: isVertical).name,
                    value: displayedLineHeightBinding,
                    suffix: "px",
                    animatable: !usesAutomaticLineHeight,
                    animation: usesAutomaticLineHeight ? nil : animationBinding(
                        key: { TextAnimationKey.lineHeight($0) },
                        fallback: styleBinding(\.manualLineHeight)
                    )
                )
                .disabled(usesAutomaticLineHeight)
                WNumericRow(
                    title: TextNumberField.letterSpacing.presentation(isVertical: isVertical).name,
                    value: styleBinding(\.letterSpacing),
                    suffix: "px",
                    animatable: true,
                    animation: animationBinding(
                        key: { TextAnimationKey.letterSpacing($0) },
                        fallback: styleBinding(\.letterSpacing)
                    )
                )
                WalavideoInspectorRow(WStrings.textAlignment) {
                    Picker(WStrings.textAlignment, selection: styleBinding(\.alignment)) {
                        ForEach(WalavideoCore.TextAlignment.allCases, id: \.self) {
                            Text($0.displayName).tag($0)
                        }
                    }
                    .labelsHidden()
                }
                WalavideoInspectorToggle(WStrings.verticalText, isOn: verticalBinding)
                WalavideoInspectorToggle(WStrings.japaneseLatinSpacing, isOn: japaneseLatinSpacingBinding)
                WalavideoInspectorRow(WStrings.textWrapping) {
                    Picker(WStrings.textWrapping, selection: wrapModeBinding) {
                        ForEach(TextWrapMode.allCases, id: \.self) {
                            Text(TextInspectorLabels.wrapMode($0, isVertical: isVertical)).tag($0)
                        }
                    }
                    .labelsHidden()
                }
                WalavideoInspectorToggle(WStrings.contextualWrapping, isOn: styleBinding(\.usesContextualWrapping))
                WNumericRow(
                    title: TextNumberField.inlineExtent.presentation(isVertical: isVertical).name,
                    value: displayedInlineExtentBinding,
                    suffix: "px",
                    animatable: true,
                    animation: animationBinding(
                        key: { TextAnimationKey.inlineExtent($0) },
                        fallback: displayedInlineExtentBinding
                    )
                )
                .disabled(wrapMode == .noWrap)
                WNumericRow(
                    title: TextNumberField.blockExtent.presentation(isVertical: isVertical).name,
                    value: displayedBlockExtentBinding,
                    suffix: "px",
                    animatable: true,
                    animation: animationBinding(
                        key: { TextAnimationKey.blockExtent($0) },
                        fallback: displayedBlockExtentBinding
                    )
                )
                .disabled(wrapMode != .fixedSize)
            }
            WalavideoInspectorRow(WStrings.objectBounds) {
                Picker(WStrings.objectBounds, selection: styleBinding(\.boundary)) {
                    ForEach(TextObjectBoundary.allCases, id: \.self) {
                        Text($0.displayName).tag($0)
                    }
                }
                .labelsHidden()
            }
            }
        }
        .onChange(of: selection) { _, value in
            model.textSelectionByObjectID[object.id] = value
        }
        .onChange(of: object.id) { _, _ in
            selection = TextUTF16Range(location: 0, length: 0)
            model.textSelectionByObjectID[object.id] = selection
        }
    }

    private var textPartCustomizationSection: some View {
        WalavideoInspectorGroup(WStrings.textPartCustomization) {
            let content = text.content as NSString
            let customization = selectedTextPartCustomization
            Table(text.partCustomizations, selection: textPartCustomizationSelection) {
                TableColumn(WStrings.textPartCustomization) { customization in
                    let range = text.normalizedSelection(customization.range)
                    Text(content.substring(with: NSRange(location: range.location, length: range.length)))
                        .lineLimit(1)
                }
            }
            .tableColumnHeaders(.hidden)
            .frame(minHeight: 88, maxHeight: 150)
            // Recreate the native table when its first selectable row becomes available.
            .id(text.partCustomizations.isEmpty)
            ControlGroup {
                Button {
                    if selection.length > 0 {
                        addTextPartCustomization(selection)
                    } else {
                        textPartRangeRequest = .init(objectID: object.id, content: text.content, location: selection.location)
                    }
                } label: {
                    Label(WStrings.addTextPartCustomization, systemImage: "plus")
                }
                .help(WStrings.addTextPartCustomization)
                .disabled(text.content.isEmpty)
                Button {
                    guard let customization else { return }
                    model.edit(mutations: [WalavideoAPI.removeTextPart(customization.id, in: object.id)])
                } label: {
                    Label(WStrings.deleteTextPartCustomization, systemImage: "minus")
                }
                .help(WStrings.deleteTextPartCustomization)
                .disabled(customization == nil)
            }
            .labelStyle(.iconOnly)
            if let id = customization?.id {
                let address = WalavideoAPI.textTypography(customization: id, in: object.id)
                if let typography = address.value(in: model.project) {
                    typographyFields(typography, address: address, windowTarget: TextTypographyTarget(
                        documentID: model.documentID, objectID: object.id,
                        range: TextUTF16Range(location: 0, length: 0), customizationID: id
                    ))
                }
                EffectsInspectorSection(object: $object, model: model, scope: .textPartCustomization(id))
                VideoEffectPropertiesInspectorSection(object: $object, model: model, scope: .textPartCustomization(id))
            }
        }
        .focusedValue(\.walavideoEffectScope, selectedTextPartEffectScope)
        .sheet(item: $textPartRangeRequest) { request in
            TextPartRangeSheet(request: request) { range in
                guard object.id == request.objectID else { return false }
                return addTextPartCustomization(range, matching: request.content)
            }
        }
    }

    @discardableResult
    private func addTextPartCustomization(_ range: TextUTF16Range, matching content: String? = nil) -> Bool {
        let address = WalavideoAPI.text(in: object.id)
        var id: UUID?
        let edited = model.edit([address]) {
            if let content, !$0.content.utf16.elementsEqual(content.utf16) { return }
            id = $0.addPartCustomization(in: range)
        }
        if edited { textPartCustomizationSelection.wrappedValue = id }
        return edited
    }

    private var effectiveRange: TextUTF16Range {
        selection.length == 0 ? text.fullRange : text.normalizedSelection(selection)
    }

    private var isVertical: Bool { text.isVertical }
    private var wrapMode: TextWrapMode { primarySpan?.style.wrapMode ?? .noWrap }
    private var usesAutomaticLineHeight: Bool {
        primarySpan?.style.usesAutomaticLineHeight ?? true
    }

    /// The kind's subtitle: follows the voice on a layer (the first layer until one is chosen).
    private var monitorsVoice: Binding<Bool> {
        Binding(get: { text.voiceMonitorLayer != nil }, set: { isOn in
            voiceMonitorLayer.wrappedValue = isOn ? (text.voiceMonitorLayer ?? 1) : nil
        })
    }

    private func textBinding<Value>(_ keyPath: WritableKeyPath<TextSpec, Value>) -> Binding<Value> {
        let field = WalavideoAPI.text(in: object.id).member(keyPath)
        return Binding(get: { field.value(in: model.project) ?? text[keyPath: keyPath] },
                       set: { value in model.edit([field]) { $0 = value } })
    }

    private var voiceMonitorLayer: Binding<Int?> {
        textBinding(\.voiceMonitorLayer)
    }

    private var resolvedText: TextSpec {
        model.evaluatedObject(object).text ?? text
    }

    private var resolvedPrimaryStyle: TextSpanStyle {
        guard let primarySpan else { return resolvedText.typingStyle }
        return resolvedText.spans.first(where: { $0.id == primarySpan.id })?.style
            ?? resolvedText.spans.first(where: {
                $0.range.location <= primarySpan.range.location
                    && primarySpan.range.location < $0.range.upperBound
            })?.style
            ?? primarySpan.style
    }

    private var automaticDimensions: TextInspectorAutomaticDimensions {
        TextInspectorMetrics.automaticDimensions(
            in: resolvedText,
            range: primarySpan?.range ?? effectiveRange
        )
    }

    private var automaticLineHeightBinding: Binding<Bool> {
        Binding(
            get: { usesAutomaticLineHeight },
            set: { enabled in
                let range = effectiveRange, evaluated = resolvedText
                model.setTextAutomaticLineHeight(enabled, in: object.id, range: range, resolvedText: evaluated)
            }
        )
    }

    private var wrapModeBinding: Binding<TextWrapMode> {
        Binding(
            get: { wrapMode },
            set: { mode in
                let dimensions = automaticDimensions
                let range = effectiveRange
                model.setTextWrapMode(mode, in: object.id, range: range, automaticDimensions: dimensions)
            }
        )
    }

    /// 自動中は保存中の手動値ではなく、現在フレームでの実効値を表示する。
    private var displayedLineHeightBinding: Binding<Double> {
        Binding(
            get: {
                guard usesAutomaticLineHeight else { return resolvedPrimaryStyle.effectiveStaticLineHeight }
                let text = resolvedText
                let range = effectiveRange
                return text.shapingSpans.lazy.filter { $0.range.intersects(range) }
                    .map(\.style.effectiveStaticLineHeight).max() ?? resolvedPrimaryStyle.effectiveStaticLineHeight
            },
            set: { newValue in
                let range = effectiveRange
                model.edit(mutations: [WalavideoAPI.editTextStyle(object.id, range: range) {
                    $0.manualLineHeight = max(0.01, newValue)
                }])
            }
        )
    }

    private var displayedInlineExtentBinding: Binding<Double> {
        Binding(
            get: {
                wrapMode == .noWrap
                    ? automaticDimensions.inline
                    : (primarySpan?.style.inlineExtent ?? text.typingStyle.inlineExtent)
            },
            set: { value in
                let range = effectiveRange
                model.edit(mutations: [WalavideoAPI.editTextStyle(object.id, range: range) {
                    $0.inlineExtent = max(0.01, value)
                }])
            }
        )
    }

    private var displayedBlockExtentBinding: Binding<Double> {
        Binding(
            get: {
                wrapMode == .fixedSize
                    ? (primarySpan?.style.blockExtent ?? text.typingStyle.blockExtent)
                    : automaticDimensions.block
            },
            set: { value in
                let range = effectiveRange
                model.edit(mutations: [WalavideoAPI.editTextStyle(object.id, range: range) {
                    $0.blockExtent = max(0.01, value)
                }])
            }
        )
    }

    private func replaceText(_ range: TextUTF16Range, _ replacement: String) {
        model.replaceTextCharacters(
            primaryID: object.id,
            targetIDs: applicableObjectIDs,
            range: range,
            replacement: replacement
        )
    }

    private func styleBinding<Value>(_ keyPath: WritableKeyPath<TextSpanStyle, Value>) -> Binding<Value> {
        WalavideoTextStyleEditing(model: model, primaryID: object.id, targetIDs: applicableObjectIDs,
                                  range: selection, text: text).value(keyPath)
    }

    private var verticalBinding: Binding<Bool> {
        Binding(
            get: { text.isVertical },
            set: { newValue in
                model.edit([WalavideoAPI.text(in: object.id)]) { $0.setVertical(newValue) }
            }
        )
    }

    private var japaneseLatinSpacingBinding: Binding<Bool> {
        textBinding(\.spacesJapaneseLatin)
    }

    private func animationBinding(
        key: (UUID) -> String,
        fallback: Binding<Double>
    ) -> WObjectAnimationBinding? {
        guard let spanID = primarySpan?.id else { return nil }
        return WObjectAnimationBinding(
            objectID: object.id,
            propertyKey: key(spanID),
            fallback: fallback,
            displayValue: { $0 },
            storageValue: { $0 }
        )
    }

    @ViewBuilder
    private func characterTypographyFields(_ group: TextCharacterGroup) -> some View {
        typographyFields(
            group.typography, address: WalavideoAPI.textTypography(group: group.id, in: object.id),
            windowTarget: TextTypographyTarget(documentID: model.documentID, objectID: object.id,
                range: text.fullRange, characterGroupID: group.id),
            fontField: GraphPort(owner: object.id, key: GraphFieldKey.textCharacterGroupFont(group.id))
        )
    }

    @ViewBuilder
    private func typographyFields(
        _ typography: TextTypography,
        address: WalavideoAPI.Field<TextTypography>,
        windowTarget: TextTypographyTarget,
        fontField: GraphPort? = nil
    ) -> some View {
        WalavideoInspectorRow(WStrings.font, field: fontField) {
            InstalledFontPickerButton(
                title: InstalledFontCatalog.familyDisplayName(for: typography.font),
                current: typography.font,
                includesEmoji: true
            ) { family in
                guard let preset = family.defaultPreset,
                      InstalledFontCatalog.familyID(for: typography.font) != family.id else { return }
                model.edit([address]) {
                    $0.font = preset.reference
                    $0.variationAxes = preset.axisValues
                }
            }
        }
        WalavideoInspectorRow(WStrings.typography) {
            Button(WStrings.open) {
                openWindow(id: WalavideoWindowID.typography, value: windowTarget)
            }
        }
        WalavideoNumericGroup {
            WNumericRow(title: TextNumberField.fontSize.presentation(isVertical: false).name, value: Binding(
                get: { address.value(in: model.project)?.fontSize ?? typography.fontSize },
                set: { size in model.edit([address.member(\.fontSize)]) { $0 = max(0.01, size) } }
            ), suffix: "px")
        }
    }

    @ViewBuilder
    private var fallbackTypographyFields: some View {
        let font = primarySpan?.style.font ?? text.typingStyle.font
        WalavideoInspectorRow(WStrings.font, field: spanFont(GraphFieldKey.textSpanFont)) {
            InstalledFontPickerButton(
                title: InstalledFontCatalog.familyDisplayName(for: font),
                current: font, includesEmoji: true
            ) { family in
                guard InstalledFontCatalog.familyID(for: font) != family.id,
                      let preset = family.defaultPreset else { return }
                let range = effectiveRange
                model.applyTextFontPreset(preset, to: applicableObjectIDs, range: range, updatesAnimation: false)
            }
        }
        WalavideoInspectorRow(WStrings.typography) {
            Button(WStrings.open) {
                openTypographyWindow(TextTypographyTarget(
                    documentID: model.documentID, objectID: object.id,
                    objectIDs: applicableObjectIDs, range: effectiveRange
                ))
            }
        }
        WalavideoNumericGroup {
            WNumericRow(
                title: TextNumberField.fontSize.presentation(isVertical: false).name,
                value: styleBinding(\.fontSize),
                suffix: "px",
                animatable: true,
                animation: animationBinding(
                    key: { TextAnimationKey.fontSize($0) },
                    fallback: styleBinding(\.fontSize)
                )
            )
        }
    }

    private func openTypographyWindow(_ target: TextTypographyTarget) {
        guard let preparedRange = model.prepareTypographyRange(
            primaryID: target.objectID,
            objectIDs: target.objectIDs,
            range: target.range
        ) else { return }
        openWindow(
            id: WalavideoWindowID.typography,
            value: TextTypographyTarget(
                documentID: target.documentID,
                objectID: target.objectID,
                objectIDs: target.objectIDs,
                range: preparedRange
            )
        )
    }
}

private enum TextCharacterGroupRow: Hashable, Identifiable {
    case custom(UUID)
    case other

    var id: Self { self }

    func group(in text: TextSpec) -> TextCharacterGroup? {
        guard case let .custom(id) = self else { return nil }
        return text.characterGroups.first { $0.id == id }
    }

    func title(in text: TextSpec) -> String {
        guard let group = group(in: text) else { return WStrings.otherCharacterKinds }
        let names = group.kinds.map(\.unicodeName).joined(separator: WStrings.characterKindSeparator)
        return WStrings.characterKindGroupName(names)
    }
}

private struct TextCharacterGroupTable: View {
    let text: TextSpec
    let objectID: UUID
    let model: EditorModel
    @Binding var selection: TextCharacterGroupRow?
    @State private var isAdding = false
    @State private var draft: Set<TextCharacterKind> = []
    @Environment(\.defaultMinListRowHeight) private var rowHeight

    private var rows: [TextCharacterGroupRow] {
        text.characterGroups.map { .custom($0.id) } + [.other]
    }

    private var availableKinds: [TextCharacterKind] {
        let used = Set(text.characterGroups.flatMap(\.kinds))
        return TextCharacterKind.availableKinds.filter { !used.contains($0) }
    }

    private var groups: WalavideoAPI.Field<[TextCharacterGroup]> {
        WalavideoAPI.text(in: objectID).member(\.characterGroups)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Table(rows, selection: $selection) {
                TableColumn(WStrings.font) { row in
                    Text(row.title(in: text))
                        .help(row.title(in: text))
                }
            }
            .tableColumnHeaders(.hidden)
            .frame(height: max(22, rowHeight) * CGFloat(max(2, min(rows.count, 5))) + 8)
            ControlGroup {
                Button {
                    draft = []
                    isAdding = true
                } label: {
                    Label(WStrings.addCharacterKindGroup, systemImage: "plus")
                }
                .disabled(availableKinds.isEmpty)
                Button {
                    guard case let .custom(id) = selection else { return }
                    model.edit([groups]) { $0.removeAll { $0.id == id } }
                    selection = .other
                } label: {
                    Label(WStrings.removeCharacterKindGroup, systemImage: "minus")
                }
                .accessibilityValue(selection?.title(in: text) ?? "")
                .disabled(selection?.group(in: text) == nil)
            }
            .labelStyle(.iconOnly)
        }
        .onChange(of: objectID) { selection = .other }
        .onChange(of: rows) { _, rows in
            if let selection, !rows.contains(selection) { self.selection = .other }
        }
        .sheet(isPresented: $isAdding) {
            VStack(alignment: .trailing) {
                List(availableKinds, id: \.self) { kind in
                    Toggle(kind.unicodeName, isOn: Binding(
                        get: { draft.contains(kind) },
                        set: { isOn in
                            if isOn { draft.insert(kind) } else { draft.remove(kind) }
                        }
                    ))
                    .toggleStyle(.checkbox)
                }
                HStack {
                    Button(WStrings.cancel, role: .cancel) { isAdding = false }
                        .keyboardShortcut(.cancelAction)
                    Button(WStrings.add) { addGroup() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(draft.isEmpty)
                }
            }
            .padding()
            .frame(minWidth: 320, idealWidth: 360, minHeight: 300, idealHeight: 400)
        }
    }

    private func addGroup() {
        let kinds = availableKinds.filter { draft.contains($0) }
        guard !kinds.isEmpty else { return }
        let group = TextCharacterGroup(kinds: kinds, typography: text.typingStyle.typography)
        model.edit([groups]) { $0.append(group) }
        selection = .custom(group.id)
        isAdding = false
    }
}

struct TextTypographyWindow: View {
    let target: TextTypographyTarget
    @Bindable var model: EditorModel
    @Environment(\.dismiss) private var dismiss

    private var object: Object? { WalavideoAPI.object(target.objectID).value(in: model.project) }
    private var spec: TextSpec? { object?.text }
    private var targetObjects: [Object] {
        let ids = target.objectIDs.isEmpty ? [target.objectID] : target.objectIDs
        return ids.compactMap { WalavideoAPI.object($0).value(in: model.project) }.filter { candidate in
            candidate.kind == .text && candidate.text?.content == spec?.content
        }
    }
    private var range: TextUTF16Range {
        guard let spec else { return target.range }
        return target.range.length == 0 ? spec.fullRange : spec.normalizedSelection(target.range)
    }
    private var spans: [TextSpan] {
        spec?.spans.filter { $0.range.intersects(range) } ?? []
    }
    private var typographyAddress: WalavideoAPI.Field<TextTypography>? {
        if let id = target.customizationID { return WalavideoAPI.textTypography(customization: id, in: target.objectID) }
        return target.characterGroupID.map { WalavideoAPI.textTypography(group: $0, in: target.objectID) }
    }

    private var primaryStyle: TextTypography? {
        if let typographyAddress { return typographyAddress.value(in: model.project) }
        return (spans.first?.style ?? spec?.typingStyle)?.typography
    }

    var body: some View {
        Group {
            if let font = primaryStyle?.font {
                ScrollView {
                    VStack(alignment: .leading) {
                        WalavideoInspectorGroup(InstalledFontCatalog.familyDisplayName(for: font)) {
                            if let family = InstalledFontCatalog.family(for: font) {
                                WalavideoInspectorRow(WStrings.presets) {
                                    Picker(WStrings.presets, selection: presetBinding(family)) {
                                        if currentPreset(in: family) == nil {
                                            Text(WStrings.custom).tag(nil as String?)
                                        }
                                        ForEach(family.presets) { preset in
                                            Text(preset.displayName)
                                                .font(.custom(
                                                    preset.postScriptName,
                                                    size: NSFont.systemFontSize
                                                ))
                                                .tag(preset.id as String?)
                                        }
                                    }
                                    .labelsHidden()
                                }
                            }
                            WalavideoNumericGroup {
                                ForEach(TextFontCatalog.axes(for: font)) { axis in
                                    WNumericRow(
                                        title: axis.name,
                                        value: axisBinding(axis),
                                        animatable: typographyAddress == nil,
                                        animation: axisAnimation(axis),
                                        sliderRange: axis.minimum < axis.maximum ? axis.minimum...axis.maximum : nil
                                    )
                                }
                            }
                        }
                        Group {
                            ControlGroup {
                                decorationToggle(WStrings.bold, systemImage: "bold", keyPath: \.syntheticBold)
                                decorationToggle(WStrings.italic, systemImage: "italic", keyPath: \.syntheticItalic)
                                decorationToggle(WStrings.underline, systemImage: "underline", keyPath: \.isUnderlined)
                                decorationToggle(WStrings.strikethrough, systemImage: "strikethrough", keyPath: \.isStruckThrough)
                            }
                            .labelStyle(.iconOnly)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            // Outside the group, but in line with the group's rows.
                            .padding(.horizontal, WalavideoNumericLayout.groupContentInset)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .background(WalavideoInspectorFocusMonitor().frame(width: 0, height: 0))
                }
            }
        }
    }

    private func axisBinding(_ axis: TextVariationAxis) -> Binding<Double> {
        Binding(
            get: {
                primaryStyle?.variationAxes[axis.identifier]
                    ?? axis.defaultValue
            },
            set: { value in
                applyAxisValue(value, axis: axis)
            }
        )
    }

    func currentPreset(in family: InstalledFontFamily) -> InstalledFontPreset? {
        guard let first = primaryStyle,
              let preset = InstalledFontCatalog.matchedPreset(
                  in: family,
                  reference: first.font,
                  axes: first.variationAxes
              ) else { return nil }

        return preset
    }

    private func presetBinding(_ family: InstalledFontFamily) -> Binding<String?> {
        Binding(
            get: { currentPreset(in: family)?.id },
            set: { id in
                guard let id,
                      let preset = family.presets.first(where: { $0.id == id }) else { return }
                applyPreset(preset)
            }
        )
    }

    func applyPreset(_ preset: InstalledFontPreset) {
        if let typographyAddress {
            model.edit([typographyAddress]) {
                $0.font = preset.reference
                $0.variationAxes = preset.axisValues
            }
            return
        }
        model.applyTextFontPreset(preset, to: sharedTextObjectIDs, range: range, updatesAnimation: true)
        TextLayoutEngine.invalidateCaches()
    }

    /// スライダー／数値欄からの軸変更。選択範囲は排他的更新を始める前に固定する。
    func applyAxisValue(
        _ value: Double,
        axis: TextVariationAxis
    ) {
        let clamped = min(max(value, axis.minimum), axis.maximum)
        updateTypography { $0.variationAxes[axis.identifier] = clamped }
    }

    private func axisAnimation(_ axis: TextVariationAxis) -> WObjectAnimationBinding? {
        guard typographyAddress == nil, let object,
              let span = spans.first else { return nil }
        let fallback = axisBinding(axis)
        return WObjectAnimationBinding(
            objectID: object.id,
            propertyKey: TextAnimationKey.axis(axis.identifier, spanID: span.id),
            fallback: fallback,
            displayValue: { $0 },
            storageValue: { $0 },
            targetObjectIDs: targetObjects.map(\.id),
            textRange: range,
            textPropertySuffix: "axis.\(axis.identifier)"
        )
    }

    private func decorationToggle(
        _ title: String,
        systemImage: String,
        keyPath: WritableKeyPath<TextTypography, Bool>
    ) -> some View {
        Toggle(isOn: Binding(
            get: {
                guard let first = primaryStyle else { return false }
                return first[keyPath: keyPath]
            },
            set: { enabled in
                updateTypography { $0[keyPath: keyPath] = enabled }
            }
        )) {
            Label(title, systemImage: systemImage)
        }
        .toggleStyle(.button)
        .controlSize(.regular)
        .help(title)
    }

    /// The window's objects whose text is the one it shows.
    private var sharedTextObjectIDs: [UUID] {
        (target.objectIDs.isEmpty ? [target.objectID] : target.objectIDs).filter {
            WalavideoAPI.object($0).value(in: model.project)?.text?.content == spec?.content
        }
    }

    private func updateTypography(_ update: @escaping (inout TextTypography) -> Void) {
        if let typographyAddress {
            model.edit([typographyAddress], update)
        } else {
            let targetRange = range
            model.edit(mutations: sharedTextObjectIDs.map { id in
                WalavideoAPI.editTextStyle(id, range: targetRange) { update(&$0.typography) }
            })
        }
    }
}

struct MissingFontRepairSheet: View {
    @Bindable var model: EditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(WStrings.fontsAreNotInstalled)
                .font(.title2)
                .fontWeight(.semibold)

            List(model.missingFontUsages) { usage in
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(usage.reference.storedName ?? TextFontCatalog.displayName(for: usage.reference))
                        Text(WStrings.valueValue(String(describing: usage.objectName), String(describing: usage.snippet)))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 12)
                    InstalledFontPickerButton(
                        title: WStrings.replacementFont,
                        current: usage.reference,
                        includesEmoji: true
                    ) { family in
                        guard let preset = family.defaultPreset else { return }
                        model.replaceMissingFont(
                            usage,
                            with: preset.reference,
                            variationAxes: preset.axisValues
                        )
                    }
                }
                .padding(.vertical, 4)
            }

            HStack {
                Spacer()
                Button(WStrings.close) { model.isMissingFontRepairPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(minWidth: 560, idealWidth: 560, minHeight: 320, idealHeight: 320)
        // The list of missing fonts can grow when people enlarge the sheet.
        .presentationSizing(.fitted)
    }
}

struct InstalledFontPreset: Identifiable {
    let reference: TextFontReference
    let postScriptName: String
    let displayName: String
    let axisValues: [UInt32: Double]
    let structuralTraits: UInt32
    let weight: Int

    var id: String {
        switch reference {
        case .system: "system"
        case .appleColorEmoji: "AppleColorEmoji"
        case let .postScriptName(name): name
        }
    }
}

struct InstalledFontFamily: Identifiable {
    let id: String
    let familyName: String
    let displayName: String
    let previewPostScriptName: String
    let presets: [InstalledFontPreset]
    let axisIdentifiers: [UInt32]

    var isVariable: Bool { !axisIdentifiers.isEmpty }
    var defaultPreset: InstalledFontPreset? {
        presets.first(where: { $0.postScriptName == previewPostScriptName }) ?? presets.first
    }
}

private struct InstalledFontFamilyChoice: Identifiable {
    let familyName: String?
    let displayName: String
    let members: [Member]

    var id: String { familyName.map { "family:\($0)" } ?? "system" }

    struct Member {
        let postScriptName: String
        let faceName: String
        let weight: Int
    }

    func matches(_ query: String) -> Bool {
        displayName.localizedCaseInsensitiveContains(query) || members.contains {
            $0.faceName.localizedCaseInsensitiveContains(query)
                || $0.postScriptName.localizedCaseInsensitiveContains(query)
        }
    }
}

/// 一覧の検索に使う名前と、表示・適用時に必要なプリセットをファミリー単位で保持する。
@MainActor
enum InstalledFontCatalog {
    private static var cachedChoices: [Bool?: [InstalledFontFamilyChoice]] = [:]
    private static var cachedChoicesByName: [String: InstalledFontFamilyChoice] = [:]
    private static var cachedFamiliesByName: [String: InstalledFontFamily] = [:]
    private static var cachedEmojiByName: [String: Bool] = [:]
    private static var cachedSystemFamily: InstalledFontFamily?

    static func families(emojiOnly: Bool?) -> [InstalledFontFamily] {
        choices(emojiOnly: emojiOnly).compactMap {
            family(for: $0, emojiOnly: emojiOnly)
        }
    }

    static func invalidate() {
        cachedChoices.removeAll()
        cachedChoicesByName.removeAll()
        cachedFamiliesByName.removeAll()
        cachedEmojiByName.removeAll()
        cachedSystemFamily = nil
        TextFontCatalog.invalidateMetadataCaches()
    }

    static func isEmojiFont(postScriptName: String) -> Bool {
        if let cached = cachedEmojiByName[postScriptName] { return cached }
        guard let font = NSFont(name: postScriptName, size: 16) else { return false }
        let result = isEmojiFont(font)
        cachedEmojiByName[postScriptName] = result
        return result
    }

    static func familyDisplayName(for reference: TextFontReference) -> String {
        choice(for: reference)?.displayName ?? TextFontCatalog.displayName(for: reference)
    }

    static func selectionDisplayName(
        reference: TextFontReference,
        axes: [UInt32: Double]
    ) -> String {
        guard let family = family(for: reference) else {
            return TextFontCatalog.displayName(for: reference)
        }
        if let preset = matchedPreset(in: family, reference: reference, axes: axes) {
            if family.presets.count == 1 { return family.displayName }
            return "\(family.displayName) \(preset.displayName)"
        }
        return family.isVariable
            ? WStrings.valueCustom(String(describing: family.displayName))
            : TextFontCatalog.displayName(for: reference)
    }

    static func familyID(for reference: TextFontReference) -> String? {
        choice(for: reference)?.id
    }

    static func matchedPreset(
        in family: InstalledFontFamily,
        reference: TextFontReference,
        axes: [UInt32: Double]
    ) -> InstalledFontPreset? {
        let exactReference = family.presets.first { referencesMatch($0.reference, reference) }
        guard family.isVariable else { return exactReference }

        var effectiveAxes = Dictionary(uniqueKeysWithValues: TextFontCatalog.axes(for: reference).map {
            ($0.identifier, $0.defaultValue)
        })
        effectiveAxes.merge(axes) { _, explicit in explicit }
        let currentTraits = structuralTraits(for: reference)
        let matching = family.presets.filter { preset in
            guard preset.structuralTraits == currentTraits else { return false }
            return family.axisIdentifiers.allSatisfy { identifier in
                guard let current = effectiveAxes[identifier],
                      let candidate = preset.axisValues[identifier] else { return false }
                return abs(current - candidate) < 0.000_001
            }
        }
        return matching.first(where: { referencesMatch($0.reference, reference) }) ?? matching.first
    }

    static func family(for reference: TextFontReference) -> InstalledFontFamily? {
        choice(for: reference).flatMap { family(for: $0, emojiOnly: nil) }
    }

    private static func choice(for reference: TextFontReference) -> InstalledFontFamilyChoice? {
        if reference == .system { return systemChoice() }
        guard let name = reference.storedName,
              let font = NSFont(name: name, size: 16),
              let familyName = font.familyName else { return nil }
        return choice(named: familyName)
    }

    fileprivate static func choices(emojiOnly: Bool?) -> [InstalledFontFamilyChoice] {
        if let cached = cachedChoices[emojiOnly] { return cached }
        let choices: [InstalledFontFamilyChoice]
        if let emojiOnly {
            choices = Self.choices(emojiOnly: nil).compactMap { choice in
                if choice.familyName == nil { return emojiOnly ? nil : choice }
                let members = choice.members.filter {
                    isEmojiFont(postScriptName: $0.postScriptName) == emojiOnly
                }
                guard !members.isEmpty else { return nil }
                return InstalledFontFamilyChoice(
                    familyName: choice.familyName,
                    displayName: choice.displayName,
                    members: members
                )
            }
        } else {
            let installed = NSFontManager.shared.availableFontFamilies.compactMap(choice(named:))
            choices = [systemChoice()] + installed.sorted {
                $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
            }
        }
        cachedChoices[emojiOnly] = choices
        return choices
    }

    private static func choice(named familyName: String) -> InstalledFontFamilyChoice? {
        if let cached = cachedChoicesByName[familyName] { return cached }
        let manager = NSFontManager.shared
        guard let entries = manager.availableMembers(ofFontFamily: familyName) else { return nil }
        let members = entries.compactMap { entry -> InstalledFontFamilyChoice.Member? in
            guard entry.count >= 3,
                  let name = entry[0] as? String,
                  let faceName = entry[1] as? String,
                  let weight = entry[2] as? NSNumber else { return nil }
            return .init(postScriptName: name, faceName: faceName.isEmpty ? WStrings.regular : faceName,
                         weight: weight.intValue)
        }
        guard !members.isEmpty else { return nil }
        let choice = InstalledFontFamilyChoice(
            familyName: familyName,
            displayName: manager.localizedName(forFamily: familyName, face: nil),
            members: members
        )
        cachedChoicesByName[familyName] = choice
        return choice
    }

    private static func systemChoice() -> InstalledFontFamilyChoice {
        InstalledFontFamilyChoice(
            familyName: nil,
            displayName: TextFontCatalog.displayName(for: .system),
            members: [.init(postScriptName: NSFont.systemFont(ofSize: 16).fontName,
                            faceName: WStrings.regular, weight: 5)]
        )
    }

    fileprivate static func family(
        for choice: InstalledFontFamilyChoice,
        emojiOnly: Bool?
    ) -> InstalledFontFamily? {
        guard let familyName = choice.familyName else { return systemFamily() }
        guard let family = buildFamily(named: familyName) else { return nil }
        guard let emojiOnly else { return family }
        let presets = family.presets.filter {
            isEmojiFont(postScriptName: $0.postScriptName) == emojiOnly
        }
        guard let first = presets.first else { return nil }
        let preview = presets.first(where: {
            ["regular", "roman", "book"].contains($0.displayName.lowercased())
        }) ?? first
        return InstalledFontFamily(
            id: family.id,
            familyName: family.familyName,
            displayName: family.displayName,
            previewPostScriptName: preview.postScriptName,
            presets: presets,
            axisIdentifiers: Array(Set(presets.flatMap { $0.axisValues.keys })).sorted()
        )
    }

    private static func systemFamily() -> InstalledFontFamily {
        if let cachedSystemFamily { return cachedSystemFamily }
        let system = NSFont.systemFont(ofSize: 16)
        let systemPreset = InstalledFontPreset(
            reference: .system,
            postScriptName: system.fontName,
            displayName: WStrings.regular,
            axisValues: axisValues(for: .system, font: system),
            structuralTraits: structuralTraits(of: system),
            weight: 5
        )
        let systemFamily = InstalledFontFamily(
            id: "system",
            familyName: system.familyName ?? system.fontName,
            displayName: TextFontCatalog.displayName(for: .system),
            previewPostScriptName: system.fontName,
            presets: [systemPreset],
            axisIdentifiers: systemPreset.axisValues.keys.sorted()
        )
        cachedSystemFamily = systemFamily
        return systemFamily
    }

    private static func buildFamily(named familyName: String) -> InstalledFontFamily? {
        if let cached = cachedFamiliesByName[familyName] { return cached }
        guard let choice = choice(named: familyName) else { return nil }
        var seen = Set<String>()
        var presets = choice.members.compactMap { member -> InstalledFontPreset? in
            guard let font = NSFont(name: member.postScriptName, size: 16) else { return nil }
            let postScriptName = font.fontName
            guard seen.insert(postScriptName).inserted else { return nil }
            let reference: TextFontReference = postScriptName == "AppleColorEmoji"
                ? .appleColorEmoji
                : .postScriptName(postScriptName)
            return InstalledFontPreset(
                reference: reference,
                postScriptName: postScriptName,
                displayName: member.faceName,
                axisValues: axisValues(for: reference, font: font),
                structuralTraits: structuralTraits(of: font),
                weight: member.weight
            )
        }
        guard let first = presets.first else { return nil }
        let axisIdentifiers = Array(Set(presets.flatMap { $0.axisValues.keys })).sorted()
        if !axisIdentifiers.isEmpty {
            presets.sort { presetOrder($0, $1, axisIdentifiers: axisIdentifiers) }
        }
        let preview = standardPreset(in: presets) ?? first
        let family = InstalledFontFamily(
            id: choice.id,
            familyName: familyName,
            displayName: choice.displayName,
            previewPostScriptName: preview.postScriptName,
            presets: presets,
            axisIdentifiers: axisIdentifiers
        )
        cachedFamiliesByName[familyName] = family
        return family
    }

    private static func axisValues(for reference: TextFontReference, font: NSFont) -> [UInt32: Double] {
        Dictionary(uniqueKeysWithValues: TextFontCatalog.axes(for: reference, font: font).map {
            ($0.identifier, $0.defaultValue)
        })
    }

    private static func standardPreset(in presets: [InstalledFontPreset]) -> InstalledFontPreset? {
        let regularNames: Set<String> = ["regular", "roman", "book", "plain", "display", "標準"]
        return presets.min { lhs, rhs in
            presetDefaultScore(lhs, regularNames: regularNames)
                < presetDefaultScore(rhs, regularNames: regularNames)
        }
    }

    private static func presetDefaultScore(
        _ preset: InstalledFontPreset,
        regularNames: Set<String>
    ) -> Double {
        let lowerName = preset.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let nameScore = regularNames.contains(lowerName) ? 0 : 100
        let weightScore = abs(Double(preset.weight - 5)) * 8
        let weightAxis = preset.axisValues[0x7767_6874].map { min(abs($0 - 400) / 8, 80) } ?? 40
        let italicPenalty = (preset.structuralTraits & NSFontDescriptor.SymbolicTraits.italic.rawValue) != 0
            ? 25.0 : 0
        return Double(nameScore) + weightScore + weightAxis + italicPenalty
    }

    private static func presetOrder(
        _ lhs: InstalledFontPreset,
        _ rhs: InstalledFontPreset,
        axisIdentifiers: [UInt32]
    ) -> Bool {
        for identifier in axisIdentifiers {
            let left = lhs.axisValues[identifier] ?? 0
            let right = rhs.axisValues[identifier] ?? 0
            if left != right { return left < right }
        }
        if lhs.structuralTraits != rhs.structuralTraits {
            return lhs.structuralTraits < rhs.structuralTraits
        }
        return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
    }

    private static func referencesMatch(
        _ lhs: TextFontReference,
        _ rhs: TextFontReference
    ) -> Bool {
        lhs == rhs || (lhs.storedName != nil && lhs.storedName == rhs.storedName)
    }

    private static func structuralTraits(for reference: TextFontReference) -> UInt32 {
        let font: NSFont? = switch reference {
        case .system: NSFont.systemFont(ofSize: 16)
        case .appleColorEmoji: NSFont(name: "AppleColorEmoji", size: 16)
        case let .postScriptName(name): NSFont(name: name, size: 16)
        }
        return font.map(structuralTraits(of:)) ?? 0
    }

    private static func structuralTraits(of font: NSFont) -> UInt32 {
        let mask: NSFontDescriptor.SymbolicTraits = [.italic, .condensed, .expanded]
        return font.fontDescriptor.symbolicTraits.intersection(mask).rawValue
    }

    private static func isEmojiFont(_ font: NSFont) -> Bool {
        if CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) { return true }

        let searchableName = [font.fontName, font.familyName ?? "", font.displayName ?? ""]
            .joined(separator: " ")
            .lowercased()
        if searchableName.contains("emoji") { return true }

        // モノクロ絵文字フォントも残す。一般的な記号フォントが混ざらないよう、
        // 補助面の離れた絵文字を複数収録していることを条件にする。
        let characterSet = CTFontCopyCharacterSet(font)
        let representativeScalars: [UTF32Char] = [0x1F600, 0x1F680, 0x1F984, 0x1F9D1]
        let coverage = representativeScalars.reduce(into: 0) { count, scalar in
            if CFCharacterSetIsLongCharacterMember(characterSet, scalar) { count += 1 }
        }
        return coverage >= 3
    }
}

struct InstalledFontPickerButton: View {
    let title: String
    let current: TextFontReference
    var includesEmoji = false
    let onSelect: (InstalledFontFamily) -> Void

    @State private var isPresented = false
    @State private var query = ""
    @State private var catalogRevision = 0

    var body: some View {
        Button(title) {
            query = ""
            isPresented = true
        }
        .lineLimit(1)
        .help(WStrings.chooseFromInstalledFonts)
        .popover(isPresented: $isPresented, arrowEdge: .trailing) {
            let currentFamilyID = InstalledFontCatalog.familyID(for: current)
            List(filteredChoices) { choice in
                InstalledFontPickerRow(
                    choice: choice,
                    emojiOnly: emojiOnly,
                    isSelected: currentFamilyID == choice.id
                ) { family in
                    onSelect(family)
                    isPresented = false
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .top)
            .safeAreaBar(edge: .top) {
                WSearchField(
                    text: $query,
                    prompt: WStrings.font
                )
                .fixedSize(horizontal: false, vertical: true)
                .padding()
            }
            .frame(width: 360, height: 440)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSFont.fontSetChangedNotification)) { _ in
            catalogRevision &+= 1
        }
    }

    private var emojiOnly: Bool? { includesEmoji ? nil : false }

    private var filteredChoices: [InstalledFontFamilyChoice] {
        _ = catalogRevision
        let choices = InstalledFontCatalog.choices(emojiOnly: emojiOnly)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? choices : choices.filter { $0.matches(trimmed) }
    }

}

private struct InstalledFontPickerRow: View {
    let choice: InstalledFontFamilyChoice
    let emojiOnly: Bool?
    let isSelected: Bool
    let onSelect: (InstalledFontFamily) -> Void

    var body: some View {
        if let family = InstalledFontCatalog.family(for: choice, emojiOnly: emojiOnly) {
            let isEmoji = emojiOnly != false && InstalledFontCatalog.isEmojiFont(
                postScriptName: family.previewPostScriptName
            )
            Button {
                onSelect(family)
            } label: {
                LabeledContent {
                    HStack {
                        if isEmoji {
                            Text("😀👍")
                                .font(.custom(family.previewPostScriptName, size: 16))
                                .accessibilityHidden(true)
                        }
                        if isSelected {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                        }
                    }
                } label: {
                    Text(choice.displayName)
                        .font(isEmoji ? .body : .custom(
                            family.previewPostScriptName,
                            size: NSFont.systemFontSize
                        ))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }
}

struct TextInspectorEditor: View {
    let text: String
    @Binding var selection: TextUTF16Range
    let onReplace: (TextUTF16Range, String) -> Void
    let onEditingBegan: () -> Void
    let onEditingEnded: () -> Void
    let onAddTextPartCustomization: ((TextUTF16Range) -> Void)?
    let onToggleBold: (() -> Void)?

    @State private var draft: String
    @State private var submittedText: String
    @State private var pendingCommit: Task<Void, Never>?
    @State private var isEditing = false

    init(
        text: String,
        selection: Binding<TextUTF16Range>,
        onReplace: @escaping (TextUTF16Range, String) -> Void,
        onEditingBegan: @escaping () -> Void,
        onEditingEnded: @escaping () -> Void,
        onAddTextPartCustomization: ((TextUTF16Range) -> Void)? = nil,
        onToggleBold: (() -> Void)? = nil
    ) {
        self.text = text
        _selection = selection
        self.onReplace = onReplace
        self.onEditingBegan = onEditingBegan
        self.onEditingEnded = onEditingEnded
        self.onAddTextPartCustomization = onAddTextPartCustomization
        self.onToggleBold = onToggleBold
        _draft = State(initialValue: text)
        _submittedText = State(initialValue: text)
    }

    var body: some View {
        TextInspectorNativeField(
            text: draft,
            selection: $selection,
            onTextChange: { value, isComposing in
                draft = value
                if !isComposing { scheduleCommit() }
            },
            onEditingBegan: {
                guard !isEditing else { return }
                isEditing = true
                onEditingBegan()
            },
            onEditingEnded: {
                guard isEditing else { return }
                flushCommit()
                isEditing = false
                onEditingEnded()
            },
            onConfirmSelection: confirmSelection
        )
            .focusedSceneValue(\.walavideoBoldAction, boldAction)
            .focusedSceneValue(\.walavideoAddTextPartCustomizationAction, addTextPartCustomizationAction)
            .onChange(of: text) { _, value in
                guard value != submittedText else { return }
                // 入力中はNSTextViewが持つ未確定文字列を優先する。
                guard !isEditing else { return }
                pendingCommit?.cancel()
                draft = value
                submittedText = value
            }
            .onDisappear {
                flushCommit()
                if isEditing { onEditingEnded() }
            }
    }

    private var boldAction: (() -> Void)? {
        guard isEditing, onToggleBold != nil else { return nil }
        return { toggleBold() }
    }

    private var addTextPartCustomizationAction: (() -> Void)? {
        guard isEditing, selection.length > 0, onAddTextPartCustomization != nil else { return nil }
        return {
            guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
                  !textView.hasMarkedText() else { return }
            addSelectedTextPartCustomization(selection)
        }
    }

    private var confirmSelection: ((TextUTF16Range) -> Void)? {
        guard onAddTextPartCustomization != nil else { return nil }
        return { addSelectedTextPartCustomization($0) }
    }

    private func addSelectedTextPartCustomization(_ range: TextUTF16Range) {
        flushCommit()
        if isEditing { onEditingEnded() }
        onAddTextPartCustomization?(range)
        if isEditing { onEditingBegan() }
    }

    private func toggleBold() {
        guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
              !textView.hasMarkedText() else { return }
        flushCommit()
        onEditingEnded()
        onToggleBold?()
        onEditingBegan()
    }

    private func scheduleCommit() {
        pendingCommit?.cancel()
        pendingCommit = Task { @MainActor in
            // 同一イベント内でIMEが行う複数の更新を1回のモデル更新へまとめる。
            await Task.yield()
            guard !Task.isCancelled else { return }
            flushCommit()
        }
    }

    private func flushCommit() {
        pendingCommit?.cancel()
        pendingCommit = nil
        guard draft != submittedText else { return }
        let change = TextSpec.difference(from: submittedText, to: draft)
        submittedText = draft
        onReplace(change.range, change.replacement)
    }
}

/// 本文編集専用の純正AppKitテキストビュー。
/// `NSTextView.selectedRanges`は最初からUTF-16の`NSRange`なので、検索欄と
/// フォーカスが移動しても別文字列由来の`String.Index`へ触れない。
struct TextInspectorNativeField: NSViewRepresentable {
    let text: String
    @Binding var selection: TextUTF16Range
    let onTextChange: (String, Bool) -> Void
    let onEditingBegan: () -> Void
    let onEditingEnded: () -> Void
    var isEditable = true
    var onConfirmSelection: ((TextUTF16Range) -> Void)? = nil
    /// For a field that opens by itself, such as in a popover, so typing can start at once.
    var focusesOnAppear = false

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.borderType = .bezelBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        guard let textView = scrollView.documentView as? NSTextView else {
            return scrollView
        }
        textView.delegate = context.coordinator
        textView.string = text
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isEditable = isEditable
        textView.isSelectable = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.textContainerInset = NSSize(width: 4, height: 3)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.alignment = .natural
        textView.baseWritingDirection = .natural
        textView.setSelectedRange(Self.nsRange(selection, in: text))
        if focusesOnAppear {
            Task { @MainActor [weak textView] in textView?.window?.makeFirstResponder(textView) }
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? NSTextView else { return }

        let isFirstResponder = textView.window?.firstResponder === textView
        if textView.string != text, !textView.hasMarkedText() {
            context.coordinator.isApplyingUpdate = true
            textView.string = text
            textView.setSelectedRange(Self.nsRange(selection, in: text))
            context.coordinator.isApplyingUpdate = false
        } else if !isFirstResponder, !textView.hasMarkedText() {
            let desired = Self.nsRange(selection, in: textView.string)
            if textView.selectedRange() != desired {
                context.coordinator.isApplyingUpdate = true
                textView.setSelectedRange(desired)
                context.coordinator.isApplyingUpdate = false
            }
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: NSScrollView,
        context: Context
    ) -> CGSize? {
        let width = proposal.width ?? 180
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let horizontalChrome: CGFloat = 18
        let verticalChrome: CGFloat = 8
        let measuringText = text.isEmpty ? " " : text
        let bounds = (measuringText as NSString).boundingRect(
            with: NSSize(
                width: max(1, width - horizontalChrome),
                height: .greatestFiniteMagnitude
            ),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let explicitLines = max(1, text.reduce(into: 1) { count, character in
            if character == "\n" { count += 1 }
        })
        let contentHeight = max(ceil(bounds.height), lineHeight * CGFloat(explicitLines))
        let minimumHeight = lineHeight + verticalChrome
        let maximumHeight = lineHeight * 6 + verticalChrome
        return CGSize(
            width: width,
            height: min(max(contentHeight + verticalChrome, minimumHeight), maximumHeight)
        )
    }

    static func selectionRange(_ range: NSRange, in text: String) -> TextUTF16Range? {
        guard range.location != NSNotFound else { return nil }
        let textLength = (text as NSString).length
        let location = min(range.location, textLength)
        let length = min(range.length, textLength - location)
        return TextUTF16Range(location: location, length: length)
    }

    private static func nsRange(_ range: TextUTF16Range, in text: String) -> NSRange {
        let textLength = (text as NSString).length
        let location = min(max(0, range.location), textLength)
        let length = min(max(0, range.length), textLength - location)
        return NSRange(location: location, length: length)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: TextInspectorNativeField
        var isApplyingUpdate = false

        init(_ parent: TextInspectorNativeField) {
            self.parent = parent
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard let confirm = parent.onConfirmSelection,
                  selector == #selector(NSResponder.insertNewline(_:)),
                  let event = NSApp.currentEvent, event.type == .keyDown,
                  event.charactersIgnoringModifiers == "\r",
                  event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]),
                  !textView.hasMarkedText(),
                  let range = TextInspectorNativeField.selectionRange(textView.selectedRange(), in: textView.string),
                  range.length > 0 else { return false }
            confirm(range)
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingUpdate,
                  let textView = notification.object as? NSTextView else { return }
            parent.onTextChange(textView.string, textView.hasMarkedText())
            publishSelection(from: textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isApplyingUpdate,
                  let textView = notification.object as? NSTextView else { return }
            publishSelection(from: textView)
        }

        func textDidBeginEditing(_ notification: Notification) {
            guard notification.object is NSTextView else { return }
            parent.onEditingBegan()
        }

        func textDidEndEditing(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.onTextChange(textView.string, false)
            publishSelection(from: textView)
            parent.onEditingEnded()
        }

        private func publishSelection(from textView: NSTextView) {
            guard let first = textView.selectedRanges.first?.rangeValue,
                  let range = TextInspectorNativeField.selectionRange(
                    first,
                    in: textView.string
                  ),
                  range != parent.selection else { return }
            parent.selection = range
        }
    }
}
