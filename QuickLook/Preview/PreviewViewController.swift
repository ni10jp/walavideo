import AppKit
import QuickLookUI
import SwiftUI
import WalavideoCore

final class PreviewViewController: NSHostingController<AnyView>, QLPreviewingController {
    @objc init() {
        super.init(rootView: AnyView(EmptyView()))
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder, rootView: AnyView(EmptyView()))
    }

    func preparePreviewOfFile(at url: URL) async throws {
        let content = try await Self.read(from: url)
        switch content {
        case let .image(image):
            show(PreviewImage(image: image))
        case let .osozai(name, instructions):
            show(ScrollView {
                VStack(alignment: .leading) {
                    Text(verbatim: name).font(.headline).accessibilityAddTraits(.isHeader)
                    Text(verbatim: instructions).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            })
        case let .character(name, image):
            show(VStack {
                Text(verbatim: name).font(.headline).accessibilityAddTraits(.isHeader)
                PreviewImage(image: image)
            }.padding())
        case let .psd(document, compositor, image):
            show(PSDQuickLookPreview(document: document, compositor: compositor, image: image))
        }
    }

    private func show(_ content: some View) {
        // Each prepared file owns its preview image and temporary layer settings.
        rootView = AnyView(content.id(UUID()))
    }

    private enum Content: Sendable {
        case image(CGImage)
        case osozai(name: String, instructions: String)
        case character(name: String, image: CGImage)
        case psd(PSDDocument, PSDCompositor, CGImage)
    }

    @concurrent
    private static func read(from url: URL) async throws -> Content {
        switch url.pathExtension.lowercased() {
        case "wai":
            switch try WalavideoWAIManifest.read(from: url) {
            case let .osozai(name, instructions):
                return .osozai(name: name, instructions: instructions)
            case let .character(name):
                let image = try WalavideoWAIManifest.withCharacterPSD(in: url) {
                    try QuickLookImage.artwork(at: $0, maximumPixelSize: 1024)
                }
                return .character(name: name, image: image)
            }
        default:
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let source = try PSDDocument(data: data)
            if source.layers.isEmpty {
                return .image(try QuickLookImage.artwork(at: url, maximumPixelSize: 1024))
            }
            let document = TachiePlayback.addingAnimationChoices(to: source, name: WStrings.tachieAutomatic)
            let compositor = try PSDCompositor(data: data)
            let image = try await PSDQuickLookPreview.render(document, with: compositor)
            return .psd(document, compositor, image)
        }
    }
}

private struct PreviewImage: View {
    let image: CGImage

    var body: some View {
        GeometryReader { geometry in
            Image(image, scale: 1, label: Text(WStrings.image))
                .resizable()
                .scaledToFit()
                .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }
}
