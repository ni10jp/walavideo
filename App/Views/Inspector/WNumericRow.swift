import AppKit
import SwiftUI
import WalavideoCore

enum TextRangeAnimationResolver {
    static func propertyKeys(
        in object: Object,
        range proposedRange: TextUTF16Range,
        suffix: String
    ) -> [String] {
        guard let text = object.text else { return [] }
        let range = proposedRange.length == 0
            ? text.fullRange
            : text.normalizedSelection(proposedRange)
        guard range.length > 0 else { return [] }
        return text.spans
            .filter { $0.range.intersects(range) }
            .map { TextAnimationKey.prefix($0.id) + suffix }
    }
}

struct WObjectAnimationBinding {
    let objectID: UUID
    let propertyKey: String
    /// 保存単位の静的値。
    let fallback: Binding<Double>
    let displayValue: (Double) -> Double
    let storageValue: (Double) -> Double
    /// テキスト範囲編集では、ウィンドウを開いた時点の適用先を固定する。
    /// span IDは範囲分割時に変わるため、文字範囲とキーのsuffixから
    /// 各オブジェクトの現在のspan IDへ解決する。
    let targetObjectIDs: [UUID]?
    let textRange: TextUTF16Range?
    let textPropertySuffix: String?
    /// For a colour component's track, the colour field the component belongs to.
    var colorField: AnimatedColorTarget? = nil

    init(
        objectID: UUID,
        property: AnimatedProperty,
        fallback: Binding<Double>
    ) {
        self.objectID = objectID
        propertyKey = property.rawValue
        self.fallback = fallback
        displayValue = { $0 }
        storageValue = { $0 }
        targetObjectIDs = nil
        textRange = nil
        textPropertySuffix = nil
    }

    init(
        objectID: UUID,
        propertyKey: String,
        fallback: Binding<Double>,
        displayValue: @escaping (Double) -> Double,
        storageValue: @escaping (Double) -> Double,
        targetObjectIDs: [UUID]? = nil,
        textRange: TextUTF16Range? = nil,
        textPropertySuffix: String? = nil
    ) {
        self.objectID = objectID
        self.propertyKey = propertyKey
        self.fallback = fallback
        self.displayValue = displayValue
        self.storageValue = storageValue
        self.targetObjectIDs = targetObjectIDs
        self.textRange = textRange
        self.textPropertySuffix = textPropertySuffix
    }
}

@MainActor
extension WObjectAnimationBinding {
    private func targets(in model: EditorModel, presentedIDs: [UUID]?) -> [Object] {
        (targetObjectIDs ?? presentedIDs ?? [objectID]).compactMap { WalavideoAPI.object($0).value(in: model.project) }
    }

    struct AnimationTargetContext {
        let object: Object
        let absoluteStartFrame: Int
        let propertyKey: String
        let fallback: Double
    }

    /// 更新クロージャに入る前に、project から読む必要がある値を全て固定する。
    /// `model.edit` の inout 更新中に project を再読込すと Swift の排他アクセス違反になる。
    fileprivate func contexts(in model: EditorModel, presentedIDs: [UUID]?) -> [AnimationTargetContext] {
        let selected = targets(in: model, presentedIDs: presentedIDs)
        let resolved = selected.flatMap { object -> [AnimationTargetContext] in
            if let proposedRange = textRange,
               let suffix = textPropertySuffix,
               object.text != nil {
                return TextRangeAnimationResolver.propertyKeys(
                    in: object,
                    range: proposedRange,
                    suffix: suffix
                ).map { propertyKey in
                        return AnimationTargetContext(
                            object: object,
                            absoluteStartFrame: object.startFrame,
                            propertyKey: propertyKey,
                            fallback: object.animationFallbackValues[propertyKey] ?? fallback.wrappedValue
                        )
                }
            }
            guard let propertyKey = resolvedPropertyKey(for: object, in: model) else { return [] }
            return [AnimationTargetContext(
                object: object,
                absoluteStartFrame: object.startFrame,
                propertyKey: propertyKey,
                fallback: object.animationFallbackValues[propertyKey] ?? fallback.wrappedValue
            )]
        }
        if textRange == nil, EffectAnimationKey.effectID(in: propertyKey) != nil, resolved.count != selected.count {
            return []
        }
        return resolved
    }

    /// Resolve the row once. A colour component follows its colour's link but has no connection point.
    func rowTargets(in model: EditorModel, presentedIDs: [UUID]?) ->
        (primary: AnimationTargetContext?, link: GraphPort?, port: GraphPort?) {
        let contexts = contexts(in: model, presentedIDs: presentedIDs)
        let primary = contexts.first { $0.object.id == objectID } ?? contexts.first
        let link = contexts.count == 1 ? primary.map { GraphPort(owner: $0.object.id, key: colorField?.rawValue ?? $0.propertyKey) } : nil
        return (primary, link, colorField == nil ? link : nil)
    }

    fileprivate func primaryContext(in model: EditorModel, presentedIDs: [UUID]?) -> AnimationTargetContext? {
        let contexts = contexts(in: model, presentedIDs: presentedIDs)
        return contexts.first(where: { $0.object.id == objectID }) ?? contexts.first
    }

    /// テキスト範囲の動的キーは span ID がオブジェクトごとに異なるため、本文一致時は
    /// primary span の文字区間から各対象オブジェクトのローカル span ID へ対応付ける。
    private func resolvedPropertyKey(for object: Object, in model: EditorModel) -> String? {
        // An effect's item is the same item of the effect standing at its position on the other object.
        if EffectAnimationKey.effectID(in: propertyKey) != nil, object.id != objectID {
            return WalavideoAPI.correspondingEffectFieldKey(propertyKey, in: objectID,
                                                           on: object.id, in: model.project)
        }
        guard propertyKey.hasPrefix("text.span."),
              object.id != objectID else { return propertyKey }
        guard let primary = WalavideoAPI.object(objectID).value(in: model.project),
              let primaryText = primary.text,
              let targetText = object.text,
              primaryText.content == targetText.content else { return nil }
        for source in primaryText.spans {
            let prefix = TextAnimationKey.prefix(source.id)
            guard propertyKey.hasPrefix(prefix) else { continue }
            let suffix = propertyKey.dropFirst(prefix.count)
            guard let target = targetText.spans.first(where: { $0.range == source.range })
                ?? targetText.spans.first(where: { $0.range.intersects(source.range) })
            else { return nil }
            return TextAnimationKey.prefix(target.id) + suffix
        }
        return nil
    }

    fileprivate func absoluteFrame(primaryLocalFrame: Int, in model: EditorModel) -> Int? {
        guard let start = model.absoluteStartFrame(of: objectID) else { return nil }
        return start + primaryLocalFrame
    }

    /// Resolve multi-object correspondence once. Retained AppKit editors keep these UUID targets.
    func keyframeValue(keyframeID: UUID, in model: EditorModel, presentedIDs: [UUID]?) -> Binding<Double> {
        struct Target {
            let objectID: UUID
            let propertyKey: String
            let keyframeID: UUID
            let fallback: Double
        }
        let contexts = contexts(in: model, presentedIDs: presentedIDs)
        let primary = contexts.first { $0.object.id == objectID } ?? contexts.first
        let primaryPoint = primary?.object.animationTimeline?.keyframes.first { $0.id == keyframeID }
        let absolute = primaryPoint.map { (primary?.absoluteStartFrame ?? 0) + $0.frame }
        let targets = contexts.compactMap { context -> Target? in
            guard let absolute,
                  let point = context.object.animationTimeline?.keyframes.first(where: {
                      context.absoluteStartFrame + $0.frame == absolute
                  }),
                  context.object.animationTimeline?.properties[context.propertyKey]?.storedValue(for: point.id) != nil
            else { return nil }
            return Target(objectID: context.object.id, propertyKey: context.propertyKey,
                keyframeID: point.id, fallback: context.fallback)
        }
        let owner = targets.first { $0.objectID == objectID } ?? targets.first
        return Binding(get: {
            guard let owner, let object = WalavideoAPI.object(owner.objectID).value(in: model.project),
                  let timeline = object.animationTimeline,
                  let point = timeline.keyframes.first(where: { $0.id == owner.keyframeID }) else {
                return displayValue(owner?.fallback ?? fallback.wrappedValue)
            }
            return displayValue(timeline.value(for: owner.propertyKey,
                at: Double(point.frame), fallback: owner.fallback))
        }, set: { value in
            let stored = storageValue(value)
            model.edit(targets.map {
                WalavideoAPI.Assignment(WalavideoAPI.keyframeValue($0.keyframeID, propertyKey: $0.propertyKey, in: $0.objectID), value: stored)
            })
        })
    }

    /// A two-point presentation can remove its source by selecting an existing neighbor.
    func selectReference(from point: ObjectKeyframe, to destination: ObjectKeyframe,
                         removingSourceIfUsed: Bool, in model: EditorModel,
                         presentedIDs: [UUID]?, actionName: String) {
        guard point.id != destination.id,
              let sourceFrame = absoluteFrame(primaryLocalFrame: point.frame, in: model),
              let destinationFrame = absoluteFrame(primaryLocalFrame: destination.frame, in: model) else { return }
        let mutations = contexts(in: model, presentedIDs: presentedIDs).map { target in
            WalavideoAPI.changeAnimation(.replaceReference(
                fromLocalFrame: sourceFrame - target.absoluteStartFrame,
                toLocalFrame: destinationFrame - target.absoluteStartFrame,
                removesSourceIfUsed: removingSourceIfUsed), key: target.propertyKey, in: target.object.id)
        }
        model.edit(mutations: mutations, actionName: actionName)
    }
}

extension EnvironmentValues {
    @Entry var walavideoAllowsNarrowNumberField = false
    /// A popover hosted by AppKit cannot inherit `openWindow`, which is read-only; its presenter passes it here.
    @Entry var walavideoPopoverOpenWindow: OpenWindowAction? = nil
}

enum WalavideoNumericLayout {
    @MainActor static let curveButtonWidth: CGFloat = {
        let object = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        object.image = NSImage(systemSymbolName: "line.diagonal", accessibilityDescription: nil)
        let cell = NSPopUpButtonCell(textCell: "", pullsDown: true)
        cell.imagePosition = .imageOnly
        cell.usesItemFromMenu = false
        cell.arrowPosition = .noArrow
        cell.isBordered = true
        cell.controlSize = .small
        cell.menuItem = object
        return cell.cellSize.width
    }()

    /// A number field's width: the standard bezeled field sized to the digits it is expected to hold
    /// (HIG Text fields: size a field to its expected input), the same for every row.
    @MainActor static let fieldWidth: CGFloat = {
        let field = NSTextField(string: "-00,000.00 px")
        field.bezelStyle = .roundedBezel
        return field.cell?.cellSize.width ?? 0
    }()

    /// The inset of a group's rows from the group's edges. A disclosure group clips its content to its
    /// bounds, and the standard slider thumb's shadow reaches 2.5 pt beyond the control's frame at each
    /// end of the track (measured; AppKit reports no alignment insets for it). The rows are indented
    /// together, so labels, fields and sliders stay aligned and read as subordinate to the group's title.
    static let groupContentInset: CGFloat = 3

    /// AppKit keeps the control's corner radius when the row height stretches it;
    /// a button-border shape would instead scale with the height.
    @MainActor static let animationCornerRadius: CGFloat = {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.controlSize = .small
        return button.effectiveCornerRadii?.topLeft ?? 0
    }()
}

struct WalavideoNumberFieldWidth: ViewModifier {
    @Environment(\.walavideoAllowsNarrowNumberField) private var allowsNarrowNumberField

    func body(content: Content) -> some View {
        let width = WalavideoNumericLayout.fieldWidth
        content.frame(minWidth: allowsNarrowNumberField ? 0 : width, idealWidth: width, maxWidth: width)
    }
}

/// Related numeric rows retain the inspector width, including inside disclosures.
struct WalavideoNumericGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The native slider keeps its range stable for one editing gesture.
struct WalavideoNumericSlider: View {
    let title: String
    @Binding var value: Double
    let initialRange: ClosedRange<Double>
    var tracksValue = false
    var isLogarithmic = false
    let onEditingChanged: (Bool) -> Void
    @State private var editingRange: ClosedRange<Double>?

    nonisolated static func expandedRange(
        _ initialRange: ClosedRange<Double>, value: Double
    ) -> ClosedRange<Double> {
        let doubled = value * 2
        // A finite input can overflow when doubled; Slider still needs finite bounds.
        let endpoint = doubled.isFinite ? doubled : value
        return min(initialRange.lowerBound, endpoint)...max(initialRange.upperBound, endpoint)
    }

    var body: some View {
        let range = editingRange ?? (tracksValue
            ? Self.expandedRange(initialRange, value: value) : initialRange)
        let position = isLogarithmic ? log2(range.lowerBound)...log2(range.upperBound) : range
        Slider(value: Binding(
            get: {
                let clamped = min(max(value, range.lowerBound), range.upperBound)
                return isLogarithmic ? log2(clamped) : clamped
            },
            set: { value = isLogarithmic ? exp2($0) : $0 }
        ), in: position) {
            Text(title)
        } onEditingChanged: { editing in
            editingRange = editing ? range : nil
            onEditingChanged(editing)
        }
        .labelsHidden()
    }
}

/// Adapts Apple's pull-down control and menu without replacing their drawing or tracking.
/// The glass design embeds the borderless control in AppKit's own interactive glass,
/// so the glass responds to the control's menu tracking instead of a SwiftUI overlay.
private struct WalavideoCurveSelectionButton<Content: View>: NSViewRepresentable {
    let image: NSImage?
    let label: String
    let displayedName: String?
    let height: CGFloat?
    let usesGlassMaterial: Bool
    @ViewBuilder let content: Content

    @MainActor
    final class Coordinator: NSObject {
        var content: Content
        let button = WalavideoGlassPopUpButton(frame: .zero, pullsDown: true)
        let displayItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")

        init(content: Content) {
            self.content = content
            super.init()
        }

        @objc func prepareMenu(_ notification: Notification) {
            guard let button = notification.object as? NSPopUpButton else { return }
            // Do not assign NSHostingMenu.rootView: it aborts on the reported OS.
            button.menu = NSHostingMenu(rootView: content)
            (button.cell as? NSPopUpButtonCell)?.menuItem = displayItem
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(content: content) }

    func makeNSView(context: Context) -> NSView {
        let button = context.coordinator.button
        button.title = ""
        button.controlSize = .small
        button.usesItemFromMenu = false
        button.menu = NSMenu()
        NotificationCenter.default.addObserver(context.coordinator,
            selector: #selector(Coordinator.prepareMenu(_:)),
            name: NSPopUpButton.willPopUpNotification, object: button)
        guard usesGlassMaterial else { return button }
        button.isBordered = false
        let glass = NSGlassEffectView()
        glass.cornerRadius = WalavideoNumericLayout.animationCornerRadius
        glass.effectIsInteractive = true
        glass.contentView = button
        return glass
    }

    func updateNSView(_ view: NSView, context: Context) {
        let button = context.coordinator.button
        context.coordinator.content = content
        button.imagePosition = displayedName == nil ? .imageOnly : .noImage
        context.coordinator.displayItem.title = displayedName ?? ""
        context.coordinator.displayItem.image = image
        if let cell = button.cell as? NSPopUpButtonCell {
            cell.menuItem = context.coordinator.displayItem
            cell.arrowPosition = .noArrow
        }
        button.setAccessibilityLabel(label)
        if let displayedName { button.setAccessibilityValue(displayedName) }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator,
            name: NSPopUpButton.willPopUpNotification, object: coordinator.button)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView,
                     context: Context) -> CGSize? {
        if let height { return CGSize(width: WalavideoNumericLayout.curveButtonWidth, height: height) }
        guard let size = context.coordinator.button.cell?.cellSize else { return nil }
        return CGSize(width: min(size.width, proposal.width ?? size.width), height: size.height)
    }
}

/// A borderless button has no bezel for AppKit to trace, so it gives its focus ring the glass's shape.
private final class WalavideoGlassPopUpButton: NSPopUpButton {
    override func drawFocusRingMask() {
        guard !isBordered else { return super.drawFocusRingMask() }
        let radius = WalavideoNumericLayout.animationCornerRadius
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }

    override var focusRingMaskBounds: NSRect {
        isBordered ? super.focusRingMaskBounds : bounds
    }
}

private struct WalavideoAnimationRowBounds: PreferenceKey {
    static var defaultValue: [UUID: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [UUID: Anchor<CGRect>],
                       nextValue: () -> [UUID: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

/// Native numeric controls share one property track with Cockpit Mode and Walavi Insight presentation.
struct WNumericRow: View {
    var title: String
    @Binding var value: Double
    var suffix: String = ""
    var animatable = false
    var format: FloatingPointFormatStyle<Double> = .number
    var sliderFormat: FloatingPointFormatStyle<Double>? = nil
    var animation: WObjectAnimationBinding? = nil
    var animationFrame: Int? = nil
    var accessory: AnyView? = nil
    var sliderRange: ClosedRange<Double>? = nil
    var sliderTracksValue = false
    /// Positions the slider by ratio, so a range symmetric in ratio puts its centre value mid-track.
    var sliderIsLogarithmic = false
    var undoActionName: String? = nil
    var requiresPositive = false
    var minimumExclusive: Double? = nil
    var maximumExclusive: Double? = nil
    var graphField: GraphPort? = nil
    var showsTitle = true
    /// A received number is read-only. Its link remains available alongside the value.
    var linkedField: GraphPort? = nil

    @Environment(\.walavideoCanChooseLinkSource) private var canChooseLinkSource
    @AppStorage(WalavideoPreferenceKey.showAllKeyframes) private var showAllKeyframes = false
    @AppStorage(WalavideoPreferenceKey.curveButtonGlassMaterial) private var curveButtonGlassMaterial = false
    @Environment(\.walavideoShowsAllKeyframes) private var presentedAllKeyframes
    @Environment(\.openWindow) private var openWindow
    @Environment(\.walavideoPopoverOpenWindow) private var popoverOpenWindow
    @Environment(EditorModel.self) private var model
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs

    var body: some View {
        let targets = animatable ? animation?.rowTargets(in: model, presentedIDs: targetIDs) : nil
        rows(primary: targets?.primary, linkedField: targets?.link, animationField: targets?.port)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(title)
            .modifier(WalavideoFieldPorts(field: graphField ?? targets?.port, name: title))
    }

    @ViewBuilder
    private func rows(primary: WObjectAnimationBinding.AnimationTargetContext?, linkedField: GraphPort?,
                      animationField: GraphPort?) -> some View {
        if let field = graphField, let source = model.graphSource(of: field) {
            WalavideoLinkedField(title: title, field: field, source: source, showsTitle: showsTitle)
        } else if let field = linkedField,
           let source = model.graphSource(of: field) {
            // A colour's link is shown once, by the colour's own row.
            if animationField != nil { WalavideoLinkedField(title: title, field: field, source: source) }
        } else if let animation, let primary,
           let timeline = primary.object.animationTimeline,
           let track = timeline.properties[primary.propertyKey] {
            animatedContents(animation, primary: primary, timeline: timeline, track: track, field: animationField)
        } else {
            numericLine(value: $value, field: linkedField ?? graphField ?? animationField,
                        animationToStart: animatable ? animation : nil) {
                if showsTitle {
                    Text(title).modifier(WalavideoFieldMenu(field: graphField ?? animationField, name: title))
                }
            }
        }
    }

    private func animatedContents(_ animation: WObjectAnimationBinding,
                                  primary: WObjectAnimationBinding.AnimationTargetContext,
                                  timeline: ObjectAnimationTimeline, track: ObjectPropertyAnimation,
                                  field: GraphPort?) -> some View {
        let localFrame = Double(displayFrame(for: primary.object.id) - primary.absoluteStartFrame)
        let all = presentedAllKeyframes ?? showAllKeyframes
        let interval = timeline.intervalPoints(at: localFrame, propertyKey: primary.propertyKey)
        let points = all ? timeline.points(for: primary.propertyKey) : interval
        return GroupBox {
            VStack(alignment: .leading) {
                kindPicker(animation, current: track.kind)
                if let method = track.method {
                    methodRows(animation, primary: primary, track: track, method: method)
                        .environment(\.walavideoAllowsNarrowNumberField, true)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    HStack(alignment: .top, spacing: 0) {
                        VStack(alignment: .leading) {
                            ForEach(points) { point in
                                numericLine(value: animation.keyframeValue(keyframeID: point.id,
                                    in: model, presentedIDs: targetIDs), field: field) {
                                    HStack {
                                        if all {
                                            Button { removeValue(animation, point: point) } label: {
                                                Label(WStrings.deleteControlPoint, systemImage: "trash")
                                            }
                                            .labelStyle(.iconOnly)
                                            .buttonSizing(.fitted)
                                            .disabled(!timeline.canRemoveValue(for: primary.propertyKey, keyframeID: point.id))
                                        }
                                        referenceLabel(animation, point: point,
                                            timeline: timeline, key: primary.propertyKey, all: all)
                                    }
                                }
                                .anchorPreference(key: WalavideoAnimationRowBounds.self, value: .bounds) {
                                    [point.id: $0]
                                }
                            }
                        }
                        Spacer().frame(width: WalavideoNumericLayout.curveButtonWidth)
                            .padding(.leading)
                    }
                    .overlayPreferenceValue(WalavideoAnimationRowBounds.self) { anchors in
                        GeometryReader { geometry in
                            ForEach(Array(points.dropLast().enumerated()), id: \.element.id) { index, point in
                                if let firstAnchor = anchors[point.id],
                                   let lastAnchor = anchors[points[index + 1].id] {
                                    let first = geometry[firstAnchor]
                                    let last = geometry[lastAnchor]
                                    let gap = last.minY - first.maxY
                                    let top = all ? first.midY + gap / 2 : first.minY
                                    let bottom = all ? last.midY - gap / 2 : last.maxY
                                    curveMenu(animation, fromID: point.id,
                                        current: track.interval(from: point.id)?.preset ?? .linear,
                                        height: bottom - top,
                                        select: { selectCurve($0, animation: animation, point: point) })
                                        .frame(maxWidth: .infinity, alignment: .trailing)
                                        .position(x: geometry.size.width / 2, y: (top + bottom) / 2)
                                }
                            }
                        }
                    }
                }
                HStack {
                    Button(WStrings.stopAnimation) { stopAnimation(animation) }
                        .buttonSizing(.flexible)
                    if all, track.method == nil {
                        // An icon-only label uses shorter button metrics than the text beside it.
                        Button { addValue(animation) } label: {
                            Text(Image(systemName: "plus"))
                        }
                        .accessibilityLabel(WStrings.addControlPoint)
                        .help(WStrings.addControlPoint)
                        .disabled(points.count >= timeline.keyframes.count)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .backgroundPreferenceValue(WalavideoAnimationRowBounds.self) { anchors in
                GeometryReader { geometry in
                    if all, let first = interval.first, let last = interval.last,
                       let firstAnchor = anchors[first.id], let lastAnchor = anchors[last.id],
                       let box = geometry.bounds(of: .named("walavideo.animationGroup")) {
                        let firstRow = geometry[firstAnchor]
                        let lastRow = geometry[lastAnchor]
                        let startsAtTop = points.first?.id == first.id
                        let gap = lastRow.minY - firstRow.maxY
                        let top = firstRow.minY - gap / 2
                        let bottom = lastRow.maxY + gap / 2
                        ConcentricRectangle(
                            uniformTopCorners: startsAtTop ? .concentric : .fixed(0),
                            uniformBottomCorners: .fixed(0))
                            .fill(Color(primary.object.color).opacity(0.12))
                            .frame(width: box.width, height: bottom - top)
                            .position(x: box.midX, y: (top + bottom) / 2)
                    }
                }
                .allowsHitTesting(false)
            }
        } label: {
            Text(title).modifier(WalavideoFieldMenu(field: field, name: title))
        }
        .coordinateSpace(name: "walavideo.animationGroup")
    }

    private func numericLine<RowLabel: View>(value: Binding<Double>, field: GraphPort? = nil,
                                             animationToStart: WObjectAnimationBinding? = nil,
                                             @ViewBuilder label: () -> RowLabel) -> some View {
        let displayFormat = sliderRange == nil ? format : (sliderFormat ?? format.precision(.fractionLength(0...2)))
        let changedValue = Binding(get: { value.wrappedValue }, set: { newValue in
            guard newValue.isFinite, newValue != value.wrappedValue else { return }
            model.beginEditGesture()
            value.wrappedValue = newValue
            model.endEditGesture(actionName: undoActionName ?? WStrings.changeValue(title))
        })
        return VStack(alignment: .leading) {
            HStack {
                label()
                Spacer(minLength: 0)
                WalavideoNumberField(title, value: changedValue,
                    format: WalavideoNumberFormatStyle(number: displayFormat),
                    isPlain: sliderRange != nil, suffix: suffix, requiresPositive: requiresPositive,
                    minimumExclusive: minimumExclusive, maximumExclusive: maximumExclusive)
                    .modifier(WalavideoNumberFieldWidth())
                    .disabled(linkedField != nil)
                if canChooseLinkSource, let field, model.receivesLink(field) {
                    WalavideoLinkButton(field: field, title: title, model: model)
                }
                if let animationToStart {
                    Button { startAnimation(animationToStart) } label: {
                        Label(WStrings.setAnimation, systemImage: "diamond.fill")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .labelStyle(.iconOnly)
                    .buttonSizing(.fitted)
                }
                let stepper = Stepper(value: changedValue, step: 1) { Text(title) }
                    .labelsHidden()
                    .disabled(linkedField != nil)
                if sliderRange == nil { stepper }
                else { stepper.hidden() }
            }
            if let sliderRange {
                WalavideoNumericSlider(title: title, value: changedValue,
                    initialRange: sliderRange, tracksValue: sliderTracksValue,
                    isLogarithmic: sliderIsLogarithmic) { editing in
                    if editing { model.beginEditGesture() }
                    else { model.endEditGesture(actionName: undoActionName ?? WStrings.changeValue(title)) }
                }
                .frame(maxWidth: .infinity)
            }
            if let accessory {
                HStack { Spacer(minLength: 0); accessory }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func referenceLabel(_ animation: WObjectAnimationBinding, point: ObjectKeyframe,
                                timeline: ObjectAnimationTimeline, key: String, all: Bool) -> some View {
        let points = timeline.points(for: key)
        let index = points.firstIndex { $0.id == point.id } ?? 0
        let lower = index == 0 ? nil : points[index - 1].frame
        let upper = index == points.count - 1 ? nil : points[index + 1].frame
        let canRemove = !all && timeline.canRemoveValue(for: key, keyframeID: point.id)
        let candidates = timeline.keyframes.filter { candidate in
            ((lower.map { $0 < candidate.frame } ?? true)
                && (upper.map { candidate.frame < $0 } ?? true))
                || (canRemove && (candidate.frame == lower || candidate.frame == upper))
        }
        return Picker(title, selection: Binding(get: { point.id }, set: { id in
            guard let destination = timeline.keyframes.first(where: { $0.id == id }) else { return }
            animation.selectReference(from: point, to: destination, removingSourceIfUsed: !all,
                in: model, presentedIDs: targetIDs, actionName: WStrings.changeValue(title))
        })) {
            ForEach(candidates) { candidate in
                Text(timeline.pointName(candidate)).tag(candidate.id)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
    }

    private func curveMenu(_ animation: WObjectAnimationBinding, fromID: UUID,
                           current: ObjectAnimationCurvePreset, height: CGFloat? = nil, title: String? = nil,
                           select: @escaping (ObjectAnimationCurvePreset) -> Void) -> some View {
        WalavideoCurveSelectionButton(image: title == nil ? curveImage(current) : nil,
            label: title ?? current.displayName, displayedName: title.map { _ in current.displayName },
            height: height,
            usesGlassMaterial: curveButtonGlassMaterial) {
            Group {
                Button(WStrings.animationSwitch) { select(.none) }
                Button(WStrings.linear) { select(.linear) }
                Menu(WStrings.decelerate) {
                    ForEach(1...10, id: \.self) { strength in
                        Button("\(strength)") { select(.decelerate(strength)) }
                    }
                }
                Menu(WStrings.accelerate) {
                    ForEach(1...10, id: \.self) { strength in
                        Button("\(strength)") { select(.accelerate(strength)) }
                    }
                }
                Menu(WStrings.accelerateDecelerate) {
                    ForEach(1...10, id: \.self) { strength in
                        Button("\(strength)") { select(.accelerateDecelerate(strength)) }
                    }
                }
                Menu(WStrings.decelerateAccelerate) {
                    ForEach(1...10, id: \.self) { strength in
                        Button("\(strength)") { select(.decelerateAccelerate(strength)) }
                    }
                }
                Button(WStrings.custom) {
                    select(.custom)
                    guard let primary = animation.primaryContext(in: model, presentedIDs: targetIDs) else { return }
                    (popoverOpenWindow ?? openWindow)(id: WalavideoWindowID.motion,
                        value: MotionEditorTarget(documentID: model.documentID, objectID: primary.object.id,
                            propertyKey: primary.propertyKey, fromKeyframeID: fromID))
                }
            }
        }
        // The control and its glass are built together for one design.
        .id(curveButtonGlassMaterial)
    }

    private func curveImage(_ preset: ObjectAnimationCurvePreset) -> NSImage? {
        switch preset {
        case .none: NSImage(systemSymbolName: "stairs", accessibilityDescription: nil)
        case .linear: NSImage(systemSymbolName: "line.diagonal", accessibilityDescription: nil)
        case .decelerate: NSImage(named: "walavideo.curve.decelerate")
        case .accelerate: NSImage(named: "walavideo.curve.accelerate")
        case .accelerateDecelerate: NSImage(named: "walavideo.curve.accelerate-decelerate")
        case .decelerateAccelerate: NSImage(named: "walavideo.curve.decelerate-accelerate")
        case .custom: NSImage(systemSymbolName: "point.bottomleft.forward.to.point.topright.scurvepath", accessibilityDescription: nil)
        }
    }

    private func kindName(_ kind: ObjectAnimationKind) -> String {
        switch kind {
        case .keyframes: WStrings.animationKindKeyframes
        case .cycle: WStrings.animationKindRepeat
        case .entrance: WStrings.animationKindEntrance
        case .exit: WStrings.animationKindExit
        case .entranceExit: WStrings.animationKindEntranceExit
        }
    }

    private func kindPicker(_ animation: WObjectAnimationBinding, current: ObjectAnimationKind) -> some View {
        Picker(WStrings.animationKind, selection: Binding(get: { current },
                                                         set: { selectKind($0, animation: animation) })) {
            ForEach(ObjectAnimationKind.allCases, id: \.self) { Text(kindName($0)).tag($0) }
        }
        .pickerStyle(.menu)
        .labelsHidden()
    }

    private func selectKind(_ kind: ObjectAnimationKind, animation: WObjectAnimationBinding) {
        let frame = displayFrame(for: animation.objectID)
        let rate = model.project.settings.frameRate
        let project = model.project
        let fields = animation.contexts(in: model, presentedIDs: targetIDs).map {
            WalavideoAPI.animationKind(in: $0.object.id, propertyKey: $0.propertyKey,
                                       atLocalFrame: Double(frame - $0.absoluteStartFrame), frameRate: rate)
        }.filter { $0.value(in: project) != nil }
        model.edit(fields, actionName: WStrings.changeAnimationKind(kindName(kind))) { $0 = kind }
    }

    private func animationSetting<Value>(_ initial: Value, animation: WObjectAnimationBinding,
                                         field: (UUID, String) -> WalavideoAPI.Field<Value>) -> Binding<Value> {
        let project = model.project
        let contexts = animation.contexts(in: model, presentedIDs: targetIDs)
        let fields = contexts.map { field($0.object.id, $0.propertyKey) }.filter { $0.value(in: project) != nil }
        let primary = contexts.first { $0.object.id == animation.objectID } ?? contexts.first
        let field = primary.map { field($0.object.id, $0.propertyKey) }
        return Binding(get: { field?.value(in: model.project) ?? initial }, set: { value in
            model.edit(fields) { $0 = value }
        })
    }

    /// The same field as this row, showing another value of the same property.
    private func valueRow(_ title: String, role: UUID, animation: WObjectAnimationBinding) -> WNumericRow {
        let stored = animationSetting(animation.storageValue(value), animation: animation) {
            WalavideoAPI.keyframeValue(role, propertyKey: $1, in: $0)
        }
        let displayed = Binding(get: { animation.displayValue(stored.wrappedValue) },
                                set: { stored.wrappedValue = animation.storageValue($0) })
        return WNumericRow(title: title, value: displayed, suffix: suffix, format: format,
                           sliderFormat: sliderFormat, sliderRange: sliderRange,
                           sliderTracksValue: sliderTracksValue, sliderIsLogarithmic: sliderIsLogarithmic,
                           undoActionName: undoActionName, requiresPositive: requiresPositive,
                           minimumExclusive: minimumExclusive, maximumExclusive: maximumExclusive,
                           graphField: canChooseLinkSource ? animation.rowTargets(in: model, presentedIDs: targetIDs).port : nil)
    }

    private func timeLabel(_ unit: AnimationTime.Unit) -> String {
        unit == .percent ? WStrings.animationTimePercent : WStrings.animationTimeSeconds
    }

    private func timeRow(_ title: String, time: Binding<AnimationTime>, rate: Double) -> WNumericRow {
        WNumericRow(title: title, value: Binding(
            get: { time.wrappedValue.unit == .percent ? time.wrappedValue.amount : time.wrappedValue.amount / rate },
            set: {
                var value = time.wrappedValue
                value.amount = value.unit == .percent ? $0 : $0 * rate
                time.wrappedValue = value
            }), suffix: timeLabel(time.wrappedValue.unit))
    }

    private func basisPicker(_ title: String, time: Binding<AnimationTime>, duration: Double) -> some View {
        WChoicePicker(title: title, selection: Binding(get: { time.wrappedValue.unit }, set: {
            time.wrappedValue = time.wrappedValue.converted(to: $0, duration: duration)
        })) {
            ForEach(AnimationTime.Unit.allCases, id: \.self) { Text(timeLabel($0)).tag($0) }
        }
        .pickerStyle(.segmented)
    }

    private func interpolationCurveRow(_ title: String, role: UUID, animation: WObjectAnimationBinding,
                                       track: ObjectPropertyAnimation) -> some View {
        WalavideoInspectorRow(title) {
            curveMenu(animation, fromID: role, current: track.interval(from: role)?.preset ?? .linear,
                      title: title) { selected in
                let fields = animation.contexts(in: model, presentedIDs: targetIDs).map {
                    WalavideoAPI.animationInterval(in: $0.object.id, propertyKey: $0.propertyKey, from: role)
                }.filter { $0.value(in: model.project) != nil }
                model.edit(fields, actionName: WStrings.changeSegmentCurve) { $0.select(selected) }
            }
        }
    }

    @ViewBuilder
    private func methodRows(_ animation: WObjectAnimationBinding,
                            primary: WObjectAnimationBinding.AnimationTargetContext,
                            track: ObjectPropertyAnimation, method: ObjectAnimationMethod) -> some View {
        let rate = model.project.settings.frameRate
        let duration = Double(primary.object.durationFrame)
        switch method {
        case let .cycle(period):
            let time = animationSetting(period, animation: animation) {
                WalavideoAPI.animationPeriod(in: $0, propertyKey: $1)
            }
            VStack(alignment: .leading) {
                basisPicker(WStrings.animationPeriodBasis, time: time, duration: duration)
                timeRow(WStrings.animationPeriod, time: time, rate: rate)
                interpolationCurveRow(WStrings.animationInterpolationCurve,
                                      role: ObjectAnimationRole.valueA, animation: animation, track: track)
                valueRow(WStrings.animationValueA, role: ObjectAnimationRole.valueA, animation: animation)
                valueRow(WStrings.animationValueB, role: ObjectAnimationRole.valueB, animation: animation)
                valueRow(WStrings.animationFirstValue, role: ObjectAnimationRole.firstValue, animation: animation)
            }
        case let .stage(entrance, exit):
            let both = entrance != nil && exit != nil
            VStack(alignment: .leading) {
                if let entrance {
                    let stage = { (target: UUID, key: String) in
                        WalavideoAPI.animationStage(in: target, propertyKey: key, entering: true)
                    }
                    valueRow(WStrings.animationEntranceValue, role: ObjectAnimationRole.entranceValue, animation: animation)
                    if !both { valueRow(WStrings.animationHold, role: ObjectAnimationRole.holdValue, animation: animation) }
                    stageRows(duration: animationSetting(entrance.duration, animation: animation) { stage($0, $1).member(\.duration) },
                              time: animationSetting(entrance.time, animation: animation) { stage($0, $1).member(\.time) },
                              durationTitle: WStrings.animationEntranceDuration,
                              detailsTitle: WStrings.animationEntranceDetails,
                              timeTitle: both ? WStrings.animationEntranceTime : WStrings.animationTiming,
                              rate: rate, duration: duration) {
                        interpolationCurveRow(WStrings.animationEntranceInterpolationCurve,
                                              role: ObjectAnimationRole.entranceValue, animation: animation, track: track)
                    }
                }
                if both { valueRow(WStrings.animationHold, role: ObjectAnimationRole.holdValue, animation: animation) }
                if let exit {
                    let stage = { (target: UUID, key: String) in
                        WalavideoAPI.animationStage(in: target, propertyKey: key, entering: false)
                    }
                    valueRow(WStrings.animationExitValue, role: ObjectAnimationRole.exitValue, animation: animation)
                    if !both { valueRow(WStrings.animationHold, role: ObjectAnimationRole.holdValue, animation: animation) }
                    stageRows(duration: animationSetting(exit.duration, animation: animation) { stage($0, $1).member(\.duration) },
                              time: animationSetting(exit.time, animation: animation) { stage($0, $1).member(\.time) },
                              durationTitle: WStrings.animationExitDuration,
                              detailsTitle: WStrings.animationExitDetails,
                              timeTitle: both ? WStrings.animationExitTime : WStrings.animationTiming,
                              rate: rate, duration: duration) {
                        interpolationCurveRow(WStrings.animationExitInterpolationCurve,
                                              role: ObjectAnimationRole.holdValue, animation: animation, track: track)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func stageRows(duration frames: Binding<Double>, time: Binding<AnimationTime>,
                           durationTitle: String, detailsTitle: String,
                           timeTitle: String, rate: Double, duration: Double,
                           @ViewBuilder curve: () -> some View) -> some View {
        let seconds = Binding(get: { frames.wrappedValue / rate }, set: { frames.wrappedValue = $0 * rate })
        WNumericRow(title: durationTitle, value: seconds, suffix: WStrings.animationTimeSeconds,
                    requiresPositive: true)
        curve()
        WAnimationDetailsButton(title: detailsTitle) {
            VStack(alignment: .leading) {
                basisPicker(WStrings.animationTimingBasis, time: time, duration: duration)
                timeRow(timeTitle, time: time, rate: rate)
            }
            .padding()
            .frame(minWidth: 280)
        }
    }

    private func startAnimation(_ animation: WObjectAnimationBinding) {
        let mutations = animation.contexts(in: model, presentedIDs: targetIDs).map { target in
            WalavideoAPI.changeAnimation(.start(fallback: target.fallback), key: target.propertyKey, in: target.object.id)
        }
        model.edit(mutations: mutations, actionName: WStrings.changeValue(title))
    }

    private func displayFrame(for objectID: UUID) -> Int {
        animationFrame ?? model.previewFrame(forObjectID: objectID) ?? model.currentFrame
    }

    private func stopAnimation(_ animation: WObjectAnimationBinding) {
        guard let primary = animation.primaryContext(in: model, presentedIDs: targetIDs) else { return }
        let frame = displayFrame(for: primary.object.id)
        let mutations = animation.contexts(in: model, presentedIDs: targetIDs).map { target in
            WalavideoAPI.changeAnimation(.stop(localFrame: Double(frame - target.absoluteStartFrame)),
                                         key: target.propertyKey, in: target.object.id)
        }
        model.edit(mutations: mutations, actionName: WStrings.changeValue(title))
    }

    private func selectCurve(_ preset: ObjectAnimationCurvePreset, animation: WObjectAnimationBinding,
                             point: ObjectKeyframe) {
        guard let absolute = animation.absoluteFrame(primaryLocalFrame: point.frame, in: model) else { return }
        let fields = animation.contexts(in: model, presentedIDs: targetIDs).compactMap { target -> WalavideoAPI.Field<ObjectAnimationInterval>? in
            guard let id = target.object.animationTimeline?.keyframes.first(where: {
                target.absoluteStartFrame + $0.frame == absolute
            })?.id else { return nil }
            let field = WalavideoAPI.animationInterval(in: target.object.id, propertyKey: target.propertyKey, from: id)
            return field.value(in: model.project) == nil ? nil : field
        }
        model.selectAnimationCurve(preset, at: fields)
    }

    private func addValue(_ animation: WObjectAnimationBinding) {
        guard let primary = animation.primaryContext(in: model, presentedIDs: targetIDs) else { return }
        let frame = displayFrame(for: primary.object.id)
        let mutations = animation.contexts(in: model, presentedIDs: targetIDs).map { target in
            WalavideoAPI.changeAnimation(.addValueNearest(localFrame: frame - target.absoluteStartFrame),
                                         key: target.propertyKey, in: target.object.id)
        }
        model.edit(mutations: mutations, actionName: WStrings.addControlPoint)
    }

    private func removeValue(_ animation: WObjectAnimationBinding, point: ObjectKeyframe) {
        guard let absolute = animation.absoluteFrame(primaryLocalFrame: point.frame, in: model) else { return }
        let mutations = animation.contexts(in: model, presentedIDs: targetIDs).map { target in
            WalavideoAPI.changeAnimation(.removeValueAt(localFrame: absolute - target.absoluteStartFrame),
                                         key: target.propertyKey, in: target.object.id)
        }
        model.edit(mutations: mutations, actionName: WStrings.deleteControlPoint)
    }
}

extension WNumericRow {
    init(title: String,
         intValue: Binding<Int>,
         minimum: Int = 0,
         suffix: String = "",
         animatable: Bool = false,
         animation: WObjectAnimationBinding? = nil,
         graphField: GraphPort? = nil) {
        self.init(
            title: title,
            value: Binding(
                get: { Double(intValue.wrappedValue) },
                set: {
                    guard let integer = Int(exactly: $0.rounded()) else { return }
                    intValue.wrappedValue = max(minimum, integer)
                }
            ),
            suffix: suffix,
            animatable: animatable,
            animation: animation, graphField: graphField
        )
    }
}

/// 標準Popoverで詳細設定を開くボタン。
private struct WAnimationDetailsButton<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    @State private var isPresented = false

    var body: some View {
        Button(title) { isPresented = true }
            .popover(isPresented: $isPresented, content: content)
    }
}
