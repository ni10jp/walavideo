import SwiftUI
import UniformTypeIdentifiers
import WalavideoCore

/// 権利表記。持ち主はスペースで、インスペクタはその値を並べるだけ。
struct RightsWatermarkSection: View {
    let spaceID: UUID
    let model: EditorModel

    private var field: WalavideoAPI.Field<RightsWatermark?> {
        WalavideoAPI.spaceRightsWatermark(spaceID)
    }

    private var value: RightsWatermark { field.value(in: model.project).flatMap { $0 } ?? RightsWatermark() }

    private func update(_ change: (inout RightsWatermark) -> Void) {
        if model.edit([field], actionName: "", { stored in
            var watermark = stored ?? RightsWatermark()
            change(&watermark)
            stored = watermark
        }) {
            model.invalidatePreview()
            model.ensureTimelineClock()
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<RightsWatermark, Value>) -> Binding<Value> {
        Binding(get: { value[keyPath: keyPath] }, set: { newValue in
            update { $0[keyPath: keyPath] = newValue }
        })
    }

    private func styleBinding<Value>(_ keyPath: WritableKeyPath<TextSpanStyle, Value>) -> Binding<Value> {
        let style: WritableKeyPath<RightsWatermark, TextSpanStyle> = \RightsWatermark.style
        return binding(style.appending(path: keyPath))
    }

    private func numericBinding(_ keyPath: WritableKeyPath<RightsWatermark, CGFloat>) -> Binding<Double> {
        let number = binding(keyPath)
        return Binding(get: { Double(number.wrappedValue) }, set: { number.wrappedValue = CGFloat($0) })
    }

    var body: some View {
        WalavideoInspectorGroup(WStrings.rightsNotice) {
            WalavideoInspectorRow(WStrings.watermarkKind) {
                Picker(WStrings.watermarkKind, selection: binding(\.kind)) {
                    Text(WStrings.text).tag(RightsWatermarkKind.text)
                    Text(WStrings.watermarkLogo).tag(RightsWatermarkKind.logo)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            switch value.kind {
            case .text:
                TextField("", text: binding(\.text))
                .accessibilityLabel(WStrings.watermarkTextAccessibility)
                WalavideoInspectorRow(WStrings.font) {
                    InstalledFontPickerButton(title: TextFontCatalog.displayName(for: value.style.font),
                                              current: value.style.font) { family in
                        guard let preset = family.defaultPreset else { return }
                        update {
                            $0.style.font = preset.reference
                            $0.style.variationAxes = preset.axisValues
                        }
                    }
                }
                WalavideoNumericGroup {
                    WNumericRow(title: WStrings.fontSize, value: styleBinding(\.fontSize), suffix: "px", requiresPositive: true)
                    WNumericRow(title: WStrings.characterSpacing, value: styleBinding(\.letterSpacing), suffix: "px")
                    ForEach(TextFontCatalog.axes(for: value.style.font)) { axis in
                        WNumericRow(title: axis.name, value: Binding(get: {
                            value.style.variationAxes[axis.identifier] ?? axis.defaultValue
                        }, set: { number in
                            update { $0.style.variationAxes[axis.identifier] = min(max(number, axis.minimum), axis.maximum) }
                        }), sliderRange: axis.minimum < axis.maximum ? axis.minimum...axis.maximum : nil)
                    }
                }
            case .logo:
                WMediaFileField(title: WStrings.watermarkLogo, objectID: nil, media: value.logo,
                                model: model, allowedContentTypes: [.image, .svg]) { url in
                    do {
                        let ref = try model.registerMedia(url: url)
                        guard let image = NSImage(contentsOf: url),
                              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                        else { throw CocoaError(.fileReadCorruptFile) }
                        update {
                            $0.logo = ref
                            $0.logoSize = CGSize(width: cgImage.width, height: cgImage.height)
                        }
                    } catch { model.presentError(error) }
                }
                WalavideoNumericGroup {
                    WNumericRow(title: WStrings.width, value: numericBinding(\.logoSize.width), suffix: "px", requiresPositive: true)
                    WNumericRow(title: WStrings.height, value: numericBinding(\.logoSize.height), suffix: "px", requiresPositive: true)
                }
            }
            WOKLCHColorField(title: WStrings.colour2, color: binding(\.color))
            WatermarkPlacementPicker(placement: binding(\.placement))
        }
    }
}

/// 権利表記とAI出力の透かしが共有する、9分割の位置の選択。
struct WatermarkPlacementPicker: View {
    @Binding var placement: WatermarkPlacement

    var body: some View {
        WalavideoInspectorRow(WStrings.position) {
            Picker(WStrings.position, selection: $placement) {
                ForEach(WatermarkPlacement.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .labelsHidden()
        }
    }
}
