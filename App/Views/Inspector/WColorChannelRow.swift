import AppKit
import SwiftUI
import WalavideoCore

/// ドラッグ中、表示整数が 1 変わるたびに Force Touch トラックパッドへ alignment 触覚。
enum DiscreteDragHaptics {
    static func tickIfDisplayedIntChanged(from old: Double, to new: Double) {
        guard old.rounded() != new.rounded() else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(
            .alignment,
            performanceTime: .now
        )
    }
}

/// 色チャンネルも標準の数値入力を使い、表示だけ小数第二位へ丸める。
struct WColorChannelRow: View {
    let title: String
    @Binding var color: OKLCHColor
    var axis: ColorChannelAxis
    var valueRangeOverride: ClosedRange<Double>? = nil
    var animation: WObjectAnimationBinding? = nil

    private var activeRange: ClosedRange<Double> { valueRangeOverride ?? axis.range }

    private var valueBinding: Binding<Double> {
        Binding(
            get: { axis.value(from: color) },
            set: { axis.apply($0, to: &color, range: activeRange) }
        )
    }

    var body: some View {
        WNumericRow(
            title: title,
            value: valueBinding,
            suffix: axis.suffix,
            animatable: true,
            format: .number.precision(.fractionLength(0...2)),
            animation: animation,
            sliderRange: activeRange,
            sliderTracksValue: axis == .oklchHue
        )
    }
}

/// HSBは作業用の値を直接編集し、OKLCHへの往復を挟まない。
struct WHSBChannelRow: View {
    let title: String
    @Binding var hsb: HSBColor
    var axis: HSBChannelAxis
    var headroom: Double = 1
    var valueRangeOverride: ClosedRange<Double>? = nil
    var animation: WObjectAnimationBinding? = nil

    private var activeRange: ClosedRange<Double> { valueRangeOverride ?? axis.range(headroom: headroom) }

    private var valueBinding: Binding<Double> {
        Binding(
            get: { axis.value(from: hsb) },
            set: { axis.apply($0, to: &hsb, range: activeRange) }
        )
    }

    var body: some View {
        WNumericRow(
            title: title,
            value: valueBinding,
            suffix: axis.suffix,
            animatable: true,
            format: .number.precision(.fractionLength(0...2)),
            animation: animation,
            sliderRange: activeRange,
            sliderTracksValue: axis == .hue
        )
    }
}

/// RGBはSDRの0…255、HDRの基準白1023とheadroomの範囲を使う。
struct WRGBChannelRow: View {
    let title: String
    @Binding var rgb: DisplayRGB
    var axis: RGBChannelAxis
    var headroom: Double = 1
    var animation: WObjectAnimationBinding? = nil

    private var activeRange: ClosedRange<Double> { axis.range(headroom: headroom) }

    private var valueBinding: Binding<Double> {
        Binding(
            get: { axis.value(from: rgb, headroom: headroom) },
            set: { axis.apply($0, to: &rgb, headroom: headroom, range: activeRange) }
        )
    }

    var body: some View {
        WNumericRow(
            title: title,
            value: valueBinding,
            animatable: true,
            format: .number.precision(.fractionLength(0...2)),
            animation: animation,
            sliderRange: activeRange
        )
    }
}

enum ColorChannelAxis: Equatable {
    case oklchLightness
    case oklchChroma
    case oklchHue
    case alpha

    var range: ClosedRange<Double> {
        switch self {
        case .oklchLightness, .oklchChroma, .alpha:
            return 0...100
        case .oklchHue:
            return 0...360
        }
    }

    var suffix: String {
        switch self {
        case .oklchLightness, .oklchChroma, .alpha:
            return "%"
        case .oklchHue:
            return "°"
        }
    }

    func value(from color: OKLCHColor) -> Double {
        switch self {
        case .oklchLightness: return color.lightness * 100
        case .oklchChroma: return color.chroma / OKLCHChroma.ceiling * 100
        case .oklchHue: return color.hue
        case .alpha: return color.alpha * 100
        }
    }

    func apply(_ raw: Double, to color: inout OKLCHColor, range: ClosedRange<Double>? = nil) {
        let bounds = range ?? self.range
        let clamped = min(max(raw, bounds.lowerBound), bounds.upperBound)
        switch self {
        case .oklchLightness:
            color.lightness = clamped / 100
        case .oklchChroma:
            color.chroma = clamped / 100 * OKLCHChroma.ceiling
        case .oklchHue:
            // 著者値は無制限。周期化は色変換／描画時だけ行う。
            color.hue = raw
        case .alpha:
            color.alpha = clamped / 100
        }
    }
}

enum HSBChannelAxis: Equatable {
    case hue
    case saturation
    case brightness

    func range(headroom: Double = 1) -> ClosedRange<Double> {
        switch self {
        case .hue: return 0...360
        case .saturation: return 0...100
        case .brightness: return 0...(100 * max(headroom, 1))
        }
    }

    var suffix: String {
        switch self {
        case .hue: return "°"
        case .saturation, .brightness: return "%"
        }
    }

    func value(from hsb: HSBColor) -> Double {
        switch self {
        case .hue: return hsb.hue
        case .saturation: return hsb.saturation * 100
        case .brightness: return hsb.brightness * 100
        }
    }

    func apply(_ raw: Double, to hsb: inout HSBColor, range: ClosedRange<Double>? = nil) {
        let bounds = range ?? self.range()
        let clamped = min(max(raw, bounds.lowerBound), bounds.upperBound)
        switch self {
        case .hue:
            // 著者値は無制限。周期化は色変換／描画時だけ行う。
            hsb.hue = raw
        case .saturation:
            hsb.saturation = clamped / 100
        case .brightness:
            hsb.brightness = clamped / 100
        }
    }
}

enum RGBChannelAxis: Equatable {
    case red
    case green
    case blue

    /// SDR=8bit(0…255)。HDR オン時は 10bit(基準白=1023)×headroom。
    static func unitScale(headroom: Double) -> Double {
        headroom > 1 + 1e-6 ? 1023 : 255
    }

    func range(headroom: Double = 1) -> ClosedRange<Double> {
        let scale = Self.unitScale(headroom: headroom)
        return 0...(scale * max(headroom, 1))
    }

    var title: String {
        switch self {
        case .red: return WStrings.red
        case .green: return WStrings.green
        case .blue: return WStrings.blue
        }
    }

    func value(from rgb: DisplayRGB, headroom: Double = 1) -> Double {
        let scale = Self.unitScale(headroom: headroom)
        switch self {
        case .red: return rgb.red * scale
        case .green: return rgb.green * scale
        case .blue: return rgb.blue * scale
        }
    }

    func apply(
        _ raw: Double,
        to rgb: inout DisplayRGB,
        headroom: Double = 1,
        range: ClosedRange<Double>? = nil
    ) {
        let bounds = range ?? self.range(headroom: headroom)
        let scale = Self.unitScale(headroom: headroom)
        let clamped = min(max(raw, bounds.lowerBound), bounds.upperBound)
        let unit = clamped / scale
        switch self {
        case .red: rgb.red = unit
        case .green: rgb.green = unit
        case .blue: rgb.blue = unit
        }
    }
}

// MARK: - リング／マップのつまみ

/// リング／マップのつまみ: 単色 fill + 白と黒のアウトライン。
struct ColorPickerThumb: View {
    var fill: Color
    var size: CGFloat = 16

    var body: some View {
        Circle()
            .fill(fill)
            .overlay {
                Circle()
                    .strokeBorder(.white, lineWidth: 2)
            }
            .overlay {
                Circle()
                    .strokeBorder(.black.opacity(0.35), lineWidth: 1)
            }
            .frame(width: size, height: size)
    }
}
