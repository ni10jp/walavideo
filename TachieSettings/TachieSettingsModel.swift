import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers
import WalavideoCore
import WalavideoUI

/// A PSD or PSB the document system opens. The edits stay in memory and are exported to a new file;
/// the file that was opened is never written.
@MainActor @Observable
final class TachieSettingsModel: ReadableDocument {
    var url: URL?
    @ObservationIgnored weak var window: NSWindow?
    var document: PSDDocument?
    var selection: Set<UUID> = [] {
        didSet {
            guard selection != oldValue, let document else { return }
            TachieOperationLog.record("select", editor: self, ["names": TachieOperationLog.names(selection, in: document.layers)])
            // A shown parts preview follows the selection.
            if partsPreview != nil { refreshPartsPreview() }
        }
    }

    /// A canvas-sized image of only the selected items, at their places, shown in the main preview
    /// in place of the whole character.
    var partsPreview: CGImage? {
        didSet { if partsPreview == nil { partsPreviewTask?.cancel() } }
    }
    private var partsPreviewTask: Task<Void, Never>?

    /// What the parts preview shows: the name of the one checked item, or how many there are.
    var partsPreviewTitle: String? {
        guard partsPreview != nil, let document else { return nil }
        let roots = document.movementRoots(selection)
        guard roots.count == 1, let root = roots.first else { return WStrings.partsCount(roots.count) }
        return TachieControlName.parse(root.name, isFolder: root.kind == .folder).displayName
    }

    func togglePartsPreview() {
        TachieOperationLog.record("checkParts", editor: self, ["open": partsPreview == nil])
        if partsPreview == nil { refreshPartsPreview() } else { partsPreview = nil }
    }

    /// Selected items are drawn even when they or their folders are hidden; their contents keep their state.
    private func refreshPartsPreview() {
        guard let document, let compositor else { return }
        var parts = document
        parts.layers = document.movementRoots(selection).map { root in
            var node = root
            node.isVisible = true
            return node
        }
        let horizontal = previewFlipHorizontal, vertical = previewFlipVertical
        partsPreviewTask?.cancel()
        partsPreviewTask = Task {
            do {
                let image = try await Self.renderParts(parts, compositor: compositor,
                    flipHorizontal: horizontal, flipVertical: vertical)
                guard !Task.isCancelled else { return }
                partsPreview = image
            } catch is CancellationError {
            } catch {
                self.error = error
            }
        }
    }

    @concurrent
    private static func renderParts(_ document: PSDDocument, compositor: PSDCompositor,
                                    flipHorizontal: Bool, flipVertical: Bool) async throws -> CGImage {
        try compositor.render(document, flipHorizontal: flipHorizontal, flipVertical: flipVertical)
    }
    var dropDestination: PSDLayerDestination?
    var draggedLayerIDs: Set<UUID> = []
    var primarySelection: UUID?
    var previewFlipHorizontal = false {
        didSet {
            TachieOperationLog.record("previewFlip", editor: self, ["horizontal": previewFlipHorizontal])
            refreshPreview()
        }
    }
    var previewFlipVertical = false {
        didSet {
            TachieOperationLog.record("previewFlip", editor: self, ["vertical": previewFlipVertical])
            refreshPreview()
        }
    }
    var preview: NSImage?
    var compositor: PSDCompositor?
    var previewImage: CGImage?
    private(set) var previewTask: Task<Void, Never>?
    var isRenderingPreview: Bool { previewTask != nil }
    private(set) var exportTask: Task<Void, Never>?
    var canExport: Bool { document != nil && exportTask == nil }
    var isInspectorPresented = true
    var isCooperationSheetPresented = false {
        didSet { TachieOperationLog.record("cooperationSheet", editor: self, ["open": isCooperationSheetPresented]) }
    }
    var isGroupPopoverPresented = false {
        didSet { TachieOperationLog.record("groupPopover", editor: self, ["open": isGroupPopoverPresented]) }
    }
    var newGroupName = ""
    var error: Error?
    var isEdited = false
    weak var undoManager: UndoManager?

    init() {}

    func presentExportPanel() {
        guard let window = NSApp.keyWindow else { return }
        exportTask = Task {
            defer { exportTask = nil }
            await TachieExportPanel.present(for: window, model: self)
        }
    }

    nonisolated static let readableContentTypes: [UTType] = [
        UTType(importedAs: "com.adobe.photoshop-image"), UTType(importedAs: "dev.walavideo.psb"),
    ]

    nonisolated func reader(configuration: sending ReadConfiguration) -> sending TachieSettingsReader {
        TachieSettingsReader()
    }

    func apply(snapshot: sending TachieSettingsReader.Loaded, previous: sending TachieSettingsReader.Loaded?) async throws {
        previewTask?.cancel()
        previewTask = nil
        compositor = snapshot.compositor
        previewImage = snapshot.image
        preview = NSImage(cgImage: snapshot.image, size: .zero)
        document = snapshot.document
        url = snapshot.url
        TachieOperationLog.record("load", editor: self, ["file": snapshot.url.lastPathComponent,
            "tree": TachieOperationLog.tree(snapshot.document.layers)])
    }

    var selectedNodes: [PSDLayerNode] {
        flattenedNodes.compactMap { selection.contains($0.node.id) ? $0.node : nil }
    }

    var primaryNode: PSDLayerNode? {
        guard let primarySelection else { return nil }
        return document?.node(id: primarySelection)
    }

    var canAddEmptyExclusiveLayer: Bool {
        guard let primaryNode else { return false }
        return TachieControlName.parse(
            primaryNode.name,
            isFolder: primaryNode.kind == .folder
        ).displayMode == .exclusive
    }

    var flattenedNodes: [(node: PSDLayerNode, depth: Int)] {
        func flatten(_ nodes: [PSDLayerNode], depth: Int) -> [(PSDLayerNode, Int)] {
            nodes.flatMap { [($0, depth)] + flatten($0.children, depth: depth + 1) }
        }
        return flatten(document?.layers ?? [], depth: 0)
    }

    var layerSearch = "" {
        didSet { TachieOperationLog.record("search", editor: self, ["text": layerSearch]) }
    }
    /// The tree scrolls to this item once it is shown again after a search, then clears it.
    var revealedLayerID: UUID?

    /// Items whose tree name contains the search text, in tree order.
    var searchResults: [PSDLayerNode] {
        flattenedNodes.map(\.node).filter { $0.matchesTreeSearch(layerSearch) }
    }

    func reveal(_ id: UUID) {
        select(id, modifiers: [])
        layerSearch = ""
        revealedLayerID = id
    }

    var cooperationGroups: [String] {
        Set(flattenedNodes.compactMap {
            TachieControlName.parse($0.node.name, isFolder: $0.node.kind == .folder).cooperationGroup
        }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The inspector button: the shared group, mixed groups, or an invitation to set one.
    var cooperationTitle: String {
        let groups = Set(selectedNodes.map { TachieControlName.parse($0.name, isFolder: $0.kind == .folder).cooperationGroup })
        return groups.count > 1 ? WStrings.mixed : groups.first.flatMap { $0 } ?? WStrings.setCooperationGroup
    }

    var selectionHasCooperationGroup: Bool {
        selectedNodes.contains { TachieControlName.parse($0.name, isFolder: $0.kind == .folder).cooperationGroup != nil }
    }

    var cooperationCategories: [String] {
        Set(cooperationGroups.compactMap(TachieControlName.cooperationCategory(of:)))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func select(_ id: UUID, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.command) {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        } else if modifiers.contains(.shift), let primarySelection,
                  let first = flattenedNodes.firstIndex(where: { $0.node.id == primarySelection }),
                  let last = flattenedNodes.firstIndex(where: { $0.node.id == id }) {
            selection.formUnion(flattenedNodes[min(first, last)...max(first, last)].map(\.node.id))
        } else {
            selection = [id]
        }
        primarySelection = selection.contains(id) ? id : flattenedNodes.last(where: { selection.contains($0.node.id) })?.node.id
    }

    /// The arrow keys move the selection through the layers in the order the tree shows them;
    /// with Shift the selection grows from where it began.
    func moveSelection(by offset: Int, among ids: [UUID], extending: Bool) {
        guard !ids.isEmpty else { return }
        let current = primarySelection.flatMap { ids.firstIndex(of: $0) }
        let target = ids[min(max((current ?? (offset > 0 ? -1 : ids.count)) + offset, 0), ids.count - 1)]
        select(target, modifiers: extending ? .shift : [])
    }

    func setRawName(_ name: String) {
        guard selection.count == 1, primarySelection != nil else { return }
        renameSelection(joinsTypingStep: true) { _ in name }
    }

    /// The name field changes the name with every key. The keys of one stay in the Undo step that the
    /// first key registered, so one Undo takes back what was typed. Another edit, or leaving the
    /// field, closes the step.
    @ObservationIgnored private var isTypingStepOpen = false

    func endTextEdit() { isTypingStepOpen = false }

    /// Flip variants follow their originals, so a mixed selection changes only the other items.
    func setDisplayMode(_ mode: TachieDisplayMode) {
        renameSelection(preferred: visibleExclusiveIDs) { node in
            let control = TachieControlName.parse(node.name, isFolder: node.kind == .folder)
            return control.flipDirection == nil ? control.settingDisplayMode(mode) : node.name
        }
    }

    func setAnimation(_ animation: TachieAnimationKind?) {
        renameSelection { node in
            guard node.kind == .folder else { return node.name }
            return TachieControlName.parse(node.name, isFolder: true).settingAnimation(animation)
        }
    }

    /// Setting a group also shows it when any of its members is shown, in the same edit.
    func setCooperationGroup(_ name: String?, renamedGroups: [String: String] = [:]) {
        let selected = Set(selectedNodes.map(\.id))
        var names: [UUID: String] = [:]
        for entry in flattenedNodes {
            let control = TachieControlName.parse(entry.node.name, isFolder: entry.node.kind == .folder)
            let group = selected.contains(entry.node.id) ? name
                : control.cooperationGroup.map { renamedGroups[$0] ?? $0 }
            if group != control.cooperationGroup { names[entry.node.id] = control.settingCooperationGroup(group) }
        }
        mutate { document in
            document.renameLayers(names)
            if let name { document.showCooperationGroup(name) }
        }
    }


    var isFlipSheetPresented = false {
        didSet { TachieOperationLog.record("flipSheet", editor: self, ["open": isFlipSheetPresented]) }
    }

    /// The original a linked flip variant follows: a same-folder item with its exact name.
    func flipOriginal(of node: PSDLayerNode) -> PSDLayerNode? {
        guard let document else { return nil }
        let siblings = document.location(of: node.id)?.parentID.flatMap { document.node(id: $0)?.children } ?? document.layers
        return PSDPreviewLayers.original(for: node, in: siblings)
    }

    /// Items in the same folder that can be an original, which never has a flip symbol itself.
    func flipCandidates(for node: PSDLayerNode) -> [PSDLayerNode] {
        guard let document else { return [] }
        let siblings = document.location(of: node.id)?.parentID.flatMap { document.node(id: $0)?.children } ?? document.layers
        return siblings.filter {
            $0.id != node.id && $0.kind != .automatic
                && TachieControlName.parse($0.name, isFolder: $0.kind == .folder).flipDirection == nil
        }
    }

    /// A variant is named after its original with the flip symbol; `+` overlays the original.
    func linkFlip(to original: PSDLayerNode, direction: TachieFlipDirection, overlays: Bool) {
        renameSelection { _ in original.name + direction.rawValue + (overlays ? "+" : "") }
    }

    func clearFlipLink() {
        renameSelection { node in
            TachieControlName.parse(node.name, isFolder: node.kind == .folder).settingFlip(nil)
        }
    }

    func toggleVisibility(_ id: UUID) {
        mutate { $0.toggleVisibility(id) }
    }

    func addEmptyExclusiveLayer() {
        guard let primarySelection, canAddEmptyExclusiveLayer else { return }
        mutate { _ = $0.addEmptyExclusiveLayer(relativeTo: primarySelection, name: WStrings.blankLayerName) }
    }

    func linkedFlipDirection(of node: PSDLayerNode) -> TachieFlipDirection? {
        document?.linkedFlipDirection(of: node)
    }

    var folderActionTitle: String {
        selection.count > 1 ? WStrings.moveIntoNewFolder : WStrings.addFolder
    }

    func addFolder() {
        guard let document else { return }
        let ids = selection
        let roots = document.movementRoots(ids)
        let destination = roots.first.flatMap { document.location(of: $0.id) }
            ?? PSDLayerDestination(parentID: nil, index: document.layers.count)
        let mode: TachieDisplayMode = !roots.isEmpty && roots.allSatisfy {
            TachieControlName.parse($0.name, isFolder: $0.kind == .folder).displayMode == .exclusive
        } ? .exclusive : .selection
        var created: UUID?
        mutate {
            created = $0.addFolder(name: TachieControlName.parse(WStrings.folder, isFolder: true).settingDisplayMode(mode),
                                   at: destination)
            if let created { $0.move(ids, to: .init(parentID: created, index: 0)) }
        }
        if let created { select(created, modifiers: []) }
    }

    var isNamingMerge = false {
        didSet { TachieOperationLog.record("mergeNameDialog", editor: self, ["open": isNamingMerge]) }
    }
    var mergeName = ""

    /// Two or more items under one parent, or one folder, become one pixel layer.
    func mergeRoots(of ids: Set<UUID>) -> [PSDLayerNode]? {
        guard let document, mergeTask == nil else { return nil }
        let roots = document.movementRoots(ids)
        guard Set(roots.map { document.location(of: $0.id)?.parentID }).count == 1,
              roots.count > 1 || roots.first?.kind == .folder else { return nil }
        return roots
    }

    private(set) var mergeTask: Task<Void, Never>?

    /// One folder keeps its name; other merges ask for the new layer's name first.
    func merge() {
        guard let roots = mergeRoots(of: selection) else { return }
        if roots.count == 1 {
            mergeSelection(named: roots[0].name)
        } else {
            mergeName = ""
            isNamingMerge = true
        }
    }

    /// Every item in the merge is composed, hidden ones included, as merging customarily does.
    /// A merged folder keeps its name, visibility, opacity and blend mode, which describe how
    /// it covers what is below.
    func mergeSelection(named name: String) {
        guard let document, let compositor, let roots = mergeRoots(of: selection) else { return }
        let preferred = visibleExclusiveIDs
        let sourceIndex = (flattenedNodes.compactMap(\.node.sourceIndex) + compositor.rasters.keys).max().map { $0 + 1 } ?? 0
        let started = ContinuousClock.now
        mergeTask = Task {
            defer { mergeTask = nil }
            do {
                let (edited, images, id) = try await Self.merge(document: document, compositor: compositor,
                    roots: roots, name: name, preferred: preferred, sourceIndex: sourceIndex)
                guard self.document?.layers == document.layers else { return }
                TachieOperationLog.record("mergeComposed", editor: self,
                    ["milliseconds": (ContinuousClock.now - started) / .milliseconds(1)])
                replaceDocument(edited, compositor: images)
                selection = [id]
                primarySelection = id
            } catch {
                self.error = error
            }
        }
    }

    @concurrent
    private static func merge(document: PSDDocument, compositor: PSDCompositor, roots: [PSDLayerNode],
                              name: String, preferred: Set<UUID>, sourceIndex: Int) async throws -> (PSDDocument, PSDCompositor, UUID) {
        let folder = roots.count == 1 ? roots[0] : nil
        func shown(_ nodes: [PSDLayerNode]) -> [PSDLayerNode] {
            nodes.map { node in
                var node = node
                node.isVisible = true
                node.children = shown(node.children)
                return node
            }
        }
        var source = document
        source.layers = shown(folder?.children ?? roots)
        let attributes = folder.flatMap { document.layerCompositing(id: $0.id) }
        let blendKey = attributes.map { $0.blendMode == "pass" ? "norm" : $0.blendMode } ?? "norm"
        let rgba = try PSDCompositor.rgba(compositor.render(source))
        var edited = document
        var images = compositor
        let result = try edited.replaceLayers(roots.map(\.id), withPixels: rgba, name: name,
            isVisible: folder?.isVisible ?? true, opacity: attributes?.opacity ?? 255,
            blendKey: blendKey, sourceIndex: sourceIndex)
        try images.addLayer(result.raster)
        PSDDocument.normalizeVisibility(in: &edited.layers, preferred: preferred)
        return (edited, images, result.id)
    }

    func deleteSelection() {
        let ids = selection
        mutate { $0.deleteLayers(ids) }
    }

    var copiedLayers: [TachieLayerTransfer] {
        guard let document, let compositor, !selection.isEmpty else { return [] }
        return [TachieLayerTransfer(document: document.copyingLayers(selection), compositor: compositor)]
    }

    func pasteLayers(_ items: [TachieLayerTransfer]) {
        guard var edited = document, var images = compositor, !items.isEmpty else { return }
        // Paste directly above the selected layer, in the same parent.
        var destination = primaryNode.flatMap { edited.location(of: $0.id) }
            ?? PSDLayerDestination(parentID: nil, index: edited.layers.count)
        do {
            var pasted: [UUID] = []
            for item in items {
                let result = try edited.pasteLayers(from: item.document, at: destination)
                images.addLayers(from: item.compositor, sourceIndices: result.sourceIndices)
                pasted += result.ids
                destination.index += result.ids.count
            }
            PSDDocument.normalizeVisibility(in: &edited.layers, preferred: visibleExclusiveIDs)
            replaceDocument(edited, compositor: images)
            selection = Set(pasted)
            primarySelection = pasted.last
        } catch {
            self.error = error
        }
    }

    var insertionBeforeID: UUID? {
        guard let document, let destination = dropDestination else { return nil }
        let siblings = destination.parentID.flatMap { document.node(id: $0)?.children } ?? document.layers
        if destination.index < siblings.count { return siblings[destination.index].id }
        guard let parent = destination.parentID,
              let parentIndex = flattenedNodes.firstIndex(where: { $0.node.id == parent }) else { return nil }
        let depth = flattenedNodes[parentIndex].depth
        return flattenedNodes.dropFirst(parentIndex + 1).first(where: { $0.depth <= depth })?.node.id
    }

    var insertionDepth: Int {
        guard let parent = dropDestination?.parentID else { return 0 }
        return (flattenedNodes.first(where: { $0.node.id == parent })?.depth ?? 0) + 1
    }

    enum MoveDirection { case up, down, left, right }

    func destination(for direction: MoveDirection) -> PSDLayerDestination? {
        guard let document, let first = document.movementRoots(selection).first,
              let location = document.location(of: first.id) else { return nil }
        let siblings = location.parentID.flatMap { document.node(id: $0)?.children } ?? document.layers
        switch direction {
        case .up:
            guard location.index > 0 else { return nil }
            return PSDLayerDestination(parentID: location.parentID, index: location.index - 1)
        case .down:
            let roots = Set(document.movementRoots(selection).map(\.id))
            guard let next = siblings.indices.dropFirst(location.index + 1).first(where: { !roots.contains(siblings[$0].id) }) else { return nil }
            return PSDLayerDestination(parentID: location.parentID, index: next + 1)
        case .left:
            guard let parent = location.parentID, let outer = document.location(of: parent) else { return nil }
            return PSDLayerDestination(parentID: outer.parentID, index: outer.index + 1)
        case .right:
            guard let folder = siblings.prefix(location.index).last(where: { $0.kind == .folder && !selection.contains($0.id) }) else { return nil }
            return PSDLayerDestination(parentID: folder.id, index: folder.children.count)
        }
    }

    func move(_ direction: MoveDirection) {
        guard let destination = destination(for: direction) else { return }
        move(to: destination)
    }

    func move(to destination: PSDLayerDestination) {
        let ids = selection
        guard document?.canMove(ids, to: destination) == true else { return }
        let preferred = visibleExclusiveIDs.subtracting(ids)
        mutate(preferred: preferred) { $0.move(ids, to: destination) }
        dropDestination = nil
    }

    func exportPNG(to destination: URL) async throws {
        guard let document, let compositor else { return }
        let started = ContinuousClock.now
        try await Self.writePNG(document, compositor: compositor, to: destination,
            flipHorizontal: previewFlipHorizontal, flipVertical: previewFlipVertical)
        TachieOperationLog.record("export", editor: self, ["format": "png", "file": destination.lastPathComponent,
            "milliseconds": (ContinuousClock.now - started) / .milliseconds(1)])
    }

    func exportPSD(to destination: URL) async throws {
        guard let document, let compositor else { return }
        let started = ContinuousClock.now
        try await Self.writePSD(document, compositor: compositor, to: destination)
        TachieOperationLog.record("export", editor: self, ["format": "psd", "file": destination.lastPathComponent,
            "milliseconds": (ContinuousClock.now - started) / .milliseconds(1),
            "tree": TachieOperationLog.tree(document.layers)])
        if self.document?.layers == document.layers { isEdited = false }
    }

    @concurrent
    private static func writePNG(_ document: PSDDocument, compositor: PSDCompositor,
                                 to destination: URL, flipHorizontal: Bool, flipVertical: Bool) async throws {
        try Task.checkCancellation()
        let data = try PSDCompositor.png(compositor.render(document,
            flipHorizontal: flipHorizontal, flipVertical: flipVertical))
        try Task.checkCancellation()
        try data.write(to: destination, options: .atomic)
    }

    @concurrent
    private static func writePSD(_ document: PSDDocument, compositor: PSDCompositor,
                                 to destination: URL) async throws {
        try Task.checkCancellation()
        let merged = try PSDCompositor.rgba(compositor.render(document))
        let data = try document.data(mergedRGBA: merged)
        try Task.checkCancellation()
        try data.write(to: destination, options: .atomic)
    }

    private func renameSelection(preferred: Set<UUID> = [], joinsTypingStep: Bool = false, operation: String = #function,
                                 _ name: (PSDLayerNode) -> String) {
        let names = Dictionary(uniqueKeysWithValues: selectedNodes.map { ($0.id, name($0)) })
        mutate(preferred: preferred, joinsTypingStep: joinsTypingStep, operation: operation) { $0.renameLayers(names) }
    }

    private func mutate(preferred: Set<UUID> = [], joinsTypingStep: Bool = false, operation: String = #function,
                        _ body: (inout PSDDocument) -> Void) {
        guard var edited = document else { return }
        body(&edited)
        PSDDocument.normalizeVisibility(in: &edited.layers, preferred: preferred)
        guard edited.layers != document?.layers else { return }
        replaceDocument(edited, joinsTypingStep: joinsTypingStep, operation: operation)
    }

    private func replaceDocument(_ value: PSDDocument, compositor: PSDCompositor? = nil, joinsTypingStep: Bool = false,
                                 operation: String = #function) {
        guard let before = document else { return }
        TachieOperationLog.record("edit", editor: self, [
            "operation": undoManager?.isUndoing == true ? "undo" : undoManager?.isRedoing == true ? "redo" : operation,
            "selection": TachieOperationLog.names(selection, in: before.layers),
            "changes": TachieOperationLog.diff(before.layers, value.layers)])
        if !(joinsTypingStep && isTypingStepOpen) {
            let beforeCompositor = self.compositor
            undoManager?.registerUndo(withTarget: self) { model in
                model.replaceDocument(before, compositor: beforeCompositor)
            }
        }
        isTypingStepOpen = joinsTypingStep
        document = value
        if let compositor { self.compositor = compositor }
        selection = selection.filter { value.node(id: $0) != nil }
        if let primarySelection, !selection.contains(primarySelection) {
            self.primarySelection = flattenedNodes.last(where: { selection.contains($0.node.id) })?.node.id
        }
        refreshPreview()
        isEdited = true
    }

    private func refreshPreview() {
        if partsPreview != nil { refreshPartsPreview() }
        guard let document, let compositor else { return }
        previewTask?.cancel()
        let horizontal = previewFlipHorizontal
        let vertical = previewFlipVertical
        let started = ContinuousClock.now
        let render = Task.detached(priority: .userInitiated) {
            try compositor.render(document, flipHorizontal: horizontal, flipVertical: vertical)
        }
        previewTask = Task {
            do {
                let image = try await withTaskCancellationHandler {
                    try await render.value
                } onCancel: {
                    render.cancel()
                }
                try Task.checkCancellation()
                TachieOperationLog.record("previewRendered", editor: self,
                    ["milliseconds": (ContinuousClock.now - started) / .milliseconds(1)])
                previewImage = image
                preview = NSImage(cgImage: image, size: .zero)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                previewImage = nil
                preview = nil
                self.error = error
            }
            previewTask = nil
        }
    }

    private var visibleExclusiveIDs: Set<UUID> {
        Set(flattenedNodes.filter {
            $0.node.isVisible && TachieControlName.parse($0.node.name, isFolder: $0.node.kind == .folder).displayMode == .exclusive
        }.map(\.node.id))
    }
}

/// Reads a PSD or PSB in the background. The main actor applies the result to the model.
struct TachieSettingsReader: DocumentReader {
    struct Loaded: Sendable {
        let url: URL
        let document: PSDDocument
        let compositor: PSDCompositor
        let image: CGImage
    }

    @concurrent
    func read(from source: URL, progress: consuming Subprogress) async throws -> sending Loaded {
        try Task.checkCancellation()
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        var document = try PSDDocument(data: data)
        PSDDocument.normalizeVisibility(in: &document.layers)
        try Task.checkCancellation()
        let compositor = try PSDCompositor(data: data)
        return Loaded(url: source, document: document, compositor: compositor, image: try compositor.render(document))
    }
}
