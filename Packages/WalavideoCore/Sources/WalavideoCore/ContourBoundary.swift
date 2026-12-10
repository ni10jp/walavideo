import CoreGraphics
import Foundation

func fittedBoundaryCornerRadius(_ radius: Double, in size: CGSize) -> Double {
    guard radius.isFinite else { return 0 }
    return max(0, min(radius, size.width / 2, size.height / 2))
}

public struct ContourBoundarySettings: Codable, Equatable, Hashable, Sendable {
    public var usesVisualSize: Bool

    public init(usesVisualSize: Bool = false) {
        self.usesVisualSize = usesVisualSize
    }
}

/// A measured rectangle in the input boundary's local coordinates, with Y pointing down.
/// Coordinates are relative to the input boundary's top-left, independent of image padding.
public struct ContourBoundaryMeasurement: Equatable, Sendable {
    public let rect: CGRect
    /// Only the visual contour has one; the geometric contour is the rectangle as measured.
    public let cornerRadius: Double?

    public init(rect: CGRect, cornerRadius: Double? = nil) {
        self.rect = rect
        self.cornerRadius = cornerRadius.map { fittedBoundaryCornerRadius($0, in: rect.size) }
    }

    /// Measure row-major coverage with the first row at the top. Each sample covers one cell.
    public static func measure(alpha: UnsafeBufferPointer<UInt8>, width: Int, height: Int,
                               usesVisualSize: Bool, bytesPerRow: Int? = nil, bytesPerPixel: Int = 1) -> Self? {
        let stride = bytesPerRow ?? width
        guard width > 0, height > 0, bytesPerPixel > 0, stride / bytesPerPixel >= width,
              (height - 1) <= Int.max / stride else { return nil }
        let lastRow = (height - 1) * stride
        guard alpha.count > lastRow, (alpha.count - lastRow - 1) / bytesPerPixel >= width - 1 else { return nil }
        var threshold: UInt8 = 1
        if usesVisualSize {
            var peak: UInt8 = 0
            for y in 0..<height {
                for x in 0..<width {
                    peak = max(peak, alpha[y * stride + x * bytesPerPixel])
                }
            }
            threshold = max(1, peak / 8)
        }
        var leftmost = Array(repeating: width, count: height)
        var rightmost = Array(repeating: -1, count: height)
        var minY = height
        var maxY = -1
        for y in 0..<height {
            for x in 0..<width where alpha[y * stride + x * bytesPerPixel] >= threshold {
                leftmost[y] = min(x, leftmost[y])
                rightmost[y] = x
                minY = min(y, minY)
                maxY = y
            }
        }
        guard minY <= maxY, let minX = leftmost.min(), let maxX = rightmost.max() else { return nil }
        let boxWidth = maxX - minX + 1
        let boxHeight = maxY - minY + 1
        var rect = CGRect(x: minX, y: minY, width: boxWidth, height: boxHeight)
        guard usesVisualSize else { return Self(rect: rect) }
        let limit = Double(min(boxWidth, boxHeight)) / 2
        var cornerArea = [Double](repeating: 0, count: 4)
        let sampleDepth = Int(ceil(limit))
        for row in 0..<sampleDepth {
            let top = minY + row
            let bottom = maxY - row
            cornerArea[0] += min(limit, Double(leftmost[top] - minX))
            cornerArea[1] += min(limit, Double(maxX - rightmost[top]))
            cornerArea[2] += min(limit, Double(leftmost[bottom] - minX))
            cornerArea[3] += min(limit, Double(maxX - rightmost[bottom]))
        }
        // Only exterior space contributes; transparent details inside a row are not part of a corner.
        let arcAreaFraction = 1 - Double.pi / 4
        let radii = cornerArea.map { min(limit, sqrt($0 / arcAreaFraction)) }.sorted()
        // The middle two corners represent the common curve even with a local protrusion.
        let radius = (radii[1] + radii[2]) / 2
        var outsets = [Double](repeating: 0, count: 4)
        for y in minY...maxY where rightmost[y] >= 0 {
            let fromTop = Double(y - minY) + 0.5
            let fromBottom = Double(maxY - y) + 0.5
            let distance = [Double(leftmost[y] - minX) + 0.5, Double(maxX - rightmost[y]) + 0.5]
            for corner in 0..<4 {
                let side = corner % 2
                let vertical = corner < 2 ? 2 : 3
                let a = distance[side]
                let b = corner < 2 ? fromTop : fromBottom
                guard a < radius, b < radius else { continue }
                if boxHeight < boxWidth {
                    let needed = radius - a - sqrt(max(0, b * (2 * radius - b)))
                    outsets[side] = max(outsets[side], needed * 2 / 3)
                } else if boxWidth < boxHeight {
                    let needed = radius - b - sqrt(max(0, a * (2 * radius - a)))
                    outsets[vertical] = max(outsets[vertical], needed * 2 / 3)
                } else {
                    let needed = (2 * radius - a - b - sqrt(2 * radius * radius - (a - b) * (a - b))) / 2
                    outsets[side] = max(outsets[side], needed * 2 / 3)
                    outsets[vertical] = max(outsets[vertical], needed * 2 / 3)
                }
            }
        }
        rect = CGRect(x: rect.minX - outsets[0], y: rect.minY - outsets[2],
                      width: rect.width + outsets[0] + outsets[1],
                      height: rect.height + outsets[2] + outsets[3])
        return Self(rect: rect, cornerRadius: radius)
    }
}
