import AppKit
import CoreGraphics
import CoreImage
import Foundation

/// Current drawing commands, independent of their source object and of later effects.
/// Pixel-processing stages consume these commands; geometric stages can sample them at their new size.
final class ScalableImage: @unchecked Sendable {
    private indirect enum Content {
        case pdf(CGPDFDocument)
        case nativeVector(NSImage)
        case transformed(ScalableImage, CGAffineTransform)
        case painted(CIImage, ScalableImage)
        case opacity(ScalableImage, Double)
        case brightness(ScalableImage, Double)
        case composition([Layer])
    }

    /// One placed object of a composition: its drawings in the composition's space and its layer opacity.
    struct Layer: Sendable {
        let drawings: [EffectDrawing]
        let opacity: CGFloat
    }

    /// Collects the placed layers of one composition, in drawing order, for the common compositor.
    final class Composition: @unchecked Sendable {
        private var layers: [Layer] = []
        private var isPixelOnly = false

        func append(_ drawings: [EffectDrawing], opacity: CGFloat) {
            layers.append(Layer(drawings: drawings, opacity: opacity))
        }

        /// A layer whose pixels a projection into depth has already fixed.
        func fixPixels() { isPixelOnly = true }

        /// The whole composition as one scalable drawing, or nil when no layer keeps drawing commands.
        func scalableImage(bounds: CGRect) -> ScalableImage? {
            guard !isPixelOnly, layers.contains(where: { layer in
                layer.drawings.contains { $0.scalableImage != nil || $0.scalableAlpha != nil }
            }) else { return nil }
            return ScalableImage(.composition(layers), bounds: bounds)
        }
    }
    private let content: Content
    let bounds: CGRect

    private init(_ content: Content, bounds: CGRect) { self.content = content; self.bounds = bounds }

    static func recording(bounds: CGRect, draw: (CGContext) -> Void) -> ScalableImage? {
        let data = NSMutableData()
        var box = bounds
        guard let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { return nil }
        context.beginPDFPage(nil)
        draw(context)
        context.endPDFPage()
        context.closePDF()
        guard let provider = CGDataProvider(data: data), let document = CGPDFDocument(provider) else { return nil }
        return ScalableImage(.pdf(document), bounds: bounds)
    }

    static func vector(_ image: NSImage) -> ScalableImage {
        ScalableImage(.nativeVector(image),bounds:CGRect(origin:.zero,size:image.size))
    }

    func transformed(by transform: CGAffineTransform) -> ScalableImage {
        if transform == .identity { return self }
        return ScalableImage(.transformed(self, transform), bounds: bounds.applying(transform))
    }

    func painted(with image: CIImage) -> ScalableImage {
        ScalableImage(.painted(image, self), bounds: bounds)
    }

    func applyingOpacity(_ amount: Double) -> ScalableImage {
        if amount == 1 { return self }
        return ScalableImage(.opacity(self, amount), bounds: bounds)
    }

    func applyingBrightness(_ amount: Double) -> ScalableImage {
        if amount == 1 { return self }
        return ScalableImage(.brightness(self, amount), bounds: bounds)
    }

    static func adjustingBrightness(_ image: CIImage, amount: Double) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: amount, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: amount, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: amount, w: 0),
        ])
    }

    func rasterized(by transform: CGAffineTransform = .identity, clip: CGRect? = nil,
                    colorSpace: CGColorSpace) throws -> CIImage {
        switch content {
        case let .transformed(source, prior):
            return try source.rasterized(by: prior.concatenating(transform), clip: clip, colorSpace: colorSpace)
        case let .painted(paint, mask):
            let mask = try mask.rasterized(by: transform, clip: clip, colorSpace: colorSpace)
            return paint.transformed(by: transform).applyingFilter("CISourceInCompositing", parameters: [
                kCIInputBackgroundImageKey: mask,
            ]).cropped(to: mask.extent)
        case let .opacity(source, amount):
            let image = try source.rasterized(by: transform, clip: clip, colorSpace: colorSpace)
            return image.applyingFilter("CIColorMatrix", parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: amount),
            ])
        case let .brightness(source, amount):
            return Self.adjustingBrightness(try source.rasterized(by: transform, clip: clip, colorSpace: colorSpace), amount: amount)
        case let .composition(layers):
            let extent = bounds.applying(transform).intersection(clip ?? bounds.applying(transform)).integral
            guard !extent.isEmpty else { return CIImage.empty() }
            return try layers.reduce(CIImage(color: .clear).cropped(to: extent)) { destination, layer in
                var drawings = EffectDrawing.transformed(layer.drawings, by: transform, extent: extent)
                for index in drawings.indices {
                    let original = layer.drawings[index]
                    if let vector = original.scalableImage {
                        drawings[index].image = try vector.rasterized(by: transform, clip: extent, colorSpace: colorSpace)
                    }
                    if let vector = original.scalableAlpha {
                        drawings[index].alphaMask = vector === original.scalableImage
                            ? drawings[index].image : try vector.rasterized(by: transform, clip: extent, colorSpace: colorSpace)
                    }
                }
                return PreparedEffectImage.composite(drawings, over: destination, opacity: layer.opacity).cropped(to: extent)
            }
        case let .nativeVector(image):
            return try rasterize(by:transform,clip:clip,colorSpace:colorSpace) { context in
                var proposed = bounds
                guard let cgImage = image.cgImage(forProposedRect:&proposed,
                    context:NSGraphicsContext(cgContext:context,flipped:false),hints:nil) else { throw CocoaError(.fileReadCorruptFile) }
                context.draw(cgImage,in:proposed)
            }
        case let .pdf(document):
            return try rasterize(by:transform,clip:clip,colorSpace:colorSpace) { context in
                guard let page = document.page(at:1) else { throw CocoaError(.coderInvalidValue) }
                context.drawPDFPage(page)
            }
        }
    }

    private func rasterize(by transform: CGAffineTransform, clip: CGRect?, colorSpace: CGColorSpace,
                           draw: (CGContext) throws -> Void) throws -> CIImage {
        let extent = bounds.applying(transform).intersection(clip ?? bounds.applying(transform)).integral
        guard !extent.isEmpty else { return CIImage.empty() }
        guard extent.width.isFinite,extent.height.isFinite,extent.width<CGFloat(Int.max),extent.height<CGFloat(Int.max),
              let context = EffectFrameRasterizer.makeContext(width:Int(extent.width),height:Int(extent.height),colorSpace:colorSpace)
        else { throw CocoaError(.coderInvalidValue) }
        context.translateBy(x:-extent.minX,y:-extent.minY)
        context.concatenate(transform)
        context.setAllowsAntialiasing(true);context.setShouldAntialias(true);context.interpolationQuality = .high
        try draw(context)
        guard let image = context.makeImage() else { throw CocoaError(.coderInvalidValue) }
        return CIImage(cgImage:image).transformed(by:CGAffineTransform(translationX:extent.minX,y:extent.minY))
    }
}
