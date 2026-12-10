import SwiftUI
import AppKit
import WalavideoCore

@MainActor
struct WColorAnimationBinding {
    let object: Binding<Object>
    let target: AnimatedColorTarget
    let model: EditorModel
    var targetObjectIDs: [UUID]? = nil

    init(
        object: Binding<Object>,
        target: AnimatedColorTarget,
        model: EditorModel
    ) {
        self.object = object
        self.target = target
        self.model = model
    }

    var selectedModel: AnimatedColorModel {
        object.wrappedValue.animationTimeline?.colorModels[colorModelKey] ?? .oklch
    }

    /// The colour part's target on each object. An effect's part is the one of the effect standing
    /// at the same position as the primary's; an object with none has no entry.
    private func targets(of objectIDs: [UUID]) -> [UUID: AnimatedColorTarget] {
        let primaryID = object.wrappedValue.id
        guard let effectID = EffectAnimationKey.effectID(in: target.rawValue) else {
            return Dictionary(uniqueKeysWithValues: objectIDs.map { ($0, target) })
        }
        let effects = WalavideoAPI.correspondingEffect(of: effectID, in: primaryID, among: objectIDs, in: model.project) ?? [:]
        return effects.filter { objectIDs.contains($0.key) }.mapValues {
            EffectAnimationKey.colorTarget(target, of: effectID, movedTo: $0)
        }
    }

    func selectModel(_ model: AnimatedColorModel) {
        let targets = targets(of: targetObjectIDs ?? [object.wrappedValue.id])
        self.model.edit(mutations: targets.map { id, target in
            WalavideoAPI.selectAnimatedColorModel(model, target: target, in: id)
        })
    }

    func applyColor(_ newColor: OKLCHColor) {
        let mutations = targets(of: targetObjectIDs ?? [object.wrappedValue.id]).map { id, target in
            WalavideoAPI.setAnimatedColor(newColor, target: target, in: id)
        }
        model.edit(mutations: mutations)
    }

    func component(
        model: AnimatedColorModel,
        index: Int,
        displayValue: @escaping (Double) -> Double,
        storageValue: @escaping (Double) -> Double
    ) -> WObjectAnimationBinding {
        let propertyKey = propertyKeys(for: model)[index]
        var binding = WObjectAnimationBinding(
            objectID: object.wrappedValue.id,
            propertyKey: propertyKey,
            fallback: Binding(
                get: {
                    guard let color = baseColor(in: object.wrappedValue) else { return 0 }
                    return Object.animationComponents(for: color, model: model)[index]
                },
                set: { _ in }
            ),
            displayValue: displayValue,
            storageValue: storageValue,
            targetObjectIDs: targetObjectIDs
        )
        binding.colorField = target
        return binding
    }

    /// The opacity is a field of its own, apart from the colour it belongs to.
    var alpha: WObjectAnimationBinding {
        WObjectAnimationBinding(
            objectID: object.wrappedValue.id,
            propertyKey: alphaPropertyKey,
            fallback: Binding(
                get: { baseColor(in: object.wrappedValue)?.alpha ?? 1 },
                set: { _ in }
            ),
            displayValue: { $0 * 100 },
            storageValue: { $0 / 100 },
            targetObjectIDs: targetObjectIDs
        )
    }

    private var colorModelKey: String {
        target.rawValue
    }

    private var alphaPropertyKey: String {
        target.alphaPropertyKey
    }

    private func propertyKeys(for colorModel: AnimatedColorModel) -> [String] {
        colorModel.propertyKeys(for: target)
    }

    private func baseColor(in value: Object) -> OKLCHColor? {
        value.baseColor(for: target)
    }
}

/// OKLCH 正典のカラーピッカー。Hue リング + L×C ガマットマップ。
///
/// つまみは `Circle` の単色 fill + strokeBorder（アウトライン）。
struct OKLCHColorPicker: View {
    @Binding var color: OKLCHColor
    var animation: WColorAnimationBinding?
    /// ストップ行では不透明度をポップオーバーへ入れる。
    var showsOpacity = false
    @State private var showPopover = false
    @State private var hdrEnabled = false
    @State private var ownsEditGesture = false
    @Environment(EditorModel.self) private var editorModel
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    // The popover is hosted by AppKit and does not inherit these, so they are passed on to its content.
    @Environment(\.walavideoShowsAllKeyframes) private var showsAllKeyframes
    @Environment(\.walavideoLinkDiagramFields) private var diagramFields
    @Environment(\.walavideoLinkDiagramBoard) private var diagramBoard
    @Environment(\.walavideoLinkDiagramTitle) private var diagramTitle
    @Environment(\.walavideoDraggedLink) private var draggedLink
    @Environment(\.openWindow) private var openWindow

    private var targetedAnimation: WColorAnimationBinding? {
        animation.map { value in
            var binding = value
            binding.targetObjectIDs = value.targetObjectIDs ?? targetIDs ?? [value.object.wrappedValue.id]
            return binding
        }
    }

    private var hdrAvailable: Bool { DisplayHDR.isAvailable() }
    private var editingHeadroom: Double {
        hdrEnabled && hdrAvailable ? DisplayHDR.editingHeadroom() : 1
    }

    var body: some View {
        Button {
            if !showPopover {
                editorModel.beginEditGesture()
                ownsEditGesture = true
            }
            showPopover.toggle()
        } label: {
            collapsedSwatch
            .frame(height: 22)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(WStrings.colour)
        .background {
            WalavideoDetachablePopover(isPresented: $showPopover, onDetach: endGestureOwnedByPopover) {
                OKLCHPickerPopover(
                    color: $color,
                    hdrEnabled: $hdrEnabled,
                    animation: targetedAnimation,
                    showsOpacity: showsOpacity
                )
                .environment(editorModel)
                .environment(\.walavideoPropertyTargetIDs, targetIDs)
                .environment(\.walavideoShowsAllKeyframes, showsAllKeyframes)
                .environment(\.walavideoLinkDiagramFields, diagramFields)
                .environment(\.walavideoLinkDiagramBoard, diagramBoard)
                .environment(\.walavideoLinkDiagramTitle, diagramTitle)
                .environment(\.walavideoDraggedLink, draggedLink)
                .environment(\.walavideoPopoverOpenWindow, openWindow)
            }
        }
        .onAppear {
            if !hdrAvailable { hdrEnabled = false }
        }
        .onChange(of: showPopover) { _, showing in
            if !showing { endGestureOwnedByPopover() }
        }
        .onDisappear { endGestureOwnedByPopover() }
    }

    /// The popover groups its edits into one undo while it is attached. A detached panel stays
    /// open beside other edits, so from then on each drag and each field commits on its own.
    private func endGestureOwnedByPopover() {
        guard ownsEditGesture else { return }
        ownsEditGesture = false
        editorModel.endEditGesture(actionName: WStrings.changeColour)
    }

    @ViewBuilder
    private var collapsedSwatch: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        // 左=不透明、右=現在の不透明度。HDR 時は左を HDR、右を SDR で比較する。
        OpacitySplitSwatch(color: color, headroom: editingHeadroom)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(shape)
        .overlay { shape.strokeBorder(.quaternary) }
        .contentShape(.focusEffect, shape)
        .accessibilityLabel(WStrings.hdrOpacityComparisonPreview)
    }
}

private enum ColorPickerModel: String, CaseIterable, Identifiable {
    case oklch = "知覚"
    case hsb = "レガシー"
    var displayName: String { self == .oklch ? WStrings.perceptual : WStrings.legacy }
    var id: String { rawValue }
}

private enum LegacyColorModel: String, CaseIterable, Identifiable {
    case hsb = "HSB"
    case rgb = "RGB"
    var id: String { rawValue }
}

private struct OKLCHPickerPopover: View {
    @Binding var color: OKLCHColor
    @Binding var hdrEnabled: Bool
    var animation: WColorAnimationBinding?
    var showsOpacity = false
    @State private var codeText = ""
    @State private var isEditingCode = false
    @State private var model: ColorPickerModel = .oklch
    @State private var legacyColorModel: LegacyColorModel = .hsb
    /// HSB 編集中の正。OKLCH 往復だと S/B が落ちてマップ右上に届かない。
    @State private var hsbWorking = HSBColor(hue: 0, saturation: 0, brightness: 1)
    @State private var rgbWorking = DisplayRGB(red: 1, green: 1, blue: 1)
    @State private var isWritingFromHSB = false
    @State private var isWritingFromRGB = false
    /// 色相リング／色相スライダー共有のフォーカス演出（0…1）。
    @State private var oklchHueFocusProgress: CGFloat = 0
    @State private var hsbHueFocusProgress: CGFloat = 0
    @State private var didInitializeAnimationModel = false

    private var hdrAvailable: Bool { DisplayHDR.isAvailable() }
    private var headroom: Double {
        hdrEnabled && hdrAvailable ? DisplayHDR.editingHeadroom() : 1
    }
    private var maxLightness: Double {
        hdrEnabled && hdrAvailable ? DisplayHDR.maxOKLCHLightness() : 1
    }
    private var lightnessPercentRange: ClosedRange<Double> {
        0...(maxLightness * 100)
    }
    private var brightnessPercentRange: ClosedRange<Double> {
        0...(100 * headroom)
    }

    private var hsbBinding: Binding<HSBColor> {
        Binding(
            get: { hsbWorking },
            set: { next in
                hsbWorking = next
                isWritingFromHSB = true
                setEditingColor(OKLCHColor(hsb: next))
                rgbWorking = HSBConversion.displayRGB(from: next, headroom: headroom)
                // onChange(of: color) より後にフラグを下ろす（同期クリアだと黒で H/S が消える）
                Task { @MainActor in
                    isWritingFromHSB = false
                }
            }
        )
    }

    private var rgbBinding: Binding<DisplayRGB> {
        Binding(
            get: { rgbWorking },
            set: { next in
                rgbWorking = next
                isWritingFromRGB = true
                let alpha = color.alpha
                setEditingColor(OKLCHConversion.oklch(fromDisplayRGB: next, alpha: alpha))
                hsbWorking = HSBConversion.hsb(
                    fromDisplayRGB: next,
                    alpha: alpha,
                    preserving: hsbWorking
                )
                Task { @MainActor in
                    isWritingFromRGB = false
                }
            }
        )
    }

    private var editingColorBinding: Binding<OKLCHColor> {
        Binding(
            get: { color },
            set: { setEditingColor($0) }
        )
    }

    private func setEditingColor(_ newColor: OKLCHColor) {
        animation?.applyColor(newColor)
        color = newColor
    }

    var body: some View {
        Form {
            Section {
            // ツールバー（スポイト・プリセット）+ タブ（知覚 / レガシー）。HDR は他の行と同じ行で切り替える。
            HStack(spacing: 10) {
                ControlGroup {
                    Button(action: sampleScreenColor) {
                        Image(systemName: "eyedropper")
                    }
                    .help(WStrings.sampleColourFromScreen)
                    .accessibilityLabel(WStrings.eyedropper)

                    Menu {
                        ForEach(PickerColorPreset.allCases) { preset in
                            Button {
                                applyPreset(preset)
                            } label: {
                                Label {
                                    Text(preset.title)
                                } icon: {
                                    Image(nsImage: PickerColorPreset.swatchImage(for: preset.nsColor))
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "swatchpalette")
                    }
                    .help(WStrings.presets)
                    .accessibilityLabel(WStrings.presets)
                }

                Spacer(minLength: 8)

                Picker(WStrings.colourModel, selection: $model) {
                    ForEach(ColorPickerModel.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 168)
                .accessibilityLabel(WStrings.colourModel)
            }

            // 両エディタを常駐させて切替時のフラッシュを防ぐ
            ZStack {
                OKLCHWheelEditor(
                    color: editingColorBinding,
                    hueFocusProgress: $oklchHueFocusProgress,
                    headroom: headroom,
                    maxLightness: maxLightness
                )
                    .opacity(model == .oklch ? 1 : 0)
                    .allowsHitTesting(model == .oklch)
                HSBWheelEditor(
                    hsb: hsbBinding,
                    hueFocusProgress: $hsbHueFocusProgress,
                    headroom: headroom
                )
                    .opacity(model == .hsb ? 1 : 0)
                    .allowsHitTesting(model == .hsb)
            }
            .frame(width: 260, height: 260)
            .frame(maxWidth: .infinity)

            }

            Section {
                Toggle(WStrings.hdr, isOn: hdrToggleBinding)
                    .disabled(!hdrAvailable)
                if model == .hsb {
                    Picker(WStrings.display, selection: $legacyColorModel) {
                        ForEach(LegacyColorModel.allCases) { kind in
                            Text(kind.rawValue).tag(kind)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }

            // 非表示の TextField を残さず、表示中モデルだけを載せる。
            Section {
                WalavideoNumericGroup {
                switch (model, legacyColorModel) {
                    case (.oklch, _):
                        Group {
                            WColorChannelRow(
                                title: WStrings.lightness,
                                color: editingColorBinding,
                                axis: .oklchLightness,
                                valueRangeOverride: lightnessPercentRange,
                                animation: animation?.component(
                                    model: .oklch,
                                    index: 0,
                                    displayValue: { $0 * 100 },
                                    storageValue: { $0 / 100 }
                                )
                            )
                            WColorChannelRow(
                                title: WStrings.chroma,
                                color: editingColorBinding,
                                axis: .oklchChroma,
                                animation: animation?.component(
                                    model: .oklch,
                                    index: 1,
                                    displayValue: { $0 / OKLCHChroma.ceiling * 100 },
                                    storageValue: { $0 / 100 * OKLCHChroma.ceiling }
                                )
                            )
                            WColorChannelRow(
                                title: WStrings.hue,
                                color: editingColorBinding,
                                axis: .oklchHue,
                                animation: animation?.component(
                                    model: .oklch,
                                    index: 2,
                                    displayValue: { $0 },
                                    storageValue: { $0 }
                                )
                            )
                        }
                    case (.hsb, .hsb):
                        Group {
                            WHSBChannelRow(
                                title: WStrings.brightness,
                                hsb: hsbBinding,
                                axis: .brightness,
                                headroom: headroom,
                                valueRangeOverride: brightnessPercentRange,
                                animation: animation?.component(
                                    model: .hsb,
                                    index: 2,
                                    displayValue: { $0 * 100 },
                                    storageValue: { $0 / 100 }
                                )
                            )
                            WHSBChannelRow(
                                title: WStrings.saturation,
                                hsb: hsbBinding,
                                axis: .saturation,
                                headroom: headroom,
                                animation: animation?.component(
                                    model: .hsb,
                                    index: 1,
                                    displayValue: { $0 * 100 },
                                    storageValue: { $0 / 100 }
                                )
                            )
                            WHSBChannelRow(
                                title: WStrings.hue,
                                hsb: hsbBinding,
                                axis: .hue,
                                headroom: headroom,
                                animation: animation?.component(
                                    model: .hsb,
                                    index: 0,
                                    displayValue: { $0 },
                                    storageValue: { $0 }
                                )
                            )
                        }
                    case (.hsb, .rgb):
                        Group {
                            WRGBChannelRow(
                                title: WStrings.red,
                                rgb: rgbBinding,
                                axis: .red,
                                headroom: headroom,
                                animation: animation?.component(
                                    model: .rgb,
                                    index: 0,
                                    displayValue: { $0 * RGBChannelAxis.unitScale(headroom: self.headroom) },
                                    storageValue: { $0 / RGBChannelAxis.unitScale(headroom: self.headroom) }
                                )
                            )
                            WRGBChannelRow(
                                title: WStrings.green,
                                rgb: rgbBinding,
                                axis: .green,
                                headroom: headroom,
                                animation: animation?.component(
                                    model: .rgb,
                                    index: 1,
                                    displayValue: { $0 * RGBChannelAxis.unitScale(headroom: self.headroom) },
                                    storageValue: { $0 / RGBChannelAxis.unitScale(headroom: self.headroom) }
                                )
                            )
                            WRGBChannelRow(
                                title: WStrings.blue,
                                rgb: rgbBinding,
                                axis: .blue,
                                headroom: headroom,
                                animation: animation?.component(
                                    model: .rgb,
                                    index: 2,
                                    displayValue: { $0 * RGBChannelAxis.unitScale(headroom: self.headroom) },
                                    storageValue: { $0 / RGBChannelAxis.unitScale(headroom: self.headroom) }
                                )
                            )
                        }
                }

                if showsOpacity {
                    WColorChannelRow(
                        title: WStrings.opacity,
                        color: editingColorBinding,
                        axis: .alpha,
                        animation: animation?.alpha
                    )
                }
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            }

            Section {
            ColorCodeTextField(
                text: $codeText,
                placeholder: model == .hsb ? "#hex / rgb / hsl" : "oklch / #hex / rgb / hsl",
                isEditing: $isEditingCode,
                onSubmit: commitCode,
                onCancel: refreshCodeText
            )
            .frame(height: 28)
            .accessibilityLabel(WStrings.colourCode)
            .onExitCommand {
                guard isEditingCode else { return }
                refreshCodeText()
                isEditingCode = false
                InspectorFocus.resign()
            }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        // A detached panel can be resized; the popover opens at the ideal size.
        .frame(minWidth: 340, idealWidth: 340, maxWidth: .infinity,
               minHeight: 240, idealHeight: 720, maxHeight: .infinity)
        .background(WalavideoInspectorFocusMonitor().frame(width: 0, height: 0))
        .containerShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onAppear {
            if !hdrAvailable { hdrEnabled = false }
            if let selected = animation?.selectedModel {
                switch selected {
                case .oklch:
                    model = .oklch
                case .hsb:
                    model = .hsb
                    legacyColorModel = .hsb
                case .rgb:
                    model = .hsb
                    legacyColorModel = .rgb
                }
            }
            syncWorkingColors(from: color)
            refreshCodeText()
            isEditingCode = false
            DispatchQueue.main.async {
                didInitializeAnimationModel = true
                isEditingCode = false
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
        }
        .onChange(of: model) { _, newModel in
            if newModel == .hsb {
                syncWorkingColors(from: color)
            }
            persistAnimationModelSelection()
            refreshCodeText()
        }
        .onChange(of: legacyColorModel) { _, newKind in
            if newKind == .rgb {
                rgbWorking = HSBConversion.displayRGB(from: hsbWorking, headroom: headroom)
            }
            persistAnimationModelSelection()
        }
        .onChange(of: hdrEnabled) { _, enabled in
            if !enabled {
                clampToSDR()
            }
            syncWorkingColors(from: color)
            refreshCodeText()
        }
        .onChange(of: color) { _, newColor in
            if !isWritingFromHSB, !isWritingFromRGB {
                syncWorkingColors(from: newColor)
            }
            guard !isEditingCode else { return }
            refreshCodeText()
        }
        .onChange(of: hsbWorking) { _, _ in
            guard model == .hsb, !isEditingCode, !isWritingFromRGB else { return }
            refreshCodeText()
        }
    }

    private var hdrToggleBinding: Binding<Bool> {
        Binding(
            get: { hdrEnabled && hdrAvailable },
            set: { hdrEnabled = $0 && hdrAvailable }
        )
    }

    private func persistAnimationModelSelection() {
        guard didInitializeAnimationModel, let animation else { return }
        let selected: AnimatedColorModel
        switch (model, legacyColorModel) {
        case (.oklch, _): selected = .oklch
        case (.hsb, .hsb): selected = .hsb
        case (.hsb, .rgb): selected = .rgb
        }
        if animation.selectedModel != selected {
            animation.selectModel(selected)
        }
    }

    private func clampToSDR() {
        if color.lightness > 1 {
            var next = color
            next.lightness = 1
            setEditingColor(next)
        }
        if hsbWorking.brightness > 1 {
            hsbWorking.brightness = 1
            setEditingColor(OKLCHColor(hsb: hsbWorking))
        }
        rgbWorking = rgbWorking.clipped(toHeadroom: 1)
    }

    private func syncWorkingColors(from source: OKLCHColor) {
        let derived = source.hsb
        if derived.brightness <= 1e-12 {
            // 黒: RGB からは H/S が取れない。OKLCH の hue と作業中の彩度を残す。
            hsbWorking = HSBColor(
                hue: source.hue,
                saturation: hsbWorking.saturation,
                brightness: 0,
                alpha: source.alpha
            )
        } else if derived.saturation <= 1e-12 {
            hsbWorking = HSBColor(
                hue: source.hue,
                saturation: 0,
                brightness: derived.brightness,
                alpha: source.alpha
            )
        } else {
            hsbWorking = derived
        }
        rgbWorking = OKLCHConversion.displayRGB(from: source, headroom: headroom)
    }

    private func refreshCodeText() {
        switch model {
        case .oklch:
            codeText = OKLCHColorCode.string(from: color)
        case .hsb:
            codeText = OKLCHColorCode.hexString(from: hsbWorking)
        }
    }

    private func commitCode() {
        let trimmed = codeText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            refreshCodeText()
            return
        }
        if let parsed = OKLCHColorCode.parse(trimmed) {
            setEditingColor(parsed)
            syncWorkingColors(from: parsed)
            refreshCodeText()
        } else {
            refreshCodeText()
        }
    }

    private func sampleScreenColor() {
        isEditingCode = false
        NSApp.keyWindow?.makeFirstResponder(nil)
        NSColorSampler().show { sampled in
            MainActor.assumeIsolated {
                guard let sampled else { return }
                setEditingColor(OKLCHColor(nsColor: sampled))
                syncWorkingColors(from: color)
                refreshCodeText()
            }
        }
    }

    private func applyPreset(_ preset: PickerColorPreset) {
        isEditingCode = false
        NSApp.keyWindow?.makeFirstResponder(nil)
        setEditingColor(preset.color)
        syncWorkingColors(from: color)
        refreshCodeText()
    }
}

/// システム色ベースのプリセット（純正 semantic → OKLCH）。
private enum PickerColorPreset: String, CaseIterable, Identifiable {
    case none, white, black, gray, red, orange, yellow, green, mint, cyan, blue, indigo, purple, pink

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return WStrings.none
        case .white: return WStrings.white
        case .black: return WStrings.black
        case .gray: return WStrings.grey
        case .red: return WStrings.red2
        case .orange: return WStrings.orange
        case .yellow: return WStrings.yellow
        case .green: return WStrings.green2
        case .mint: return WStrings.mint
        case .cyan: return WStrings.cyan
        case .blue: return WStrings.blue2
        case .indigo: return WStrings.indigo
        case .purple: return WStrings.purple
        case .pink: return WStrings.pink
        }
    }

    var nsColor: NSColor {
        switch self {
        case .none: return .clear
        case .white: return .white
        case .black: return .black
        case .gray: return .systemGray
        case .red: return .systemRed
        case .orange: return .systemOrange
        case .yellow: return .systemYellow
        case .green: return .systemGreen
        case .mint: return .systemMint
        case .cyan: return .systemCyan
        case .blue: return .systemBlue
        case .indigo: return .systemIndigo
        case .purple: return .systemPurple
        case .pink: return .systemPink
        }
    }

    var color: OKLCHColor {
        OKLCHColor(nsColor: nsColor)
    }

    /// Menu は SwiftUI の Shape fill を潰すため、非テンプレート NSImage で色見本を渡す。
    static func swatchImage(for nsColor: NSColor, size: CGFloat = 12) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size))
        image.lockFocus()
        nsColor.setFill()
        NSBezierPath(ovalIn: NSRect(x: 0, y: 0, width: size, height: size)).fill()
        image.unlockFocus()
        image.isTemplate = false
        return image
    }
}

/// 左揃え。Popover 展開時は自動 first responder にならず、クリック／Tab／VoiceOver で編集開始。
private struct ColorCodeTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    @Binding var isEditing: Bool
    var onSubmit: () -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> ClickToFocusTextField {
        let field = ClickToFocusTextField(string: "")
        field.placeholderString = placeholder
        field.alignment = .left
        field.isBordered = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.isEditable = true
        field.isSelectable = true
        field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.focusRingType = .default
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.submitted(_:))
        return field
    }

    func updateNSView(_ field: ClickToFocusTextField, context: Context) {
        context.coordinator.parent = self
        // 編集中は string を上書きしない（キャレット／入力が飛ぶ）
        if field.stringValue != text, field.currentEditor() == nil {
            field.stringValue = text
        }
        // ここでは first responder を触らない。
        // クリック直後は isEditing がまだ false のまま update が走り、外すとフォーカス不能になる。
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ColorCodeTextField

        init(parent: ColorCodeTextField) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            parent.isEditing = true
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            (obj.object as? ClickToFocusTextField)?.endUserFocus()
            parent.isEditing = false
            if let movement = obj.userInfo?[NSText.movementUserInfoKey] as? NSNumber,
               movement.intValue == NSTextMovement.cancel.rawValue {
                parent.onCancel()
            } else {
                parent.onSubmit()
            }
        }

        /// Return は resign → `controlTextDidEndEditing` で一度だけ commit。
        @objc func submitted(_ sender: ClickToFocusTextField) {
            sender.endUserFocus()
            sender.window?.makeFirstResponder(nil)
        }
    }
}

/// Popover の自動フォーカスは拒否し、クリック／Tab／VoiceOver では受け付ける。
private final class ClickToFocusTextField: NSTextField {
    private var userRequestedFocus = false

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        if userRequestedFocus || currentEditor() != nil {
            return super.becomeFirstResponder()
        }
        // Tab などキー操作によるフォーカスは許可。プログラム的な自動フォーカスは拒否。
        if let event = NSApp.currentEvent, event.type == .keyDown {
            userRequestedFocus = true
            return super.becomeFirstResponder()
        }
        return false
    }

    override func mouseDown(with event: NSEvent) {
        userRequestedFocus = true
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func accessibilityPerformPress() -> Bool {
        userRequestedFocus = true
        window?.makeFirstResponder(self)
        return true
    }

    func endUserFocus() {
        userRequestedFocus = false
    }
}

struct WOKLCHColorField: View {
    let title: String
    @Binding var color: OKLCHColor
    var animation: WColorAnimationBinding?
    var showsOpacityInPopover = false

    var body: some View {
        WalavideoInspectorRow(title) {
            OKLCHColorPicker(
                color: $color,
                animation: animation,
                showsOpacity: showsOpacityInPopover
            )
        }
    }
}

// MARK: - Hue ring + L×C gamut

/// OKLCH 彩度スライダー／マップの固定上限（ガマット探索の天井）。
enum OKLCHChroma {
    static let ceiling = 0.4
}

/// 標準カラーホイール幾何（macOS カラーパネル系）。
/// 赤＝右(0°)、緑＝左上(120°)、青＝左下(240°)。数学角・反時計回り。
private enum HueRingGeometry {
    static func point(hue: Double, center: CGPoint, radius: CGFloat) -> CGPoint {
        let rad = CyclicDegrees.phase(hue) * .pi / 180
        return CGPoint(
            x: center.x + CGFloat(cos(rad)) * radius,
            y: center.y - CGFloat(sin(rad)) * radius
        )
    }

    static func hue(dx: CGFloat, dy: CGFloat) -> Double {
        var degrees = atan2(Double(-dy), Double(dx)) * 180 / .pi
        if degrees < 0 { degrees += 360 }
        return degrees
    }

    /// グラデーション location（時計回り・右起点）→ 色相。
    static func hue(forGradientLocation t: Double) -> Double {
        let u = ((t.truncatingRemainder(dividingBy: 1)) + 1).truncatingRemainder(dividingBy: 1)
        let hue = (1 - u) * 360
        return hue >= 360 ? 0 : hue
    }

    /// `AngularGradient` の起点。0°＝右端（実機では上端ではなく単位円の 0°側）。
    /// ここから時計回りに stops を塗る。色相は逆順に載せ、見た目は反時計回りの標準ホイールになる。
    static let gradientStartAngle = Angle.degrees(0)
}

/// 色相ドラッグ中のリングとマップの切り替わりの緩急。
private enum HueInteraction {
    static let animation = Animation.smooth(duration: 0.22)
}

/// 色相リング。畳みの内縁がぼけながら中心へ収束する放射不透明度マスク。
/// [`RadialGradient`](https://developer.apple.com/documentation/swiftui/radialgradient) +
/// [`UnitCurve`](https://developer.apple.com/documentation/swiftui/unitcurve) のみ。
/// [`@Animatable`](https://developer.apple.com/documentation/swiftui/animatable()) で progress をフレーム補間する。
@Animatable
private struct HueFocusRingVisual: View {
    /// 0 = 畳み（内縁シャープ）、1 = 内縁がぼけて中心へ収束
    var progress: CGFloat
    @AnimatableIgnored var outerRadius: CGFloat
    @AnimatableIgnored var restInnerRadius: CGFloat
    @AnimatableIgnored var gradientStops: [Gradient.Stop] = HueRingStyle.oklchStops(lightness: 0.65, chroma: 0.18)

    /// 不透明度ランプのイージング（ネイティブ `UnitCurve`）。
    private static let opacityCurve = UnitCurve.easeInOut
    /// ランプ用ストップ数（曲線に忠実かつ軽量な程度）。
    private static let opacityStopCount = 12
    /// progress=1 のとき内縁ぼけが占める、操作帯内半径に対する比率。
    private static let maxSoftFraction: CGFloat = 0.42

    var body: some View {
        let diameter = outerRadius * 2
        Circle()
            .fill(
                AngularGradient(
                    stops: gradientStops,
                    center: .center,
                    angle: HueRingGeometry.gradientStartAngle
                )
            )
            .frame(width: diameter, height: diameter)
            .mask {
                Circle()
                    .fill(
                        RadialGradient(
                            stops: Self.opacityStops(
                                progress: progress,
                                outerRadius: outerRadius,
                                restInnerRadius: restInnerRadius
                            ),
                            center: .center,
                            startRadius: 0,
                            endRadius: outerRadius
                        )
                    )
            }
            .allowsHitTesting(false)
    }

    /// 操作帯（`restInnerRadius`…`outerRadius`）は常に 100%。
    /// 畳み内縁から soft が育ち、同じ内縁位置が中心へ収束する（中心は 0%）。
    private static func opacityStops(
        progress: CGFloat,
        outerRadius: CGFloat,
        restInnerRadius: CGFloat
    ) -> [Gradient.Stop] {
        let outer = max(outerRadius, 1)
        let touchInnerT = min(1, max(0, restInnerRadius / outer))
        let p = min(1, max(0, progress))

        // 内縁のぼけ幅（最初に輪郭が溶ける）
        let softT = touchInnerT * Self.maxSoftFraction * p
        // 内縁そのものが中心へ寄る量
        let convergeT = touchInnerT * p
        // 100% に達する位置＝操作帯内縁（触る領域は常に不透明）
        let rampEndT = touchInnerT
        // 0% 側の開始。p=0 で内縁に一致（シャープ）、p=1 で中心（0）
        let rampStartT = max(0, touchInnerT - softT - convergeT)

        var stops: [Gradient.Stop] = [
            .init(color: .clear, location: 0)
        ]

        if rampStartT > 0.0001 {
            stops.append(.init(color: .clear, location: rampStartT))
        }

        let rampSpan = rampEndT - rampStartT
        if rampSpan > 0.0001 {
            for i in 1...opacityStopCount {
                let u = Double(i) / Double(opacityStopCount)
                let eased = opacityCurve.value(at: u)
                let location = rampStartT + rampSpan * CGFloat(u)
                stops.append(
                    .init(color: Color.white.opacity(eased), location: min(1, location))
                )
            }
        }

        stops.append(.init(color: .white, location: rampEndT))
        if rampEndT < 1 {
            stops.append(.init(color: .white, location: 1))
        }
        return stops
    }
}

/// リングの色の元。色相はリングの一周に含まれるので、明度・彩度・ヘッドルームが変わる時だけ作り直す。
private enum HueRingSource: Equatable {
    case oklch(lightness: Double, chroma: Double, headroom: Double)
    case hsb(headroom: Double)

    var stops: [Gradient.Stop] {
        switch self {
        case let .oklch(lightness, chroma, headroom):
            return HueRingStyle.oklchStops(lightness: lightness, chroma: chroma, headroom: headroom)
        case let .hsb(headroom):
            return HueRingStyle.hsbStops(headroom: headroom)
        }
    }
}

private struct HueRing: View {
    var progress: CGFloat
    var outerRadius: CGFloat
    var restInnerRadius: CGFloat
    var source: HueRingSource
    @State private var stops: [Gradient.Stop]

    init(progress: CGFloat, outerRadius: CGFloat, restInnerRadius: CGFloat, source: HueRingSource) {
        self.progress = progress
        self.outerRadius = outerRadius
        self.restInnerRadius = restInnerRadius
        self.source = source
        _stops = State(initialValue: source.stops)
    }

    var body: some View {
        HueFocusRingVisual(progress: progress, outerRadius: outerRadius,
                           restInnerRadius: restInnerRadius, gradientStops: stops)
            .onChange(of: source) { _, next in stops = next.stops }
    }
}

private struct OKLCHWheelEditor: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var color: OKLCHColor
    /// 0 = 通常（操作帯のみ）、1 = 中心まで不透明度ランプ。色相スライダーと共有。
    @Binding var hueFocusProgress: CGFloat
    var headroom: Double = 1
    var maxLightness: Double = 1
    @State private var isDraggingHue = false
    @Environment(EditorModel.self) private var model

    private let ringWidth: CGFloat = 22
    private let gap: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let outerRadius = side / 2
            let restInnerRadius = outerRadius - ringWidth
            let mapSide = (restInnerRadius - gap) * sqrt(2)
            let ringCenter = CGPoint(x: outerRadius, y: outerRadius)
            let diameter = outerRadius * 2

            ZStack {
                OKLCHGamutMap(
                    color: $color,
                    suspendHueRefresh: isDraggingHue || hueFocusProgress > 0.001,
                    headroom: headroom,
                    maxLightness: maxLightness
                )
                .frame(width: mapSide, height: mapSide)
                .opacity(1 - Double(hueFocusProgress))
                .allowsHitTesting(hueFocusProgress < 0.05 && !isDraggingHue)

                HueRing(
                    progress: hueFocusProgress,
                    outerRadius: outerRadius,
                    restInnerRadius: restInnerRadius,
                    source: .oklch(lightness: color.lightness, chroma: color.chroma, headroom: headroom)
                )

                Color.clear
                    .frame(width: diameter, height: diameter)
                    .contentShape(
                        Annulus(outerRadius: outerRadius, innerRadius: restInnerRadius),
                        eoFill: true
                    )
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .local)
                            .onChanged { drag in
                                let dx = drag.location.x - ringCenter.x
                                let dy = drag.location.y - ringCenter.y
                                let distance = hypot(dx, dy)
                                if !isDraggingHue {
                                    guard distance >= restInnerRadius - 2, distance <= outerRadius + 2 else { return }
                                    beginHueFocus()
                                }
                                setHue(HueRingGeometry.hue(dx: dx, dy: dy))
                            }
                            .onEnded { _ in
                                guard isDraggingHue else { return }
                                endHueFocus()
                            }
                    )
                    .accessibilityRepresentation {
                        Stepper(WStrings.hue, value: Binding(get: { color.hue }, set: setHue))
                            .accessibilityValue(WStrings.valueDegrees(color.hue.formatted(.number.precision(.fractionLength(0)))))
                    }

                ColorPickerThumb(fill: Color(color, headroom: headroom))
                .position(
                    HueRingGeometry.point(
                        hue: color.hue,
                        center: ringCenter,
                        radius: outerRadius - ringWidth / 2
                    )
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(WStrings.perceptualColourPicker)
    }

    private func beginHueFocus() {
        InspectorFocus.resign()
        model.beginEditGesture()
        withAnimation(reduceMotion ? nil : HueInteraction.animation) {
            isDraggingHue = true
            hueFocusProgress = 1
        }
    }

    private func endHueFocus() {
        withAnimation(reduceMotion ? nil : HueInteraction.animation) {
            isDraggingHue = false
            hueFocusProgress = 0
        }
        model.endEditGesture(actionName: WStrings.changeColour)
    }

    private func setHue(_ raw: Double) {
        let hue = CyclicDegrees.nearestEquivalent(of: raw, to: color.hue)
        let previous = color.hue
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            var next = color
            next.hue = hue
            color = next
        }
        DiscreteDragHaptics.tickIfDisplayedIntChanged(from: previous, to: hue)
    }
}

// MARK: - HSB wheel (Hue + S×B)

private struct HSBWheelEditor: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var hsb: HSBColor
    @Binding var hueFocusProgress: CGFloat
    var headroom: Double = 1
    @State private var isDraggingHue = false
    @Environment(EditorModel.self) private var model

    private let ringWidth: CGFloat = 22
    private let gap: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let outerRadius = side / 2
            let restInnerRadius = outerRadius - ringWidth
            let mapSide = (restInnerRadius - gap) * sqrt(2)
            let ringCenter = CGPoint(x: outerRadius, y: outerRadius)
            let diameter = outerRadius * 2
            let current = hsb

            ZStack {
                HSBSBMap(
                    hsb: current,
                    suspendHueRefresh: isDraggingHue || hueFocusProgress > 0.001,
                    headroom: headroom,
                    onChange: { next in
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            let previous = hsb
                            hsb = next
                            DiscreteDragHaptics.tickIfDisplayedIntChanged(
                                from: previous.brightness * 100,
                                to: next.brightness * 100
                            )
                        }
                    }
                )
                .frame(width: mapSide, height: mapSide)
                .opacity(1 - Double(hueFocusProgress))
                .allowsHitTesting(hueFocusProgress < 0.05 && !isDraggingHue)

                HueRing(
                    progress: hueFocusProgress,
                    outerRadius: outerRadius,
                    restInnerRadius: restInnerRadius,
                    source: .hsb(headroom: headroom)
                )

                Color.clear
                    .frame(width: diameter, height: diameter)
                    .contentShape(
                        Annulus(outerRadius: outerRadius, innerRadius: restInnerRadius),
                        eoFill: true
                    )
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .local)
                            .onChanged { drag in
                                let dx = drag.location.x - ringCenter.x
                                let dy = drag.location.y - ringCenter.y
                                let distance = hypot(dx, dy)
                                if !isDraggingHue {
                                    guard distance >= restInnerRadius - 2, distance <= outerRadius + 2 else { return }
                                    InspectorFocus.resign()
                                    model.beginEditGesture()
                                    withAnimation(reduceMotion ? nil : HueInteraction.animation) {
                                        isDraggingHue = true
                                        hueFocusProgress = 1
                                    }
                                }
                                setHSBHue(HueRingGeometry.hue(dx: dx, dy: dy))
                            }
                            .onEnded { _ in
                                guard isDraggingHue else { return }
                                withAnimation(reduceMotion ? nil : HueInteraction.animation) {
                                    isDraggingHue = false
                                    hueFocusProgress = 0
                                }
                                model.endEditGesture(actionName: WStrings.changeColour)
                            }
                    )
                    .accessibilityRepresentation {
                        Stepper(WStrings.hue, value: Binding(get: { hsb.hue }, set: setHSBHue))
                            .accessibilityValue(WStrings.valueDegrees(hsb.hue.formatted(.number.precision(.fractionLength(0)))))
                    }

                ColorPickerThumb(fill: Color(
                    HSBColor(hue: current.hue, saturation: 1, brightness: min(1, headroom)),
                    headroom: headroom
                ))
                .position(
                    HueRingGeometry.point(
                        hue: current.hue,
                        center: ringCenter,
                        radius: outerRadius - ringWidth / 2
                    )
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(WStrings.legacyColourPicker)
    }

    private func setHSBHue(_ raw: Double) {
        var next = hsb
        let previous = next.hue
        next.hue = CyclicDegrees.nearestEquivalent(of: raw, to: previous)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            hsb = next
        }
        DiscreteDragHaptics.tickIfDisplayedIntChanged(from: previous, to: next.hue)
    }
}

private struct HSBSBMap: View {
    var hsb: HSBColor
    @State private var isDragging = false
    @Environment(EditorModel.self) private var model
    var suspendHueRefresh: Bool = false
    var headroom: Double = 1
    var onChange: (HSBColor) -> Void

    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?
    @State private var renderedHue: Double = -1
    @State private var renderedHeadroom: Double = -1
    @State private var lastSize: CGSize = .zero
    @State private var renderGeneration = 0

    private var wantsEDR: Bool { headroom > 1 + 1e-6 }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack(alignment: .topLeading) {
                ColorMapImage(image: image, displayScale: displayScale, allowsHDR: wantsEDR)
                    .frame(width: size.width, height: size.height)

                ColorPickerThumb(fill: Color(hsb, headroom: headroom))
                .position(HSBMapMath.handlePoint(hsb: hsb, in: size, maxBrightness: headroom))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { drag in
                        if !isDragging {
                            guard HSBMapMath.contains(drag.location, in: size) else { return }
                            InspectorFocus.resign()
                            model.beginEditGesture()
                            isDragging = true
                        }
                        onChange(
                            HSBMapMath.color(
                                at: drag.location,
                                current: hsb,
                                in: size,
                                maxBrightness: headroom
                            )
                        )
                    }
                    .onEnded { _ in
                        guard isDragging else { return }
                        isDragging = false
                        model.endEditGesture(actionName: WStrings.changeColour)
                    }
            )
            .onAppear {
                lastSize = size
                refreshIfNeeded(hue: hsb.hue, size: size)
            }
            .onChange(of: hsb.hue) { _, newHue in
                guard !suspendHueRefresh else { return }
                refreshIfNeeded(hue: newHue, size: lastSize)
            }
            .onChange(of: headroom) { _, _ in
                refreshIfNeeded(hue: hsb.hue, size: lastSize, force: true)
            }
            .onChange(of: suspendHueRefresh) { _, suspended in
                if !suspended {
                    refreshIfNeeded(hue: hsb.hue, size: lastSize, force: true)
                }
            }
            .onChange(of: geo.size) { _, newSize in
                lastSize = newSize
                refreshIfNeeded(hue: hsb.hue, size: newSize, force: true)
            }
            .accessibilityHidden(true)
        }
    }

    private func refreshIfNeeded(hue: Double, size: CGSize, force: Bool = false) {
        let quantized = (CyclicDegrees.phase(hue) * 2).rounded() / 2
        let headroomChanged = abs(headroom - renderedHeadroom) > 1e-6
        guard force || headroomChanged || abs(quantized - renderedHue) > 0.01,
              size.width > 1, size.height > 1 else { return }
        renderedHue = quantized
        renderedHeadroom = headroom
        let pixelWidth = Int((size.width * displayScale).rounded())
        let pixelHeight = Int((size.height * displayScale).rounded())
        let mapHeadroom = headroom
        let edr = wantsEDR
        renderGeneration += 1
        let generation = renderGeneration
        Task.detached(priority: .userInitiated) {
            let rendered = HSBSBRenderer.image(
                hue: quantized,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                headroom: mapHeadroom,
                wantsEDR: edr
            )
            await MainActor.run {
                guard generation == renderGeneration else { return }
                image = rendered
            }
        }
    }
}

private enum HSBMapMath {
    static func color(
        at point: CGPoint,
        current: HSBColor,
        in size: CGSize,
        maxBrightness: Double
    ) -> HSBColor {
        guard size.width > 0, size.height > 0 else { return current }
        let x = min(max(0, point.x), size.width)
        let y = min(max(0, point.y), size.height)
        let hi = max(maxBrightness, 1e-6)
        var next = current
        next.saturation = Double(x / size.width)
        next.brightness = min(max(0, (1 - Double(y / size.height)) * hi), hi)
        return next
    }

    static func handlePoint(hsb: HSBColor, in size: CGSize, maxBrightness: Double) -> CGPoint {
        let hi = max(maxBrightness, 1e-6)
        return CGPoint(
            x: CGFloat(min(max(0, hsb.saturation), 1)) * size.width,
            y: CGFloat(1 - min(max(0, hsb.brightness), hi) / hi) * size.height
        )
    }

    static func contains(_ point: CGPoint, in size: CGSize) -> Bool {
        size.width > 0 && size.height > 0
            && (0...size.width).contains(point.x)
            && (0...size.height).contains(point.y)
    }
}

private enum HSBSBRenderer {
    static func image(
        hue: Double,
        pixelWidth: Int,
        pixelHeight: Int,
        headroom: Double,
        wantsEDR: Bool
    ) -> CGImage? {
        let hi = max(headroom, 1e-6)
        if wantsEDR {
            // EDR: 線形成分を extendedLinearDisplayP3 へ（WWDC21/22）
            return HDRBitmap.makeEDRImage(
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight
            ) { column, row, width, height in
                let brightness = height == 1 ? hi : (1 - Double(row) / Double(height - 1)) * hi
                let saturation = width == 1 ? 0.0 : Double(column) / Double(width - 1)
                let encoded = HSBConversion.displayRGB(
                    from: HSBColor(hue: hue, saturation: saturation, brightness: brightness),
                    headroom: hi
                )
                let linear = OKLCHConversion.linearComponents(fromDisplayRGB: encoded)
                return (linear.red, linear.green, linear.blue, 1)
            }
        }
        // SDR: HDR 追加前と同じ 8bit Display P3
        return HDRBitmap.makeSDRImage(
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        ) { column, row, width, height in
            let brightness = height == 1 ? 1.0 : 1 - Double(row) / Double(height - 1)
            let saturation = width == 1 ? 0.0 : Double(column) / Double(width - 1)
            let rgb = HSBConversion.displayRGB(
                from: HSBColor(hue: hue, saturation: saturation, brightness: brightness),
                headroom: 1
            )
            return (rgb.red, rgb.green, rgb.blue, 1)
        }
    }
}

/// 色相環グラデーション。`AngularGradient` の時計回りに載せつつ、見た目は標準ホイール（反時計回り）。
private enum HueRingStyle {
    /// 知覚: 現在の明度・彩度を固定し、色相だけを一周させる。
    static func oklchStops(
        lightness: Double,
        chroma: Double,
        headroom: Double = 1
    ) -> [Gradient.Stop] {
        let count = 72
        let l = max(0, lightness)
        let c = max(0, chroma)
        return (0...count).map { index in
            let t = Double(index) / Double(count)
            let hue = HueRingGeometry.hue(forGradientLocation: t)
            let sample = OKLCHColor(lightness: l, chroma: c, hue: hue, alpha: 1)
            return Gradient.Stop(color: Color(sample, headroom: headroom), location: t)
        }
    }

    /// レガシー色相環（表示 RGB の HSV 色相）。
    static func hsbStops(headroom: Double = 1) -> [Gradient.Stop] {
        let count = 72
        let bri = min(1, max(headroom, 1))
        return (0...count).map { index in
            let t = Double(index) / Double(count)
            let hue = HueRingGeometry.hue(forGradientLocation: t)
            let sample = HSBColor(hue: hue, saturation: 1, brightness: bri)
            return Gradient.Stop(color: Color(sample, headroom: headroom), location: t)
        }
    }
}

private struct Annulus: Shape {
    var outerRadius: CGFloat
    var innerRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(ellipseIn: CGRect(
            x: rect.midX - outerRadius,
            y: rect.midY - outerRadius,
            width: outerRadius * 2,
            height: outerRadius * 2
        ))
        path.addEllipse(in: CGRect(
            x: rect.midX - innerRadius,
            y: rect.midY - innerRadius,
            width: innerRadius * 2,
            height: innerRadius * 2
        ))
        return path
    }
}

// MARK: - L×C map（正方形。ガマット外＝フォールバック範囲は非表示。選択は可）

private struct OKLCHGamutMap: View {
    @Binding var color: OKLCHColor
    @State private var isDragging = false
    @Environment(EditorModel.self) private var model
    /// 色相ドラッグ中はビットマップ再生成を止め、ハンドル追従を優先する。
    var suspendHueRefresh: Bool = false
    var headroom: Double = 1
    var maxLightness: Double = 1
    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?
    @State private var renderedHue: Double = -1
    @State private var renderedHeadroom: Double = -1
    @State private var renderedMaxL: Double = -1
    @State private var lastSize: CGSize = .zero
    @State private var renderGeneration = 0

    private var wantsEDR: Bool { headroom > 1 + 1e-6 }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack(alignment: .topLeading) {
                ColorMapImage(image: image, displayScale: displayScale, allowsHDR: wantsEDR)
                    .frame(width: size.width, height: size.height)

                ColorPickerThumb(fill: Color(color, headroom: headroom))
                .position(
                    GamutMapMath.handlePoint(
                        color: color,
                        in: size,
                        maxLightness: maxLightness
                    )
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { drag in
                        if !isDragging {
                            guard GamutMapMath.contains(drag.location, in: size) else { return }
                            InspectorFocus.resign()
                            model.beginEditGesture()
                            isDragging = true
                        }
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            let previous = color
                            let next = GamutMapMath.color(
                                at: drag.location,
                                current: color,
                                in: size,
                                maxLightness: maxLightness
                            )
                            color = next
                            // 明度 % が 1 変わるごと（表示の整数に合わせる）
                            DiscreteDragHaptics.tickIfDisplayedIntChanged(
                                from: previous.lightness * 100,
                                to: next.lightness * 100
                            )
                        }
                    }
                    .onEnded { _ in
                        guard isDragging else { return }
                        isDragging = false
                        model.endEditGesture(actionName: WStrings.changeColour)
                    }
            )
            .onAppear {
                lastSize = size
                refreshIfNeeded(hue: color.hue, size: size)
            }
            .onChange(of: color.hue) { _, newHue in
                guard !suspendHueRefresh else { return }
                refreshIfNeeded(hue: newHue, size: lastSize)
            }
            .onChange(of: headroom) { _, _ in
                refreshIfNeeded(hue: color.hue, size: lastSize, force: true)
            }
            .onChange(of: maxLightness) { _, _ in
                refreshIfNeeded(hue: color.hue, size: lastSize, force: true)
            }
            .onChange(of: suspendHueRefresh) { _, suspended in
                if !suspended {
                    refreshIfNeeded(hue: color.hue, size: lastSize, force: true)
                }
            }
            .onChange(of: geo.size) { _, newSize in
                lastSize = newSize
                refreshIfNeeded(hue: color.hue, size: newSize, force: true)
            }
            .accessibilityHidden(true)
        }
    }

    private func refreshIfNeeded(hue: Double, size: CGSize, force: Bool = false) {
        let quantized = (CyclicDegrees.phase(hue) * 2).rounded() / 2
        let paramsChanged = abs(headroom - renderedHeadroom) > 1e-6
            || abs(maxLightness - renderedMaxL) > 1e-6
        guard force || paramsChanged || abs(quantized - renderedHue) > 0.01,
              size.width > 1, size.height > 1 else { return }
        renderedHue = quantized
        renderedHeadroom = headroom
        renderedMaxL = maxLightness
        let pixelWidth = Int((size.width * displayScale).rounded())
        let pixelHeight = Int((size.height * displayScale).rounded())
        let mapHeadroom = headroom
        let mapMaxL = maxLightness
        let edr = wantsEDR
        renderGeneration += 1
        let generation = renderGeneration
        // メインスレッドを塞がない（色相ドラッグ後の再生成も含む）
        Task.detached(priority: .userInitiated) {
            let rendered = OKLCHGamutRenderer.image(
                hue: quantized,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                headroom: mapHeadroom,
                maxLightness: mapMaxL,
                wantsEDR: edr
            )
            await MainActor.run {
                guard generation == renderGeneration else { return }
                image = rendered
            }
        }
    }
}

/// 正方形 L×C マップの座標 ↔ OKLCH。ガマット境界への張り付きはしない（指＝つまみ）。
private enum GamutMapMath {
    static func color(
        at point: CGPoint,
        current: OKLCHColor,
        in size: CGSize,
        maxLightness: Double
    ) -> OKLCHColor {
        guard size.width > 0, size.height > 0 else { return current }
        let x = min(max(0, point.x), size.width)
        let y = min(max(0, point.y), size.height)
        var next = current
        next.lightness = lightness(atY: y, height: size.height, maxLightness: maxLightness)
        next.chroma = chroma(atX: x, width: size.width)
        return next
    }

    static func handlePoint(color: OKLCHColor, in size: CGSize, maxLightness: Double) -> CGPoint {
        CGPoint(
            x: x(forChroma: color.chroma, width: size.width),
            y: y(forLightness: color.lightness, height: size.height, maxLightness: maxLightness)
        )
    }

    static func contains(_ point: CGPoint, in size: CGSize) -> Bool {
        size.width > 0 && size.height > 0
            && (0...size.width).contains(point.x)
            && (0...size.height).contains(point.y)
    }

    static func lightness(atY y: CGFloat, height: CGFloat, maxLightness: Double) -> Double {
        let hi = max(maxLightness, 1e-6)
        return min(max(0, (1 - Double(y / height)) * hi), hi)
    }

    static func y(forLightness lightness: Double, height: CGFloat, maxLightness: Double) -> CGFloat {
        let hi = max(maxLightness, 1e-6)
        return CGFloat(1 - min(max(0, lightness), hi) / hi) * height
    }

    static func chroma(atX x: CGFloat, width: CGFloat) -> Double {
        Double(x / width) * OKLCHGamutRenderer.chromaCeiling
    }

    static func x(forChroma chroma: Double, width: CGFloat) -> CGFloat {
        CGFloat(min(max(0, chroma), OKLCHGamutRenderer.chromaCeiling) / OKLCHGamutRenderer.chromaCeiling) * width
    }
}

private enum OKLCHGamutRenderer {
    static let chromaCeiling = OKLCHChroma.ceiling

    /// ガマット内だけ塗る。外（フォールバックになる範囲）は透明。選択座標はそのまま保持可能。
    static func image(
        hue: Double,
        pixelWidth: Int,
        pixelHeight: Int,
        headroom: Double,
        maxLightness: Double,
        wantsEDR: Bool
    ) -> CGImage? {
        let hi = max(headroom, 1e-6)
        let maxL = max(maxLightness, 1e-6)
        if wantsEDR {
            return HDRBitmap.makeEDRImage(
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight
            ) { column, row, width, height in
                let lightness = height == 1 ? maxL : (1 - Double(row) / Double(height - 1)) * maxL
                let chroma = width == 1 ? 0.0 : Double(column) / Double(width - 1) * chromaCeiling
                guard OKLCHConversion.isInGamut(
                    lightness: lightness,
                    chroma: chroma,
                    hue: hue,
                    headroom: hi
                ) else {
                    return (0, 0, 0, 0)
                }
                let linear = OKLCHConversion.unmappedLinearRGB(
                    from: OKLCHColor(lightness: lightness, chroma: chroma, hue: hue, alpha: 1)
                )
                return (linear.red, linear.green, linear.blue, 1)
            }
        }
        return HDRBitmap.makeSDRImage(
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        ) { column, row, width, height in
            let lightness = height == 1 ? 1.0 : 1 - Double(row) / Double(height - 1)
            let chroma = width == 1 ? 0.0 : Double(column) / Double(width - 1) * chromaCeiling
            guard OKLCHConversion.isInGamut(
                lightness: lightness,
                chroma: chroma,
                hue: hue,
                headroom: 1
            ) else {
                return (0, 0, 0, 0)
            }
            let rgb = OKLCHConversion.unmappedDisplayRGB(
                from: OKLCHColor(lightness: lightness, chroma: chroma, hue: hue, alpha: 1)
            )
            return (rgb.red, rgb.green, rgb.blue, 1)
        }
    }
}
