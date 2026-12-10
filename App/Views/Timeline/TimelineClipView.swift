import AppKit
import SwiftUI
import WalavideoCore

enum TimelineClipPanMode: Equatable {
    case move
    case resizeStart
    case resizeEnd
    case keyframe(UUID)
}

enum TimelineClipHitTarget: Equatable {
    case resizeStart
    case resizeEnd
    case keyframe(UUID)
    case body
}

struct TimelineClipSelectionBorderGeometry: Equatable {
    let outerRect: CGRect
    let innerRect: CGRect
    let outerCornerRadius: CGFloat
    let innerCornerRadius: CGFloat
}

/// 全周2 pt・左右4 ptを一つの内向き輪郭として描く選択枠。
/// 独立した丸端線を重ねないため、内側へ逆向きに膨らむ角を作らない。
struct TimelineClipSelectionBorder: Shape {
    func path(in rect: CGRect) -> Path {
        let geometry = TimelineClipInteraction.selectionBorderGeometry(in: rect.size)
        var path = Path()
        path.addPath(Path(
            roundedRect: geometry.outerRect,
            cornerRadius: geometry.outerCornerRadius,
            style: .continuous
        ))
        if geometry.innerRect.width > 0, geometry.innerRect.height > 0 {
            path.addPath(Path(
                roundedRect: geometry.innerRect,
                cornerRadius: geometry.innerCornerRadius,
                style: .continuous
            ))
        }
        return path
    }
}

enum TimelineClipInteraction {
    /// クリップの両端が重ならない幅に制限する。
    static let resizeHandleWidth: CGFloat = 20
    static let resizeHandleHeight: CGFloat = 20
    static let resizeHandlePillWidth: CGFloat = 2
    static let resizeHandlePillHeight: CGFloat = 12
    static let selectionBorderWidth: CGFloat = 2
    /// x=4 ptのピル長軸に対し、2 pt幅のピルを1 ptの内側余白とともに収める。
    static let selectedEdgeBorderWidth: CGFloat = 6
    /// The marker is drawn 8 pt; the area that takes a press is larger (HIG Pointing devices).
    static let keyframeMarkerHitSize: CGFloat = 20
    static let cornerRadius: CGFloat = 4

    static func resizeHandleRegions(in size: CGSize) -> (leading: CGRect, trailing: CGRect) {
        let width = max(0, size.width)
        let height = min(resizeHandleHeight, max(0, size.height))
        let y = (max(0, size.height) - height) / 2
        let leadingWidth = min(resizeHandleWidth, width / 2)
        let trailingWidth = leadingWidth
        return (
            CGRect(x: 0, y: y, width: leadingWidth, height: height),
            CGRect(x: width - trailingWidth, y: y, width: trailingWidth, height: height)
        )
    }

    static func presentedWidth(
        interactionWidth: CGFloat,
        minimumWidth: CGFloat,
        leadingTranslation: CGFloat,
        trailingTranslation: CGFloat
    ) -> CGFloat {
        max(
            minimumWidth,
            interactionWidth + trailingTranslation - leadingTranslation
        )
    }

    static func presentedOffset(
        moveTranslation: CGSize,
        leadingResizeTranslation: CGFloat
    ) -> CGSize {
        CGSize(
            width: moveTranslation.width + leadingResizeTranslation,
            height: moveTranslation.height
        )
    }

    static func hitTarget(
        startLocation: CGPoint,
        clipSize: CGSize,
        allowsResize: Bool,
        keyframeCenters: [(id: UUID, point: CGPoint)]
    ) -> TimelineClipHitTarget {
        if allowsResize {
            let handles = resizeHandleRegions(in: clipSize)
            if handles.leading.contains(startLocation) {
                return .resizeStart
            }
            if !handles.trailing.isEmpty, handles.trailing.contains(startLocation) {
                return .resizeEnd
            }
        }

        let markerRadius = keyframeMarkerHitSize / 2
        if let keyframe = keyframeCenters.lazy.filter({
            abs(startLocation.x - $0.point.x) <= markerRadius
                && abs(startLocation.y - $0.point.y) <= markerRadius
        }).min(by: {
            hypot(startLocation.x - $0.point.x, startLocation.y - $0.point.y)
                < hypot(startLocation.x - $1.point.x, startLocation.y - $1.point.y)
        }) {
            return .keyframe(keyframe.id)
        }
        return .body
    }

    static func panMode(
        startLocation: CGPoint,
        clipSize: CGSize,
        allowsResize: Bool,
        keyframeCenters: [(id: UUID, point: CGPoint)]
    ) -> TimelineClipPanMode {
        switch hitTarget(
            startLocation: startLocation,
            clipSize: clipSize,
            allowsResize: allowsResize,
            keyframeCenters: keyframeCenters
        ) {
        case .resizeStart:
            return .resizeStart
        case .resizeEnd:
            return .resizeEnd
        case let .keyframe(id):
            return .keyframe(id)
        case .body:
            return .move
        }
    }

    static func selectionBorderGeometry(in size: CGSize) -> TimelineClipSelectionBorderGeometry {
        let width = max(0, size.width)
        let height = max(0, size.height)
        let outerRect = CGRect(x: 0, y: 0, width: width, height: height)
        let innerRect = CGRect(
            x: selectedEdgeBorderWidth,
            y: selectionBorderWidth,
            width: max(0, width - selectedEdgeBorderWidth * 2),
            height: max(0, height - selectionBorderWidth * 2)
        )
        return TimelineClipSelectionBorderGeometry(
            outerRect: outerRect,
            innerRect: innerRect,
            outerCornerRadius: cornerRadius,
            // 上下の内側インセット分を差し引き、外側と同じY座標に中心を保つ。
            innerCornerRadius: max(0, cornerRadius - selectionBorderWidth)
        )
    }
}

/// コックピットモードのタイムライン上のクリップ。
struct TimelineClipView: View {
    let object: Object
    @Bindable var model: EditorModel
    let pxPerFrame: CGFloat
    let layerNumber: Int
    var layerIsHidden = false
    var onDraggingObjectChanged: (UUID?) -> Void = { _ in }
    @Environment(\.openWindow) private var openWindow

    @State private var dragOriginStart: Int = 0
    @State private var dragOriginDuration: Int = 0
    @State private var dragOriginLayerNumber: Int = 1
    @State private var isDragging = false
    @State private var panMode: TimelineClipPanMode?
    @State private var moveTranslation: CGSize = .zero
    @State private var leadingResizeTranslation: CGFloat = 0
    @State private var trailingResizeTranslation: CGFloat = 0
    @State private var activeDragResolution: TimelineObjectDragResolution?

    /// 操作中も動かさない、モデル確定値のクリップ位置。
    private var interactionLeading: CGFloat {
        TimelineLayout.x(forFrame: object.startFrame, pxPerFrame: pxPerFrame)
    }

    /// 行レイアウトとドラッグ開始時の計算基準にだけ使う、モデル確定幅。
    private var interactionWidth: CGFloat {
        max(
            pxPerFrame,
            TimelineLayout.x(forFrame: object.durationFrame, pxPerFrame: pxPerFrame)
        )
    }

    /// モデルを書き換えず、操作中だけ追従する表示幅。
    private var presentedWidth: CGFloat {
        if let peer = peerPlacement {
            return max(pxPerFrame, TimelineLayout.x(forFrame: peer.object.durationFrame, pxPerFrame: pxPerFrame))
        }
        return TimelineClipInteraction.presentedWidth(
            interactionWidth: interactionWidth,
            minimumWidth: pxPerFrame,
            leadingTranslation: leadingResizeTranslation,
            trailingTranslation: trailingResizeTranslation
        )
    }

    /// 同時に動かす選択中のクリップを、基準のクリップと同じ移動結果に従って表示する。
    private var peerPlacement: TimelineResolvedObjectPlacement? {
        guard !isDragging else { return nil }
        return model.timelineDragPlacement(forPeer: object.id)
    }

    private var presentedOffset: CGSize {
        if let peer = peerPlacement {
            return CGSize(
                width: CGFloat(peer.object.startFrame - object.startFrame) * pxPerFrame,
                height: CGFloat(peer.layerIndex + 1 - layerNumber) * TimelineLayout.rowHeight
            )
        }
        return TimelineClipInteraction.presentedOffset(
            moveTranslation: moveTranslation,
            leadingResizeTranslation: leadingResizeTranslation
        )
    }
    private var isSelected: Bool {
        model.isSelected(object.id)
    }

    private var timelineFill: AnyShapeStyle { object.walavideoFill }

    @Environment(\.layoutDirection) private var interfaceLayoutDirection

    var body: some View {
        HStack(spacing: 0) {
            Color.clear
                .frame(width: interactionLeading)
                .allowsHitTesting(false)

            clipBody
                .zIndex(isDragging ? 1 : 0)

            Color.clear
                .frame(maxWidth: .infinity)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .environment(\.layoutDirection, .leftToRight)
    }

    private var clipBody: some View {
        ZStack(alignment: .topLeading) {
            interactiveClipPresentation
                .offset(presentedOffset)
        }
        // 行レイアウトの基準だけは確定幅で保ち、認識・ポインタ面は実表示側に置く。
        .frame(width: interactionWidth, height: TimelineLayout.rowHeight, alignment: .topLeading)
    }

    private var interactiveClipPresentation: some View {
        TimelineClipInteractionContainer(
            configuration: TimelineClipInteractionConfiguration(
                width: presentedWidth,
                height: TimelineLayout.rowHeight,
                isSelected: isSelected,
                accessibilityName: displayName,
                onSelect: { model.select(object.id) },
                keyframeCenters: keyframeCenters,
                timelineMagnification: pxPerFrame / TimelineLayout.defaultPxPerFrame,
                alignmentCandidates: alignmentCandidates,
                onPan: handleNativePan,
                onPrimaryClick: handlePrimaryClick,
                onMiddleClick: { point, _ in
                    toggleKeyframe(atContentX: point.x)
                }
            )
        ) {
            clipPresentation
                // This content has its own NSHostingView. Keep time coordinates aligned
                // with AppKit hit regions; only the text and menus inherit UI direction.
                .environment(\.layoutDirection, .leftToRight)
                .contextMenu {
                    clipContextMenu
                        .environment(\.layoutDirection, interfaceLayoutDirection)
                }
        }
        .frame(width: presentedWidth, height: TimelineLayout.rowHeight)
        .accessibilityRepresentation {
            VStack {
                Button(displayName) { model.select(object.id) }
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityCustomContent(Text(WStrings.start),
                        Text(object.startFrame.formatted()),
                        importance: .high)
                    .accessibilityCustomContent(Text(WStrings.duration),
                        Text(object.durationFrame.formatted()),
                        importance: .high)
                    .accessibilityCustomContent(Text(WStrings.layerNumber), Text(layerNumber.formatted()), importance: .high)
                    .accessibilityAdjustableAction { direction in
                        let delta = direction == .increment ? 1 : -1
                        let (number, overflow) = layerNumber.addingReportingOverflow(delta)
                        guard !overflow else { return }
                        if !isSelected { model.select(object.id) }
                        model.setLayerNumbers(primaryID: object.id, targetIDs: model.selectedObjectIDs,
                                              requestedNumber: number)
                    }
                if isSelected {
                    TextField(WStrings.moveLayer, value: Binding(get: { layerNumber }, set: { number in
                        model.setLayerNumbers(primaryID: object.id, targetIDs: model.selectedObjectIDs,
                                              requestedNumber: number)
                    }), format: .number)
                    .accessibilityLabel(WStrings.moveLayer)
                }
            }
            .accessibilityElement(children: .contain)
        }
    }

    @ViewBuilder
    private var clipContextMenu: some View {
        let mediaKind = object.media?.kind
        if object.kind == .audio || object.kind == .video {
            Button(WStrings.editSubtitle) {
                model.select(object.id)
                openWindow(id: WalavideoWindowID.subtitlePanel)
            }
        }
        if mediaKind == .video && !model.hasProxy(for: object) {
            Button(WStrings.createProxy) {
                model.createProxy(for: object)
            }
        }

        WalavideoAddVariableMenu(object: object, model: model)

        Button(WStrings.delete, role: .destructive) {
            model.select(object.id)
            model.deleteSelectedObject()
        }
    }

    private var clipPresentation: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .leading) {
                let presentedObject = activeDragResolution?.anchor?.object ?? peerPlacement?.object ?? object
                if let waveform = model.waveform(for: presentedObject), !waveform.isEmpty {
                    TimelineWaveform(
                        object: presentedObject,
                        speed: model.speedCurve(of: presentedObject),
                        pointsPerFrame: pxPerFrame,
                        waveform: waveform,
                        sourceDuration: object.media.flatMap { model.mediaDurationSeconds(for: $0) },
                        frameRate: model.project.settings.frameRate
                    )
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
                if let naturalDuration = model.naturalDurationFrame(for: presentedObject),
                   naturalDuration < presentedObject.durationFrame {
                    // 素材を使い切る位置。オブジェクトが素材より長い時だけ内側に現れる。
                    Rectangle()
                        .fill(.primary)
                        .frame(width: 1)
                        .offset(x: TimelineLayout.x(forFrame: naturalDuration, pxPerFrame: pxPerFrame))
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
                Text(displayName)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.layoutDirection, interfaceLayoutDirection)
                keyframeMarkers
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .frame(width: presentedWidth, height: TimelineLayout.rowHeight)
        .background(
            RoundedRectangle(
                cornerRadius: TimelineClipInteraction.cornerRadius,
                style: .continuous
            )
                .fill(timelineFill)
                .opacity(layerIsHidden ? 0.45 : 1)
        )
        .overlay {
            selectionChrome
        }
        .clipShape(RoundedRectangle(
            cornerRadius: TimelineClipInteraction.cornerRadius,
            style: .continuous
        ))
    }

    @ViewBuilder
    private var keyframeMarkers: some View {
        if isSelected, let timeline = object.animationTimeline {
            ForEach(timeline.keyframes.dropFirst().dropLast()) { keyframe in
                Image(systemName: "diamond.fill")
                    .font(.system(size: 8))
                    .position(
                        x: CGFloat(keyframe.frame) * pxPerFrame,
                        y: TimelineLayout.rowHeight / 2
                    )
                    .help(WStrings.keyframes)
            }
        }
    }

    @ViewBuilder
    private var selectionChrome: some View {
        if isSelected {
            TimelineClipSelectionBorder()
                .fill(.primary, style: FillStyle(eoFill: true))
                .allowsHitTesting(false)
        }
    }

    private var keyframeCenters: [(id: UUID, point: CGPoint)] {
        guard isSelected, let timeline = object.animationTimeline else { return [] }
        return timeline.keyframes.dropFirst().dropLast().map { keyframe in
            (
                keyframe.id,
                CGPoint(
                    x: CGFloat(keyframe.frame) * pxPerFrame,
                    y: TimelineLayout.rowHeight / 2
                )
            )
        }
    }

    private func handleNativePan(
        state: NSGestureRecognizer.State,
        translation: CGPoint?,
        resolvedMode: TimelineClipPanMode,
        modifierFlags: NSEvent.ModifierFlags,
        alignment: TimelineClipAlignmentCandidate?
    ) -> TimelineClipPanFeedback {
        switch state {
        case .began:
            panMode = resolvedMode
            beginDragIfNeeded()

            if !model.isSelected(object.id) {
                if resolvedMode == .move, !modifierFlags.intersection([.command, .shift]).isEmpty {
                    model.toggleSelection(object.id)
                } else {
                    model.select(object.id)
                }
            }
            return initialPanFeedback(for: resolvedMode)

        case .changed:
            guard let panMode, let translation else {
                resetPanState()
                return .none
            }
            let effectiveX = alignment?.alignedTranslationX ?? translation.x
            switch panMode {
            case .move:
                guard let resolution = model.resolvedMoveSelectedObjects(
                    anchorID: object.id,
                    startFrame: dragOriginStart + deltaFrames(effectiveX),
                    targetLayerNumber: dragOriginLayerNumber + deltaLayers(translation.y)
                ) else { return .none }
                apply(resolution, for: panMode)
                return panFeedback(
                    for: resolution,
                    mode: panMode,
                    alignment: alignment
                )
            case .resizeStart:
                guard let resolution = model.resolvedResizeSelectedObjects(
                    anchorID: object.id,
                    resizeStart: true,
                    requestedBoundary: dragOriginStart + deltaFrames(effectiveX)
                ) else { return .none }
                apply(resolution, for: panMode)
                return panFeedback(
                    for: resolution,
                    mode: panMode,
                    alignment: alignment
                )
            case .resizeEnd:
                let originEnd = dragOriginStart + dragOriginDuration
                guard let resolution = model.resolvedResizeSelectedObjects(
                    anchorID: object.id,
                    resizeStart: false,
                    requestedBoundary: originEnd + deltaFrames(effectiveX)
                ) else { return .none }
                apply(resolution, for: panMode)
                return panFeedback(
                    for: resolution,
                    mode: panMode,
                    alignment: alignment
                )
            case .keyframe:
                return .none
            }

        case .ended:
            guard let panMode else {
                resetPanState()
                return .none
            }
            switch panMode {
            case .move, .resizeStart, .resizeEnd:
                if let activeDragResolution {
                    model.commitTimelineObjectDragResolution(
                        activeDragResolution,
                        actionName: panMode == .move ? WStrings.moveObjects : WStrings.resizeObjects
                    )
                }
            case let .keyframe(keyframeID):
                guard let translation else { break }
                model.moveAlignedKeyframes(
                    clickedObjectID: object.id,
                    keyframeID: keyframeID,
                    frameDelta: deltaFrames(translation.x)
                )
            }
            resetPanState()
            return .none

        case .cancelled, .failed:
            resetPanState()
            return .none

        case .possible:
            return .none

        @unknown default:
            resetPanState()
            return .none
        }
    }

    /// Appleのフィルターへ、実際に操作している辺と同一階層の編集点だけを渡す。
    private func alignmentCandidates(
        for translation: CGPoint,
        mode: TimelineClipPanMode
    ) -> [TimelineClipAlignmentCandidate] {
        // このクロージャはAppKitの進行中パンセッションから`.changed`時だけ呼ばれる。
        // SwiftUI更新前の`isDragging == false`をセッションが保持しても候補を失わないよう、
        // 候補生成の可否を重複したUI状態では判定しない。
        let resolver = model.timelineDragResolver(anchorID: object.id)
        let editPoints = model.timelineMagnetEditPoints(
            anchorID: object.id
        )
        let originEnd = dragOriginStart + dragOriginDuration
        let targetLayer = dragOriginLayerNumber + deltaLayers(translation.y)
        var candidates: [TimelineClipAlignmentCandidate] = []

        switch mode {
        case .move:
            candidates.reserveCapacity(editPoints.count * 2)
            guard let unaligned = resolver.move(
                startFrame: dragOriginStart + deltaFrames(translation.x),
                targetLayerNumber: targetLayer
            )?.anchor else { return [] }
            let defaultLeadingX = CGFloat(unaligned.object.startFrame) * pxPerFrame
            let defaultTrailingX = CGFloat(unaligned.object.endFrame) * pxPerFrame
            for point in editPoints {
                for source in [TimelineClipAlignmentSource.leadingEdge, .trailingEdge] {
                    let requestedStart = source == .leadingEdge
                        ? point.frame
                        : point.frame - dragOriginDuration
                    guard resolver.canAlignMove(startFrame: requestedStart) else { continue }
                    candidates.append(TimelineClipAlignmentCandidate(
                        id: TimelineClipAlignmentID(
                            source: source,
                            target: point.target,
                            targetFrame: point.frame
                        ),
                        initialX: CGFloat(
                            source == .leadingEdge ? dragOriginStart : originEnd
                        ) * pxPerFrame,
                        defaultX: source == .leadingEdge ? defaultLeadingX : defaultTrailingX,
                        alignedX: CGFloat(point.frame) * pxPerFrame,
                        alignedTranslationX: CGFloat(requestedStart - dragOriginStart) * pxPerFrame
                    ))
                }
            }

        case .resizeStart, .resizeEnd:
            candidates.reserveCapacity(editPoints.count + 1)
            let resizeStart = mode == .resizeStart
            let originBoundary = resizeStart ? dragOriginStart : originEnd
            let source: TimelineClipAlignmentSource = resizeStart ? .leadingEdge : .trailingEdge
            guard let unaligned = resolver.resize(
                resizeStart: resizeStart,
                requestedBoundary: originBoundary + deltaFrames(translation.x)
            )?.anchor else { return [] }
            let unalignedBoundary = resizeStart
                ? unaligned.object.startFrame
                : unaligned.object.endFrame
            for point in editPoints {
                guard resolver.canAlignResize(
                    resizeStart: resizeStart,
                    boundary: point.frame
                ) else { continue }
                candidates.append(TimelineClipAlignmentCandidate(
                    id: TimelineClipAlignmentID(
                        source: source,
                        target: point.target,
                        targetFrame: point.frame
                    ),
                    initialX: CGFloat(originBoundary) * pxPerFrame,
                    defaultX: CGFloat(unalignedBoundary) * pxPerFrame,
                    alignedX: CGFloat(point.frame) * pxPerFrame,
                    alignedTranslationX: CGFloat(point.frame - originBoundary) * pxPerFrame
                ))
            }

            if let naturalDuration = model.naturalDurationFrame(for: object) {
                let naturalBoundary = resizeStart
                    ? originEnd - naturalDuration
                    : dragOriginStart + naturalDuration
                if naturalBoundary >= 0,
                   resolver.canAlignResize(
                       resizeStart: resizeStart,
                       boundary: naturalBoundary
                   ) {
                    candidates.append(TimelineClipAlignmentCandidate(
                        id: TimelineClipAlignmentID(
                            source: source,
                            target: .mediaEnd(object.id),
                            targetFrame: naturalBoundary
                        ),
                        initialX: CGFloat(originBoundary) * pxPerFrame,
                        defaultX: CGFloat(unalignedBoundary) * pxPerFrame,
                        alignedX: CGFloat(naturalBoundary) * pxPerFrame,
                        alignedTranslationX: CGFloat(naturalBoundary - originBoundary) * pxPerFrame
                    ))
                }
            }

        case .keyframe:
            return []
        }

        candidates.sort {
            let firstDistance = abs($0.alignedX - $0.defaultX)
            let secondDistance = abs($1.alignedX - $1.defaultX)
            if firstDistance != secondDistance { return firstDistance < secondDistance }
            if $0.id.targetFrame != $1.id.targetFrame {
                return $0.id.targetFrame < $1.id.targetFrame
            }
            if $0.id.target != $1.id.target {
                return $0.id.target < $1.id.target
            }
            return $0.id.source == .leadingEdge && $1.id.source == .trailingEdge
        }
        return candidates
    }

    private func apply(
        _ resolution: TimelineObjectDragResolution,
        for mode: TimelineClipPanMode
    ) {
        guard let anchor = resolution.anchor else { return }
        activeDragResolution = resolution
        model.timelineDragResolution = resolution
        moveTranslation.height = CGFloat(
            anchor.layerIndex + 1 - dragOriginLayerNumber
        ) * TimelineLayout.rowHeight
        switch mode {
        case .move:
            moveTranslation.width = CGFloat(anchor.object.startFrame - dragOriginStart) * pxPerFrame
            leadingResizeTranslation = 0
            trailingResizeTranslation = 0
        case .resizeStart:
            moveTranslation.width = 0
            leadingResizeTranslation = CGFloat(anchor.object.startFrame - dragOriginStart) * pxPerFrame
            trailingResizeTranslation = 0
        case .resizeEnd:
            moveTranslation.width = 0
            leadingResizeTranslation = 0
            let originEnd = dragOriginStart + dragOriginDuration
            trailingResizeTranslation = CGFloat(anchor.object.endFrame - originEnd) * pxPerFrame
        case .keyframe:
            break
        }
    }

    private func initialPanFeedback(for mode: TimelineClipPanMode) -> TimelineClipPanFeedback {
        let originEnd = dragOriginStart + dragOriginDuration
        let boundary: Int
        switch mode {
        case .move, .resizeStart:
            boundary = dragOriginStart
        case .resizeEnd:
            boundary = originEnd
        case .keyframe:
            return .none
        }
        return TimelineClipPanFeedback(
            horizontalDetent: TimelineClipPanDetent(
                axis: .horizontal,
                id: boundary
            ),
            verticalDetent: TimelineClipPanDetent(
                axis: .vertical,
                id: dragOriginLayerNumber
            )
        )
    }

    private func panFeedback(
        for resolution: TimelineObjectDragResolution,
        mode: TimelineClipPanMode,
        alignment: TimelineClipAlignmentCandidate?
    ) -> TimelineClipPanFeedback {
        guard let anchor = resolution.anchor else { return .none }
        let boundary: Int
        switch mode {
        case .move, .resizeStart:
            boundary = anchor.object.startFrame
        case .resizeEnd:
            boundary = anchor.object.endFrame
        case .keyframe:
            return .none
        }
        let layerNumber = anchor.layerIndex + 1
        return TimelineClipPanFeedback(
            horizontalDetent: TimelineClipPanDetent(
                axis: .horizontal,
                id: boundary
            ),
            verticalDetent: TimelineClipPanDetent(
                axis: .vertical,
                id: layerNumber
            ),
            magneticAlignmentID: alignment?.id
        )
    }

    private func handlePrimaryClick(at point: CGPoint, modifierFlags: NSEvent.ModifierFlags) {
        if modifierFlags.contains(.option) {
            toggleKeyframe(atContentX: point.x)
        } else if !modifierFlags.intersection([.command, .shift]).isEmpty {
            model.toggleSelection(object.id)
        } else {
            model.select(object.id)
        }
    }

    private func toggleKeyframe(atContentX x: CGFloat) {
        let local = max(0, min(
            object.durationFrame,
            deltaFrames(x)
        ))
        if let absoluteStart = model.absoluteStartFrame(of: object.id) {
            model.toggleKeyframe(
                clickedObjectID: object.id,
                absoluteFrame: absoluteStart + local
            )
        }
    }

    private func resetPanState() {
        let wasDragging = isDragging || panMode != nil
        isDragging = false
        panMode = nil
        moveTranslation = .zero
        leadingResizeTranslation = 0
        trailingResizeTranslation = 0
        activeDragResolution = nil
        if wasDragging {
            model.timelineDragResolution = nil
            onDraggingObjectChanged(nil)
        }
    }

    private func beginDragIfNeeded() {
        guard !isDragging else { return }
        isDragging = true
        dragOriginStart = object.startFrame
        dragOriginDuration = object.durationFrame
        dragOriginLayerNumber = layerNumber
        onDraggingObjectChanged(object.id)
    }

    private func deltaFrames(_ translation: CGFloat) -> Int {
        Int((translation / pxPerFrame).rounded())
    }

    private func deltaLayers(_ translation: CGFloat) -> Int {
        Int((translation / TimelineLayout.rowHeight).rounded())
    }

    private var displayName: String { WalavideoObjectDisplayName.displayName(for: object) }
}

/// 元素材の実サンプル。音量・ミュート・パンは反映せず、速度の時間写像だけ反映する。
struct TimelineWaveform: NSViewRepresentable {
    let object: Object
    let speed: SpeedCurve
    let pointsPerFrame: CGFloat
    let waveform: AudioWaveform
    let sourceDuration: Double?
    let frameRate: Double

    func makeNSView(context: Context) -> TimelineWaveformNSView {
        TimelineWaveformNSView(waveform: self)
    }

    func updateNSView(_ view: TimelineWaveformNSView, context: Context) {
        view.waveform = self
        view.needsDisplay = true
    }
}

final class TimelineWaveformNSView: NSView {
    var waveform: TimelineWaveform

    init(waveform: TimelineWaveform) {
        self.waveform = waveform
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let size = bounds.size
        let source = waveform.waveform
        // AppKit also requests offscreen pixels to cache for responsive scrolling.
        let rect = dirtyRect.intersection(bounds)
        guard !source.isEmpty, size.width > 0, size.height > 0, !rect.isEmpty else { return }
        let object = waveform.object
        let fps = max(1, waveform.frameRate)
        let objectDuration = Double(object.durationFrame) / fps
        let inset = min(3, max(0, (size.width - 1) / 2))
        // Bin boundaries follow timeline time. The first and last visible strokes also
        // cover the inset, so even a clip narrower than one bin shows its true peak.
        let spacing: CGFloat = 2
        let count = max(1, Int(ceil((size.width - 2 * inset) / spacing)))
        let first = max(0, Int(floor((rect.minX - inset - 1) / spacing)))
        let end = min(count, Int(ceil((rect.maxX - inset + 1) / spacing)) + 1)
        guard first < end else { return }
        func sourceTime(_ index: Int) -> Double {
            let x = index == 0 ? 0 : inset + CGFloat(index) * spacing
            let time = index == count ? objectDuration : min(objectDuration, x / waveform.pointsPerFrame / fps)
            return object.unwrappedMediaSourceTime(localTime: time, durationSeconds: objectDuration, speed: waveform.speed)
        }
        let halfPixel = convertFromBacking(NSSize(width: 1, height: 1)).height / 2
        let path = NSBezierPath()
        let holdsLastFrame = object.mediaParams?.tailMode != .loop
        var next = sourceTime(first)
        for index in first..<end {
            // Each line shows the true peak of the source played until the next line.
            let start = next
            next = sourceTime(index + 1)
            let peak: Float
            if let sourceDuration = waveform.sourceDuration, sourceDuration > 0 {
                if holdsLastFrame {
                    // Same as the audio: nothing plays after the source end with a held last frame.
                    guard start < sourceDuration else { continue }
                    peak = source.peak(from: start, to: min(next, sourceDuration))
                } else if next - start >= sourceDuration {
                    peak = source.peak(from: 0, to: sourceDuration)
                } else {
                    let wrapped = start.truncatingRemainder(dividingBy: sourceDuration)
                    let wrappedEnd = wrapped + next - start
                    peak = wrappedEnd <= sourceDuration
                        ? source.peak(from: wrapped, to: wrappedEnd)
                        : max(source.peak(from: wrapped, to: sourceDuration),
                              source.peak(from: 0, to: wrappedEnd - sourceDuration))
                }
            } else {
                peak = source.peak(from: start, to: next)
            }
            guard peak > 0 else { continue }
            let amplitude = max(halfPixel, CGFloat(peak) * size.height * 0.44)
            let x = min(inset + CGFloat(index) * spacing + 0.5, size.width - inset - min(1, size.width) / 2)
            path.move(to: CGPoint(x: x, y: size.height / 2 - amplitude))
            path.line(to: CGPoint(x: x, y: size.height / 2 + amplitude))
        }
        NSColor.secondaryLabelColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

extension Object {
    /// 利用者が選んだ色をOSの階層スタイルで薄く敷き、前景はシステム色に任せる。タイムラインとリンク図で共通。
    var walavideoFill: AnyShapeStyle {
        let color = Color(self.color)
        return isHidden ? AnyShapeStyle(color.quinary) : AnyShapeStyle(color.tertiary)
    }
}

/// "Add Object" > "Variable", as in the add-object menu, over the object's time, so that linking the
/// variable to the object's fields keeps their look. The clip's and the link diagram's menus show it.
struct WalavideoAddVariableMenu: View {
    let object: Object
    let model: EditorModel

    var body: some View {
        Menu(WStrings.addObject) {
            Button(ObjectKind.variable.displayName) {
                model.insertEmptyObject(kind: .variable, preferredStartFrame: object.startFrame,
                                        durationFrame: object.durationFrame, preferredLayerID: nil)
            }
        }
    }
}
