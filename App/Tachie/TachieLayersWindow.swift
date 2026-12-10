import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalavideoCore
import WalavideoUI

struct TachieLayersWindow: View {
    let objectID: UUID?
    @Bindable var model: EditorModel

    func settingsBinding(for object: Object, settings: TachiePlayback) -> Binding<TachiePlayback> {
        let field = WalavideoAPI.objectTachie(object.id)
        return Binding(get: { field.value(in: model.project).flatMap { $0 } ?? settings }, set: { value in
            model.edit([field], actionName: WStrings.changeValue(WStrings.tachieLayers)) { $0 = value }
        })
    }

    var body: some View {
        if let id = objectID, let object = WalavideoAPI.object(id).value(in: model.project), let settings = object.tachie {
            TachieLayersWindowContent(object: object, settings: settingsBinding(for: object, settings: settings), model: model)
                .id(id)
        }
    }
}

/// Derive visibility from the project object; do not keep a second editable document.
private struct TachieLayersWindowContent: View {
    let object: Object
    @Binding var settings: TachiePlayback
    let model: EditorModel
    @State private var asset: TachieAsset?
    @State private var preview: CGImage?
    @State private var search = ""
    @State private var zoom = TachiePreviewZoom()
    @State private var previewFlipHorizontal: Bool
    @State private var previewFlipVertical: Bool
    @Environment(\.dismiss) private var dismiss

    init(object: Object, settings: Binding<TachiePlayback>, model: EditorModel) {
        self.object = object
        self.model = model
        _settings = settings
        _previewFlipHorizontal = State(initialValue: settings.wrappedValue.flipHorizontal)
        _previewFlipVertical = State(initialValue: settings.wrappedValue.flipVertical)
    }

    private struct PreviewRequest: Equatable {
        let assetID: UUID?
        let settings: TachiePlayback
    }

    var body: some View {
        var previewSettings = settings
        previewSettings.flipHorizontal = previewFlipHorizontal
        previewSettings.flipVertical = previewFlipVertical
        return NavigationSplitView {
            Group {
                if let asset {
                    let document = settings.applying(to: asset.document)
                    TachieLayerTreeContent(layers: document.layers, images: asset.compositor.images,
                                           search: $search, changeVisibility: changeVisibility)
                        .background(WalavideoInspectorFocusMonitor().frame(width: 0, height: 0))
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 300, max: 480)
        } detail: {
            MovingCheckerboard().overlay {
                TachieZoomableImage(image: preview.map { NSImage(cgImage: $0, size: .zero) }, zoom: zoom)
            }
            .focusedSceneValue(\.tachiePreviewZoom, zoom)
            .toolbar {
                ToolbarItemGroup {
                    TachiePreviewFlipControls(horizontal: $previewFlipHorizontal, vertical: $previewFlipVertical)
                        .disabled(asset == nil)
                }
            }
        }
        // Visibility changes apply at once, so the window ends with the system's Done button.
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(role: .confirm) { dismiss() }
            }
        }
        .searchable(text: $search, placement: .sidebar)
        .navigationTitle(WStrings.windowTitleWithKind(model.projectDisplayName, object.media?.displayName ?? ""))
        .background(WalavideoTabbingDisallowed())
        .task(id: object.media?.token) {
            asset = nil
            guard let media = object.media, let url = model.resolvedURL(for: media) else { return }
            do {
                let loaded = try await TachieAssets.shared.asset(at: url)
                try Task.checkCancellation()
                asset = loaded
            } catch is CancellationError {
            } catch { model.presentError(error) }
        }
        .task(id: PreviewRequest(assetID: asset.flatMap { _ in object.media?.token }, settings: previewSettings)) {
            guard let asset else { preview = nil; return }
            do {
                let image = try await Self.render(asset: asset, settings: previewSettings)
                try Task.checkCancellation()
                preview = image
            } catch is CancellationError {
            } catch { model.presentError(error) }
        }
    }

    @concurrent
    private static func render(asset: TachieAsset, settings: TachiePlayback) async throws -> CGImage {
        let document = TachiePlayback.animate(settings.applying(to: asset.document), mouth: 0, eyes: 1)
        return try asset.compositor.render(document, flipHorizontal: settings.flipHorizontal,
                                           flipVertical: settings.flipVertical)
    }

    private func changeVisibility(_ node: PSDLayerNode) {
        guard let asset else { return }
        var document = settings.applying(to: asset.document)
        let before = document.layers
        document.toggleVisibility(node.id)
        TachieOperationLog.record("playbackVisibility", editor: model, [
            "object": object.id.uuidString.prefix(8).description, "clicked": node.name,
            "changes": TachieOperationLog.diff(before, document.layers)])
        var value = settings
        value.capture(document)
        settings = value
    }
}
