import SwiftUI
import WalavideoCore

extension ColorPattern {
    init(initialColor: OKLCHColor) {
        let gray = 128.0 / 255.0
        self.init(kind: .checkerboard,
                  colors: [initialColor, .white, .black,
                           OKLCHConversion.oklch(fromDisplayRGB: .init(red: gray, green: gray, blue: gray))],
                  size: 100, positionX: 0, positionY: 0, angleDegrees: 0)
    }
}

/// Bindings to one colour part of an object, named by the target its keyframes use. Fill,
/// outline, shadow and colour variables share them.
@MainActor
struct ColorContentBindings {
    let object: Binding<Object>
    let target: AnimatedColorTarget
    let model: EditorModel
    /// The effect whose colour part this is, and the objects presented together with `object`.
    /// A write reaches the part of the effect standing at the same position on each of them.
    var effectID: UUID? = nil
    var targetIDs: [UUID] = []
    var displayedContent: ColorContent? = nil

    /// The colour part on each object it is written to.
    private var parts: [(objectID: UUID, target: AnimatedColorTarget)] {
        guard let effectID else { return [(object.wrappedValue.id, target)] }
        let effects = WalavideoAPI.correspondingEffect(
            of: effectID, in: object.wrappedValue.id, among: targetIDs, in: model.project) ?? [:]
        return effects.map { ($0.key, EffectAnimationKey.colorTarget(target, of: effectID, movedTo: $0.value)) }
    }

    var fields: [WalavideoAPI.Field<ColorContent>] {
        parts.map { WalavideoAPI.color($0.target, in: $0.objectID) }
    }

    /// A Boolean of the colour part on each object, one source each, so that a checkbox shows the
    /// standard mixed state where they differ.
    func boolSources(_ member: (WalavideoAPI.Field<ColorContent>) -> WalavideoAPI.Field<Bool>) -> [Binding<Bool>] {
        fields.map(member).map { field in
            Binding(get: { field.value(in: model.project) ?? false },
                    set: { value in model.edit([field]) { $0 = value } })
        }
    }

    var content: Binding<ColorContent> {
        if let displayedContent { return .constant(displayedContent) }
        let field = WalavideoAPI.color(target, in: object.wrappedValue.id)
        return Binding(
            get: { field.value(in: model.project) ?? .solid(.white) },
            set: { content in model.edit([field]) { $0 = content } }
        )
    }

    var kind: Binding<FillKind> {
        Binding(get: { content.wrappedValue.kind }, set: { kind in
            model.edit(fields) { content in
                var candidate = content
                candidate.kind = kind
                if kind == .pattern {
                    guard editPattern([target.rawValue + ".paint.kind": .text(kind.rawValue)], in: &candidate) else { return }
                }
                content = candidate
            }
        })
    }
    var paintKind: Binding<ColorPaintKind> {
        Binding(get: { content.wrappedValue.paint.kind }, set: { kind in
            model.edit(fields) { content in
                var candidate = content
                if kind == .pattern, candidate.pattern == nil {
                    candidate.pattern = ColorPattern(initialColor: candidate.color)
                }
                guard case let .color(updated)? = WalavideoAPI.compoundEditGroup(for: candidate, target: target)
                    .value(applying: [target.rawValue + ".paint.kind": .text(kind.rawValue)]) else { return }
                content = updated
            }
        })
    }
    var color: Binding<OKLCHColor> { contentBinding(\.color) }
    var gradient: Binding<FillGradientSettings> { contentBinding(\.gradient) }
    var pattern: Binding<ColorPattern?> { contentBinding(\.pattern) }
    /// The file is each object's own, so it is written on the primary only.
    var media: Binding<ColorMedia> {
        Binding(get: { content.wrappedValue.media }, set: { value in
            model.edit([WalavideoAPI.color(target, in: object.wrappedValue.id).member(\.media)]) { $0 = value }
        })
    }

    var materialPreset: Binding<ColorMaterialPreset?> {
        Binding(
            get: { content.wrappedValue.material.preset },
            set: { preset in
                guard let preset, content.wrappedValue.kind == .material else { return }
                model.edit(fields.map { $0.member(\.material.preset) }) { $0 = preset }
            }
        )
    }

    var plasticIsTransparent: Binding<Bool> {
        Binding(
            get: { content.wrappedValue.material.plastic.isTransparent },
            set: { value in
                model.edit(fields.map(\.plasticIsTransparent)) { $0 = value }
            }
        )
    }

    var plasticDiamondCut: Binding<Bool> {
        Binding(get: { content.wrappedValue.material.plastic.diamondCut }, set: { value in
            model.edit(fields.map(\.plasticDiamondCut)) { $0 = value }
        })
    }

    var plasticAdjustsContrast: Binding<Bool> {
        Binding(get: { content.wrappedValue.material.plastic.adjustsContrast }, set: { value in
            model.edit(fields.map(\.plasticAdjustsContrast)) { $0 = value }
        })
    }

    var plasticContentLayer: Binding<Int?> {
        Binding(get: { content.wrappedValue.material.plastic.contentLayer }, set: { value in
            model.edit(fields.map(\.plasticContentLayer)) { $0 = value }
        })
    }

    func materialValue(_ parameter: ColorMaterialParameter) -> Binding<Double> {
        Binding(
            get: { parameter.value(in: content.wrappedValue.material) },
            set: { number in
                guard content.wrappedValue.kind == .material else { return }
                model.edit(fields.map { $0.materialParameter(parameter) }) { $0 = number }
            }
        )
    }

    /// The object's own boundary, before its effects and placement.
    var objectSize: CGSize { objectBounds(for: object.wrappedValue) }

    var colorAnimation: WColorAnimationBinding {
        WColorAnimationBinding(object: object, target: target, model: model)
    }

    var gradientShape: Binding<FillGradientShape> { gradientBinding(\.shape) }
    var gradientCenterX: Binding<Double> { gradientBinding(\.centerX) }
    var gradientCenterY: Binding<Double> { gradientBinding(\.centerY) }
    var gradientAngle: Binding<Double> { gradientBinding(\.angleDegrees) }
    var gradientWidth: Binding<Double> { gradientBinding(\.width) }
    var gradientHeight: Binding<Double> { gradientBinding(\.height) }
    var gradientRepetition: Binding<FillGradientRepeat> { gradientBinding(\.repetition) }
    var gradientColorSpace: Binding<FillGradientColorSpace> { gradientBinding(\.colorSpace) }

    var gradientUnit: Binding<FillGradientUnit> {
        Binding(
            get: { gradient.wrappedValue.unit },
            set: { unit in
                model.beginEditGesture()
                for part in parts {
                    guard let object = WalavideoAPI.object(part.objectID).value(in: model.project) else { continue }
                    model.edit(mutations: [WalavideoAPI.convertGradientUnit(unit, target: part.target,
                        objectID: part.objectID, bounds: objectBounds(for: object))])
                }
                model.endEditGesture(actionName: WStrings.edit)
            }
        )
    }

    var gradientColorCurveKind: Binding<FillGradientColorCurveKind> {
        Binding(
            get: { gradient.wrappedValue.colorCurve.kind },
            set: { kind in
                model.edit(fields.map { $0.member(\.gradient) }) { gradient in
                    if kind == .custom, gradient.colorCurve.customCurve == nil {
                        gradient.colorCurve.customCurve = .linear
                    }
                    gradient.colorCurve.kind = kind
                }
            }
        )
    }

    func gradientStopColor(_ stopID: UUID) -> Binding<OKLCHColor> {
        Binding(
            get: { gradient.wrappedValue.stops.first(where: { $0.id == stopID })?.color ?? .white },
            set: { color in
                var value = gradient.wrappedValue
                guard let index = value.stops.firstIndex(where: { $0.id == stopID }) else { return }
                value.stops[index].color = color
                gradient.wrappedValue = value
            }
        )
    }

    func gradientStopPosition(_ stopID: UUID) -> Binding<Double> {
        let field = WalavideoAPI.gradientStopPosition(stopID, of: target, in: object.wrappedValue.id)
        return Binding(
            get: { field.value(in: model.project) ?? 0 },
            set: { position in model.edit([field]) { $0 = position } }
        )
    }

    func gradientStopAnimation(_ stopID: UUID) -> WColorAnimationBinding {
        WColorAnimationBinding(object: object, target: target.gradientStopColor(stopID), model: model)
    }

    func numericRow(title: String, value: Binding<Double>, suffix: String, key: String,
                    requiresPositive: Bool = false) -> some View {
        let owner = GraphPort(owner: object.wrappedValue.id, key: target.rawValue)
        let connectedOwner = model.graphSource(of: owner) == nil ? nil : owner
        return WNumericRow(title: title, value: value, suffix: suffix, animatable: true,
                           animation: numericAnimation(key: key, fallback: value), requiresPositive: requiresPositive,
                           graphField: connectedOwner)
    }

    func numericAnimation(key: String, fallback: Binding<Double>) -> WObjectAnimationBinding {
        WObjectAnimationBinding(objectID: object.wrappedValue.id, propertyKey: key, fallback: fallback,
                              displayValue: { $0 }, storageValue: { $0 })
    }

    @discardableResult
    private func editPattern(_ values: [String: WalavideoAPI.EditFieldValue], in content: inout ColorContent) -> Bool {
        var candidate = content
        if candidate.pattern == nil { candidate.pattern = ColorPattern(initialColor: candidate.color) }
        guard case let .color(updated)? = WalavideoAPI.compoundEditGroup(for: candidate, target: target)
            .value(applying: values) else { return false }
        content = updated
        return true
    }

    func patternNumber(_ keyPath: WritableKeyPath<ColorPattern, Double>, key: String,
                       fallback: Double) -> Binding<Double> {
        Binding(
            get: { pattern.wrappedValue?[keyPath: keyPath] ?? fallback },
            set: { value in
                model.edit(fields) { content in
                    editPattern([key: .number(value)], in: &content)
                }
            }
        )
    }

    func patternKind(fallback: ColorPatternKind) -> Binding<ColorPatternKind> {
        Binding(
            get: { pattern.wrappedValue?.kind ?? fallback },
            set: { kind in
                model.edit(fields) { content in
                    let pattern = content.pattern ?? ColorPattern(initialColor: content.color)
                    var values: [String: WalavideoAPI.EditFieldValue] = [target.rawValue + ".pattern.kind": .text(kind.rawValue)]
                    if pattern.colors.count < kind.colorCount {
                        let defaults = ColorPattern(initialColor: content.color).colors
                        for index in pattern.colors.count..<kind.colorCount {
                            let color = defaults[index]
                            let colorTarget = target.patternColor(index)
                            let keys = AnimatedColorModel.oklch.propertyKeys(for: colorTarget) + [colorTarget.alphaPropertyKey]
                            for (key, value) in zip(keys, [color.lightness, color.chroma, color.hue, color.alpha]) {
                                values[key] = .number(value)
                            }
                        }
                    }
                    editPattern(values, in: &content)
                }
            }
        )
    }

    func patternSize(fallback: Double) -> Binding<Double> {
        patternNumber(\.size, key: target.patternSize, fallback: fallback)
    }

    func patternColor(_ index: Int, fallback: OKLCHColor) -> Binding<OKLCHColor> {
        Binding(
            get: {
                guard let colors = pattern.wrappedValue?.colors, colors.indices.contains(index) else { return fallback }
                return colors[index]
            },
            set: { value in
                model.edit(fields) { content in
                    let pattern = content.pattern ?? ColorPattern(initialColor: content.color)
                    var values: [String: WalavideoAPI.EditFieldValue] = [:]
                    if pattern.colors.count <= index {
                        let defaults = ColorPattern(initialColor: content.color).colors
                        for missing in pattern.colors.count...index {
                            let color = defaults[missing]
                            let colorTarget = target.patternColor(missing)
                            let keys = AnimatedColorModel.oklch.propertyKeys(for: colorTarget) + [colorTarget.alphaPropertyKey]
                            for (key, value) in zip(keys, [color.lightness, color.chroma, color.hue, color.alpha]) {
                                values[key] = .number(value)
                            }
                        }
                    }
                    let colorTarget = target.patternColor(index)
                    let keys = AnimatedColorModel.oklch.propertyKeys(for: colorTarget) + [colorTarget.alphaPropertyKey]
                    for (key, component) in zip(keys, [value.lightness, value.chroma, value.hue, value.alpha]) {
                        values[key] = .number(component)
                    }
                    editPattern(values, in: &content)
                }
            }
        )
    }

    private func contentBinding<Value>(_ keyPath: WritableKeyPath<ColorContent, Value>) -> Binding<Value> {
        Binding(
            get: { content.wrappedValue[keyPath: keyPath] },
            set: { newValue in model.edit(fields.map { $0.member(keyPath) }) { $0 = newValue } }
        )
    }

    private func gradientBinding<Value>(_ keyPath: WritableKeyPath<FillGradientSettings, Value>) -> Binding<Value> {
        Binding(
            get: { gradient.wrappedValue[keyPath: keyPath] },
            set: { newValue in
                model.edit(fields.map { $0.member(\.gradient) }) { $0[keyPath: keyPath] = newValue }
            }
        )
    }

    private func objectBounds(for object: Object) -> CGSize {
        let projectSize = model.editingSpace.pixelSize
        return ObjectPlacement.objectDrawSize(
            for: object,
            projectSize: projectSize,
            mediaPixelSize: { model.pixelSize(for: $0) },
            spacePixelSize: { model.project.spaces[model.project.spaceIndex($0)].pixelSize },
            textLayoutSize: { TextLayoutEngine.layout($0).size }
        )
    }
}

/// The one colour part every effect that paints shares: its kind and everything that kind uses.
/// The part is one field: its kind row carries the part's connection point, and a link replaces
/// the whole part. `title` names the part where its value is shown linked.
struct ColorContentProperties: View {
    let bindings: ColorContentBindings
    var title = WStrings.colour
    /// False where the part is shown as a value that is not an object's own, such as a link's value.
    var isField = true
    @Environment(\.openWindow) private var openWindow

    private var gradient: FillGradientSettings { bindings.gradient.wrappedValue }
    private var unitSuffix: String { gradient.unit == .percentage ? "%" : "px" }
    private var field: GraphPort? {
        isField ? GraphPort(owner: bindings.object.wrappedValue.id, key: bindings.target.rawValue) : nil
    }

    @Environment(\.walavideoInsightEditing) private var insightEditing

    var body: some View {
        if let field, let source = bindings.model.graphSource(of: field) {
            // The link's value stands where the part's rows were, with the part's connection point.
            WalavideoLinkedField(title: title, field: field, source: source)
                .modifier(WalavideoFieldPorts(field: field, name: WStrings.typeLabel))
        } else {
            rows
        }
    }

    private var rows: some View {
        WalavideoNumericGroup {
            WalavideoInspectorRow(WStrings.typeLabel, field: field) {
                Picker(WStrings.typeLabel, selection: bindings.kind) {
                    ForEach(FillKind.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
            }
            if bindings.kind.wrappedValue == .material {
                WalavideoInspectorGroup(WStrings.material) {
                    WalavideoColorMaterialPresetPicker(selection: bindings.materialPreset)
                    if bindings.content.wrappedValue.material.preset.isFluent {
                        FluentMaterialProperties(bindings: bindings)
                    }
                    if bindings.content.wrappedValue.material.preset == .plastic {
                        WalavideoInspectorToggle(WStrings.clearPlastic, sources: bindings.boolSources { $0.plasticIsTransparent })
                        if bindings.plasticIsTransparent.wrappedValue {
                            WalavideoInspectorToggle(WStrings.materialAdjustContrast, sources: bindings.boolSources { $0.plasticAdjustsContrast })
                            if bindings.plasticAdjustsContrast.wrappedValue {
                                WalavideoInspectorRow(WStrings.materialContentLayer) {
                                    Picker(WStrings.materialContentLayer, selection: bindings.plasticContentLayer) {
                                        Text(verbatim: "").tag(Int?.none)
                                        ForEach(Array(bindings.model.editingTimeline.layers.enumerated()), id: \.offset) { index, layer in
                                            if !layer.objects.contains(where: { $0.id == bindings.object.wrappedValue.id }) {
                                                Text((index + 1).formatted()).tag(Optional(index + 1))
                                            }
                                        }
                                    }
                                    .labelsHidden()
                                }
                            }
                        }
                        WalavideoInspectorToggle(WStrings.materialDiamondCut, sources: bindings.boolSources { $0.plasticDiamondCut })
                    }
                    ForEach(bindings.content.wrappedValue.material.preset.parameters) { parameter in
                        if parameter == .bevelXPositive {
                            WalavideoBevelPopover(bindings: bindings)
                        } else if ![.bevelXNegative, .bevelYPositive, .bevelYNegative].contains(parameter) {
                            WalavideoColorMaterialNumericProperty(bindings: bindings, parameter: parameter)
                        }
                    }
                }
                WalavideoInspectorGroup(WStrings.colour) {
                    WalavideoInspectorRow(WStrings.typeLabel) {
                        Picker(WStrings.typeLabel, selection: bindings.paintKind) {
                            ForEach(ColorPaintKind.allCases, id: \.self) { Text($0.displayName).tag($0) }
                        }
                        .labelsHidden()
                    }
                    paintRows
                }
            } else {
                paintRows
            }
        }
    }

    @ViewBuilder
    private var paintRows: some View {
        switch bindings.paintKind.wrappedValue {
        case .solid:
            WOKLCHColorField(title: WStrings.colour, color: bindings.color, animation: bindings.colorAnimation)
            WColorChannelRow(title: WStrings.opacity, color: bindings.color, axis: .alpha,
                             animation: bindings.colorAnimation.alpha)
        case .gradient:
            gradientRows
        case .pattern:
            patternRows
        case .media:
            mediaRows
        }
    }

    @ViewBuilder
    private var patternRows: some View {
        if let pattern = bindings.pattern.wrappedValue {
            let target = bindings.target
            WEnumPicker(title: WStrings.colorPattern,
                        selection: bindings.patternKind(fallback: pattern.kind))
            ForEach(0..<min(pattern.kind.colorCount, pattern.colors.count), id: \.self) { index in
                let animation = WColorAnimationBinding(object: bindings.object,
                    target: target.patternColor(index), model: bindings.model)
                WOKLCHColorField(title: WStrings.colorPatternColor((index + 1).formatted()),
                                 color: bindings.patternColor(index, fallback: pattern.colors[index]),
                                 animation: animation)
            }
            bindings.numericRow(title: WStrings.colorPatternSize,
                                value: bindings.patternSize(fallback: pattern.size),
                                suffix: "px", key: target.patternSize, requiresPositive: true)
            bindings.numericRow(title: WStrings.colorPatternPositionX,
                                value: bindings.patternNumber(\.positionX, key: target.patternPositionX, fallback: pattern.positionX),
                                suffix: "px", key: target.patternPositionX)
            bindings.numericRow(title: WStrings.colorPatternPositionY,
                                value: bindings.patternNumber(\.positionY, key: target.patternPositionY, fallback: pattern.positionY),
                                suffix: "px", key: target.patternPositionY)
            bindings.numericRow(title: WStrings.angle,
                                value: bindings.patternNumber(\.angleDegrees, key: target.patternAngle, fallback: pattern.angleDegrees),
                                suffix: "°", key: target.patternAngle)
        }
    }

    /// The image or video, its crop, and for a video how it runs over the object's time.
    @ViewBuilder
    private var mediaRows: some View {
        let media = bindings.media
        WMediaFileField(title: WStrings.file, objectID: bindings.object.wrappedValue.id, media: media.wrappedValue.media,
                        model: bindings.model, allowedContentTypes: [.image, .movie],
                        field: isField ? GraphPort(owner: bindings.object.wrappedValue.id, key: bindings.target.mediaKey) : nil,
                        onSelect: { url in
            do { media.wrappedValue.media = try bindings.model.registerMedia(url: url) }
            catch { bindings.model.presentError(error) }
        })
        Button(WStrings.trimming) {
            let target = MediaCropTarget(objectID: bindings.object.wrappedValue.id, target: bindings.target.rawValue)
            if insightEditing { bindings.model.insight.showPreviewControls(.crop(target), in: bindings.model) }
            else { bindings.model.mediaCropTarget = target }
        }
        .disabled(media.wrappedValue.media == nil || !isField)
        .frame(maxWidth: .infinity, alignment: .trailing)
        if media.wrappedValue.media?.kind == .video {
            WEnumPicker(title: WStrings.timelineRepetition, selection: media.repetition)
            WNumericRow(title: WStrings.playbackSpeed, value: media.speedPercent, suffix: "%")
        }
    }

    @ViewBuilder
    private var gradientRows: some View {
        let target = bindings.target
        WEnumPicker(title: WStrings.gradientShape, selection: bindings.gradientShape)
        bindings.numericRow(title: WStrings.centreX, value: bindings.gradientCenterX, suffix: unitSuffix,
                            key: target.gradientCenterX)
        bindings.numericRow(title: WStrings.centreY, value: bindings.gradientCenterY, suffix: unitSuffix,
                            key: target.gradientCenterY)
        bindings.numericRow(title: WStrings.angle, value: bindings.gradientAngle, suffix: "°", key: target.gradientAngle)
        if gradient.shape != .conic {
            bindings.numericRow(title: WStrings.width, value: bindings.gradientWidth, suffix: unitSuffix,
                                key: target.gradientWidth)
        }
        if gradient.shape == .diamond {
            bindings.numericRow(title: WStrings.height, value: bindings.gradientHeight, suffix: unitSuffix,
                                key: target.gradientHeight)
        }
        WEnumPicker(title: WStrings.unit, selection: bindings.gradientUnit)
        Button(WStrings.stops) {
            openWindow(id: WalavideoWindowID.gradientStops,
                       value: GradientStopsEditorTarget(documentID: bindings.model.documentID,
                                                objectID: bindings.object.wrappedValue.id, target: target.rawValue))
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        WEnumPicker(title: WStrings.repeatLabel, selection: bindings.gradientRepetition)
        WEnumPicker(title: WStrings.colourInterpolation, selection: bindings.gradientColorSpace)
        WalavideoInspectorRow(WStrings.colourCurve) {
            Picker(WStrings.colourCurve, selection: bindings.gradientColorCurveKind) {
                ForEach(FillGradientColorCurveKind.allCases, id: \.self) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            .labelsHidden()
        }
        .onChange(of: bindings.gradientColorCurveKind.wrappedValue) { _, kind in
            guard kind == .custom else { return }
            openWindow(id: WalavideoWindowID.propertyCurve,
                       value: PropertyCurveEditorTarget(documentID: bindings.model.documentID,
                                                     objectID: bindings.object.wrappedValue.id, source: .gradient(target.rawValue)))
        }
    }
}

struct WalavideoColorMaterialPresetPicker: View {
    @Binding var selection: ColorMaterialPreset?
    @Environment(\.defaultMinListRowHeight) private var defaultMinListRowHeight

    var body: some View {
        Table(ColorMaterialPreset.allCases, selection: $selection) {
            TableColumn(WStrings.material) { Text($0.displayName) }
        }
        .tableColumnHeaders(.hidden)
        .frame(height: max(1, defaultMinListRowHeight) * CGFloat(ColorMaterialPreset.allCases.count))
    }
}

/// One material field, also usable on its own by Walavi Insight.
struct WalavideoColorMaterialNumericProperty: View {
    let bindings: ColorContentBindings
    let parameter: ColorMaterialParameter

    var body: some View {
        WNumericRow(title: parameter.displayName, value: bindings.materialValue(parameter),
                    suffix: parameter.suffix, animatable: true,
                    animation: bindings.numericAnimation(key: parameter.animationKey(for: bindings.target),
                                                         fallback: bindings.materialValue(parameter)),
                    sliderRange: parameter.range)
    }
}

private struct WalavideoBevelPopover: View {
    let bindings: ColorContentBindings
    @State private var isPresented = false
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    @Environment(\.walavideoShowsAllKeyframes) private var showsAllKeyframes
    @Environment(\.walavideoLinkDiagramFields) private var diagramFields
    @Environment(\.walavideoLinkDiagramBoard) private var diagramBoard
    @Environment(\.walavideoLinkDiagramTitle) private var diagramTitle
    @Environment(\.walavideoDraggedLink) private var draggedLink
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(WStrings.materialBevel) { isPresented.toggle() }
            .background {
                WalavideoDetachablePopover(isPresented: $isPresented) {
                    WalavideoNumericGroup {
                        ForEach([ColorMaterialParameter.bevelXPositive, .bevelXNegative,
                                 .bevelYPositive, .bevelYNegative]) { parameter in
                            WalavideoColorMaterialNumericProperty(bindings: bindings, parameter: parameter)
                        }
                    }
                    .padding()
                    .frame(minWidth: 300)
                    .environment(bindings.model)
                    .environment(\.walavideoPropertyTargetIDs, targetIDs)
                    .environment(\.walavideoShowsAllKeyframes, showsAllKeyframes)
                    .environment(\.walavideoLinkDiagramFields, diagramFields)
                    .environment(\.walavideoLinkDiagramBoard, diagramBoard)
                    .environment(\.walavideoLinkDiagramTitle, diagramTitle)
                    .environment(\.walavideoDraggedLink, draggedLink)
                    .environment(\.walavideoPopoverOpenWindow, openWindow)
                }
            }
    }
}

/// Each field addresses the same color part used by Insight and the ordered effect evaluator.
struct FluentMaterialProperties: View {
    let bindings: ColorContentBindings
    private func binding<Value>(_ path: WritableKeyPath<FluentMaterialSettings, Value>) -> Binding<Value> {
        Binding(get: { bindings.content.wrappedValue.material.fluent[keyPath: path] },
                set: { value in
                    bindings.model.edit(bindings.fields.map { $0.fluentMaterial.member(path) }) { $0 = value }
                })
    }
    /// A Boolean view of a member on the material of each object, one source each.
    private func sources<Value>(_ path: WritableKeyPath<FluentMaterialSettings, Value>,
                                isOn: @escaping (Value) -> Bool, value: @escaping (Bool) -> Value) -> [Binding<Bool>] {
        bindings.fields.map { field in
            let member = field.fluentMaterial.member(path)
            return Binding(get: { member.value(in: bindings.model.project).map(isOn) ?? false },
                           set: { newValue in bindings.model.edit([member]) { $0 = value(newValue) } })
        }
    }
    var body: some View {
        if bindings.content.wrappedValue.material.preset == .mica {
            WalavideoInspectorToggle(WStrings.materialEmphasizesTint,
                                     sources: sources(\.emphasizesTint, isOn: { $0 }, value: { $0 }))
        }
        WalavideoInspectorToggle(WStrings.materialDarkTheme,
                                 sources: sources(\.appearance, isOn: { $0 == .dark }, value: { $0 ? .dark : .light }))
        EffectImageSourceField(source: binding(\.source), title: WStrings.materialBackdropAppearance,
            noneTitle: WStrings.materialBackdrop, imageTitle: WStrings.materialImageVideo,
            layerTitle: WStrings.materialBackdropLayer, includesBackground: true,
            allowedContentTypes: [.image, .movie], objectID: bindings.object.wrappedValue.id, model: bindings.model)
    }
}
