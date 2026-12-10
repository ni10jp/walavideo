import Foundation

/// HSB（HSV）成分。H は任意の有限度数（表示時のみ360°周期）、S/alpha 0…1、B は SDR で 0…1、HDR ではヘッドルームまで。
public struct HSBColor: Equatable, Sendable {
    public var hue: Double
    public var saturation: Double
    public var brightness: Double
    public var alpha: Double

    public init(hue: Double, saturation: Double, brightness: Double, alpha: Double = 1) {
        self.hue = hue
        self.saturation = saturation
        self.brightness = brightness
        self.alpha = alpha
    }
}

/// Display RGB ↔ HSB。OKLCH 正典への橋渡しは `OKLCHConversion` 経由。
public enum HSBConversion {
    public static func hsb(fromDisplayRGB rgb: DisplayRGB, alpha: Double = 1) -> HSBColor {
        let r = rgb.red, g = rgb.green, b = rgb.blue
        let maxC = max(r, g, b)
        let minC = min(r, g, b)
        let delta = maxC - minC
        let brightness = maxC
        let saturation = maxC <= 1e-12 ? 0 : delta / maxC
        var hue: Double = 0
        if delta > 1e-12 {
            if maxC == r {
                hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
                if hue < 0 { hue += 6 }
            } else if maxC == g {
                hue = ((b - r) / delta) + 2
            } else {
                hue = ((r - g) / delta) + 4
            }
            hue *= 60
        }
        return HSBColor(hue: hue, saturation: saturation, brightness: brightness, alpha: alpha)
    }

    /// 無彩色（黒・白・グレー）では RGB から色相・彩度が復元できないため、`previous` を残す。
    public static func hsb(
        fromDisplayRGB rgb: DisplayRGB,
        alpha: Double = 1,
        preserving previous: HSBColor
    ) -> HSBColor {
        let derived = hsb(fromDisplayRGB: rgb, alpha: alpha)
        if derived.brightness <= 1e-12 {
            return HSBColor(
                hue: previous.hue,
                saturation: previous.saturation,
                brightness: 0,
                alpha: alpha
            )
        }
        if derived.saturation <= 1e-12 {
            return HSBColor(
                hue: previous.hue,
                saturation: 0,
                brightness: derived.brightness,
                alpha: alpha
            )
        }
        return HSBColor(
            hue: CyclicDegrees.nearestEquivalent(of: derived.hue, to: previous.hue),
            saturation: derived.saturation,
            brightness: derived.brightness,
            alpha: derived.alpha
        )
    }

    /// - Parameter headroom: B の上限。SDR=1。HDR では EDR ヘッドルーム。
    public static func displayRGB(from hsb: HSBColor, headroom: Double = 1) -> DisplayRGB {
        let h = CyclicDegrees.phase(hsb.hue)
        let s = min(max(hsb.saturation, 0), 1)
        let v = min(max(hsb.brightness, 0), max(headroom, 0))
        if s <= 1e-12 {
            return DisplayRGB(red: v, green: v, blue: v)
        }
        let c = v * s
        let x = c * (1 - abs((h / 60).truncatingRemainder(dividingBy: 2) - 1))
        let m = v - c
        let rgb: (Double, Double, Double)
        switch h {
        case 0..<60: rgb = (c, x, 0)
        case 60..<120: rgb = (x, c, 0)
        case 120..<180: rgb = (0, c, x)
        case 180..<240: rgb = (0, x, c)
        case 240..<300: rgb = (x, 0, c)
        default: rgb = (c, 0, x)
        }
        return DisplayRGB(red: rgb.0 + m, green: rgb.1 + m, blue: rgb.2 + m)
    }
}

extension OKLCHColor {
    /// 表示色経由の HSB（編集 UI 用。正典は常に OKLCH）。
    /// HDR 成分を落とさないよう、十分大きな headroom で表示 RGB を取る。
    public var hsb: HSBColor {
        let headroom = max(1, OKLCHConversion.unmappedDisplayRGB(from: self).maxComponent)
        let rgb = OKLCHConversion.displayRGB(from: self, headroom: max(headroom, 1))
        var hsb = HSBConversion.hsb(fromDisplayRGB: rgb, alpha: alpha)
        hsb.hue = CyclicDegrees.nearestEquivalent(of: hsb.hue, to: hue)
        return hsb
    }

    public init(hsb: HSBColor) {
        let headroom = max(1, hsb.brightness)
        let rgb = HSBConversion.displayRGB(from: hsb, headroom: headroom)
        self = OKLCHConversion.oklch(fromDisplayRGB: rgb, alpha: hsb.alpha)
        hue += CyclicDegrees.turnOffset(of: hsb.hue)
    }
}
