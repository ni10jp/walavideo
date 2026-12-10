import AppKit
import SwiftUI

enum TimelineClipAlignmentSource: Hashable {
    case leadingEdge
    case trailingEdge
}

struct TimelineClipAlignmentID: Hashable {
    var source: TimelineClipAlignmentSource
    var target: TimelineMagnetTarget
    var targetFrame: Int
}

struct TimelineClipAlignmentCandidate {
    var id: TimelineClipAlignmentID
    var initialX: CGFloat
    var defaultX: CGFloat
    var alignedX: CGFloat
    var alignedTranslationX: CGFloat
}

enum TimelineClipDetentAxis: Hashable {
    case horizontal
    case vertical
}

struct TimelineClipPanDetent {
    var axis: TimelineClipDetentAxis
    var id: Int
}

struct TimelineClipPanFeedback {
    var horizontalDetent: TimelineClipPanDetent?
    var verticalDetent: TimelineClipPanDetent?
    var magneticAlignmentID: TimelineClipAlignmentID?

    static let none = TimelineClipPanFeedback()
}

/// クリップ表示と入力を一つのAppKitビュー階層へ集約するための内部設定。
struct TimelineClipInteractionConfiguration {
    var width: CGFloat
    var height: CGFloat
    var isSelected: Bool
    var accessibilityName: String
    var onSelect: () -> Void
    var keyframeCenters: [(id: UUID, point: CGPoint)]
    var timelineMagnification: CGFloat
    var alignmentCandidates: (CGPoint, TimelineClipPanMode) -> [TimelineClipAlignmentCandidate]
    var onPan: (
        NSGestureRecognizer.State,
        CGPoint?,
        TimelineClipPanMode,
        NSEvent.ModifierFlags,
        TimelineClipAlignmentCandidate?
    ) -> TimelineClipPanFeedback
    var onPrimaryClick: (CGPoint, NSEvent.ModifierFlags) -> Void
    var onMiddleClick: (CGPoint, NSEvent.ModifierFlags) -> Void
}

/// クリップの既存SwiftUI表示を子 `NSHostingView` として保持し、
/// ポインタ・パン・クリックを同じ親AppKit面へ集約する。
struct TimelineClipInteractionContainer<Content: View>: NSViewRepresentable {
    var configuration: TimelineClipInteractionConfiguration
    var content: Content

    init(
        configuration: TimelineClipInteractionConfiguration,
        @ViewBuilder content: () -> Content
    ) {
        self.configuration = configuration
        self.content = content()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(configuration: configuration)
    }

    func makeNSView(context: Context) -> TimelineClipInteractionNSView<Content> {
        let view = TimelineClipInteractionNSView(
            rootView: content,
            configuration: configuration
        )
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(
        _ nsView: TimelineClipInteractionNSView<Content>,
        context: Context
    ) {
        context.coordinator.update(configuration: configuration)
        nsView.update(content: content, configuration: configuration)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: TimelineClipInteractionNSView<Content>,
        context: Context
    ) -> CGSize? {
        CGSize(
            width: max(0, configuration.width),
            height: max(0, configuration.height)
        )
    }

    static func dismantleNSView(
        _ nsView: TimelineClipInteractionNSView<Content>,
        coordinator: Coordinator
    ) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, NSGestureRecognizerDelegate {
        private final class PanSession {
            let mode: TimelineClipPanMode
            let modifierFlags: NSEvent.ModifierFlags
            let documentView: NSView
            let detentHapticsEnabled: Bool
            let pointsPerFrame: CGFloat
            let feedbackFilter = NSAlignmentFeedbackFilter()
            let alignmentCandidates: (CGPoint, TimelineClipPanMode) -> [TimelineClipAlignmentCandidate]
            let onPan: (
                NSGestureRecognizer.State,
                CGPoint?,
                TimelineClipPanMode,
                NSEvent.ModifierFlags,
                TimelineClipAlignmentCandidate?
            ) -> TimelineClipPanFeedback
            var activeAlignmentID: TimelineClipAlignmentID?
            var lastAlignment: TimelineClipAlignmentCandidate?
            var lastPresentedAlignmentPositions: [TimelineClipAlignmentSource: CGFloat] = [:]
            var lastDetentIDs: [TimelineClipDetentAxis: Int] = [:]
            var horizontalCadenceProgress: CGFloat = 0.5

            init(
                mode: TimelineClipPanMode,
                modifierFlags: NSEvent.ModifierFlags,
                documentView: NSView,
                detentHapticsEnabled: Bool,
                pointsPerFrame: CGFloat,
                alignmentCandidates: @escaping (
                    CGPoint,
                    TimelineClipPanMode
                ) -> [TimelineClipAlignmentCandidate],
                onPan: @escaping (
                    NSGestureRecognizer.State,
                    CGPoint?,
                    TimelineClipPanMode,
                    NSEvent.ModifierFlags,
                    TimelineClipAlignmentCandidate?
                ) -> TimelineClipPanFeedback
            ) {
                self.mode = mode
                self.modifierFlags = modifierFlags
                self.documentView = documentView
                self.detentHapticsEnabled = detentHapticsEnabled
                self.pointsPerFrame = pointsPerFrame
                self.alignmentCandidates = alignmentCandidates
                self.onPan = onPan
            }
        }

        private struct ClickSession {
            let location: CGPoint
            let modifierFlags: NSEvent.ModifierFlags
            let action: (CGPoint, NSEvent.ModifierFlags) -> Void
        }

        private var configuration: TimelineClipInteractionConfiguration
        private weak var interactionView: TimelineClipInteractionNSView<Content>?
        private weak var panRecognizer: NSPanGestureRecognizer?
        private weak var primaryClickRecognizer: NSClickGestureRecognizer?
        private weak var middleClickRecognizer: NSClickGestureRecognizer?
        private var panSession: PanSession?
        private var primaryClickSession: ClickSession?
        private var middleClickSession: ClickSession?

        init(configuration: TimelineClipInteractionConfiguration) {
            self.configuration = configuration
        }

        func attach(to view: TimelineClipInteractionNSView<Content>) {
            interactionView = view

            let pan = NSPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.buttonMask = 0x1
            pan.delaysPrimaryMouseButtonEvents = true
            pan.delegate = self
            pan.name = "walavideo timeline clip pan"
            view.addGestureRecognizer(pan)
            panRecognizer = pan

            let primaryClick = NSClickGestureRecognizer(
                target: self,
                action: #selector(handlePrimaryClick(_:))
            )
            primaryClick.buttonMask = 0x1
            primaryClick.delegate = self
            primaryClick.name = "walavideo timeline clip primary click"
            view.addGestureRecognizer(primaryClick)
            primaryClickRecognizer = primaryClick

            let middleClick = NSClickGestureRecognizer(
                target: self,
                action: #selector(handleMiddleClick(_:))
            )
            middleClick.buttonMask = 0x4
            middleClick.delegate = self
            middleClick.name = "walavideo timeline clip middle click"
            view.addGestureRecognizer(middleClick)
            middleClickRecognizer = middleClick

        }

        func update(configuration: TimelineClipInteractionConfiguration) {
            self.configuration = configuration
        }

        func detach() {
            if let panSession {
                _ = panSession.onPan(
                    .cancelled,
                    nil,
                    panSession.mode,
                    panSession.modifierFlags,
                    nil
                )
            }
            panSession = nil
            primaryClickSession = nil
            middleClickSession = nil
            interactionView = nil
            panRecognizer = nil
            primaryClickRecognizer = nil
            middleClickRecognizer = nil
        }

        func gestureRecognizer(
            _ gestureRecognizer: NSGestureRecognizer,
            shouldAttemptToRecognizeWith event: NSEvent
        ) -> Bool {
            guard let interactionView else { return false }
            if let scrollView = interactionView.enclosingScrollView {
                interactionView.window?.makeFirstResponder(scrollView)
            }
            let location = interactionView.convert(event.locationInWindow, from: nil)

            if gestureRecognizer === panRecognizer {
                let mode = TimelineClipInteraction.panMode(
                    startLocation: location,
                    clipSize: interactionView.bounds.size,
                    allowsResize: configuration.isSelected,
                    keyframeCenters: configuration.keyframeCenters
                )
                guard let documentView = interactionView.enclosingScrollView?.documentView
                else {
                    panSession = nil
                    return false
                }
                // ポインタ進入通知より先にマウスダウンが届く場合も、
                // 伸縮開始と同じ実ハンドルの純正カーソルを必ず一致させる。
                interactionView.applyResizeCursor(for: mode)
                panSession = PanSession(
                    mode: mode,
                    modifierFlags: event.modifierFlags,
                    documentView: documentView,
                    detentHapticsEnabled: configuration.timelineMagnification >= 15,
                    pointsPerFrame: TimelineLayout.defaultPxPerFrame
                        * configuration.timelineMagnification,
                    alignmentCandidates: configuration.alignmentCandidates,
                    onPan: configuration.onPan
                )
                return true
            }

            if gestureRecognizer === primaryClickRecognizer {
                primaryClickSession = ClickSession(
                    location: location,
                    modifierFlags: event.modifierFlags,
                    action: configuration.onPrimaryClick
                )
                return true
            }

            if gestureRecognizer === middleClickRecognizer {
                middleClickSession = ClickSession(
                    location: location,
                    modifierFlags: event.modifierFlags,
                    action: configuration.onMiddleClick
                )
                return true
            }

            return false
        }

        func gestureRecognizer(
            _ gestureRecognizer: NSGestureRecognizer,
            shouldRequireFailureOf otherGestureRecognizer: NSGestureRecognizer
        ) -> Bool {
            gestureRecognizer === primaryClickRecognizer
                && otherGestureRecognizer === panRecognizer
        }

        @objc private func handlePan(_ recognizer: NSPanGestureRecognizer) {
            guard let session = panSession else { return }
            let translation = recognizer.translation(in: session.documentView)
            let velocity = recognizer.velocity(in: session.documentView)
            let point = CGPoint(x: translation.x, y: translation.y)
            session.feedbackFilter.update(withPanRecognizer: recognizer)

            let alignment = recognizer.state == .changed
                ? resolvedAlignment(for: point, session: session)
                : nil
            let feedback = session.onPan(
                recognizer.state,
                point,
                session.mode,
                session.modifierFlags,
                recognizer.state == .ended ? session.lastAlignment : alignment
            )
            performFeedback(
                feedback: feedback,
                session: session,
                state: recognizer.state,
                velocity: velocity
            )
            if recognizer.state == .ended
                || recognizer.state == .cancelled
                || recognizer.state == .failed {
                panSession = nil
            }
        }

        private func resolvedAlignment(
            for translation: CGPoint,
            session: PanSession
        ) -> TimelineClipAlignmentCandidate? {
            if case .keyframe = session.mode { return nil }
            let candidates = session.alignmentCandidates(translation, session.mode)
            var accepted: TimelineClipAlignmentCandidate?
            for candidate in candidates {
                let previousX = session.lastPresentedAlignmentPositions[candidate.id.source]
                    ?? candidate.initialX
                if session.feedbackFilter.alignmentFeedbackTokenForHorizontalMovement(
                    in: session.documentView,
                    previousX: previousX,
                    alignedX: candidate.alignedX,
                    defaultX: candidate.defaultX
                ) != nil {
                    accepted = candidate
                    break
                }
            }
            let acceptedOffset = accepted.map { $0.alignedX - $0.defaultX } ?? 0
            for source in [TimelineClipAlignmentSource.leadingEdge, .trailingEdge] {
                guard let defaultX = candidates.first(where: { $0.id.source == source })?.defaultX
                else { continue }
                session.lastPresentedAlignmentPositions[source] = defaultX + acceptedOffset
            }
            session.lastAlignment = accepted
            return accepted
        }

        private func performFeedback(
            feedback: TimelineClipPanFeedback,
            session: PanSession,
            state: NSGestureRecognizer.State,
            velocity: CGPoint
        ) {
            let detents = [feedback.horizontalDetent, feedback.verticalDetent].compactMap { $0 }
            defer {
                for detent in detents {
                    session.lastDetentIDs[detent.axis] = detent.id
                }
            }
            guard state == .changed else { return }
            let changedAxes = Set(detents.compactMap { detent in
                session.lastDetentIDs[detent.axis] == detent.id ? nil : detent.axis
            })

            if let alignmentID = feedback.magneticAlignmentID {
                let isNewAlignment = session.activeAlignmentID != alignmentID
                session.activeAlignmentID = alignmentID
                if isNewAlignment {
                    NSHapticFeedbackManager.defaultPerformer.perform(
                        .alignment,
                        performanceTime: .now
                    )
                    return
                }
                // 吸着中に抑止するのは横の通常目盛りだけ。
                // 同じ吸着位置のままレイヤーが変わった場合は、レイヤー触覚を残す。
                if changedAxes.contains(.vertical) {
                    NSHapticFeedbackManager.defaultPerformer.perform(
                        .generic,
                        performanceTime: .now
                    )
                }
                return
            }

            session.activeAlignmentID = nil
            if changedAxes.contains(.vertical) {
                NSHapticFeedbackManager.defaultPerformer.perform(
                    .generic,
                    performanceTime: .now
                )
                return
            }
            guard session.detentHapticsEnabled,
                  changedAxes.contains(.horizontal),
                  shouldPerformHorizontalDetent(
                    velocity: velocity,
                    session: session
                  ) else { return }
            NSHapticFeedbackManager.defaultPerformer.perform(
                .generic,
                performanceTime: .now
            )
        }

        /// AppKitの速度値だけを使い、速い操作ほど要求頻度を滑らかに下げる。
        private func shouldPerformHorizontalDetent(
            velocity: CGPoint,
            session: PanSession
        ) -> Bool {
            let pointsPerDetent = max(0.0001, session.pointsPerFrame)
            let pointsPerSecond = abs(velocity.x)
            let referenceDetentsPerSecond: CGFloat = 10
            let speed = pointsPerSecond / pointsPerDetent
            let normalizedSpeed = speed / referenceDetentsPerSecond
            let cadenceWeight = 1 / (1 + normalizedSpeed * normalizedSpeed)
            var progress = session.horizontalCadenceProgress
            progress += cadenceWeight
            if progress >= 1 {
                session.horizontalCadenceProgress = progress - 1
                return true
            }
            session.horizontalCadenceProgress = progress
            return false
        }

        @objc private func handlePrimaryClick(_ recognizer: NSClickGestureRecognizer) {
            guard recognizer.state == .ended,
                  let session = primaryClickSession
            else { return }
            primaryClickSession = nil
            session.action(session.location, session.modifierFlags)
        }

        @objc private func handleMiddleClick(_ recognizer: NSClickGestureRecognizer) {
            guard recognizer.state == .ended,
                  let session = middleClickSession
            else { return }
            middleClickSession = nil
            session.action(session.location, session.modifierFlags)
        }
    }
}

/// 表示とAppKit認識器を同じ実寸で所有する単一AppKit面。
final class TimelineClipInteractionNSView<Content: View>: NSView {
    private let hostingView: TimelineClipContentHostingView<Content>
    private let leadingHandle: TimelineClipCursorHandleNSView
    private let trailingHandle: TimelineClipCursorHandleNSView
    private var showsResizeHandles: Bool
    private var onSelect: () -> Void

    init(rootView: Content, configuration: TimelineClipInteractionConfiguration) {
        hostingView = TimelineClipContentHostingView(rootView: rootView)
        leadingHandle = TimelineClipCursorHandleNSView(position: .left)
        trailingHandle = TimelineClipCursorHandleNSView(position: .right)
        showsResizeHandles = configuration.isSelected
        onSelect = configuration.onSelect
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(configuration.accessibilityName)
        setAccessibilitySelected(configuration.isSelected)
        hostingView.sizingOptions = []
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        addSubview(hostingView)
        addSubview(leadingHandle)
        addSubview(trailingHandle)
        updateHandleVisibility()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    func update(content: Content, configuration: TimelineClipInteractionConfiguration) {
        hostingView.rootView = content
        onSelect = configuration.onSelect
        setAccessibilityLabel(configuration.accessibilityName)
        setAccessibilitySelected(configuration.isSelected)
        let nextShowsResizeHandles = configuration.isSelected
        if showsResizeHandles != nextShowsResizeHandles {
            showsResizeHandles = nextShowsResizeHandles
            updateHandleVisibility()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        window?.makeFirstResponder(enclosingScrollView)
        onSelect()
        return true
    }

    override func layout() {
        super.layout()
        hostingView.frame = bounds
        let regions = TimelineClipInteraction.resizeHandleRegions(in: bounds.size)
        updateFrame(of: leadingHandle, to: regions.leading)
        updateFrame(of: trailingHandle, to: regions.trailing)
    }

    private func updateFrame(of handle: NSView, to frame: NSRect) {
        guard handle.frame != frame else { return }
        handle.frame = frame
    }

    private func updateHandleVisibility() {
        leadingHandle.setActive(showsResizeHandles)
        trailingHandle.setActive(showsResizeHandles)
    }

    func applyResizeCursor(for mode: TimelineClipPanMode) {
        switch mode {
        case .resizeStart:
            leadingHandle.applyCursor()
        case .resizeEnd:
            trailingHandle.applyCursor()
        case .move, .keyframe:
            break
        }
    }
}

/// クリップ表示上のホイールを既存のタイムライン `NSScrollView` へそのまま渡す。
final class TimelineClipContentHostingView<Content: View>: NSHostingView<Content> {
    /// 子表示上のホイールを既存のタイムライン `NSScrollView` へそのまま渡す。
    override func scrollWheel(with event: NSEvent) {
        guard let scrollView = enclosingScrollView else {
            super.scrollWheel(with: event)
            return
        }
        scrollView.scrollWheel(with: event)
    }
}

/// 表示中の2×12 ptピルを描く7×20 pt実ハンドル。
/// 同じビューが伸縮開始と純正カーソル矩形も所有する。
/// ジェスチャーは公式仕様どおり親コンテナの認識器へ届く。
final class TimelineClipCursorHandleNSView: NSView {
    private let cursor: NSCursor
    private let position: NSCursor.FrameResizePosition
    private var cursorTrackingArea: NSTrackingArea?

    init(position: NSCursor.FrameResizePosition) {
        self.position = position
        cursor = NSCursor.frameResize(position: position, directions: .all)
        super.init(frame: .zero)
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }

    override func mouseEntered(with event: NSEvent) {
        guard !isHidden else { return }
        applyCursor()
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
        super.mouseExited(with: event)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, NSCursor.current == cursor {
            NSCursor.arrow.set()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    func applyCursor() {
        cursor.set()
    }

    func setActive(_ isActive: Bool) {
        if !isActive, NSCursor.current == cursor {
            NSCursor.arrow.set()
        }
        isHidden = !isActive
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // `.inVisibleRect` はAppKitが移動・サイズ・クリップへ自動追従する。
        // 更新通知のたびに作り直すと、ポインタ進入中にも追跡セッションが
        // リセットされ続け、`cursorUpdate(with:)` が配送されない。
        guard cursorTrackingArea == nil else { return }
        let trackingArea = NSTrackingArea(
            rect: .zero,
            options: [
                .mouseEnteredAndExited,
                .activeInKeyWindow,
                .inVisibleRect,
            ],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        cursorTrackingArea = trackingArea
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !isHidden else { return }
        let pillSize = NSSize(
            width: TimelineClipInteraction.resizeHandlePillWidth,
            height: TimelineClipInteraction.resizeHandlePillHeight
        )
        // 6 ptの左右枠の中心X（左3 pt／右 width - 3 pt）とピルの長軸を一致させる。
        let centerOffset: CGFloat = position == .left ? -0.5 : 0.5
        let pillRect = NSRect(
            x: bounds.midX - pillSize.width / 2 + centerOffset,
            y: bounds.midY - pillSize.height / 2,
            width: pillSize.width,
            height: pillSize.height
        )
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // OSの文字色の選択枠と区別する。
        context.setFillColor(NSColor.textBackgroundColor.cgColor)
        context.addPath(Capsule(style: .continuous).path(in: pillRect).cgPath)
        context.fillPath()
    }

}
