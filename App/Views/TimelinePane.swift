import SwiftUI
import AppKit
import WalavideoCore

/// コックピットモードのタイムライン。行はレイヤー、オブジェクトを表すバーはクリップ。
///
/// スクロール範囲は有限:
/// - 横: 右端オブジェクト終端 + 30 秒（それより右へは行けない）
/// - 縦: 最下位使用レイヤー + 10（それより下へは行けない）
/// 見切れ防止は document をビューポートまで底上げするだけ（スクロール可能域は増やさない）。
struct TimelinePane: View {
    @Bindable var model: EditorModel
    @State private var buttonZoomAnchorRequest = TimelineButtonZoomAnchorRequest()
    @State private var scrollBridge = TimelineScrollBridge()
    /// メインタイムラインだけが素材ドロップを受け付ける。
    var mediaDropTargeted: Binding<Bool>? = nil

    private var px: CGFloat { model.timelinePxPerFrame }

    /// スコープ内の動画長（0 … 右端オブジェクト終端）。再生用の `model.durationFrame`（最低 1）とは別。
    private var scopeDurationFrame: Int { model.editingTimeline.durationFrame }

    private var scopeUsedLayerCount: Int { model.editingTimeline.usedLayerCount }

    /// 素材ドロップはタイムラインの全域（左上の隅・ルーラー・レイヤーの列・トラック）で同じに受ける。
    private var onMediaDropTargetedChange: ((Bool) -> Void)? {
        mediaDropTargeted.map { binding in { binding.wrappedValue = $0 } }
    }

    private var onMediaDrop: (([URL]) -> Void)? {
        mediaDropTargeted == nil ? nil : { urls in model.insertMedia(urls: urls) }
    }

    var body: some View {
        GeometryReader { geo in
            let timelineHeight = max(geo.size.height, 1)
            let viewportTrackWidth = max(1, geo.size.width - TimelineLayout.headerWidth - 1)
            let viewportTrackHeight = max(timelineHeight - TimelineLayout.rulerHeight, 1)

            let used = scopeUsedLayerCount
            // 論理端は used+10。ビューポート覆い行数は ceil（端数での最下行見切れ防止）。
            let targetLayers = TimelineLayout.layerCount(
                usedLayerCount: used,
                viewportHeight: viewportTrackHeight
            )
            let paddingFrames = model.project.settings.frames(
                seconds: TimelineLayout.trailingPaddingSeconds
            )
            // 論理端は duration+30s。覆いフレームは ceil（端数での右端見切れ防止）。
            let totalFrames = TimelineLayout.totalFrames(
                durationFrame: scopeDurationFrame,
                paddingFrames: paddingFrames,
                viewportWidth: viewportTrackWidth,
                pxPerFrame: px
            )
            let documentWidth = TimelineLayout.documentWidth(
                totalFrames: totalFrames,
                pxPerFrame: px,
                viewportWidth: viewportTrackWidth
            )
            let documentHeight = TimelineLayout.documentHeight(
                layerCount: max(model.editingTimeline.layers.count, targetLayers),
                viewportHeight: viewportTrackHeight
            )

            ZStack(alignment: .bottomTrailing) {
                HStack(spacing: 0) {
                    TimelineLayerHeaderPane(
                        model: model,
                        viewportHeight: viewportTrackHeight,
                        documentHeight: documentHeight,
                        scrollBridge: scrollBridge,
                        onMediaDropTargetedChange: onMediaDropTargetedChange,
                        onMediaDrop: onMediaDrop
                    )
                    .frame(width: TimelineLayout.headerWidth, height: timelineHeight)
                    .clipped()

                    Divider()

                    TimelineTrackPane(
                        model: model,
                        usedLayerCount: used,
                        documentWidth: documentWidth,
                        totalFrames: totalFrames,
                        documentHeight: documentHeight,
                        pxPerFrame: px,
                        viewportWidth: viewportTrackWidth,
                        viewportHeight: viewportTrackHeight,
                        buttonZoomAnchorRequest: buttonZoomAnchorRequest,
                        scrollBridge: scrollBridge,
                        onMediaDropTargetedChange: onMediaDropTargetedChange,
                        onMediaDrop: onMediaDrop
                    )
                    .frame(width: viewportTrackWidth, height: timelineHeight)
                    .clipped()
                }
                .frame(width: max(geo.size.width, 1), height: timelineHeight, alignment: .topLeading)
                .clipped()
                // The layer headers stay beside frame 0, as time runs left to right in every language.
                .environment(\.layoutDirection, .leftToRight)

                // ナビゲーション層のフローティング Glass（コンテンツ本体には載せない）。
                zoomOverlay
                    .padding(.trailing, TimelineLayout.zoomOverlayPadding)
                    .padding(.bottom, TimelineLayout.zoomOverlayPadding)
            }
            .frame(width: max(geo.size.width, 1), height: max(geo.size.height, 1), alignment: .topLeading)
            .background(Color(nsColor: .controlBackgroundColor))
            // scopeDurationFrame / px は body で読む → documentWidth 再計算 → updateNSView が縮小適用。
        }
        .clipped()
        .onKeyPress(.deleteForward, phases: .down) { press in
            guard press.modifiers == .command,
                  !EditorModel.isEditingTextInput else { return .ignored }
            model.deleteSelectedObject()
            return .handled
        }

    }

    // MARK: - ズーム（標準 ControlGroup）

    /// 純正 `ControlGroup`。macOS 26 では Liquid Glass のセグメント見た目をシステムが付ける。
    /// カスタム `.glassEffect` は使わない（[Adopting Liquid Glass](https://developer.apple.com/documentation/TechnologyOverviews/adopting-liquid-glass) / components.md）。
    private var zoomOverlay: some View {
        let magnification = px / TimelineLayout.defaultPxPerFrame
        return ControlGroup {
            Button {
                setTimelineZoomFromButton(px / 1.25)
            } label: {
                Label(WStrings.zoomOut, systemImage: "minus.magnifyingglass")
            }
            .help(WStrings.zoomOut)

            Button {
                setTimelineZoomFromButton(TimelineLayout.defaultPxPerFrame)
            } label: {
                Text("\(Double(magnification).formatted(.number.precision(.fractionLength(1))))×")
                    .monospacedDigit()
            }
            .help(WStrings.resetZoom)
            .accessibilityLabel(WStrings.zoom)
            .accessibilityValue(WStrings.valueTimes(Double(magnification).formatted(.number.precision(.fractionLength(1)))))

            Button {
                setTimelineZoomFromButton(px * 1.25)
            } label: {
                Label(WStrings.zoomIn, systemImage: "plus.magnifyingglass")
            }
            .help(WStrings.zoomIn)
        }
        .controlSize(.small)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(WStrings.timelineView)
    }

    private func setTimelineZoomFromButton(_ requestedPxPerFrame: CGFloat) {
        let oldPxPerFrame = px
        let newPxPerFrame = TimelineLayout.clampPxPerFrame(requestedPxPerFrame)
        buttonZoomAnchorRequest.prepare(
            frame: max(0, model.currentFrame),
            oldPxPerFrame: oldPxPerFrame,
            newPxPerFrame: newPxPerFrame
        )
        model.setTimelineZoom(newPxPerFrame)
    }

}

// MARK: - 列

/// 中身を SwiftUI のまま、素材ドロップだけを他の部分と同じ AppKit コンテナで受ける。
private struct TimelineMediaDropHost<Content: View>: NSViewRepresentable {
    var onTargetedChange: ((Bool) -> Void)?
    var onDrop: (([URL]) -> Void)?
    @ViewBuilder var content: Content

    func makeNSView(context: Context) -> TimelineScrollContainer {
        let container = TimelineScrollContainer(frame: .zero)
        let host = NSHostingView(rootView: content)
        host.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            host.topAnchor.constraint(equalTo: container.topAnchor),
            host.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    func updateNSView(_ container: TimelineScrollContainer, context: Context) {
        container.configureMediaDrop(onTargetedChange: onTargetedChange, onDrop: onDrop)
        (container.subviews.first as? NSHostingView<Content>)?.rootView = content
    }

    static func dismantleNSView(_ container: TimelineScrollContainer, coordinator: ()) {
        container.configureMediaDrop(onTargetedChange: nil, onDrop: nil)
    }
}

private struct TimelineLayerHeaderPane: View {
    @Bindable var model: EditorModel
    let viewportHeight: CGFloat
    let documentHeight: CGFloat
    let scrollBridge: TimelineScrollBridge
    var onMediaDropTargetedChange: ((Bool) -> Void)?
    var onMediaDrop: (([URL]) -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            TimelineMediaDropHost(onTargetedChange: onMediaDropTargetedChange, onDrop: onMediaDrop) {
                if model.project.spaces.count > 1 {
                    Picker(selection: Binding(get: { model.editingSpaceID }, set: { model.selectSpace($0) })) {
                        ForEach(model.project.spaces) { space in
                            Text(space.name).tag(space.id)
                        }
                    } label: { Text(model.editingSpace.name) }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                } else { Color.clear }
            }
                .frame(height: TimelineLayout.rulerHeight)
                .frame(maxWidth: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))

            TimelineHeaderNSScrollView(
                viewportHeight: viewportHeight,
                documentHeight: documentHeight,
                model: model,
                scrollBridge: scrollBridge,
                onMediaDropTargetedChange: onMediaDropTargetedChange,
                onMediaDrop: onMediaDrop
            )
            .frame(width: TimelineLayout.headerWidth, height: viewportHeight)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .clipped()
    }
}

private struct TimelineTrackPane: View {
    @Bindable var model: EditorModel
    let usedLayerCount: Int
    let documentWidth: CGFloat
    let totalFrames: Int
    let documentHeight: CGFloat
    let pxPerFrame: CGFloat
    let viewportWidth: CGFloat
    let viewportHeight: CGFloat
    let buttonZoomAnchorRequest: TimelineButtonZoomAnchorRequest
    let scrollBridge: TimelineScrollBridge
    var onMediaDropTargetedChange: ((Bool) -> Void)?
    var onMediaDrop: (([URL]) -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            TimelineRulerNSScrollView(
                viewportWidth: viewportWidth,
                totalFrames: totalFrames,
                pxPerFrame: pxPerFrame,
                model: model,
                scrollBridge: scrollBridge,
                onMediaDropTargetedChange: onMediaDropTargetedChange,
                onMediaDrop: onMediaDrop
            )
            .frame(width: viewportWidth, height: TimelineLayout.rulerHeight)
            .clipped()

            TimelineTrackNSScrollView(
                viewportWidth: viewportWidth,
                viewportHeight: viewportHeight,
                documentWidth: documentWidth,
                documentHeight: documentHeight,
                totalFrames: totalFrames,
                model: model,
                scrollBridge: scrollBridge,
                buttonZoomAnchorRequest: buttonZoomAnchorRequest,
                onMediaDropTargetedChange: onMediaDropTargetedChange,
                onMediaDrop: onMediaDrop,
                onMagnifyDelta: { delta in
                    let next = model.timelinePxPerFrame * (1 + delta)
                    model.setTimelineZoom(next)
                    return model.timelinePxPerFrame
                }
            )
            .frame(width: viewportWidth, height: viewportHeight)
        }
        .frame(
            width: viewportWidth,
            height: viewportHeight + TimelineLayout.rulerHeight,
            alignment: .topLeading
        )
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

// MARK: - レイヤー行ヘッダー

struct TimelineLayerHeaderView: View {
    let number: Int
    let layerID: UUID?
    let displayRowCount: Int
    @Bindable var model: EditorModel

    init(display: TimelineDisplayRow, model: EditorModel) {
        number = display.number
        layerID = display.layer.id
        displayRowCount = model.editingTimeline.layers.count
        self.model = model
    }

    init(number: Int, layerID: UUID?, displayRowCount: Int, model: EditorModel) {
        self.number = number
        self.displayRowCount = displayRowCount
        self.layerID = layerID
        self.model = model
    }

    private var layer: Layer? {
        layerID.flatMap { WalavideoAPI.layer($0, in: model.editingSpaceID).value(in: model.project) }
    }

    private func updateLayer(_ change: WalavideoAPI.LayerChange) {
        if let layerID { model.updateLayer(layerID, change) }
        else { model.updateLayer(number: number, change) }
    }

    private var resolvedName: String {
        layer?.displayName(number: number) ?? Layer.defaultName(number: number)
    }

    /// Names the visibility button by what pressing it does to this layer.
    var visibilityName: String {
        layer?.isHidden == true ? WStrings.showValue(resolvedName) : WStrings.hideValue(resolvedName)
    }

    var body: some View {
        if let layerID {
            // Any layer can be dragged to another place in the layer tree.
            header.draggable(TimelineLayerDrag(id: layerID))
        } else { header }
    }

    private var header: some View {
        HStack(spacing: 4) {
            Button {
                updateLayer(.toggleVisibility)
            } label: {
                Image(systemName: (layer?.isHidden == true) ? "eye.slash" : "eye")
                    .font(.caption2)
                    .frame(width: TimelineLayout.visibilityControlWidth)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(visibilityName)
            .help(visibilityName)

            Text("\(displayRowCount)")
                .hidden()
                .overlay(alignment: .trailing) {
                    Text("\(number)")
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Text(resolvedName)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(WStrings.layerName)
                .accessibilityValue(resolvedName)

            Button {
                model.layerSettingsTarget = LayerSettingsTarget(layerID: layerID, number: number)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.caption2)
                    .frame(width: 20)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(WStrings.layerSettings)
            .accessibilityLabel(WStrings.layerSettings)
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    model.clearSelection()
                }
        }
        .clipped()
        .background(TimelineRowChrome.stripe(number))
        .overlay(alignment: .bottom) {
            TimelineRowChrome.separator
        }
        .contextMenu {
            Button(WStrings.layerSettings2) {
                model.layerSettingsTarget = LayerSettingsTarget(layerID: layerID, number: number)
            }
            Divider()
            Button((layer?.isHidden == true) ? WStrings.display : WStrings.hidden) {
                updateLayer(.toggleVisibility)
            }
            Button((layer?.isMuted == true) ? WStrings.unmute : WStrings.mute) {
                updateLayer(.toggleMute)
            }
        }

    }
}

enum TimelineRowChrome {
    static func stripe(_ number: Int) -> Color {
        let colors = NSColor.alternatingContentBackgroundColors
        guard !colors.isEmpty else {
            return Color(nsColor: number.isMultiple(of: 2) ? .controlBackgroundColor : .textBackgroundColor)
        }
        return Color(nsColor: colors[(number - 1) % colors.count])
    }

    static var separator: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(height: 1)
            .allowsHitTesting(false)
    }
}

struct LayerSettingsTarget: Hashable {
    var layerID: UUID?
    var number: Int
}

struct LayerSettingsSheet: View {
    let layerID: UUID?
    let layerNumber: Int
    @Bindable var model: EditorModel
    var close: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var selectedVoiceLayers: Set<UUID> = []

    private var layer: Layer? {
        if let layerID { return WalavideoAPI.layer(layerID, in: model.editingSpaceID).value(in: model.project) }
        return model.editingTimeline.layers.indices.contains(layerNumber - 1)
            ? model.editingTimeline.layers[layerNumber - 1] : nil
    }

    private func updateLayer(_ change: WalavideoAPI.LayerChange) {
        if let layerID { model.updateLayer(layerID, change) }
        else { model.updateLayer(number: layerNumber, change) }
    }

    private var nameBinding: Binding<String> {
        Binding(
            get: {
                layer?.displayName(number: layerNumber) ?? Layer.defaultName(number: layerNumber)
            },
            set: { newValue in updateLayer(.name(newValue)) }
        )
    }

    private var opacityBinding: Binding<Double> {
        Binding(
            get: { layer?.opacityPercent ?? 100 },
            set: { newValue in updateLayer(.opacity(min(100, max(0, newValue)))) }
        )
    }

    private var volumeBinding: Binding<Double> {
        Binding(
            get: { layer?.volumePercent ?? 100 },
            set: { newValue in updateLayer(.volume(min(100, max(0, newValue)))) }
        )
    }

    /// The row's default gap in seconds; it is kept in frames like each position's gap.
    private var gapBinding: Binding<Double> {
        let rate = model.project.settings.frameRate
        return Binding(
            get: { Double(layer?.voice?.defaultGap ?? layer?.magic?.defaultGap ?? 0) / rate },
            set: { seconds in
                let frames = Int((seconds * rate).rounded())
                updateLayer(.gap(frames))
            }
        )
    }

    /// The color of the magic layer or the voice layer, which is the color of every object on it.
    private func layerColorBinding(_ id: UUID) -> Binding<OKLCHColor> {
        Binding(
            get: {
                let layer = WalavideoAPI.layer(id, in: model.editingSpaceID).value(in: model.project)
                return layer?.voice?.color ?? layer?.magic?.color ?? .black
            },
            set: { color in
                model.updateLayer(id, .color(color))
            }
        )
    }

    private var isHiddenBinding: Binding<Bool> {
        Binding(
            get: { layer?.isHidden ?? false },
            set: { newValue in updateLayer(.hidden(newValue)) }
        )
    }

    private var isMutedBinding: Binding<Bool> {
        Binding(
            get: { layer?.isMuted ?? false },
            set: { newValue in updateLayer(.muted(newValue)) }
        )
    }

    var body: some View {
        Group {
            if close == nil {
                settings
                    .frame(minWidth: 420, idealWidth: 420, minHeight: layer?.magic != nil ? 560 : (layer?.voice != nil ? 480 : 320),
                           idealHeight: layer?.magic != nil ? 620 : (layer?.voice != nil ? 540 : 380))
                    .presentationSizing(.fitted)
            } else {
                settings
            }
        }
        .environment(model)
    }

    private var settings: some View {
        VStack {
            Form {
                if let layerID {
                    WNumericRow(title: ApprovedUIStrings.layerNumber, value: Binding(
                        get: { Double((model.editingTimeline.layers.firstIndex { $0.id == layerID } ?? layerNumber - 1) + 1) },
                        set: { if let number = Int(exactly: $0.rounded()) { model.moveLayer(layerID, toNumber: max(1, number)) } }
                    ), format: .number.precision(.fractionLength(0)), undoActionName: WStrings.moveObjects)
                    if layer?.magic != nil || layer?.voice != nil {
                        WOKLCHColorField(title: layer?.magic != nil ? WStrings.magicLayerColor : WStrings.voiceLayerColor,
                                         color: layerColorBinding(layerID))
                    }
                }
                if layer?.magic != nil {
                    Section(WStrings.magicLayer) {
                        WalavideoInspectorRow(WStrings.assignedFolder) {
                            Button {
                                guard let layerID else { return }
                                let spaceID = model.editingSpaceID
                                Task { _ = await WalavideoFolderActions.chooseMagicFolder(in: spaceID, replacing: layerID, model: model) }
                            } label: {
                                Label(layer?.name ?? "", systemImage: "folder")
                            }
                        }
                        WNumericRow(title: WStrings.magicGap, value: gapBinding, suffix: WStrings.sec, sliderRange: 0...2)
                        WalavideoInspectorRow(WStrings.sortOrder) {
                            Picker(WStrings.sortOrder, selection: Binding(get: { layer?.magic?.sort ?? .name }, set: { value in
                                updateLayer(.sort(value))
                            })) {
                                Text(WStrings.name).tag(MagicLayer.Sort.name)
                                Text(WStrings.addedDate).tag(MagicLayer.Sort.added)
                                Text(WStrings.modifiedDate).tag(MagicLayer.Sort.modified)
                                Text(WStrings.createdDate).tag(MagicLayer.Sort.created)
                            }
                            .labelsHidden()
                        }
                    }
                    Section(WStrings.voiceLayers) {
                        if let parent = layerID {
                            let voiceLayers = model.editingTimeline.layers.filter { $0.voice?.parentID == parent }
                            WalavideoEditableList(elements: voiceLayers, selection: $selectedVoiceLayers,
                                                  onMove: { model.moveVoiceLayers(parentID: parent, from: $0, to: $1,
                                                                                       in: model.editingSpaceID) }) { voiceLayer in
                                HStack {
                                    WCommittedText(
                                        title: WStrings.voiceLayerName,
                                        value: WalavideoAPI.layer(voiceLayer.id, in: model.editingSpaceID)
                                            .value(in: model.project)?.name ?? ""
                                    ) { name in
                                        model.updateLayer(voiceLayer.id, .name(name))
                                    }
                                    .labelsHidden()
                                    OKLCHColorPicker(color: layerColorBinding(voiceLayer.id))
                                        .frame(width: 44)
                                        .accessibilityLabel(WStrings.voiceLayerColor)
                                }
                            }
                            WalavideoEditableListBar {
                                WalavideoEditableListButton(systemName: "plus", name: WStrings.add) {
                                    if let id = model.addVoiceLayer(parentID: parent, name: "", color: WalavideoRequiredValues.cockpitModeColor(), in: model.editingSpaceID) {
                                        selectedVoiceLayers = [id]
                                    }
                                }
                                WalavideoEditableListButton(systemName: "minus", name: WStrings.delete,
                                                            disabled: !model.editingTimeline.canRemoveVoiceLayers(selectedVoiceLayers)) {
                                    if model.removeVoiceLayers(selectedVoiceLayers) {
                                        selectedVoiceLayers = []
                                    }
                                }
                            }
                        }
                    }
                } else {
                    WLabeledText(title: layer?.voice == nil ? WStrings.name : WStrings.voiceLayerName, text: nameBinding)
                    if layer?.voice != nil {
                        WNumericRow(title: WStrings.magicGap, value: gapBinding, suffix: WStrings.sec, sliderRange: 0...2)
                        Section(WStrings.filenameIdentifier) {
                            WalavideoInspectorToggle(WStrings.matchVoiceLayerName, isOn: Binding(get: { layer?.voice?.filenameIdentifier == nil }, set: { matches in
                                updateLayer(.matchVoiceLayerName(matches))
                            }))
                            WLabeledText(title: WStrings.filenameIdentifier, text: Binding(get: {
                                layer?.voice?.filenameIdentifier ?? layer?.name ?? ""
                            }, set: { value in updateLayer(.filenameIdentifier(value)) }))
                                .disabled(layer?.voice?.filenameIdentifier == nil)
                        }
                    }
                }
                WNumericRow(title: WStrings.opacity, value: opacityBinding, suffix: "%", sliderRange: 0...100)
                WNumericRow(title: WStrings.volume, value: volumeBinding, suffix: "%", sliderRange: 0...100)
                    .disabled(layer?.isMuted == true)
                WalavideoInspectorToggle(WStrings.hidden, isOn: isHiddenBinding)
                WalavideoInspectorToggle(WStrings.mute, isOn: isMutedBinding)
            }
            .formStyle(.grouped)
            HStack {
                if let layerID {
                    Button(WStrings.deleteLayer, role: .destructive) {
                        closeSettings()
                        model.deleteLayer(layerID)
                    }
                    .disabled(layer?.voice != nil && !model.editingTimeline.canRemoveVoiceLayers([layerID]))
                }
                Spacer()
                // Edits apply at once, so the sheet ends with the system's Done button (HIG Sheets).
                Button(role: .confirm, action: closeSettings).keyboardShortcut(.cancelAction)
            }
                .padding([.horizontal, .bottom])
        }
    }

    private func closeSettings() {
        if let close { close() } else { dismiss() }
    }
}
