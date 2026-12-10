import AppKit
import SwiftUI
import WalavideoCore
import WalavideoUI

struct PSDQuickLookPreview: View {
    @State private var document: PSDDocument
    @State private var image: CGImage
    @State private var search = ""
    @State private var zoom = TachiePreviewZoom()
    @State private var flipHorizontal = false
    @State private var flipVertical = false
    @State private var renderTask: Task<Void, Never>?
    let compositor: PSDCompositor

    init(document: PSDDocument, compositor: PSDCompositor, image: CGImage) {
        _document = State(initialValue: document)
        _image = State(initialValue: image)
        self.compositor = compositor
    }

    var body: some View {
        NavigationSplitView {
            TachieLayerTreeContent(layers: document.layers, images: compositor.images,
                                   search: $search, changeVisibility: toggleVisibility)
                .navigationSplitViewColumnWidth(min: 220, ideal: 300, max: 480)
        } detail: {
            MovingCheckerboard().overlay {
                TachieZoomableImage(image: NSImage(cgImage: image, size: .zero), zoom: zoom)
            }
            .toolbar {
                ToolbarItemGroup {
                    TachiePreviewFlipControls(horizontal: $flipHorizontal, vertical: $flipVertical)
                }
            }
        }
        .searchable(text: $search, placement: .sidebar)
        .onDisappear { renderTask?.cancel() }
        .onChange(of: flipHorizontal) { refreshImage() }
        .onChange(of: flipVertical) { refreshImage() }
    }

    private func toggleVisibility(_ node: PSDLayerNode) {
        document.toggleVisibility(node.id)
        refreshImage()
    }

    private func refreshImage() {
        let document = document
        let horizontal = flipHorizontal, vertical = flipVertical
        renderTask?.cancel()
        renderTask = Task {
            do {
                let updated = try await Self.render(document, with: compositor, horizontal: horizontal, vertical: vertical)
                try Task.checkCancellation()
                image = updated
            } catch {
                // Keep the last rendered preview if the render was superseded or failed.
            }
        }
    }

    @concurrent
    static func render(_ document: PSDDocument, with compositor: PSDCompositor,
                       horizontal: Bool = false, vertical: Bool = false) async throws -> CGImage {
        try compositor.render(TachiePlayback.animate(document, mouth: 0, eyes: 1),
                              flipHorizontal: horizontal, flipVertical: vertical)
    }
}
