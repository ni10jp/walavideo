import Foundation

/// 周期的な度数値。著者値は常にそのまま保持し、位相化は描画・変換時だけに使う。
public enum CyclicDegrees {
    public static let fullTurn = 360.0

    /// 描画に使う 0…360° の等価位相。
    public static func phase(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0 }
        let remainder = degrees.truncatingRemainder(dividingBy: fullTurn)
        return remainder < 0 ? remainder + fullTurn : remainder
    }

    /// `phaseDegrees` を、`reference` と最も近い同値の周回へ持ち上げる。
    public static func nearestEquivalent(of phaseDegrees: Double, to reference: Double) -> Double {
        let phase = phase(phaseDegrees)
        guard reference.isFinite else { return phase }
        return phase + ((reference - phase) / fullTurn).rounded() * fullTurn
    }

    /// 変換前の度数が持つ、見た目に影響しない周回分。
    public static func turnOffset(of degrees: Double) -> Double {
        guard degrees.isFinite else { return 0 }
        return degrees - phase(degrees)
    }
}

/// OKLCH 正典の色([docs/design/color.md])。
/// L ≥ 0（SDR は概ね 0…1、HDR では 1 超可）、C ≥ 0、H は任意の有限度数（描画時のみ360°周期）、alpha 0…1。
public struct OKLCHColor: Codable, Sendable, Equatable, Hashable {
    public var lightness: Double
    public var chroma: Double
    public var hue: Double
    public var alpha: Double

    public init(lightness: Double, chroma: Double, hue: Double, alpha: Double = 1) {
        self.lightness = lightness
        self.chroma = chroma
        self.hue = hue
        self.alpha = alpha
    }

    /// 表示 RGB が基準白を超えるか（HDR ハイライト）。
    public var exceedsSDR: Bool {
        OKLCHConversion.unmappedDisplayRGB(from: self).exceedsSDR
            || lightness > 1 + 1e-6
    }

    public static let white = OKLCHColor(lightness: 1, chroma: 0, hue: 0)
    public static let black = OKLCHColor(lightness: 0, chroma: 0, hue: 0)
    public static let clear = OKLCHColor(lightness: 0, chroma: 0, hue: 0, alpha: 0)

    /// オブジェクトの既定タイトル色(タイムライン表示色)。`要確認`。
    public static let defaultObjectColor = OKLCHColor(lightness: 0.65, chroma: 0.12, hue: 250)

    /// タイムライン上のクリップ／行スウォッチ専用。明度だけ固定し、C/H で区別する。
    public static let timelineDisplayLightness: Double = 0.65

    public var forTimelineDisplay: OKLCHColor {
        OKLCHColor(
            lightness: Self.timelineDisplayLightness,
            chroma: chroma,
            hue: hue,
            alpha: alpha
        )
    }
}
