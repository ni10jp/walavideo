import AppKit
import CoreGraphics
import SwiftUI
import WalavideoCore

/// 画面の EDR ヘッドルーム取得（NSScreen 一次 API）。
enum DisplayHDR {

    static func isAvailable(for screen: NSScreen? = NSScreen.main) -> Bool {
        guard let screen else { return false }
        return screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1 + 1e-3
    }

    static func editingHeadroom(for screen: NSScreen? = NSScreen.main) -> Double {
        guard let screen else { return 1 }
        let potential = screen.maximumPotentialExtendedDynamicRangeColorComponentValue
        if potential > 1 { return potential }
        let current = screen.maximumExtendedDynamicRangeColorComponentValue
        return max(current, 1)
    }

    static func maxOKLCHLightness(for screen: NSScreen? = NSScreen.main) -> Double {
        OKLCHConversion.maxLightness(forHeadroom: editingHeadroom(for: screen))
    }
}

/// 半透明の下地。AppKit の動的システム色を使い、外観・コントラスト設定へ追従する。
struct TransparencyCheckerboard: View {
    static let tileSize: CGFloat = 4
    var overlay: Color? = nil

    var body: some View {
        Canvas(opaque: false, rendersAsynchronously: false) { context, size in
            let controlBackground = Color(nsColor: .controlBackgroundColor)
            let underPageBackground = Color(nsColor: .underPageBackgroundColor)
            var row = 0
            var y: CGFloat = 0
            while y < size.height {
                var col = 0
                var x: CGFloat = 0
                while x < size.width {
                    context.fill(
                        Path(CGRect(x: x, y: y, width: Self.tileSize, height: Self.tileSize)),
                        with: .color(
                            (row + col).isMultiple(of: 2)
                                ? controlBackground
                                : underPageBackground
                        )
                    )
                    x += Self.tileSize
                    col += 1
                }
                y += Self.tileSize
                row += 1
            }
            if let overlay {
                context.fill(
                    Path(CGRect(origin: .zero, size: size)),
                    with: .color(overlay)
                )
            }
        }
    }
}

// MARK: - 畳み不透明度比較スウォッチ（純 SwiftUI。手製 CALayer EDR は使わない）

/// 左＝不透明な色、右＝現在の不透明度を適用した色。
///
/// - 境界は `HStack` の幾何分割のみ（画像リサイズ補間を使わない）。
/// - HDR 時は左をHDR・右をSDRで描き、不透明度が反映される右側と比較する。
/// - EDR 表示は SwiftUI `Color` + `extendedLinearDisplayP3` 線形成分
///   （WWDC21 *Explore HDR rendering with EDR* / WWDC22 *Display EDR content…*）。
/// - 手製 `CALayer.wantsExtendedDynamicRangeContent` は、非 ISO HDR コンテンツでは
///   公式の想定外で、隣接 SDR の見え方を壊し得るため使わない
///   （WWDC23 *Support HDR images*: CALayer HDR は ISO HDR タグ付き内容向け）。
struct OpacitySplitSwatch: View {
    var color: OKLCHColor
    var headroom: Double

    private var opaqueColor: OKLCHColor {
        var result = color
        result.alpha = 1
        return result
    }

    var body: some View {
        HStack(spacing: 0) {
            Rectangle()
                .fill(Color(opaqueColor, headroom: max(headroom, 1)))
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            TransparencyCheckerboard(overlay: Color(color))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - マップ表示（SwiftUI Image + allowedDynamicRange）

/// WWDC23: HDR 静止画は `Image` + `allowedDynamicRange`。
struct ColorMapImage: View {
    var image: CGImage?
    var displayScale: CGFloat
    var allowsHDR: Bool

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: displayScale)
                    .resizable()
                    .interpolation(.high)
                    .allowedDynamicRange(allowsHDR ? .high : .standard)
            }
        }
    }
}

// MARK: - ビットマップ生成

enum HDRBitmap {
    /// SDR マップ用。従来どおり 8bit Display P3（HDR 追加前と同じ経路）。
    static func makeSDRImage(
        pixelWidth: Int,
        pixelHeight: Int,
        fill: (_ column: Int, _ row: Int, _ width: Int, _ height: Int) -> (r: Double, g: Double, b: Double, a: Double)
    ) -> CGImage? {
        let width = max(pixelWidth, 1)
        let height = max(pixelHeight, 1)
        let bytesPerRow = width * 4
        var data = [UInt8](repeating: 0, count: bytesPerRow * height)

        for row in 0..<height {
            for column in 0..<width {
                let sample = fill(column, row, width, height)
                let offset = row * bytesPerRow + column * 4
                data[offset] = UInt8(min(max(sample.r * 255, 0), 255))
                data[offset + 1] = UInt8(min(max(sample.g * 255, 0), 255))
                data[offset + 2] = UInt8(min(max(sample.b * 255, 0), 255))
                data[offset + 3] = UInt8(min(max(sample.a * 255, 0), 255))
            }
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let cfData = data.withUnsafeBytes { Data($0) as CFData }
        guard let provider = CGDataProvider(data: cfData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// HDR マップ用。線形 float + `extendedLinearDisplayP3`（WWDC21/22 EDR）。
    static func makeEDRImage(
        pixelWidth: Int,
        pixelHeight: Int,
        fill: (_ column: Int, _ row: Int, _ width: Int, _ height: Int) -> (r: Double, g: Double, b: Double, a: Double)
    ) -> CGImage? {
        let width = max(pixelWidth, 1)
        let height = max(pixelHeight, 1)
        let bytesPerRow = width * MemoryLayout<Float>.size * 4
        var data = [Float](repeating: 0, count: width * height * 4)

        for row in 0..<height {
            for column in 0..<width {
                let sample = fill(column, row, width, height)
                let a = min(max(sample.a, 0), 1)
                let offset = (row * width + column) * 4
                data[offset] = Float(sample.r * a)
                data[offset + 1] = Float(sample.g * a)
                data[offset + 2] = Float(sample.b * a)
                data[offset + 3] = Float(a)
            }
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            ?? CGColorSpace(name: CGColorSpace.extendedDisplayP3)
            ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little
            .union(.floatComponents)
            .union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))

        let cfData = data.withUnsafeBytes { Data($0) as CFData }
        guard let provider = CGDataProvider(data: cfData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 32,
            bitsPerPixel: 128,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
