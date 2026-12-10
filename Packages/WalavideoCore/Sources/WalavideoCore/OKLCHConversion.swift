import Foundation

/// 表示参照 RGB。SDR では概ね 0…1。HDR では基準白を超える成分（>1）を許す。
public struct DisplayRGB: Sendable, Equatable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// 各成分を `[0, headroom]` にクリップ（SDR なら `headroom == 1`）。
    public func clipped(toHeadroom headroom: Double = 1) -> DisplayRGB {
        let hi = max(headroom, 0)
        return DisplayRGB(
            red: min(max(red, 0), hi),
            green: min(max(green, 0), hi),
            blue: min(max(blue, 0), hi)
        )
    }

    /// いずれかの成分が基準白（1）を超えるか。
    public var exceedsSDR: Bool {
        red > 1 + 1e-6 || green > 1 + 1e-6 || blue > 1 + 1e-6
    }

    public var maxComponent: Double {
        max(red, green, blue)
    }
}

public enum OKLCHConversion {
    /// ガマット探索の実用上限（CSS oklch 慣行）。
    public static let chromaSearchCeiling = 0.4

    /// OKLCH → ガンマ符号化表示 RGB（SDR UI / `Color(.displayP3, …)` 用）。
    /// `headroom` を超える成分は C を落として L/H を保持。
    public static func displayRGB(from color: OKLCHColor, headroom: Double = 1) -> DisplayRGB {
        let linear = linearRGB(from: color, headroom: headroom)
        return linearToSRGB((linear.red, linear.green, linear.blue))
    }

    /// OKLCH → 線形 RGB（Apple EDR: 基準白=1.0、`extendedLinearDisplayP3` 用）。
    /// WWDC21 *Explore HDR rendering with EDR* / WWDC22 *Display EDR content…*
    public static func linearRGB(from color: OKLCHColor, headroom: Double = 1) -> DisplayRGB {
        let hi = max(headroom, 1e-6)
        var c = color.chroma
        let step = max(color.chroma / 32, 0.001)
        let epsilon = 1e-4
        while c >= 0 {
            let lab = oklchToOklab(lightness: color.lightness, chroma: c, hue: color.hue)
            let linear = oklabToLinearRGB(l: lab.l, a: lab.a, b: lab.b)
            if linear.r >= -epsilon && linear.r <= hi + epsilon &&
                linear.g >= -epsilon && linear.g <= hi + epsilon &&
                linear.b >= -epsilon && linear.b <= hi + epsilon {
                return DisplayRGB(
                    red: min(max(linear.r, 0), hi),
                    green: min(max(linear.g, 0), hi),
                    blue: min(max(linear.b, 0), hi)
                )
            }
            c -= step
        }
        // 無彩色フォールバック: L を線形の粗い近似として使う（UI 用）。
        let gray = min(max(color.lightness, 0), hi)
        return DisplayRGB(red: gray, green: gray, blue: gray)
    }

    /// ガマットマップなしのガンマ符号化表示 RGB（範囲外成分あり得る）。マップの「真色」判定用。
    public static func unmappedDisplayRGB(from color: OKLCHColor) -> DisplayRGB {
        unmappedDisplayRGB(lightness: color.lightness, chroma: color.chroma, hue: color.hue)
    }

    /// ガマットマップなしの線形 RGB。
    public static func unmappedLinearRGB(from color: OKLCHColor) -> DisplayRGB {
        let lab = oklchToOklab(lightness: color.lightness, chroma: color.chroma, hue: color.hue)
        let linear = oklabToLinearRGB(l: lab.l, a: lab.a, b: lab.b)
        return DisplayRGB(red: linear.r, green: linear.g, blue: linear.b)
    }

    /// `headroom` 内にマップなしで収まるか（フォールバック不要か）。
    /// 判定は線形成分（EDR と同じ基準白=1）で行う。
    public static func isInGamut(
        lightness: Double,
        chroma: Double,
        hue: Double,
        headroom: Double = 1
    ) -> Bool {
        let hi = max(headroom, 1e-6)
        let epsilon = 1e-4
        let lab = oklchToOklab(lightness: lightness, chroma: chroma, hue: hue)
        let linear = oklabToLinearRGB(l: lab.l, a: lab.a, b: lab.b)
        return linear.r >= -epsilon && linear.r <= hi + epsilon &&
            linear.g >= -epsilon && linear.g <= hi + epsilon &&
            linear.b >= -epsilon && linear.b <= hi + epsilon
    }

    public static func isInGamut(_ color: OKLCHColor, headroom: Double = 1) -> Bool {
        isInGamut(
            lightness: color.lightness,
            chroma: color.chroma,
            hue: color.hue,
            headroom: headroom
        )
    }

    /// 表示 RGB → OKLCH（ガマットマップなし逆変換）。HDR 成分（>1）も受け付ける。
    public static func oklch(fromDisplayRGB rgb: DisplayRGB, alpha: Double = 1) -> OKLCHColor {
        let linear = srgbToLinear(rgb)
        let lab = linearRGBToOklab(r: linear.r, g: linear.g, b: linear.b)
        let (l, c, h) = oklabToOklch(l: lab.l, a: lab.a, b: lab.b)
        return OKLCHColor(lightness: max(0, l), chroma: max(0, c), hue: h, alpha: alpha)
    }

    /// ガンマ符号化 Display RGB → 線形成分（EDR 表示用）。
    public static func linearComponents(fromDisplayRGB rgb: DisplayRGB) -> DisplayRGB {
        let linear = srgbToLinear(rgb)
        return DisplayRGB(red: linear.r, green: linear.g, blue: linear.b)
    }

    /// 指定 L/H における、`headroom` 内の最大 Chroma（UI スライダー／マップ用）。
    public static func maxChroma(
        lightness: Double,
        hue: Double,
        headroom: Double = 1,
        searchCeiling: Double = chromaSearchCeiling
    ) -> Double {
        let hi = max(headroom, 1e-6)
        var low = 0.0
        var high = max(searchCeiling, 0)
        while high - low > 0.0001 {
            let mid = (low + high) / 2
            if isInGamut(lightness: lightness, chroma: mid, hue: hue, headroom: hi) {
                low = mid
            } else {
                high = mid
            }
        }
        return low
    }

    /// 無彩色線形 `(headroom, headroom, headroom)` の OKLCH 明度。L スライダー上限用。
    public static func maxLightness(forHeadroom headroom: Double) -> Double {
        let hi = max(headroom, 1)
        if hi <= 1 + 1e-9 { return 1 }
        let lab = linearRGBToOklab(r: hi, g: hi, b: hi)
        let (l, _, _) = oklabToOklch(l: lab.l, a: lab.a, b: lab.b)
        return max(1, l)
    }

    // MARK: - Internals

    private static func unmappedDisplayRGB(
        lightness: Double,
        chroma: Double,
        hue: Double
    ) -> DisplayRGB {
        let lab = oklchToOklab(lightness: lightness, chroma: chroma, hue: hue)
        let linear = oklabToLinearRGB(l: lab.l, a: lab.a, b: lab.b)
        return linearToSRGB(linear)
    }

    // MARK: - OKLCH ↔ OKLab

    static func oklchToOklab(lightness: Double, chroma: Double, hue: Double) -> (l: Double, a: Double, b: Double) {
        let hRad = CyclicDegrees.phase(hue) * .pi / 180
        return (lightness, chroma * cos(hRad), chroma * sin(hRad))
    }

    static func oklabToOklch(l: Double, a: Double, b: Double) -> (l: Double, c: Double, h: Double) {
        let c = sqrt(a * a + b * b)
        var h = atan2(b, a) * 180 / .pi
        if h < 0 { h += 360 }
        return (l, c, h)
    }

    // MARK: - OKLab ↔ linear sRGB (CSS Color 4)

    static func oklabToLinearRGB(l: Double, a: Double, b: Double) -> (r: Double, g: Double, b: Double) {
        let l_ = l + 0.3963377774 * a + 0.2158037573 * b
        let m_ = l - 0.1055613458 * a - 0.0638541728 * b
        let s_ = l - 0.0894841775 * a - 1.2914855480 * b
        let l3 = l_ * l_ * l_
        let m3 = m_ * m_ * m_
        let s3 = s_ * s_ * s_
        let r = +4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
        let g = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
        let b = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3
        return (r, g, b)
    }

    static func linearRGBToOklab(r: Double, g: Double, b: Double) -> (l: Double, a: Double, b: Double) {
        let l_ = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b
        let m_ = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b
        let s_ = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b
        let l = cbrtSigned(l_)
        let m = cbrtSigned(m_)
        let s = cbrtSigned(s_)
        let L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        let a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let b = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        return (L, a, b)
    }

    /// 拡張レンジ向け。負の線形成分も扱う（HDR 逆変換の安定化）。
    private static func cbrtSigned(_ value: Double) -> Double {
        if value >= 0 { return cbrt(value) }
        return -cbrt(-value)
    }

    /// 伝達関数は CSS sRGB。1 を超える／負も同じ式で延長（extended sRGB）。
    static func linearToSRGB(_ linear: (r: Double, g: Double, b: Double)) -> DisplayRGB {
        func channel(_ c: Double) -> Double {
            let sign: Double = c < 0 ? -1 : 1
            let absC = abs(c)
            let encoded: Double
            if absC <= 0.0031308 {
                encoded = 12.92 * absC
            } else {
                encoded = 1.055 * pow(absC, 1 / 2.4) - 0.055
            }
            return sign * encoded
        }
        return DisplayRGB(red: channel(linear.r), green: channel(linear.g), blue: channel(linear.b))
    }

    static func srgbToLinear(_ rgb: DisplayRGB) -> (r: Double, g: Double, b: Double) {
        func channel(_ c: Double) -> Double {
            let sign: Double = c < 0 ? -1 : 1
            let absC = abs(c)
            let linear: Double
            if absC <= 0.04045 {
                linear = absC / 12.92
            } else {
                linear = pow((absC + 0.055) / 1.055, 2.4)
            }
            return sign * linear
        }
        return (channel(rgb.red), channel(rgb.green), channel(rgb.blue))
    }
}
