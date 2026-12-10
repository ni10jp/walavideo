import SwiftUI
import AppKit
import WalavideoCore

extension Color {
    /// SDR 表示。常にガンマ符号化 Display P3（HDR オフの畳みと同一経路）。
    init(_ c: OKLCHColor) {
        let rgb = OKLCHConversion.displayRGB(from: c, headroom: 1)
        self = Color(
            .displayP3,
            red: min(max(rgb.red, 0), 1),
            green: min(max(rgb.green, 0), 1),
            blue: min(max(rgb.blue, 0), 1),
            opacity: c.alpha
        )
    }

    /// `headroom == 1` または基準白以内 → `Color(oklch)` と同一。
    /// 基準白超え → Apple EDR（線形 + `extendedLinearDisplayP3`）。
    init(_ c: OKLCHColor, headroom: Double) {
        let hi = max(headroom, 1)
        if hi <= 1 + 1e-6 {
            self.init(c)
            return
        }
        let linear = OKLCHConversion.linearRGB(from: c, headroom: hi)
        if !linear.exceedsSDR {
            // SDR 内は必ずガンマ Display P3 経路（経路差で色が変わらないようにする）
            self.init(c)
            return
        }
        self = Self.edrColor(linear: linear, opacity: c.alpha)
    }

    /// HSB 編集 UI 用。OKLCH 往復せず Display RGB を直接使う。
    init(_ hsb: HSBColor) {
        let rgb = HSBConversion.displayRGB(from: hsb, headroom: 1)
        self = Color(
            .displayP3,
            red: min(max(rgb.red, 0), 1),
            green: min(max(rgb.green, 0), 1),
            blue: min(max(rgb.blue, 0), 1),
            opacity: hsb.alpha
        )
    }

    init(_ hsb: HSBColor, headroom: Double) {
        let hi = max(headroom, 1)
        if hi <= 1 + 1e-6 {
            self.init(hsb)
            return
        }
        let rgb = HSBConversion.displayRGB(from: hsb, headroom: hi)
        if !rgb.exceedsSDR {
            self.init(hsb)
            return
        }
        // HSB の displayRGB はガンマ側。EDR には線形へ戻してから載せる。
        let linear = OKLCHConversion.linearComponents(fromDisplayRGB: rgb)
        self = Self.edrColor(linear: linear, opacity: hsb.alpha)
    }

    /// WWDC21/22: EDR は線形成分を `extendedLinearDisplayP3` に載せる。
    private static func edrColor(linear: DisplayRGB, opacity: Double) -> Color {
        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            ?? CGColorSpace(name: CGColorSpace.extendedDisplayP3)
            ?? CGColorSpaceCreateDeviceRGB()
        let components: [CGFloat] = [
            CGFloat(linear.red),
            CGFloat(linear.green),
            CGFloat(linear.blue),
            CGFloat(min(max(opacity, 0), 1)),
        ]
        if let cg = CGColor(colorSpace: space, components: components) {
            return Color(cg)
        }
        return Color(
            .displayP3,
            red: min(max(linear.red, 0), 1),
            green: min(max(linear.green, 0), 1),
            blue: min(max(linear.blue, 0), 1),
            opacity: opacity
        )
    }
}

extension OKLCHColor {
    init(_ color: Color) {
        self.init(nsColor: NSColor(color))
    }

    /// スポイト等の AppKit 色。拡張 Display P3 の CGColor 経由で安全に変換し、だめなら sRGB にフォールバック。
    init(nsColor: NSColor) {
        if let space = CGColorSpace(name: CGColorSpace.extendedDisplayP3),
           let converted = nsColor.cgColor.converted(to: space, intent: .defaultIntent, options: nil),
           let components = converted.components, components.count >= 4 {
            let rgb = DisplayRGB(
                red: Double(components[0]),
                green: Double(components[1]),
                blue: Double(components[2])
            )
            self = OKLCHConversion.oklch(fromDisplayRGB: rgb, alpha: Double(components[3]))
            return
        }
        guard let converted = nsColor.usingColorSpace(.displayP3)
            ?? nsColor.usingColorSpace(.sRGB) else {
            self = OKLCHColor(lightness: 0, chroma: 0, hue: 0, alpha: Double(nsColor.alphaComponent))
            return
        }
        let rgb = DisplayRGB(
            red: Double(converted.redComponent),
            green: Double(converted.greenComponent),
            blue: Double(converted.blueComponent)
        )
        self = OKLCHConversion.oklch(fromDisplayRGB: rgb, alpha: Double(converted.alphaComponent))
    }
}

extension SwiftUI.BlendMode {
    init(_ b: WalavideoCore.BlendMode) {
        switch b {
        case .normal: self = .normal
        case .multiply: self = .multiply
        case .screen: self = .screen
        case .overlay: self = .overlay
        case .darken: self = .darken
        case .lighten: self = .lighten
        case .colorDodge: self = .colorDodge
        case .colorBurn: self = .colorBurn
        case .softLight: self = .softLight
        case .hardLight: self = .hardLight
        case .difference: self = .difference
        case .exclusion: self = .exclusion
        case .hue: self = .hue
        case .saturation: self = .saturation
        case .color: self = .color
        case .luminosity: self = .luminosity
        case .plusLighter: self = .plusLighter
        }
    }
}

extension UnitPoint {
    init(anchor: CGPoint) {
        self.init(x: anchor.x, y: anchor.y)
    }
}
