import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Shared layer rendering for the editor, material previews, and video export.
public struct PSDCompositor: Sendable {
    public private(set) var rasters: [Int: PSDLayerRaster]
    public private(set) var images: [Int: CGImage]

    public init(url: URL) throws {
        try self.init(data: Data(contentsOf: url))
    }

    public init(data: Data) throws {
        let decoded = try PSDLayerImageDecoder.decode(data: data)
        rasters = Dictionary(uniqueKeysWithValues: decoded.layers.map { ($0.sourceIndex, $0) })
        images = try Dictionary(uniqueKeysWithValues: decoded.layers.map { ($0.sourceIndex, try Self.image($0)) })
    }

    private static func image(_ layer: PSDLayerRaster) throws -> CGImage {
        guard let provider = CGDataProvider(data: layer.rgba as CFData),
              let image = CGImage(width: layer.width, height: layer.height,
                                  bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: layer.width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw CocoaError(.coderInvalidValue) }
        return image
    }

    /// A layer made by merging. An empty one has no raster, like an empty decoded layer.
    public mutating func addLayer(_ raster: PSDLayerRaster) throws {
        guard raster.width > 0 else { return }
        images[raster.sourceIndex] = try Self.image(raster)
        rasters[raster.sourceIndex] = raster
    }

    public mutating func addLayers(from source: PSDCompositor, sourceIndices: [Int: Int]) {
        for (old, new) in sourceIndices {
            if var raster = source.rasters[old] {
                raster.sourceIndex = new
                rasters[new] = raster
                images[new] = source.images[old]
            }
        }
    }

    public func render(_ document: PSDDocument, flipHorizontal: Bool = false, flipVertical: Bool = false) throws -> CGImage {
        guard let context = CGContext(data: nil, width: document.width, height: document.height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CocoaError(.coderInvalidValue) }
        context.translateBy(x: flipHorizontal ? CGFloat(document.width) : 0,
                            y: flipVertical ? CGFloat(document.height) : 0)
        context.scaleBy(x: flipHorizontal ? -1 : 1, y: flipVertical ? -1 : 1)
        let direction: TachieFlipDirection? = flipHorizontal ? (flipVertical ? .both : .horizontal) : (flipVertical ? .vertical : nil)
        func alphaMask(width: Int, height: Int, drawMask: (CGContext) throws -> Void) throws -> CGImage? {
            guard width > 0, height > 0 else { return nil }
            var rgbaBytes = [UInt8](repeating: 0, count: width * height * 4)
            try rgbaBytes.withUnsafeMutableBytes { raw in
                guard let maskContext = CGContext(
                    data: raw.baseAddress, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                ) else {
                    throw CocoaError(.coderInvalidValue)
                }
                try drawMask(maskContext)
            }
            var alphaBytes = [UInt8](repeating: 0, count: width * height)
            for index in 0..<(width * height) {
                alphaBytes[index] = rgbaBytes[index * 4 + 3]
            }
            guard let provider = CGDataProvider(data: Data(alphaBytes) as CFData) else { return nil }
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                           bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
        func draw(_ nodes: [PSDLayerNode], in targetContext: CGContext) throws {
            var clippingBase: (image: CGImage, rect: CGRect)?
            for index in nodes.indices.reversed() {
                let node = nodes[index]
                try Task.checkCancellation()
                let attributes = document.layerCompositing(id: node.id)
                let clipped = attributes?.clipping == true
                if !clipped { clippingBase = nil }
                guard node.isVisible else { continue }
                if clipped, clippingBase == nil { continue }
                let needsClippingBase = !clipped && index > nodes.startIndex
                    && document.layerCompositing(id: nodes[index - 1].id)?.clipping == true
                let opacity = Int(attributes?.opacity ?? (node.kind == .folder ? 255 : (node.sourceIndex.flatMap { rasters[$0]?.opacity } ?? 255)))
                if node.kind == .folder {
                    let blend = attributes?.blendMode ?? "pass"
                    targetContext.saveGState()
                    if clipped, let clippingBase { targetContext.clip(to: clippingBase.rect, mask: clippingBase.image) }
                    if opacity != 255 || blend != "pass" {
                        targetContext.setAlpha(CGFloat(opacity) / 255)
                        targetContext.setBlendMode(try Self.blendMode(blend == "pass" ? "norm" : blend))
                        targetContext.beginTransparencyLayer(auxiliaryInfo: nil)
                        try draw(node.children, in: targetContext)
                        targetContext.endTransparencyLayer()
                    } else {
                        try draw(node.children, in: targetContext)
                    }
                    targetContext.restoreGState()
                    if needsClippingBase {
                        let canvasRect = CGRect(x: 0, y: 0, width: document.width, height: document.height)
                        if let mask = try alphaMask(width: document.width, height: document.height, drawMask: { maskContext in
                            if opacity != 255 {
                                maskContext.setAlpha(CGFloat(opacity) / 255)
                                maskContext.beginTransparencyLayer(auxiliaryInfo: nil)
                                try draw(node.children, in: maskContext)
                                maskContext.endTransparencyLayer()
                            } else {
                                try draw(node.children, in: maskContext)
                            }
                        }) {
                            clippingBase = (mask, canvasRect)
                        }
                    }
                } else if let index = node.sourceIndex, let layer = rasters[index], let image = images[index] {
                    let rect = CGRect(x: layer.left, y: document.height - layer.top - layer.height,
                                      width: layer.width, height: layer.height)
                    targetContext.saveGState()
                    if clipped, let clippingBase { targetContext.clip(to: clippingBase.rect, mask: clippingBase.image) }
                    targetContext.setAlpha(CGFloat(layer.opacity) / 255)
                    targetContext.setBlendMode(try Self.blendMode(layer.blendModeKey))
                    targetContext.draw(image, in: rect)
                    targetContext.restoreGState()
                    if needsClippingBase {
                        let alphaFactor = CGFloat(layer.opacity) / 255
                        if let mask = try alphaMask(width: layer.width, height: layer.height, drawMask: { maskContext in
                            maskContext.setAlpha(alphaFactor)
                            maskContext.draw(image, in: CGRect(x: 0, y: 0, width: layer.width, height: layer.height))
                        }) {
                            clippingBase = (mask, rect)
                        }
                    }
                }
            }
        }
        try draw(PSDPreviewLayers.resolve(document.layers, direction: direction), in: context)
        guard let image = context.makeImage() else { throw CocoaError(.coderInvalidValue) }
        return image
    }

    public static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }

    public static func rgba(_ image: CGImage) throws -> Data {
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { throw CocoaError(.coderInvalidValue) }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        for pixel in 0..<(width * height) {
            let alpha = Int(pixels[pixel * 4 + 3])
            if alpha > 0 {
                for channel in 0..<3 {
                    pixels[pixel * 4 + channel] = UInt8(min(255, (Int(pixels[pixel * 4 + channel]) * 255 + alpha / 2) / alpha))
                }
            }
        }
        return Data(pixels)
    }

    private static func blendMode(_ key: String) throws -> CGBlendMode {
        switch key {
        case "norm": .normal
        case "mul ": .multiply
        case "scrn": .screen
        case "over": .overlay
        case "dark": .darken
        case "lite": .lighten
        case "div ": .colorDodge
        case "idiv": .colorBurn
        case "hLit": .hardLight
        case "sLit": .softLight
        case "diff": .difference
        case "smud": .exclusion
        case "hue ": .hue
        case "sat ": .saturation
        case "colr": .color
        case "lum ": .luminosity
        case "lddg": .plusLighter
        case "dkCl": .darken
        case "lgCl": .lighten
        case "diss": .normal
        default: throw CocoaError(.featureUnsupported)
        }
    }
}
