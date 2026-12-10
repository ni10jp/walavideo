import AppKit
import SwiftUI
import WalavideoCore

/// タイムライン軌道のスクロール本体（唯一のユーザースクロール）。
///
/// ## 契約（macOS 26 / AppKit Scroll View Guide）
/// 1. `sizeThatFits` はビューポートのみ。
/// 2. `documentView.frame` ＝描画寸法。論理サイズがビューポート未満のときだけ底上げ。
/// 3. 従属ヘッダーは公式 Synchronizing Scroll Views どおり、
///    本体 `contentView` の `boundsDidChange` を**同ターンで** `scroll(to:)`（SwiftUI Observable 経由禁止）。
///    ルーラーは viewport 固定描画＋ `scrollOriginX` ミラー（全幅 document は高ズームで止まる）。
/// 4. `tile()` enforcer は document **サイズだけ**書き戻す。origin は触らない（elasticity を壊して分離する）。
/// 5. `rootView` は make 時のみ。描画は `.frame`＝hosting frame（`sizingOptions = []` の中央寄せ回避）。
struct TimelineTrackNSScrollView: NSViewRepresentable {
    var viewportWidth: CGFloat
    var viewportHeight: CGFloat
    var documentWidth: CGFloat
    var documentHeight: CGFloat
    var totalFrames: Int
    var model: EditorModel
    let scrollBridge: TimelineScrollBridge
    var buttonZoomAnchorRequest: TimelineButtonZoomAnchorRequest
    var onMediaDropTargetedChange: ((Bool) -> Void)?
    var onMediaDrop: (([URL]) -> Void)?
    var onMagnifyDelta: (CGFloat) -> CGFloat

    func makeCoordinator() -> Coordinator {
        Coordinator(
            scrollBridge: scrollBridge,
            onMagnifyDelta: onMagnifyDelta,
            onMediaDropTargetedChange: onMediaDropTargetedChange,
            onMediaDrop: onMediaDrop
        )
    }

    func makeNSView(context: Context) -> TimelineScrollContainer {
        let container = TimelineScrollContainer(frame: .zero)
        configureObjectClipboard(on: container)
        context.coordinator.configureObjectInsertion(model: model)
        let size = resolvedDocumentSize
        context.coordinator.prepareCanvasSize(size)
        context.coordinator.playheadFrame = max(0, model.currentFrame)
        context.coordinator.pxPerFrame = model.timelinePxPerFrame
        context.coordinator.scrollView?.pxPerFrame = context.coordinator.pxPerFrame
        let maximumFrame = max(0, totalFrames - 1)
        context.coordinator.onPlayheadSeek = { [model] frame in
            model.setPlayhead(frame: frame, maximumFrame: maximumFrame)
        }

        let root = TimelineTrackDocumentRoot(
            model: model,
            canvasSize: context.coordinator.canvasSize
        )
        context.coordinator.install(in: container, root: root)
        context.coordinator.scrollView?.pxPerFrame = context.coordinator.pxPerFrame
        context.coordinator.applyDocumentSize(size, clampOriginToDocument: false)
        context.coordinator.layoutPlayhead()
        return container
    }

    func updateNSView(_ container: TimelineScrollContainer, context: Context) {
        configureObjectClipboard(on: container)
        context.coordinator.configureObjectInsertion(model: model)
        context.coordinator.onMagnifyDelta = onMagnifyDelta
        context.coordinator.onMediaDropTargetedChange = onMediaDropTargetedChange
        context.coordinator.onMediaDrop = onMediaDrop
        container.configureMediaDrop(
            onTargetedChange: onMediaDropTargetedChange,
            onDrop: onMediaDrop
        )
        context.coordinator.playheadFrame = max(0, model.currentFrame)
        if let request = buttonZoomAnchorRequest.consume() {
            context.coordinator.scrollView?.prepareFrameMagnificationAnchor(
                frame: request.frame,
                oldPxPerFrame: request.oldPxPerFrame,
                newPxPerFrame: request.newPxPerFrame
            )
        }
        context.coordinator.pxPerFrame = model.timelinePxPerFrame
        context.coordinator.scrollView?.pxPerFrame = context.coordinator.pxPerFrame
        let maximumFrame = max(0, totalFrames - 1)
        context.coordinator.onPlayheadSeek = { [model] frame in
            model.setPlayhead(frame: frame, maximumFrame: maximumFrame)
        }

        let size = resolvedDocumentSize
        if context.coordinator.needsDocumentUpdate(to: size) {
            context.coordinator.applyDocumentSize(size, clampOriginToDocument: true)
        }
        context.coordinator.scrollView?.applyPendingMagnificationOrigin()
        context.coordinator.layoutPlayhead()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: TimelineScrollContainer,
        context: Context
    ) -> CGSize? {
        let width = proposal.width ?? max(viewportWidth, 1)
        let height = proposal.height ?? max(viewportHeight, 1)
        return CGSize(width: max(width, 1), height: max(height, 1))
    }

    static func dismantleNSView(_ nsView: TimelineScrollContainer, coordinator: Coordinator) {
        nsView.configureMediaDrop(onTargetedChange: nil, onDrop: nil)
        nsView.configureObjectClipboard(
            canCopy: nil,
            canPaste: nil,
            copy: nil,
            paste: nil,
            cut: nil
        )
        coordinator.detach()
    }

    private func configureObjectClipboard(on container: TimelineScrollContainer) {
        container.configureObjectClipboard(
            canCopy: { [model] in
                model.canCopySelectedObjects()
            },
            canPaste: { [model] in
                model.canPasteObjects()
            },
            copy: { [model] in
                model.copySelectedObjects()
            },
            paste: { [model] in
                model.pasteObjects()
            },
            cut: { [model] in
                model.cutSelectedObjects()
            }
        )
    }

    private var resolvedDocumentSize: CGSize {
        CGSize(
            width: max(documentWidth, max(viewportWidth, 1)),
            height: max(documentHeight, max(viewportHeight, 1))
        )
    }

    @MainActor
    final class Coordinator {
        let scrollBridge: TimelineScrollBridge
        var onMagnifyDelta: (CGFloat) -> CGFloat
        var onMediaDropTargetedChange: ((Bool) -> Void)?
        var onMediaDrop: (([URL]) -> Void)?
        var onPlayheadSeek: (Int) -> Void = { _ in }
        var playheadFrame: Int = 0
        var pxPerFrame: CGFloat = TimelineLayout.defaultPxPerFrame
        let canvasSize = TimelineTrackCanvasSize()

        private var hostingView: TimelineTrackHostingView<TimelineTrackDocumentRoot>?
        private var documentView: TimelineScrollDocumentView?
        var scrollView: TimelineTrackScrollNSView?
        private var playheadOverlay: TimelinePlayheadOverlay?
        private var boundsObserver: NSObjectProtocol?
        private var isUpdatingDocumentSize = false
        private var lastAppliedSize: CGSize = .zero
        private weak var objectInsertionModel: EditorModel?

        init(
            scrollBridge: TimelineScrollBridge,
            onMagnifyDelta: @escaping (CGFloat) -> CGFloat,
            onMediaDropTargetedChange: ((Bool) -> Void)?,
            onMediaDrop: (([URL]) -> Void)?
        ) {
            self.scrollBridge = scrollBridge
            self.onMagnifyDelta = onMagnifyDelta
            self.onMediaDropTargetedChange = onMediaDropTargetedChange
            self.onMediaDrop = onMediaDrop
        }

        func prepareCanvasSize(_ size: CGSize) {
            canvasSize.width = size.width
            canvasSize.height = size.height
        }

        func configureObjectInsertion(model: EditorModel) {
            objectInsertionModel = model
            documentView?.selectionModel = model
        }

        func needsDocumentUpdate(to size: CGSize) -> Bool {
            abs(size.width - lastAppliedSize.width) > 0.5
                || abs(size.height - lastAppliedSize.height) > 0.5
        }

        private func emptyAreaContextMenu(for event: NSEvent) -> NSMenu? {
            guard let model = objectInsertionModel,
                  let documentView else { return nil }
            let point = documentView.convert(event.locationInWindow, from: nil)
            guard point.x >= 0, point.y >= 0 else { return nil }

            let frame = TimelineLayout.frame(atX: point.x, pxPerFrame: pxPerFrame)
            let rowIndex = Int(point.y / TimelineLayout.rowHeight)
            let layers = model.editingTimeline.layers

            if layers.indices.contains(rowIndex),
               layers[rowIndex].objects.contains(where: {
                   $0.startFrame <= frame && frame < $0.endFrame
               }) {
                return nil
            }

            let preferredLayerID = layers.indices.contains(rowIndex)
                ? layers[rowIndex].id
                : nil
            return objectInsertionMenu(
                model: model,
                preferredStartFrame: frame,
                preferredLayerID: preferredLayerID,
                preferredLayerNumber: rowIndex + 1
            )
        }

        func objectInsertionMenu(
            model: EditorModel,
            preferredStartFrame: Int,
            preferredLayerID: UUID?,
            preferredLayerNumber: Int
        ) -> NSMenu {
            let menu = NSMenu()
            menu.addItem(ObjectInsertionMenuItem.addObjectMenuItem { [weak model] item in
                model?.insertEmptyObject(kind: item.kind, tachie: item.tachie,
                                         preferredStartFrame: preferredStartFrame,
                                         preferredLayerID: preferredLayerID,
                                         preferredLayerNumber: preferredLayerNumber)
            })
            return menu
        }

        func install(in container: TimelineScrollContainer, root: TimelineTrackDocumentRoot) {
            detach()
            container.configureMediaDrop(
                onTargetedChange: onMediaDropTargetedChange,
                onDrop: onMediaDrop
            )

            let scrollView = TimelineTrackScrollNSView(frame: container.bounds)
            scrollView.autoresizingMask = [.width, .height]
            scrollView.drawsBackground = false
            scrollView.borderType = .noBorder
            scrollView.hasVerticalScroller = true
            scrollView.hasHorizontalScroller = true
            scrollView.autohidesScrollers = true
            scrollView.allowsMagnification = false
            scrollView.usesPredominantAxisScrolling = false
            scrollView.horizontalScrollElasticity = .allowed
            scrollView.verticalScrollElasticity = .allowed
            scrollView.scrollerStyle = .overlay
            scrollView.automaticallyAdjustsContentInsets = false
            scrollView.contentInsets = NSEdgeInsets()
            scrollView.scrollerInsets = NSEdgeInsets()
            scrollView.contentView.postsBoundsChangedNotifications = true
            scrollView.pxPerFrame = pxPerFrame
            scrollView.magnifyHandler = { [weak self] delta in
                self?.onMagnifyDelta(delta) ?? TimelineLayout.defaultPxPerFrame
            }

            let hosting = TimelineTrackHostingView(rootView: root)
            hosting.contextMenuProvider = { [weak self] event in
                self?.emptyAreaContextMenu(for: event)
            }
            hosting.sizingOptions = []
            hosting.translatesAutoresizingMaskIntoConstraints = true
            let document = TimelineScrollDocumentView(frame: .zero)
            document.selectionModel = objectInsertionModel
            document.addSubview(hosting)
            // Left to right before the document is set, so the clip view starts at frame 0.
            scrollView.contentView.userInterfaceLayoutDirection = .leftToRight
            document.userInterfaceLayoutDirection = .leftToRight
            scrollView.documentView = document
            scrollView.documentSizeEnforcer = { [weak self] in
                self?.enforceDocumentMatchingClip()
            }

            // 再生ヘッドは document 外の viewport オーバーレイ（縦 overshoot でレイヤーと泣き別れしない）。
            let overlay = TimelinePlayheadOverlay(frame: .zero)
            overlay.onDragContentX = { [weak self] contentX in
                guard let self else { return }
                self.onPlayheadSeek(
                    TimelineLayout.frame(atX: contentX, pxPerFrame: self.pxPerFrame)
                )
            }

            container.addSubview(scrollView)
            container.addSubview(overlay)
            container.scrollView = scrollView
            container.layoutPlayheadHandler = { [weak self] in
                self?.layoutPlayhead()
            }

            self.scrollView = scrollView
            documentView = document
            hostingView = hosting
            playheadOverlay = overlay
            scrollBridge.trackScrollView = scrollView

            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.layoutPlayhead()
                    // ヘッダーは SynchroScroll、ルーラーは viewport 描画。両方ここから同ターンでミラー。
                    self?.scrollBridge.mirrorTrackOriginToSlaves()
                }
            }
            layoutPlayhead()
        }

        func detach() {
            if scrollBridge.trackScrollView === scrollView {
                scrollBridge.trackScrollView = nil
            }
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
                self.boundsObserver = nil
            }
            scrollView?.documentSizeEnforcer = nil
            scrollView?.magnifyHandler = nil
            (playheadOverlay?.superview as? TimelineScrollContainer)?
                .layoutPlayheadHandler = nil
            scrollView?.removeFromSuperview()
            playheadOverlay?.removeFromSuperview()
            scrollView = nil
            documentView = nil
            hostingView = nil
            playheadOverlay = nil
            lastAppliedSize = .zero
        }

        func layoutPlayhead() {
            guard let scrollView, let overlay = playheadOverlay else { return }
            let originX = scrollView.contentView.documentVisibleRect.origin.x
            let contentX = TimelineLayout.playheadX(forFrame: playheadFrame, pxPerFrame: pxPerFrame)
            overlay.scrollOriginX = originX
            overlay.setLineX(
                contentX - originX,
                viewportSize: scrollView.bounds.size
            )
        }

        func applyDocumentSize(_ size: CGSize, clampOriginToDocument: Bool) {
            guard let scrollView, let document = documentView, let hosting = hostingView else { return }
            // 実クリップ境界に合わせて底上げ（GeometryReader 推定より NSScrollView の実寸を優先）。
            let clip = scrollView.contentView.bounds.size
            let enforced = CGSize(
                width: max(size.width, max(clip.width, 1)),
                height: max(size.height, max(clip.height, 1))
            )
            // The first document starts at frame 0 in every language (AppKit starts a right-to-left clip view
            // at its right end).
            let isFirst = lastAppliedSize == .zero
            let origin = isFirst ? NSPoint(x: 0, y: scrollView.contentView.bounds.origin.y) : scrollView.contentView.bounds.origin
            isUpdatingDocumentSize = true
            lastAppliedSize = enforced
            canvasSize.width = enforced.width
            canvasSize.height = enforced.height
            scrollView.forcedDocumentSize = enforced
            document.frame = NSRect(origin: .zero, size: enforced)
            hosting.frame = NSRect(origin: .zero, size: enforced)
            hosting.layoutSubtreeIfNeeded()
            if clampOriginToDocument || isFirst {
                clampOrigin(origin, in: scrollView, documentSize: enforced)
            }
            isUpdatingDocumentSize = false
            scrollBridge.mirrorTrackOriginToSlaves()
            layoutPlayhead()
        }

        private func clampOrigin(
            _ origin: NSPoint,
            in scrollView: TimelineTrackScrollNSView,
            documentSize: CGSize
        ) {
            let visible = scrollView.contentView.bounds.size
            let clamped = NSPoint(
                x: min(max(origin.x, 0), max(0, documentSize.width - visible.width)),
                y: min(max(origin.y, 0), max(0, documentSize.height - visible.height))
            )
            guard scrollView.contentView.bounds.origin != clamped else { return }
            scrollView.contentView.scroll(to: clamped)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        /// `tile()` / `layout` 時: document を実クリップ未満にしない。origin は触らない。
        func enforceDocumentMatchingClip() {
            guard !isUpdatingDocumentSize,
                  let scrollView,
                  let document = documentView,
                  let hosting = hostingView
            else { return }
            var size = scrollView.forcedDocumentSize
            guard size.width > 1, size.height > 1 else { return }
            let clip = scrollView.contentView.bounds.size
            size.width = max(size.width, clip.width)
            size.height = max(size.height, clip.height)
            var changed = false
            if abs(size.width - scrollView.forcedDocumentSize.width) > 0.5
                || abs(size.height - scrollView.forcedDocumentSize.height) > 0.5
            {
                scrollView.forcedDocumentSize = size
                lastAppliedSize = size
                canvasSize.width = size.width
                canvasSize.height = size.height
                changed = true
            }
            if document.frame.size != size {
                document.frame = NSRect(origin: .zero, size: size)
                changed = true
            }
            if hosting.frame.size != size {
                hosting.frame = NSRect(origin: .zero, size: size)
                changed = true
            }
            if changed {
                hosting.layoutSubtreeIfNeeded()
            }
        }
    }
}

@Observable
final class TimelineTrackCanvasSize {
    var width: CGFloat = 1
    var height: CGFloat = 1
}

final class TimelineButtonZoomAnchorRequest {
    struct Request {
        let frame: Int
        let oldPxPerFrame: CGFloat
        let newPxPerFrame: CGFloat
    }

    private var pending: Request?

    func prepare(frame: Int, oldPxPerFrame: CGFloat, newPxPerFrame: CGFloat) {
        guard abs(oldPxPerFrame - newPxPerFrame) > 0.000_001 else {
            pending = nil
            return
        }
        pending = Request(
            frame: frame,
            oldPxPerFrame: oldPxPerFrame,
            newPxPerFrame: newPxPerFrame
        )
    }

    func consume() -> Request? {
        defer { pending = nil }
        return pending
    }
}

struct TimelineTrackDocumentRoot: View {
    @Bindable var model: EditorModel
    var canvasSize: TimelineTrackCanvasSize
    @State private var draggingObjectID: UUID?

    var body: some View {
        let width = max(canvasSize.width, 1)
        let height = max(canvasSize.height, 1)
        TimelineRowsTable(
            rowCount: max(model.editingTimeline.layers.count,
                TimelineLayout.coveringRowCount(viewportHeight: height)),
            spaceID: model.editingSpaceID,
            width: width,
            raisedRow: draggingObjectID.flatMap { model.layerNumber(containingObjectID: $0).map { $0 - 1 } }
        ) { row in
            TimelineTrackTableRow(row: row, model: model, canvasSize: canvasSize,
                draggingObjectID: $draggingObjectID)
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .ignoresSafeArea()
    }
}

private struct TimelineTrackTableRow: View {
    let row: Int
    @Bindable var model: EditorModel
    var canvasSize: TimelineTrackCanvasSize
    @Binding var draggingObjectID: UUID?

    var body: some View {
        if model.editingTimeline.layers.indices.contains(row) {
            let layer = model.editingTimeline.layers[row]
            TimelineTrackRowView(
                display: TimelineDisplayRow(TimelineRow(number: row + 1, layer: layer)),
                model: model, contentWidth: max(canvasSize.width, 1),
                pxPerFrame: model.timelinePxPerFrame, draggingObjectID: $draggingObjectID
            )
            .id(layer.id)
        } else {
            TimelineRowChrome.stripe(row + 1)
                .overlay {
                    TimelineGapShading(model: model, contentWidth: max(canvasSize.width, 1),
                                       pxPerFrame: model.timelinePxPerFrame)
                }
                .overlay(alignment: .bottom) { TimelineRowChrome.separator }
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { model.clearSelection() })
        }
    }
}

/// AppKit owns the visible-row lifecycle and reuses cells; the document keeps its full size.
private struct TimelineRowsTable<RowContent: View>: NSViewRepresentable {
    let rowCount: Int
    let spaceID: UUID
    let width: CGFloat
    var raisedRow: Int? = nil
    /// When set, a layer dragged from a row (its identifier as text) can be dropped between rows.
    var onDropLayer: ((UUID, Int) -> Void)? = nil
    @ViewBuilder var rowContent: (Int) -> RowContent

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> TimelineRowsTableView {
        let table = TimelineRowsTableView()
        table.headerView = nil
        table.style = .plain
        table.rowSizeStyle = .custom
        table.rowHeight = TimelineLayout.rowHeight
        table.intercellSpacing = .zero
        table.usesAutomaticRowHeights = false
        table.selectionHighlightStyle = .none
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .noColumnAutoresizing
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("walavideo.timeline.row"))
        column.minWidth = 1
        column.maxWidth = .greatestFiniteMagnitude
        column.width = width
        table.addTableColumn(column)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        if onDropLayer != nil { table.registerForDraggedTypes([TimelineLayerDrag.pasteboardType]) }
        return table
    }

    func updateNSView(_ table: TimelineRowsTableView, context: Context) {
        let previous = context.coordinator.parent
        context.coordinator.parent = self
        table.tableColumns[0].width = width
        if previous.rowCount != rowCount || previous.spaceID != spaceID {
            table.reloadData()
        }
        table.enumerateAvailableRowViews { view, row in
            view.layer?.zPosition = row == raisedRow ? 1 : 0
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: TimelineRowsTable
        init(parent: TimelineRowsTable) { self.parent = parent }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.rowCount }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let identifier = NSUserInterfaceItemIdentifier("walavideo.timeline.row")
            let content = parent.rowContent(row)
            if let host = tableView.makeView(withIdentifier: identifier, owner: self)
                as? TimelineTrackHostingView<RowContent> {
                host.rootView = content
                return host
            }
            let host = TimelineTrackHostingView(rootView: content)
            host.identifier = identifier
            host.sizingOptions = []
            return host
        }

        func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            guard parent.onDropLayer != nil, Self.layerID(in: info) != nil else { return [] }
            tableView.setDropRow(row, dropOperation: .above)
            return .move
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                       dropOperation: NSTableView.DropOperation) -> Bool {
            guard let onDropLayer = parent.onDropLayer, let id = Self.layerID(in: info) else { return false }
            onDropLayer(id, row)
            return true
        }

        private static func layerID(in info: any NSDraggingInfo) -> UUID? {
            TimelineLayerDrag.id(in: info.draggingPasteboard)
        }

        func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
            rowView.clipsToBounds = false
            rowView.wantsLayer = true
            rowView.layer?.zPosition = row == parent.raisedRow ? 1 : 0
        }
    }
}

private final class TimelineRowsTableView: NSTableView {
    override func menu(for event: NSEvent) -> NSMenu? {
        // The track document owns insertion menus; clip/header hosts own their own menus.
        enclosingScrollView?.documentView?.subviews.first?.menu(for: event)
    }
}

final class TimelineScrollContainer: NSView, NSUserInterfaceValidations {
    weak var scrollView: TimelineTrackScrollNSView?
    var layoutPlayheadHandler: (() -> Void)?
    private let mediaDrop = MediaFileDropTarget()
    private var canCopyObjects: (() -> Bool)?
    private var canPasteObjects: (() -> Bool)?
    private var copyObjects: (() -> Void)?
    private var pasteObjects: (() -> Void)?
    private var cutObjects: (() -> Void)?

    func configureObjectClipboard(
        canCopy: (() -> Bool)?,
        canPaste: (() -> Bool)?,
        copy: (() -> Void)?,
        paste: (() -> Void)?,
        cut: (() -> Void)?
    ) {
        canCopyObjects = canCopy
        canPasteObjects = canPaste
        copyObjects = copy
        pasteObjects = paste
        cutObjects = cut
    }

    @objc func copy(_ sender: Any?) {
        copyObjects?()
    }

    @objc func paste(_ sender: Any?) {
        pasteObjects?()
    }

    @objc func cut(_ sender: Any?) {
        cutObjects?()
    }

    func validateUserInterfaceItem(
        _ object: any NSValidatedUserInterfaceItem
    ) -> Bool {
        switch object.action {
        case #selector(copy(_:)), #selector(cut(_:)):
            return canCopyObjects?() ?? false
        case #selector(paste(_:)):
            return canPasteObjects?() ?? false
        default:
            return false
        }
    }

    func configureMediaDrop(
        onTargetedChange: ((Bool) -> Void)?,
        onDrop: (([URL]) -> Void)?
    ) {
        mediaDrop.configure(self, onTargetedChange: onTargetedChange, onDrop: onDrop)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { mediaDrop.update(sender) }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { mediaDrop.update(sender) }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { mediaDrop.clear() }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { mediaDrop.prepare(sender) }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { mediaDrop.perform(sender) }
    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) { mediaDrop.clear() }
    override func draggingEnded(_ sender: any NSDraggingInfo) { mediaDrop.clear() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func layout() {
        super.layout()
        scrollView?.frame = bounds
        scrollView?.documentSizeEnforcer?()
        layoutPlayheadHandler?()
    }
}

final class TimelineScrollDocumentView: NSView {
    weak var selectionModel: EditorModel?
    private var selectionStart: CGPoint?
    private var initialSelection: [UUID] = []
    private let selectionOutline = CAShapeLayer()

    override var isFlipped: Bool { true }
    // NSScrollView passes first responder status to its document view. Accepting it lets a timeline
    // click reach TimelineScrollContainer's copy/cut/paste through the standard responder chain.
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
              let model = selectionModel,
              let target = adjacentObject(keyCode: event.keyCode, model: model) else {
            super.keyDown(with: event)
            return
        }
        model.select(target.object.id)
        scrollToVisible(objectRect(for: target.object, row: target.row, pxPerFrame: model.timelinePxPerFrame))
    }

    private func adjacentObject(keyCode: UInt16, model: EditorModel) -> (row: Int, object: Object)? {
        let layers = model.editingTimeline.layers
        guard let selected = model.selectedObjectID else { return nil }
        for (row, layer) in layers.enumerated() {
            guard let object = layer.objects.first(where: { $0.id == selected }) else { continue }
            switch keyCode {
            case 123:
                return layer.objects.lazy.filter { $0.startFrame < object.startFrame }
                    .max(by: { $0.startFrame < $1.startFrame }).map { (row, $0) }
            case 124:
                return layer.objects.lazy.filter { $0.startFrame > object.startFrame }
                    .min(by: { $0.startFrame < $1.startFrame }).map { (row, $0) }
            case 125, 126:
                let destination = row + (keyCode == 125 ? 1 : -1)
                guard layers.indices.contains(destination) else { return nil }
                let frame = model.currentFrame
                return layers[destination].objects.first {
                    $0.startFrame <= frame && frame < $0.endFrame
                }.map { (destination, $0) }
            default:
                return nil
            }
        }
        return nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        if let event = NSApp.currentEvent, event.type == .leftMouseDown,
           event.modifierFlags.contains(.command), bounds.contains(local),
           let model = selectionModel,
           !containsObject(at: local, model: model) {
            return self
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        guard event.modifierFlags.contains(.command), let model = selectionModel else {
            super.mouseDown(with: event)
            return
        }
        window?.makeFirstResponder(enclosingScrollView)
        selectionStart = convert(event.locationInWindow, from: nil)
        initialSelection = model.selectedObjectIDs
        wantsLayer = true
        selectionOutline.fillColor = nil
        selectionOutline.strokeColor = NSColor.controlAccentColor.cgColor
        selectionOutline.zPosition = 1
        layer?.addSublayer(selectionOutline)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = selectionStart, let model = selectionModel else {
            super.mouseDragged(with: event)
            return
        }
        let end = convert(event.locationInWindow, from: nil)
        let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
            width: abs(end.x - start.x), height: abs(end.y - start.y))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionOutline.frame = rect
        selectionOutline.path = CGPath(rect: CGRect(origin: .zero, size: rect.size), transform: nil)
        CATransaction.commit()
        let originallySelected = Set(initialSelection)
        var selection = initialSelection
        let rowHeight = TimelineLayout.rowHeight
        let scale = model.timelinePxPerFrame
        for (row, layer) in model.editingTimeline.layers.enumerated() {
            let top = CGFloat(row) * rowHeight
            if top > rect.maxY { break }
            guard top + rowHeight >= rect.minY else { continue }
            for object in layer.objects
                where objectRect(for: object, row: row, pxPerFrame: scale).intersects(rect)
                && !originallySelected.contains(object.id) {
                selection.append(object.id)
            }
        }
        model.selectedObjectIDs = selection
    }

    override func mouseUp(with event: NSEvent) {
        guard selectionStart != nil else {
            super.mouseUp(with: event)
            return
        }
        mouseDragged(with: event)
        selectionStart = nil
        initialSelection = []
        selectionOutline.removeFromSuperlayer()
    }

    private func containsObject(at point: CGPoint, model: EditorModel) -> Bool {
        let layers = model.editingTimeline.layers
        let rowHeight = TimelineLayout.rowHeight
        guard point.y >= 0, point.y < CGFloat(layers.count) * rowHeight else { return false }
        let row = Int((point.y / rowHeight).rounded(.down))
        let scale = model.timelinePxPerFrame
        return layers[row].objects.contains {
            objectRect(for: $0, row: row, pxPerFrame: scale).contains(point)
        }
    }

    private func objectRect(for object: Object, row: Int, pxPerFrame: CGFloat) -> CGRect {
        CGRect(x: TimelineLayout.x(forFrame: object.startFrame, pxPerFrame: pxPerFrame),
               y: CGFloat(row) * TimelineLayout.rowHeight,
               width: TimelineLayout.x(forFrame: object.durationFrame, pxPerFrame: pxPerFrame),
               height: TimelineLayout.rowHeight)
    }
}

/// トラック viewport 上の再生ヘッド。document に入れないので縦 overshoot でも泣き別れしない。
/// 横スクロール／overshoot には `documentVisibleRect.origin.x` で追従する。
final class TimelinePlayheadOverlay: NSView {
    var onDragContentX: ((CGFloat) -> Void)?
    /// 現在の横スクロール原点（コンテンツ X への換算用）。
    var scrollOriginX: CGFloat = 0

    private let lineWidth: CGFloat = 2
    private let hitSlop: CGFloat = 3

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    func setLineX(_ x: CGFloat, viewportSize: CGSize) {
        let rounded = x.rounded()
        let hitWidth = hitSlop * 2
        let isOutsideViewport = rounded + lineWidth / 2 < 0
            || rounded - lineWidth / 2 > viewportSize.width
        let nextFrame = NSRect(
            x: rounded - hitWidth / 2,
            y: 0,
            width: hitWidth,
            height: max(0, viewportSize.height)
        )
        guard frame != nextFrame || isHidden != isOutsideViewport else { return }
        frame = nextFrame
        isHidden = isOutsideViewport
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    /// The line moves sideways only (HIG Pointing devices: a vertical divider that moves left or right).
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlAccentColor.setFill()
        NSRect(x: bounds.midX - lineWidth / 2, y: 0, width: lineWidth, height: bounds.height).fill()
    }

    override func mouseDown(with event: NSEvent) {
        seek(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        seek(with: event)
    }

    private func seek(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        onDragContentX?(frame.minX + local.x + scrollOriginX)
    }
}

@MainActor
final class TimelineTrackHostingView<Content: View>: NSHostingView<Content> {
    var contextMenuProvider: (@MainActor (NSEvent) -> NSMenu?)?

    override func mouseDown(with event: NSEvent) {
        if let scrollView = enclosingScrollView {
            window?.makeFirstResponder(scrollView)
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider?(event) ?? super.menu(for: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let scrollView = enclosingScrollView else {
            super.scrollWheel(with: event)
            return
        }
        scrollView.scrollWheel(with: event)
    }
}

class TimelineTrackScrollNSView: NSScrollView {
    /// Time runs left to right in every language, as the system's playback controls over the preview show it
    /// in Arabic (seen 2026-12-06), so frame 0 is at the left edge where the scroll view starts.
    override var userInterfaceLayoutDirection: NSUserInterfaceLayoutDirection {
        get { .leftToRight }
        set {}
    }
    var magnifyHandler: ((CGFloat) -> CGFloat)?
    /// 現在のタイムライン倍率。
    var pxPerFrame: CGFloat = TimelineLayout.defaultPxPerFrame
    var forcedDocumentSize: CGSize = .zero
    var documentSizeEnforcer: (() -> Void)?
    private var pendingMagnificationOriginX: CGFloat?

    override var acceptsFirstResponder: Bool { true }

    override func magnify(with event: NSEvent) {
        let visibleRect = contentView.documentVisibleRect
        let pointInContentView = contentView.convert(event.locationInWindow, from: nil)
        handleMagnification(
            delta: event.magnification,
            cursorX: pointInContentView.x - visibleRect.origin.x
        )
    }

    /// モデル更新より先に旧倍率とポインタ位置を確定し、ポインタ下のフレームを固定する。
    func handleMagnification(delta: CGFloat, cursorX: CGFloat) {
        let originX = pendingMagnificationOriginX ?? contentView.documentVisibleRect.origin.x
        let oldPxPerFrame = pxPerFrame
        let newPxPerFrame = magnifyHandler?(delta)
            ?? oldPxPerFrame * (1 + delta)
        pendingMagnificationOriginX = TimelineLayout.zoomedOriginX(
            originX: originX,
            cursorX: cursorX,
            oldPxPerFrame: oldPxPerFrame,
            newPxPerFrame: newPxPerFrame
        )
        pxPerFrame = newPxPerFrame
        DispatchQueue.main.async { [weak self] in
            self?.applyPendingMagnificationOrigin()
        }
    }

    /// ボタン操作では、再生位置をズーム前後で同じ画面位置に固定する。
    func prepareFrameMagnificationAnchor(
        frame: Int,
        oldPxPerFrame: CGFloat,
        newPxPerFrame: CGFloat
    ) {
        let originX = contentView.documentVisibleRect.origin.x
        let frameScreenX = TimelineLayout.x(forFrame: frame, pxPerFrame: oldPxPerFrame) - originX
        pendingMagnificationOriginX = TimelineLayout.zoomedOriginX(
            originX: originX,
            cursorX: frameScreenX,
            oldPxPerFrame: oldPxPerFrame,
            newPxPerFrame: newPxPerFrame
        )
    }

    /// document の再レイアウト後に、操作元に応じて予約された横スクロール原点を適用する。
    func applyPendingMagnificationOrigin() {
        guard let target = pendingMagnificationOriginX,
              let documentView,
              contentView.bounds.width > 0
        else { return }

        let maxOriginX = max(0, documentView.bounds.width - contentView.bounds.width)
        let clampedTarget = min(max(target, 0), maxOriginX)
        let origin = contentView.bounds.origin
        guard abs(origin.x - clampedTarget) > 0.5 else {
            pendingMagnificationOriginX = nil
            return
        }
        contentView.scroll(to: NSPoint(x: clampedTarget, y: origin.y))
        reflectScrolledClipView(contentView)
        pendingMagnificationOriginX = nil
    }

    override func tile() {
        // The clip view and the document keep the scroll view's direction, so the origin stays at frame 0.
        if contentView.userInterfaceLayoutDirection != .leftToRight { contentView.userInterfaceLayoutDirection = .leftToRight }
        if let documentView, documentView.userInterfaceLayoutDirection != .leftToRight {
            documentView.userInterfaceLayoutDirection = .leftToRight
        }
        super.tile()
        documentSizeEnforcer?()
    }

    /// document / hosting のサイズだけを書き戻す。origin は触らない。
    func enforceForcedDocumentSize() {
        let size = forcedDocumentSize
        guard size.width > 1, size.height > 1, let document = documentView else { return }
        var changed = false
        if document.frame.size != size {
            document.frame = NSRect(origin: .zero, size: size)
            changed = true
        }
        if let hosting = document.subviews.first, hosting.frame.size != size {
            hosting.frame = NSRect(origin: .zero, size: size)
            changed = true
        }
        if changed {
            document.layoutSubtreeIfNeeded()
        }
    }
}

// MARK: - 公式 Synchronizing Scroll Views

/// 本体と従属スクローラーの弱参照ハブ。
@MainActor
final class TimelineScrollBridge {
    weak var trackScrollView: TimelineTrackScrollNSView? {
        didSet { reconnectSlaves() }
    }
    weak var headerScrollView: TimelineHeaderScrollNSView? {
        didSet { reconnectSlaves() }
    }
    /// ルーラーは巨大 document を持たない（viewport 描画）。origin.x だけミラーする。
    weak var rulerTicksView: TimelineRulerTicksView? {
        didSet { reconnectSlaves() }
    }

    private func reconnectSlaves() {
        rulerTicksView?.trackScrollView = trackScrollView
        headerScrollView?.setSynchronizedScrollView(trackScrollView)
        mirrorTrackOriginToSlaves()
    }

    func mirrorTrackOriginToSlaves() {
        guard let track = trackScrollView else { return }
        let origin = track.contentView.documentVisibleRect.origin
        headerScrollView?.mirrorOriginY(origin.y)
        rulerTicksView?.setScrollOriginX(origin.x)
    }
}

/// レイヤーヘッダー列（Y 同期スレーブ）。
/// [Synchronizing Scroll Views](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/NSScrollViewGuide/Articles/SynchroScroll.html)
struct TimelineHeaderNSScrollView: NSViewRepresentable {
    var viewportHeight: CGFloat
    var documentHeight: CGFloat
    var model: EditorModel
    let scrollBridge: TimelineScrollBridge
    var onMediaDropTargetedChange: ((Bool) -> Void)?
    var onMediaDrop: (([URL]) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(scrollBridge: scrollBridge) }

    func makeNSView(context: Context) -> TimelineScrollContainer {
        let container = TimelineScrollContainer(frame: .zero)
        let size = resolvedDocumentSize
        context.coordinator.canvasSize.height = size.height
        context.coordinator.canvasSize.width = size.width

        let root = TimelineHeaderDocumentRoot(
            model: model,
            canvasSize: context.coordinator.canvasSize
        )
        context.coordinator.install(in: container, root: root)
        context.coordinator.applyDocumentSize(size)
        return container
    }

    func updateNSView(_ container: TimelineScrollContainer, context: Context) {
        container.configureMediaDrop(onTargetedChange: onMediaDropTargetedChange, onDrop: onMediaDrop)
        let size = resolvedDocumentSize
        if context.coordinator.needsDocumentUpdate(to: size) {
            context.coordinator.applyDocumentSize(size)
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: TimelineScrollContainer,
        context: Context
    ) -> CGSize? {
        let width = proposal.width ?? TimelineLayout.headerWidth
        let height = proposal.height ?? max(viewportHeight, 1)
        return CGSize(width: max(width, 1), height: max(height, 1))
    }

    static func dismantleNSView(_ nsView: TimelineScrollContainer, coordinator: Coordinator) {
        nsView.configureMediaDrop(onTargetedChange: nil, onDrop: nil)
        coordinator.detach()
    }

    private var resolvedDocumentSize: CGSize {
        CGSize(
            width: TimelineLayout.headerWidth,
            height: max(documentHeight, max(viewportHeight, 1))
        )
    }

    @MainActor
    final class Coordinator {
        let scrollBridge: TimelineScrollBridge
        init(scrollBridge: TimelineScrollBridge) { self.scrollBridge = scrollBridge }
        let canvasSize = TimelineTrackCanvasSize()
        private var hostingView: TimelineTrackHostingView<TimelineHeaderDocumentRoot>?
        private var documentView: TimelineScrollDocumentView?
        private var scrollView: TimelineHeaderScrollNSView?
        private var lastAppliedSize: CGSize = .zero

        func needsDocumentUpdate(to size: CGSize) -> Bool {
            abs(size.width - lastAppliedSize.width) > 0.5
                || abs(size.height - lastAppliedSize.height) > 0.5
        }

        func install(in container: TimelineScrollContainer, root: TimelineHeaderDocumentRoot) {
            detach()

            let scrollView = TimelineHeaderScrollNSView(frame: container.bounds)
            scrollView.autoresizingMask = [.width, .height]
            scrollView.drawsBackground = false
            scrollView.borderType = .noBorder
            scrollView.hasVerticalScroller = false
            scrollView.hasHorizontalScroller = false
            scrollView.autohidesScrollers = true
            scrollView.scrollerStyle = .overlay
            scrollView.allowsMagnification = false
            scrollView.horizontalScrollElasticity = .none
            scrollView.verticalScrollElasticity = .none
            scrollView.automaticallyAdjustsContentInsets = false
            scrollView.contentInsets = NSEdgeInsets()
            scrollView.scrollerInsets = NSEdgeInsets()

            let document = TimelineScrollDocumentView(frame: .zero)
            let hosting = TimelineTrackHostingView(rootView: root)
            hosting.sizingOptions = []
            hosting.translatesAutoresizingMaskIntoConstraints = true
            document.addSubview(hosting)

            // Left to right before the document is set, so the clip view starts at frame 0.
            scrollView.contentView.userInterfaceLayoutDirection = .leftToRight
            document.userInterfaceLayoutDirection = .leftToRight
            scrollView.documentView = document
            scrollView.documentSizeEnforcer = { [weak scrollView] in
                scrollView?.enforceForcedDocumentSize()
            }

            container.addSubview(scrollView)
            container.scrollView = scrollView
            self.scrollView = scrollView
            documentView = document
            hostingView = hosting
            scrollBridge.headerScrollView = scrollView
        }

        func detach() {
            if scrollBridge.headerScrollView === scrollView {
                scrollBridge.headerScrollView = nil
            }
            scrollView?.stopSynchronizing()
            scrollView?.documentSizeEnforcer = nil
            scrollView?.removeFromSuperview()
            scrollView = nil
            documentView = nil
            hostingView = nil
            lastAppliedSize = .zero
        }

        func applyDocumentSize(_ size: CGSize) {
            guard let scrollView, let document = documentView, let hosting = hostingView else { return }
            lastAppliedSize = size
            canvasSize.width = size.width
            canvasSize.height = size.height
            scrollView.forcedDocumentSize = size
            document.frame = NSRect(origin: .zero, size: size)
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()
            if let track = scrollBridge.trackScrollView {
                scrollView.mirrorOriginY(track.contentView.documentVisibleRect.origin.y)
            }
        }
    }
}

struct TimelineHeaderDocumentRoot: View {
    @Bindable var model: EditorModel
    var canvasSize: TimelineTrackCanvasSize

    var body: some View {
        let width = max(canvasSize.width, 1)
        let height = max(canvasSize.height, 1)
        let rowCount = max(model.editingTimeline.layers.count,
            TimelineLayout.coveringRowCount(viewportHeight: height))
        TimelineRowsTable(
            rowCount: rowCount,
            spaceID: model.editingSpaceID, width: width,
            onDropLayer: { id, row in
                // Dropped above a row: rows after the layer's old place close up first.
                guard let from = model.editingTimeline.layers.firstIndex(where: { $0.id == id }) else { return }
                model.moveLayer(id, toNumber: (row > from ? row - 1 : row) + 1)
            }
        ) { row in
            TimelineHeaderTableRow(row: row, rowCount: rowCount, model: model)
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .ignoresSafeArea()
    }
}

private struct TimelineHeaderTableRow: View {
    let row: Int
    let rowCount: Int
    @Bindable var model: EditorModel

    var body: some View {
        let layer = model.editingTimeline.layers.indices.contains(row)
            ? model.editingTimeline.layers[row] : nil
        TimelineLayerHeaderView(number: row + 1, layerID: layer?.id, displayRowCount: rowCount, model: model)
            .id(layer?.id)
    }
}

/// ルーラー（X 同期）。ビューポート固定幅で AppKit `draw(_:)`。
/// タイムライン全幅の document を持たない（高ズームで CALayer 幅上限に当たり目盛が止まるのを避ける）。
struct TimelineRulerNSScrollView: NSViewRepresentable {
    var viewportWidth: CGFloat
    var totalFrames: Int
    var pxPerFrame: CGFloat
    var model: EditorModel
    let scrollBridge: TimelineScrollBridge
    var onMediaDropTargetedChange: ((Bool) -> Void)?
    var onMediaDrop: (([URL]) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(scrollBridge: scrollBridge) }

    func makeNSView(context: Context) -> TimelineScrollContainer {
        let container = TimelineScrollContainer(frame: .zero)
        let maximumFrame = max(0, totalFrames - 1)
        context.coordinator.onSeek = { [model] frame in
            model.setPlayhead(frame: frame, maximumFrame: maximumFrame)
        }
        context.coordinator.install(in: container)
        context.coordinator.onRemoveGap = { [model] gap in
            model.removeTimelineGap(gap)
        }
        context.coordinator.apply(
            gaps: model.editingTimelineGaps,
            contentEndFrame: model.editingTimelineEnd,
            totalFrames: totalFrames,
            pxPerFrame: pxPerFrame,
            frameRate: model.project.settings.frameRate,
            playheadFrame: max(0, model.currentFrame),
            isPlaying: model.isPlaying
        )
        return container
    }

    func updateNSView(_ container: TimelineScrollContainer, context: Context) {
        container.configureMediaDrop(onTargetedChange: onMediaDropTargetedChange, onDrop: onMediaDrop)
        let maximumFrame = max(0, totalFrames - 1)
        context.coordinator.onSeek = { [model] frame in
            model.setPlayhead(frame: frame, maximumFrame: maximumFrame)
        }
        context.coordinator.apply(
            gaps: model.editingTimelineGaps,
            contentEndFrame: model.editingTimelineEnd,
            totalFrames: totalFrames,
            pxPerFrame: pxPerFrame,
            frameRate: model.project.settings.frameRate,
            playheadFrame: max(0, model.currentFrame),
            isPlaying: model.isPlaying
        )
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: TimelineScrollContainer,
        context: Context
    ) -> CGSize? {
        let width = proposal.width ?? max(viewportWidth, 1)
        let height = proposal.height ?? TimelineLayout.rulerHeight
        return CGSize(width: max(width, 1), height: max(height, 1))
    }

    static func dismantleNSView(_ nsView: TimelineScrollContainer, coordinator: Coordinator) {
        nsView.configureMediaDrop(onTargetedChange: nil, onDrop: nil)
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        let scrollBridge: TimelineScrollBridge
        init(scrollBridge: TimelineScrollBridge) { self.scrollBridge = scrollBridge }
        var onSeek: (Int) -> Void = { _ in }
        var onRemoveGap: (Range<Int>) -> Void = { _ in }

        private var ticksView: TimelineRulerTicksView?
        private var playheadOverlay: TimelinePlayheadOverlay?
        private var lastPlayheadFrame: Int = 0

        func install(in container: TimelineScrollContainer) {
            detach()

            let ticks = TimelineRulerTicksView(frame: container.bounds)
            ticks.autoresizingMask = [.width, .height]
            ticks.onSeek = { [weak self] frame in
                self?.onSeek(frame)
            }
            ticks.onRemoveGap = { [weak self] gap in
                self?.onRemoveGap(gap)
            }
            ticks.onScrollOriginChange = { [weak self] _ in
                self?.layoutPlayhead()
            }

            let overlay = TimelinePlayheadOverlay(frame: .zero)
            overlay.onDragContentX = { [weak self] contentX in
                guard let self, let ticks = self.ticksView else { return }
                self.onSeek(TimelineLayout.frame(atX: contentX, pxPerFrame: ticks.pxPerFrame))
            }

            container.addSubview(ticks)
            container.addSubview(overlay)
            container.layoutPlayheadHandler = { [weak self] in
                self?.layoutPlayhead()
            }
            // ヘッダー角などと揃えるため scrollView スロットは空のまま。

            ticksView = ticks
            playheadOverlay = overlay
            scrollBridge.rulerTicksView = ticks

            if let track = scrollBridge.trackScrollView {
                ticks.setScrollOriginX(track.contentView.documentVisibleRect.origin.x)
            }
        }

        func detach() {
            if scrollBridge.rulerTicksView === ticksView {
                scrollBridge.rulerTicksView = nil
            }
            (playheadOverlay?.superview as? TimelineScrollContainer)?
                .layoutPlayheadHandler = nil
            ticksView?.removeFromSuperview()
            playheadOverlay?.removeFromSuperview()
            ticksView = nil
            playheadOverlay = nil
        }

        func apply(
            gaps: [Range<Int>],
            contentEndFrame: Int,
            totalFrames: Int,
            pxPerFrame: CGFloat,
            frameRate: Double,
            playheadFrame: Int,
            isPlaying: Bool
        ) {
            guard let ticks = ticksView else { return }
            ticks.contentEndFrame = contentEndFrame
            ticks.totalFrames = totalFrames
            ticks.pxPerFrame = pxPerFrame
            ticks.frameRate = frameRate
            ticks.setPlayheadFrame(playheadFrame, isPlaying: isPlaying)
            ticks.gaps = gaps
            ticks.needsDisplay = true

            if let track = scrollBridge.trackScrollView {
                ticks.setScrollOriginX(track.contentView.documentVisibleRect.origin.x)
            }
            lastPlayheadFrame = playheadFrame
            layoutPlayhead()
        }

        func layoutPlayhead() {
            guard let overlay = playheadOverlay, let ticks = ticksView else { return }
            let originX = ticks.scrollOriginX
            let contentX = TimelineLayout.playheadX(
                forFrame: lastPlayheadFrame,
                pxPerFrame: ticks.pxPerFrame
            )
            overlay.scrollOriginX = originX
            overlay.setLineX(
                contentX - originX,
                viewportSize: overlay.superview?.bounds.size ?? .zero
            )
        }
    }
}

/// ルーラー目盛。ビューポートサイズのまま、`scrollOriginX` で見える範囲だけ描く。
final class TimelineRulerTicksView: NSView {
    weak var trackScrollView: TimelineTrackScrollNSView?
    var gaps: [Range<Int>] = [] {
        didSet {
            guard gaps != oldValue else { return }
            hoveredGap = nil
            pressedGap = nil
            let currentGaps = Set(gaps)
            gapAccessibilityElements = gapAccessibilityElements.filter { currentGaps.contains($0.key) }
            if window != nil {
                NSAccessibility.post(element: self, notification: .layoutChanged)
            }
        }
    }
    var contentEndFrame: Int = 0
    var totalFrames: Int = 0
    var pxPerFrame: CGFloat = TimelineLayout.defaultPxPerFrame
    var frameRate: Double = 60
    var onSeek: ((Int) -> Void)?
    var onRemoveGap: ((Range<Int>) -> Void)?
    var onScrollOriginChange: ((CGFloat) -> Void)?
    private(set) var playheadFrame: Int = 0

    private(set) var scrollOriginX: CGFloat = 0
    private var hoveredGap: Range<Int>? {
        didSet { if hoveredGap != oldValue { needsDisplay = true } }
    }
    private var pressedGap: Range<Int>?
    private var gapTrackingArea: NSTrackingArea?
    private lazy var playheadAccessibilityElement = TimelinePlayheadAccessibilityElement(ruler: self)
    private var gapAccessibilityElements: [Range<Int>: TimelineGapAccessibilityElement] = [:]

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }

    func setPlayheadFrame(_ frame: Int, isPlaying: Bool) {
        guard playheadFrame != frame else { return }
        playheadFrame = frame
        if !isPlaying, window != nil {
            NSAccessibility.post(element: playheadAccessibilityElement, notification: .valueChanged)
        }
    }

    /// Once the ruler is clicked or reached with the keyboard, the arrow keys move the playhead by a
    /// frame, or by ten with Shift (HIG Keyboards: Full Keyboard Access).
    override var acceptsFirstResponder: Bool { true }
    override func drawFocusRingMask() { bounds.fill() }
    override var focusRingMaskBounds: NSRect { bounds }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
            return super.keyDown(with: event)
        }
        let step = event.modifierFlags.contains(.shift) ? 10 : 1
        switch event.keyCode {
        case 123: onSeek?(playheadFrame - step)
        case 124: onSeek?(playheadFrame + step)
        default: super.keyDown(with: event)
        }
    }

    func setScrollOriginX(_ x: CGFloat) {
        let rounded = x
        guard abs(rounded - scrollOriginX) > 0.01 else { return }
        scrollOriginX = rounded
        needsDisplay = true
        onScrollOriginChange?(rounded)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()

        NSColor.quaternarySystemFill.setFill()
        for gap in gaps(fromX: dirtyRect.minX, throughX: dirtyRect.maxX) {
            gapRect(gap).fill(using: .sourceOver)
        }
        let contentEndX = TimelineLayout.x(forFrame: contentEndFrame, pxPerFrame: pxPerFrame) - scrollOriginX
        if contentEndX < bounds.maxX {
            NSRect(x: contentEndX, y: 0, width: bounds.maxX - contentEndX, height: bounds.height)
                .fill(using: .sourceOver)
        }

        let px = max(pxPerFrame, 0.001)
        let step = max(1, TimelineLayout.tickInterval(pxPerFrame: px))
        let fps = max(frameRate, 0.001)
        let origin = scrollOriginX

        // ビューポート＋ dirtyRect が覆うコンテンツ X → フレーム。
        let contentMinX = origin + dirtyRect.minX
        let contentMaxX = origin + dirtyRect.maxX
        let first = max(0, Int(floor(contentMinX / px)) / step * step)
        let last = min(totalFrames, Int(ceil(contentMaxX / px)) + step)

        let tickColor = NSColor.secondaryLabelColor.withAlphaComponent(0.6)
        let baseline = NSColor.secondaryLabelColor.withAlphaComponent(0.5)
        baseline.setStroke()
        let base = NSBezierPath()
        base.move(to: NSPoint(x: dirtyRect.minX, y: bounds.height - 0.5))
        base.line(to: NSPoint(x: dirtyRect.maxX, y: bounds.height - 0.5))
        base.lineWidth = 1
        base.stroke()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .natural
        let attrs: [NSAttributedString.Key: Any] = [
            // 10 pt is the smallest size HIG Typography recommends on macOS.
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph
        ]

        tickColor.setStroke()
        var frame = first
        while frame <= last {
            let contentX = TimelineLayout.x(forFrame: frame, pxPerFrame: px)
            let x = contentX - origin
            let tick = NSBezierPath()
            tick.move(to: NSPoint(x: x + 0.5, y: bounds.height - 8))
            tick.line(to: NSPoint(x: x + 0.5, y: bounds.height))
            tick.lineWidth = 1
            tick.stroke()

            let seconds = Double(frame) / fps
            // Both numbers in the locale's digits; the seconds with the locale's own unit.
            let time = Measurement(value: seconds, unit: UnitDuration.seconds).formatted(
                .measurement(width: .narrow, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(1))))
            let label = "\(frame.formatted())\n\(time)" as NSString
            label.draw(at: NSPoint(x: x + 2, y: 2), withAttributes: attrs)

            frame += step
        }

        if let hoveredGap {
            let rect = gapRect(hoveredGap)
            NSColor.systemRed.setFill()
            rect.fill()
            drawTrashSymbol(in: rect.intersection(bounds))
        }
    }

    private func drawTrashSymbol(in rect: NSRect) {
        guard let symbol = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)?
            .withSymbolConfiguration(
                NSImage.SymbolConfiguration(textStyle: .body)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
            ) else { return }
        let size = symbol.size
        guard rect.width >= size.width else { return }
        symbol.draw(in: NSRect(
            x: rect.midX - size.width / 2,
            y: rect.midY - size.height / 2,
            width: size.width,
            height: size.height
        ))
    }

    fileprivate func gapRect(_ gap: Range<Int>) -> NSRect {
        let minX = TimelineLayout.x(forFrame: gap.lowerBound, pxPerFrame: pxPerFrame) - scrollOriginX
        let maxX = TimelineLayout.x(forFrame: gap.upperBound, pxPerFrame: pxPerFrame) - scrollOriginX
        return NSRect(x: minX, y: 0, width: maxX - minX, height: bounds.height)
    }

    private func gap(at event: NSEvent) -> Range<Int>? {
        let local = convert(event.locationInWindow, from: nil)
        return gaps(fromX: local.x, throughX: local.x).first { gapRect($0).contains(local) }
    }

    /// Timeline.gaps is ordered and disjoint. Keep boundary candidates for CGRect to check.
    private func gaps(fromX minX: CGFloat, throughX maxX: CGFloat) -> ArraySlice<Range<Int>> {
        var lower = 0
        var upper = gaps.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if gapRect(gaps[middle]).maxX < minX { lower = middle + 1 }
            else { upper = middle }
        }
        return gaps[lower...].prefix { gapRect($0).minX <= maxX }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard gapTrackingArea == nil else { return }
        let trackingArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        gapTrackingArea = trackingArea
    }

    override func mouseMoved(with event: NSEvent) {
        hoveredGap = gap(at: event)
    }

    override func mouseExited(with event: NSEvent) {
        hoveredGap = nil
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pressedGap = gap(at: event)
        if pressedGap == nil {
            seek(with: event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard pressedGap == nil else { return }
        seek(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressedGap = nil }
        guard let pressedGap, gap(at: event) == pressedGap else { return }
        onRemoveGap?(pressedGap)
    }

    override func accessibilityChildren() -> [Any]? {
        let visibleGaps: [TimelineGapAccessibilityElement] = gaps(fromX: bounds.minX, throughX: bounds.maxX).compactMap { gap in
            guard bounds.intersects(gapRect(gap)) else { return nil }
            if let element = gapAccessibilityElements[gap] { return element }
            let element = TimelineGapAccessibilityElement(ruler: self, gap: gap)
            gapAccessibilityElements[gap] = element
            return element
        }
        return visibleGaps + [playheadAccessibilityElement]
    }

    override func scrollWheel(with event: NSEvent) {
        if let track = trackScrollView {
            track.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    private func seek(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        onSeek?(TimelineLayout.frame(atX: local.x + scrollOriginX, pxPerFrame: pxPerFrame))
    }
}

/// 再生ヘッドを、増減で1フレームずつ動かせる要素としてVoiceOverへ公開する。値は現在のフレーム。
private final class TimelinePlayheadAccessibilityElement: NSAccessibilityElement {
    private weak var ruler: TimelineRulerTicksView?

    init(ruler: TimelineRulerTicksView) {
        self.ruler = ruler
        super.init()
        setAccessibilityElement(true)
        setAccessibilityEnabled(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(WStrings.playhead)
        setAccessibilityOrientation(.horizontal)
        setAccessibilityParent(ruler)
    }

    override func accessibilityFrame() -> NSRect {
        MainActor.assumeIsolated { [ruler] in
            guard let ruler else { return .zero }
            let x = TimelineLayout.playheadX(forFrame: ruler.playheadFrame, pxPerFrame: ruler.pxPerFrame)
                - ruler.scrollOriginX
            let width = min(6, ruler.bounds.width)
            let left = min(max(ruler.bounds.minX, x - width / 2), ruler.bounds.maxX - width)
            let rect = NSRect(x: left, y: ruler.bounds.minY, width: width, height: ruler.bounds.height)
            return NSAccessibility.screenRect(fromView: ruler, rect: rect)
        }
    }

    override func accessibilityValue() -> Any? {
        let frame: Int? = MainActor.assumeIsolated { [ruler] in ruler?.playheadFrame }
        return frame
    }
    override func accessibilityMinValue() -> Any? { 0 }
    override func accessibilityMaxValue() -> Any? {
        let maximum: Int? = MainActor.assumeIsolated { [ruler] in ruler.map { max(0, $0.totalFrames - 1) } }
        return maximum
    }

    override func accessibilityPerformIncrement() -> Bool { step(by: 1) }
    override func accessibilityPerformDecrement() -> Bool { step(by: -1) }

    private func step(by delta: Int) -> Bool {
        MainActor.assumeIsolated { [ruler] in
            guard let ruler, let seek = ruler.onSeek else { return false }
            let frame = ruler.playheadFrame + delta
            guard (0..<ruler.totalFrames).contains(frame) else { return false }
            seek(frame)
            return true
        }
    }
}

/// ルーラー上の空白を削除するボタンとしてVoiceOverへ公開する。
private final class TimelineGapAccessibilityElement: NSAccessibilityElement {
    private weak var ruler: TimelineRulerTicksView?
    private let gap: Range<Int>

    init(ruler: TimelineRulerTicksView, gap: Range<Int>) {
        self.ruler = ruler
        self.gap = gap
        super.init()
        setAccessibilityElement(true)
        setAccessibilityEnabled(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(WStrings.removeTimelineGap)
        setAccessibilityParent(ruler)
    }

    override func accessibilityFrame() -> NSRect {
        MainActor.assumeIsolated { [ruler, gap] in
            guard let ruler else { return .zero }
            let rect = ruler.gapRect(gap).intersection(ruler.bounds)
            guard !rect.isEmpty else { return .zero }
            return NSAccessibility.screenRect(fromView: ruler, rect: rect)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        MainActor.assumeIsolated { [ruler, gap] in
            guard let ruler, ruler.gaps.contains(gap), let remove = ruler.onRemoveGap else { return false }
            remove(gap)
            return true
        }
    }
}

/// Y 同期スレーブ（公式 SynchroScrollView 相当）。ホイールは本体へ転送。
final class TimelineHeaderScrollNSView: TimelineTrackScrollNSView {
    private weak var synchronizedScrollView: NSScrollView?

    func setSynchronizedScrollView(_ scrollView: NSScrollView?) {
        stopSynchronizing()
        guard let scrollView else { return }
        synchronizedScrollView = scrollView
        let content = scrollView.contentView
        content.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(synchronizedBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: content
        )
        mirrorOriginY(content.documentVisibleRect.origin.y)
    }

    func stopSynchronizing() {
        NotificationCenter.default.removeObserver(
            self,
            name: NSView.boundsDidChangeNotification,
            object: synchronizedScrollView?.contentView
        )
        synchronizedScrollView = nil
    }

    @objc private func synchronizedBoundsDidChange(_ notification: Notification) {
        guard let clipView = notification.object as? NSClipView else { return }
        mirrorOriginY(clipView.documentVisibleRect.origin.y)
    }

    func mirrorOriginY(_ y: CGFloat) {
        let cur = contentView.bounds.origin
        let newOffset = NSPoint(x: 0, y: y)
        guard !NSEqualPoints(cur, newOffset) else { return }
        contentView.scroll(to: newOffset)
        reflectScrolledClipView(contentView)
    }

    override func scrollWheel(with event: NSEvent) {
        if let track = synchronizedScrollView {
            track.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopSynchronizing()
        }
    }
}
