import AppKit
import SwiftUI
import WalavideoCore

/// Row positions change while scrolling; keeping them here leaves the document and its
/// flattened entries to the parent, which recomputes them only when the settings change.
public struct TachieLayerTreeContent: View {
    let entries: [(node: PSDLayerNode, depth: Int)]
    let images: [Int: CGImage]
    @Binding var search: String
    let changeVisibility: (PSDLayerNode) -> Void
    @State private var revealedID: UUID?
    @State private var visibleWidth: CGFloat = 0
    @State private var rowWidth: CGFloat = 0

    public init(layers: [PSDLayerNode], images: [Int: CGImage], search: Binding<String>,
                changeVisibility: @escaping (PSDLayerNode) -> Void) {
        entries = Self.flatten(layers)
        self.images = images
        _search = search
        self.changeVisibility = changeVisibility
    }

    /// Flip variants follow their originals. Check each level against its own siblings.
    private static func flatten(_ nodes: [PSDLayerNode], depth: Int = 0) -> [(node: PSDLayerNode, depth: Int)] {
        nodes.filter { PSDPreviewLayers.original(for: $0, in: nodes) == nil }
            .flatMap { [($0, depth)] + flatten($0.children, depth: depth + 1) }
    }

    public var body: some View {
        let shownEntries = search.isEmpty ? entries
            : entries.filter { $0.node.matchesTreeSearch(search) }.map { (node: $0.node, depth: 0) }
        ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading) {
                    if search.isEmpty {
                        ForEach(entries, id: \.node.id) { entry in
                            layerRow(entry.node, depth: entry.depth)
                                .padding(.horizontal)
                                .frame(minWidth: visibleWidth, maxWidth: .infinity, alignment: .leading)
                                .tachieRowFrame(entry.node.id)
                                .id(entry.node.id)
                        }
                    } else {
                        // As in the tachie settings window, the control switches visibility and the
                        // rest of a match leads to its place in the tree.
                        ForEach(entries.filter { $0.node.matchesTreeSearch(search) }, id: \.node.id) { entry in
                            let reveal = {
                                search = ""
                                revealedID = entry.node.id
                            }
                            TachieLayerRowContent(node: entry.node,
                                image: entry.node.sourceIndex.flatMap { images[$0] }
                                    .map { NSImage(cgImage: $0, size: .zero) },
                                flipDirection: nil,
                                toggle: { changeVisibility(entry.node) })
                            .padding(.vertical, 5).padding(.horizontal, 8)
                            .contentShape(.rect)
                            .onTapGesture(perform: reveal)
                            .focusable()
                            .onKeyPress(.return, phases: [.down, .repeat]) { press in
                                guard press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else { return .ignored }
                                reveal()
                                return .handled
                            }
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel(TachieControlName.parse(entry.node.name, isFolder: entry.node.kind == .folder).displayName)
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction { reveal() }
                            .padding(.horizontal)
                            .frame(minWidth: visibleWidth, maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(width: max(visibleWidth, rowWidth), alignment: .leading)
                .backgroundPreferenceValue(TachieTreeAnchorsPreference.self) { anchors in
                    if search.isEmpty {
                        GeometryReader { geometry in
                            TachieFolderGuides(entries: entries, rowFrames: anchors.rows.mapValues { geometry[$0] },
                                               controlCenters: anchors.controls.mapValues { geometry[$0].midX })
                        }
                    }
                }
                .padding(.vertical)
            }
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.containerSize.width }) { _, width in
                visibleWidth = width
            }
            .onChange(of: revealedID) { _, id in
                guard let id else { return }
                proxy.scrollTo(id, anchor: .center)
                revealedID = nil
            }
        }
        .onChange(of: shownEntries.map { TachieLayerWidthInput($0) }, initial: true) { _, _ in
            rowWidth = TachieLayerRowContent.treeWidth(entries: shownEntries, flipDirection: { _ in nil })
        }
    }

    private func layerRow(_ node: PSDLayerNode, depth: Int) -> some View {
        let control = TachieControlName.parse(node.name, isFolder: node.kind == .folder)
        return Button { changeVisibility(node) } label: {
            TachieLayerRowContent(node: node,
                image: node.sourceIndex.flatMap { images[$0] }.map { NSImage(cgImage: $0, size: .zero) },
                flipDirection: nil,
                toggle: { changeVisibility(node) })
            .allowsHitTesting(false)
            .padding(.vertical, 5).padding(.horizontal, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(control.displayName)
        .accessibilityAddTraits(node.isVisible ? .isSelected : [])
        .padding(.leading, CGFloat(depth) * TachieLayerRowContent.indentation)
    }

}
