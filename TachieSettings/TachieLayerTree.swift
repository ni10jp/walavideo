import AppKit
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import WalavideoCore
import WalavideoUI

struct TachieLayerTree: View {
    @Bindable var model: TachieSettingsModel
    @State private var visibleWidth: CGFloat = 0
    @State private var rowWidth: CGFloat = 0

    var body: some View {
        let entries = model.layerSearch.isEmpty ? model.flattenedNodes
            : model.searchResults.map { (node: $0, depth: 0) }
        ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                if model.layerSearch.isEmpty {
                    TachieLayerTreeRows(model: model, entries: entries, width: max(visibleWidth, rowWidth))
                } else {
                    // Search results only switch visibility or lead to the item in the tree.
                    LazyVStack(alignment: .leading) {
                        ForEach(entries, id: \.node.id) { entry in
                            let node = entry.node
                            TachieLayerRowContent(node: node,
                                image: node.sourceIndex.flatMap { model.compositor?.images[$0] }.map { NSImage(cgImage: $0, size: .zero) },
                                flipDirection: model.linkedFlipDirection(of: node),
                                toggle: { model.toggleVisibility(node.id) })
                            .padding(.vertical, 5)
                            .padding(.horizontal, 8)
                            .contentShape(.rect)
                            .onTapGesture { model.reveal(node.id) }
                            .focusable()
                            .onKeyPress(.return, phases: [.down, .repeat]) { press in
                                guard press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else { return .ignored }
                                model.reveal(node.id)
                                return .handled
                            }
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel(TachieControlName.parse(node.name, isFolder: node.kind == .folder).displayName)
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction { model.reveal(node.id) }
                            .padding(.horizontal)
                            .frame(minWidth: visibleWidth, maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(width: max(visibleWidth, rowWidth), alignment: .leading)
                    .padding(.vertical)
                }
            }
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.containerSize.width }) { _, width in
                visibleWidth = width
            }
            .onChange(of: model.revealedLayerID) { _, id in
                guard let id else { return }
                proxy.scrollTo(id, anchor: .center)
                model.revealedLayerID = nil
            }
        }
        .onChange(of: entries.map { TachieLayerWidthInput($0, flipDirection: model.linkedFlipDirection(of: $0.node)) }, initial: true) { _, _ in
            rowWidth = TachieLayerRowContent.treeWidth(entries: entries, flipDirection: model.linkedFlipDirection)
        }
        .focusable(interactions: .edit)
        .onKeyPress(.space) {
            guard !model.selection.isEmpty else { return .ignored }
            model.togglePartsPreview()
            return .handled
        }
        .onMoveCommand { direction in
            let ids = entries.map(\.node.id)
            let extending = NSEvent.modifierFlags.contains(.shift)
            switch direction {
            case .up: model.moveSelection(by: -1, among: ids, extending: extending)
            case .down: model.moveSelection(by: 1, among: ids, extending: extending)
            default: break
            }
        }
        // The system's Edit > Delete, Delete and Forward Delete reach the tree here.
        .onDeleteCommand { model.deleteSelection() }
        .copyable(model.copiedLayers)
        .pasteDestination(for: TachieLayerTransfer.self, action: model.pasteLayers) { items in
            model.document == nil ? [] : items
        }
        .contextMenu { TachieLayerActions(model: model) }
    }
}

/// Geometry changes while rows are loaded must not rebuild the editor's document and commands.
private struct TachieLayerTreeRows: View {
    let model: TachieSettingsModel
    let entries: [(node: PSDLayerNode, depth: Int)]
    let width: CGFloat
    @State private var dropGeometry = TachieLayerDropGeometry()

    var body: some View {
        LazyVStack(alignment: .leading) {
            ForEach(entries, id: \.node.id) { entry in
                TachieLayerRow(model: model, node: entry.node, depth: entry.depth)
                    .padding(.horizontal)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .tachieRowFrame(entry.node.id)
                    .id(entry.node.id)
            }
        }
        .frame(width: width, alignment: .leading)
        .backgroundPreferenceValue(TachieTreeAnchorsPreference.self) { anchors in
            GeometryReader { geometry in
                let frames = anchors.rows.mapValues { geometry[$0] }
                TachieFolderGuides(entries: entries, rowFrames: frames,
                                   controlCenters: anchors.controls.mapValues { geometry[$0].midX })
                    .onChange(of: frames, initial: true) { _, frames in dropGeometry.rowFrames = frames }
            }
        }
        .contentShape(.rect)
        .onDrop(of: [UTType.tachieLayers], delegate: TachieLayerDrop(model: model, geometry: dropGeometry))
        .overlayPreferenceValue(TachieTreeAnchorsPreference.self) { anchors in
            GeometryReader { geometry in
                if model.dropDestination != nil {
                    if let id = model.insertionBeforeID, let anchor = anchors.rows[id] {
                        insertionLine.offset(y: geometry[anchor].minY)
                    } else if model.insertionBeforeID == nil {
                        insertionLine.offset(y: geometry.size.height - 2)
                    }
                }
            }
            .allowsHitTesting(false)
        }
        .padding(.vertical)
    }

    private var insertionLine: some View {
        Rectangle().fill(Color.accentColor).frame(height: 2)
            .padding(.leading, CGFloat(model.insertionDepth) * TachieLayerRowContent.indentation + 8)
            .padding(.trailing, 8)
            .padding(.horizontal)
            .allowsHitTesting(false)
    }
}

/// SwiftUI owns the standard Edit menu and keyboard routing. Only the layer data is app-specific.
struct TachieLayerTransfer: Transferable, Sendable {
    let document: PSDDocument
    let compositor: PSDCompositor

    static let contentType = UTType(exportedAs: "dev.walavideo.tachie-layer-copy", conformingTo: .data)

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: contentType) { item in
            try await item.data()
        } importing: { data in
            try await Self.decode(data)
        }
    }

    /// Pasting reads only the layer records, so the canvas composite is left out:
    /// composing and storing it made copying take seconds on large canvases.
    @concurrent
    func data() async throws -> Data {
        try document.data()
    }

    @concurrent
    static func decode(_ data: Data) async throws -> Self {
        try Self(document: PSDDocument(data: data), compositor: PSDCompositor(data: data))
    }
}

/// DropDelegate reads the latest measurements without rebuilding the rows after each measurement.
@MainActor
final class TachieLayerDropGeometry {
    var rowFrames: [UUID: CGRect]
    init(rowFrames: [UUID: CGRect] = [:]) { self.rowFrames = rowFrames }
}

private struct TachieLayerRow: View {
    @Bindable var model: TachieSettingsModel
    let node: PSDLayerNode
    let depth: Int
    @Environment(\.isFocused) private var treeIsFocused
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        let selected = model.selection.contains(node.id)
        // As in the system's lists: the accent colour with white text while the tree has focus
        // in the active window, and the unemphasized colour otherwise.
        let emphasized = selected && treeIsFocused && appearsActive
        TachieLayerRowContent(node: node,
            image: node.sourceIndex.flatMap { model.compositor?.images[$0] }.map { NSImage(cgImage: $0, size: .zero) },
            flipDirection: model.linkedFlipDirection(of: node),
            toggle: { model.toggleVisibility(node.id) })
        .padding(.vertical, 5)
        .padding(.horizontal, 8)
        .foregroundStyle(emphasized ? AnyShapeStyle(Color(nsColor: .alternateSelectedControlTextColor)) : AnyShapeStyle(.primary))
        .background(selected ? Color(nsColor: emphasized ? .selectedContentBackgroundColor
                                                          : .unemphasizedSelectedContentBackgroundColor) : .clear,
                    in: .rect(cornerRadius: 6))
        .overlay {
            if model.dropDestination?.parentID == node.id {
                RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 2)
            }
        }

        .padding(.leading, CGFloat(depth) * TachieLayerRowContent.indentation)
        .contentShape(.rect)
        .onTapGesture { model.select(node.id, modifiers: NSEvent.modifierFlags) }
        // The row is chosen by the click above, so it is a selectable element for VoiceOver, too.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(TachieControlName.parse(node.name, isFolder: node.kind == .folder).displayName)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.select(node.id, modifiers: []) }
        .onDrag {
            if !model.selection.contains(node.id) { model.select(node.id, modifiers: []) }
            let ids = model.selection
            model.draggedLayerIDs = ids
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: UTType.tachieLayers.identifier, visibility: .ownProcess) { completion in
                do { completion(try JSONEncoder().encode(ids), nil) }
                catch { completion(nil, error) }
                return nil
            }
            return provider
        }
        .contextMenu { TachieLayerActions(model: model, target: node) }
    }
}

struct TachiePreview: View {
    @Bindable var model: TachieSettingsModel
    @State private var zoom = TachiePreviewZoom()
    var body: some View {
        MovingCheckerboard()
            .overlay {
                // Checking parts swaps the image in place, keeping the zoom and position.
                TachieZoomableImage(image: model.partsPreview.map { NSImage(cgImage: $0, size: .zero) } ?? model.preview,
                                    zoom: zoom)
                if model.isRenderingPreview {
                    ProgressView()
                        .controlSize(.large)
                }
            }
            // While checking parts, a label over the preview says what it shows. Clear Liquid Glass
            // keeps the preview visible behind it; the glass chooses the text colour.
            .overlay(alignment: .bottom) {
                if let title = model.partsPreviewTitle {
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .glassEffect(.clear, in: .capsule)
                        .padding()
                }
            }
            .onChange(of: model.partsPreviewTitle) { _, title in
                if let title { AccessibilityNotification.Announcement(title).post() }
            }
            .focusedSceneValue(\.tachiePreviewZoom, zoom)
    }
}

struct TachieLayerDrop: DropDelegate {
    let model: TachieSettingsModel
    let geometry: TachieLayerDropGeometry

    func validateDrop(info: DropInfo) -> Bool { !model.draggedLayerIDs.isEmpty && info.hasItemsConforming(to: [UTType.tachieLayers]) }

    func dropEntered(info: DropInfo) {
        model.dropDestination = destination(at: info.location)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        model.dropDestination = destination(at: info.location)
        return DropProposal(operation: model.dropDestination == nil ? .forbidden : .move)
    }

    func destination(at point: CGPoint) -> PSDLayerDestination? {
        guard let document = model.document,
              let row = geometry.rowFrames.min(by: {
                  (abs($0.value.midY - point.y), $0.value.minY) < (abs($1.value.midY - point.y), $1.value.minY)
              }),
              let node = document.node(id: row.key),
              let location = document.location(of: node.id) else { return nil }
        let destination: PSDLayerDestination
        if node.kind == .folder, point.y >= row.value.minY + row.value.height / 3 {
            destination = PSDLayerDestination(parentID: node.id, index: node.children.count)
        } else {
            destination = PSDLayerDestination(parentID: location.parentID,
                                              index: location.index + (point.y >= row.value.midY ? 1 : 0))
        }
        return document.canMove(model.draggedLayerIDs, to: destination) ? destination : nil
    }

    func dropExited(info: DropInfo) { model.dropDestination = nil }

    func performDrop(info: DropInfo) -> Bool {
        guard let destination = destination(at: info.location),
              let provider = info.itemProviders(for: [UTType.tachieLayers]).first else { return false }
        provider.loadDataRepresentation(forTypeIdentifier: UTType.tachieLayers.identifier) { data, error in
            Task { @MainActor in
                do {
                    if let error { throw error }
                    guard let data else { throw CocoaError(.coderReadCorrupt) }
                    let ids = try JSONDecoder().decode(Set<UUID>.self, from: data)
                    guard let document = model.document,
                          ids.allSatisfy({ document.node(id: $0) != nil }) else { return }
                    model.selection = ids
                    model.move(to: destination)
                } catch { model.error = error }
            }
        }
        model.dropDestination = nil
        model.draggedLayerIDs = []
        return true
    }
}

private extension UTType {
    static let tachieLayers = UTType(exportedAs: "dev.walavideo.psd-layer", conformingTo: .data)
}

private struct TachieLayerActions: View {
    let model: TachieSettingsModel
    var target: PSDLayerNode?

    private var selectedIDs: Set<UUID> {
        if let target, !model.selection.contains(target.id) { return [target.id] }
        return model.selection
    }

    private func selectTarget() {
        if let target, !model.selection.contains(target.id) { model.select(target.id, modifiers: []) }
    }

    var body: some View {
        if model.document != nil {
            Button(selectedIDs.count > 1 ? WStrings.moveIntoNewFolder : WStrings.addFolder) {
                selectTarget()
                model.addFolder()
            }
            if model.mergeRoots(of: selectedIDs) != nil {
                Button(WStrings.mergeParts) {
                    selectTarget()
                    model.merge()
                }
            }
            if target.map({ TachieControlName.parse($0.name, isFolder: $0.kind == .folder).displayMode == .exclusive })
                ?? model.canAddEmptyExclusiveLayer {
                Button(WStrings.addBlankLayer) {
                    selectTarget()
                    model.addEmptyExclusiveLayer()
                }
            }
            if !selectedIDs.isEmpty {
                Divider()
                Button(WStrings.delete, role: .destructive) {
                    selectTarget()
                    model.deleteSelection()
                }
            }
        }
    }
}
