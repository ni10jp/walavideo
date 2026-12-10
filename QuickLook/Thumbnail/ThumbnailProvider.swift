import QuickLookThumbnailing
import WalavideoCore

final class ThumbnailProvider: QLThumbnailProvider {
    override func provideThumbnail(for request: QLFileThumbnailRequest,
                                   _ handler: @escaping (QLThumbnailReply?, (any Error)?) -> Void) {
        do {
            let url = request.fileURL
            guard case .character = try WalavideoWAIManifest.read(from: url) else {
                handler(nil, nil)
                return
            }
            let maximumPixels = Int(ceil(max(request.maximumSize.width, request.maximumSize.height) * request.scale))
            let image = try WalavideoWAIManifest.withCharacterPSD(in: url) {
                try QuickLookImage.artwork(at: $0, maximumPixelSize: maximumPixels)
            }
            let scale = min(request.maximumSize.width / CGFloat(image.width),
                            request.maximumSize.height / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            handler(QLThumbnailReply(contextSize: size, drawing: { context in
                context.draw(image, in: CGRect(origin: .zero, size: size))
                return true
            }), nil)
        } catch {
            handler(nil, error)
        }
    }
}
