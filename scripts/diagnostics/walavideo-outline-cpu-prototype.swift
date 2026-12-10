import Foundation
import Accelerate
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import WalavideoCore
@testable import walavideo

// Investigation only: alpha-level integration is a measured approximation, not a shipping effect.
struct AlphaContours {
    struct Node { var point: CGPoint; var neighbors: [Int] }
    let values: [Float]
    let width: Int
    let height: Int
    let cells: [(x: Int, y: Int, samples: SIMD4<Float>)]

    init(values: [Float], width: Int, height: Int) {
        self.values = values; self.width = width; self.height = height
        var cells: [(x: Int, y: Int, samples: SIMD4<Float>)] = []
        for y in 0..<(height - 1) {
            for x in 0..<(width - 1) {
                let index = y * width + x
                let samples = SIMD4(values[index], values[index + 1], values[index + width + 1], values[index + width])
                if samples.min() != samples.max() {
                    cells.append((x, y, samples))
                }
            }
        }
        self.cells = cells
    }

    func path(at threshold: Float) -> CGPath {
        var nodes: [Int: Node] = [:]
        func connect(_ a: Int, _ b: Int, x: Int, y: Int, samples: SIMD4<Float>) {
            func vertex(_ edge: Int) -> (Int, CGPoint) {
                let indices = [(0, 1), (1, 2), (3, 2), (0, 3)]
                let (i, j) = indices[edge]
                let t = CGFloat((threshold - samples[i]) / (samples[j] - samples[i]))
                switch edge {
                case 0: return ((y * width + x) * 2, CGPoint(x: CGFloat(x) + t + 0.5, y: CGFloat(y) + 0.5))
                case 1: return ((y * width + x + 1) * 2 + 1, CGPoint(x: CGFloat(x) + 1.5, y: CGFloat(y) + t + 0.5))
                case 2: return (((y + 1) * width + x) * 2, CGPoint(x: CGFloat(x) + t + 0.5, y: CGFloat(y) + 1.5))
                default: return ((y * width + x) * 2 + 1, CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + t + 0.5))
                }
            }
            let (i, p) = vertex(a), (j, q) = vertex(b)
            nodes[i, default: Node(point: p, neighbors: [])].neighbors.append(j)
            nodes[j, default: Node(point: q, neighbors: [])].neighbors.append(i)
        }
        let pairs: [[(Int, Int)]] = [[], [(3, 0)], [(0, 1)], [(3, 1)], [(1, 2)], [],
                                   [(0, 2)], [(3, 2)], [(2, 3)], [(0, 2)], [],
                                   [(1, 2)], [(1, 3)], [(0, 1)], [(3, 0)], []]
        for cell in cells {
                let x = cell.x, y = cell.y, samples = cell.samples
                var code = 0
                for i in 0..<4 where samples[i] >= threshold { code |= 1 << i }
                if code == 0 || code == 15 { continue }
                let edges: [(Int, Int)]
                if code == 5 || code == 10 {
                    let determinant = (samples[0] - threshold) * (samples[2] - threshold)
                                    - (samples[1] - threshold) * (samples[3] - threshold)
                    edges = determinant > 0 ? [(0, 1), (2, 3)] : [(0, 3), (1, 2)]
                } else { edges = pairs[code] }
                for (a, b) in edges { connect(a, b, x: x, y: y, samples: samples) }
        }
        let result = CGMutablePath()
        var visited: Set<Int> = []
        for start in nodes.keys.sorted() where !visited.contains(start) {
            var points: [CGPoint] = []
            var previous = -1, current = start
            repeat {
                guard let node = nodes[current], node.neighbors.count == 2 else { fatalError("Open contour") }
                visited.insert(current)
                points.append(node.point)
                let next = node.neighbors[0] == previous ? node.neighbors[1] : node.neighbors[0]
                previous = current
                current = next
            } while current != start
            let polygon = simplified(points)
            guard let first = polygon.first else { continue }
            result.move(to: first)
            for point in polygon.dropFirst() { result.addLine(to: point) }
            result.closeSubpath()
        }
        return result
    }

    // Remove sampling stair steps before native line joining. Tolerance is in the 2x mask grid.
    private func simplified(_ points: [CGPoint]) -> [CGPoint] {
        guard points.count > 3 else { return points }
        func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            let dx = b.x - a.x, dy = b.y - a.y
            let length = dx * dx + dy * dy
            if length == 0 { return hypot(p.x - a.x, p.y - a.y) }
            let t = min(1, max(0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / length))
            return hypot(p.x - a.x - t * dx, p.y - a.y - t * dy)
        }
        func reduce(_ points: ArraySlice<CGPoint>) -> [CGPoint] {
            guard let first = points.first, let last = points.last else { return [] }
            if points.count <= 2 { return Array(points) }
            var largest: CGFloat = 0, pivot = points.startIndex
            for i in points.indices.dropFirst().dropLast() {
                let d = distance(points[i], first, last)
                if d > largest { largest = d; pivot = i }
            }
            if largest <= 1.0 { return [first, last] }
            return Array(reduce(points[...pivot]).dropLast()) + reduce(points[pivot...])
        }
        let split = points.indices.max {
            hypot(points[$0].x - points[0].x, points[$0].y - points[0].y)
                < hypot(points[$1].x - points[0].x, points[$1].y - points[0].y)
        }!
        let closed = points + [points[0]]
        var polygon = Array(reduce(closed[...split]).dropLast()) + Array(reduce(closed[split...]).dropLast())
        var index = 0
        while polygon.count > 3 && index < polygon.count {
            let previous = (index + polygon.count - 1) % polygon.count
            let next = (index + 1) % polygon.count
            if distance(polygon[index], polygon[previous], polygon[next]) <= 1.0 {
                polygon.remove(at: index)
                index = 0
            } else { index += 1 }
        }
        return polygon
    }
}

let context = CIContext(options: [.useSoftwareRenderer: false, .workingColorSpace: NSNull()])
let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
func alpha(_ image: CIImage, extent: CGRect) -> [Float] {
    let width = Int(extent.width), height = Int(extent.height)
    var values = [Float](repeating: 0, count: width * height)
    values.withUnsafeMutableBytes {
        context.render(image, toBitmap: $0.baseAddress!, rowBytes: width * 4, bounds: extent,
                       format: .Af, colorSpace: nil)
    }
    return values
}

func nativeExpansion(_ image: CIImage, extent: CGRect, spread: CGFloat,
                     join: CGLineJoin, limit: CGFloat, levels: Int) throws -> CIImage {
    let scale = CGAffineTransform(scaleX: 2, y: 2)
    let bounds = extent.applying(scale)
    let source = image.samplingLinear().transformed(by: scale)
    let values = alpha(source, extent: bounds)
    let contours = AlphaContours(values: values, width: Int(bounds.width), height: Int(bounds.height))
    let highest = values.max() ?? 0
    let outputWidth = Int(extent.width), outputHeight = Int(extent.height)
    var accumulated = [Float](repeating: 0, count: outputWidth * outputHeight)
    var scratch = [Float](repeating: 0, count: outputWidth)
    var weight = highest / Float(levels) / 255
    for level in 0..<levels where highest > 0 {
        let path = contours.path(at: (Float(level) + 0.5) * highest / Float(levels))
        let stroke = spread == 0 ? path : path.copy(strokingWithWidth: abs(spread) * 4,
                                                  lineCap: .butt, lineJoin: join, miterLimit: limit)
        let region = path.boundingBoxOfPath.union(stroke.boundingBoxOfPath)
            .applying(CGAffineTransform(scaleX: 0.5, y: 0.5)).insetBy(dx: -2, dy: -2)
            .integral.intersection(CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight))
        if region.isEmpty { continue }
        let width = Int(region.width), height = Int(region.height)
        guard let bitmap = CGContext(data: nil, width: width, height: height,
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                     bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue),
              let bytes = bitmap.data?.assumingMemoryBound(to: UInt8.self)
        else { throw CocoaError(.coderInvalidValue) }
        bitmap.translateBy(x: -region.minX, y: -region.minY)
        bitmap.scaleBy(x: 0.5, y: 0.5)
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.setStrokeColor(gray: 1, alpha: 1)
        bitmap.setLineWidth(abs(spread) * 4)
        bitmap.setLineJoin(join)
        bitmap.setLineCap(.butt)
        bitmap.setMiterLimit(limit)
        bitmap.addPath(path)
        if spread > 0 { bitmap.drawPath(using: .eoFillStroke) }
        else {
            bitmap.drawPath(using: .eoFill)
            if spread < 0 {
                bitmap.setBlendMode(.clear)
                bitmap.addPath(path)
                bitmap.strokePath()
            }
        }
        scratch.withUnsafeMutableBufferPointer { floats in
            accumulated.withUnsafeMutableBufferPointer { output in
                for y in 0..<height {
                    let row = output.baseAddress! + (Int(region.maxY) - 1 - y) * outputWidth + Int(region.minX)
                    vDSP_vfltu8(bytes + y * bitmap.bytesPerRow, 1, floats.baseAddress!, 1, vDSP_Length(width))
                    vDSP_vsma(floats.baseAddress!, 1, &weight, row, 1, row, 1, vDSP_Length(width))
                }
            }
        }
    }
    let data = accumulated.withUnsafeBytes { Data($0) }
    return CIImage(bitmapData: data, bytesPerRow: outputWidth * 4,
                   size: CGSize(width: outputWidth, height: outputHeight), format: .Af, colorSpace: nil)
        .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))

}

func source(side: Int, opacity: CGFloat, rounded: Bool) throws -> CGImage {
    guard let bitmap = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw CocoaError(.coderInvalidValue) }
    bitmap.setFillColor(CGColor(gray: 1, alpha: opacity))
    if rounded {
        let rect = CGRect(x: CGFloat(side) * 0.28, y: CGFloat(side) * 0.28,
                          width: CGFloat(side) * 0.44, height: CGFloat(side) * 0.44)
        bitmap.addPath(CGPath(roundedRect: rect, cornerWidth: CGFloat(side) * 0.1,
                             cornerHeight: CGFloat(side) * 0.1, transform: nil))
    } else {
        bitmap.move(to: CGPoint(x: CGFloat(side) * 0.32, y: CGFloat(side) * 0.25))
        bitmap.addLine(to: CGPoint(x: CGFloat(side) * 0.5, y: CGFloat(side) * 0.72))
        bitmap.addLine(to: CGPoint(x: CGFloat(side) * 0.7, y: CGFloat(side) * 0.25))
        bitmap.closePath()
    }
    bitmap.fillPath()
    guard let result = bitmap.makeImage() else { throw CocoaError(.coderInvalidValue) }
    return result
}

func writePNG(_ image: CIImage, extent: CGRect, name: String) throws {
    let url = URL(fileURLWithPath: "/tmp/walavideo-file-loading-outline-2026-10-12/\(name).png")
    let paint = CIImage(color: .white).cropped(to: extent)
        .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: image])
    let opaque = paint.composited(over: CIImage(color: .black).cropped(to: extent))
    let cg = context.createCGImage(opaque, from: extent, format: .RGBA8,
                                   colorSpace: CGColorSpaceCreateDeviceRGB())!
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, cg, nil)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
}

@MainActor
func run() throws {
    for opacity in [0.1, 0.3, 0.8] {
        let cg = try source(side: 128, opacity: opacity, rounded: false)
        let image = CIImage(cgImage: cg), extent = image.extent
        let original = alpha(image, extent: extent)
        let restored = alpha(try nativeExpansion(image, extent: extent, spread: 0,
                                join: .round, limit: 4, levels: 128), extent: extent)
        let error = zip(original, restored).map { abs($0 - $1) }
        let flipped = (0..<128).flatMap { y in Array(restored[(127 - y) * 128..<(128 - y) * 128]) }
        let flipError = zip(original, flipped).map { abs($0 - $1) }
        print("RESTORE opacity=\(opacity) maxAlpha=\(restored.max() ?? 0) mae=\(error.reduce(0, +) / Float(error.count)) maxError=\(error.max() ?? 0) flippedMAE=\(flipError.reduce(0, +) / Float(flipError.count))")
    }
    for (outputWidth, side) in [(256, 256), (960, 540), (1920, 1080)] {
        let cg = try source(side: side, opacity: 0.3, rounded: false)
        let extent = CGRect(x: 0, y: 0, width: outputWidth, height: side)
        let image = CIImage(cgImage: cg)
            .transformed(by: CGAffineTransform(translationX: CGFloat(outputWidth - side) / 2, y: 0))
            .cropped(to: extent)
        let spread = CGFloat(side) / 16
        // Warm-up is excluded from all repeated timing records.
        _ = try nativeExpansion(image, extent: extent, spread: spread, join: .miter, limit: 4, levels: 32)
        for repeatIndex in 0..<3 {
        let input = CIImage(cgImage: try source(side: side, opacity: 0.3 + CGFloat(repeatIndex) * 0.025, rounded: false))
            .transformed(by: CGAffineTransform(translationX: CGFloat(outputWidth - side) / 2, y: 0))
            .cropped(to: extent)
        for levels in [32, 128] {
            for (name, join, limit) in [("miter", CGLineJoin.miter, CGFloat(4)),
                                       ("bevel", .bevel, 4), ("round", .round, 4),
                                       ("limited-miter", .miter, 1.1)] {
                let start = CFAbsoluteTimeGetCurrent()
                let expanded = try nativeExpansion(input, extent: extent, spread: spread,
                                                    join: join, limit: limit, levels: levels)
                let pixels = alpha(expanded, extent: extent)
                let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000
                let count = pixels.filter { $0 > 0.01 }.count
                print("CPU size=\(outputWidth)x\(side) levels=\(levels) join=\(name) repeat=\(repeatIndex) ms=\(elapsed) maxAlpha=\(pixels.max() ?? 0) pixels=\(count)")
                if side == 256 && levels == 128 && repeatIndex == 0 {
                    try writePNG(expanded, extent: extent, name: "walavideo-cpu-\(name)")
                }
            }
        }
        }
        for repeatIndex in 0..<4 {
        let input = CIImage(cgImage: try source(side: side, opacity: 0.3 + CGFloat(max(0, repeatIndex - 1)) * 0.025, rounded: false))
            .transformed(by: CGAffineTransform(translationX: CGFloat(outputWidth - side) / 2, y: 0))
            .cropped(to: extent)
        var frame = EffectFrame(currentImage: input, alphaMask: input, drawingBounds: extent,
                                itemBounds: extent)
        let start = CFAbsoluteTimeGetCurrent()
        let evaluator = EffectFrameEvaluator(colorSpace: colorSpace)
        evaluator.applyOutline(.init(color: .white, width: Double(spread), position: .outside,
                                     lineJoin: .round), to: &frame)
        let pixels = alpha(frame.currentAlphaMask, extent: extent)
        print("GPU size=\(outputWidth)x\(side) repeat=\(repeatIndex) ms=\((CFAbsoluteTimeGetCurrent() - start) * 1000) maxAlpha=\(pixels.max() ?? 0) pixels=\(pixels.filter { $0 > 0.01 }.count)")
        if side == 256 && repeatIndex == 1 { try writePNG(frame.currentAlphaMask, extent: extent, name: "walavideo-gpu-round") }
        }
    }
}
try await run()
