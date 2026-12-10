import AppKit

/// SVGをAppKitの`NSImage`で読み込み、ファイル本来の大きさでラスタライズする。
/// 実寸の取得と描画で同じ結果を使い、境界と画素の大きさを一致させる。
enum VectorImageLoader {
    static func scalableImage(url: URL) -> ScalableImage? {
        guard let image = NSImage(contentsOf: url) else { return nil }
        return ScalableImage.vector(image)
    }

    static func cgImage(url: URL) -> CGImage? {
        guard let image = NSImage(contentsOf: url) else { return nil }
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: [.ctm: NSAffineTransform()])
    }
}
