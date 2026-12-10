import Foundation

/// 色コード文字列 ↔ `OKLCHColor`。
///
/// 受け付ける入力（大文字小文字・前後空白は無視）:
/// - `oklch(...)`（CSS Color 4）
/// - `#RGB` / `#RGBA` / `#RRGGBB` / `#RRGGBBAA`（`#` 省略可）
/// - `rgb(...)` / `rgba(...)`
/// - `hsl(...)` / `hsla(...)`
///
/// hex / rgb / hsl は sRGB として解釈し OKLCH へ変換する。`oklch` はそのまま正典値にする。
public enum OKLCHColorCode {
    /// 編集用の正規化文字列（常に `oklch(...)`）。
    public static func string(from color: OKLCHColor) -> String {
        let lPercent = color.lightness * 100
        if color.alpha >= 1 - 1e-9 {
            return String(format: "oklch(%.1f%% %.4f %.1f)", lPercent, color.chroma, color.hue)
        }
        return String(
            format: "oklch(%.1f%% %.4f %.1f / %.0f%%)",
            lPercent, color.chroma, color.hue, color.alpha * 100
        )
    }

    /// HSB タブ用の表示文字列（`#RRGGBB` / `#RRGGBBAA`）。
    public static func hexString(from color: OKLCHColor) -> String {
        let rgb = OKLCHConversion.displayRGB(from: color)
        let r = Int((min(max(rgb.red, 0), 1) * 255).rounded())
        let g = Int((min(max(rgb.green, 0), 1) * 255).rounded())
        let b = Int((min(max(rgb.blue, 0), 1) * 255).rounded())
        if color.alpha >= 1 - 1e-9 {
            return String(format: "#%02X%02X%02X", r, g, b)
        }
        let a = Int((min(max(color.alpha, 0), 1) * 255).rounded())
        return String(format: "#%02X%02X%02X%02X", r, g, b, a)
    }

    /// HSB タブ用（作業用 HSB → 表示 hex）。
    public static func hexString(from hsb: HSBColor) -> String {
        hexString(from: OKLCHColor(hsb: hsb))
    }

    public static func parse(_ raw: String) -> OKLCHColor? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        if lower.hasPrefix("oklch(") {
            return parseOKLCHFunction(trimmed)
        }
        if lower.hasPrefix("hsb(") || lower.hasPrefix("hsv(") {
            return parseHSBFunction(trimmed)
        }
        if lower.hasPrefix("rgba(") || lower.hasPrefix("rgb(") {
            return parseRGBFunction(trimmed)
        }
        if lower.hasPrefix("hsla(") || lower.hasPrefix("hsl(") {
            return parseHSLFunction(trimmed)
        }
        if let hex = parseHex(trimmed) {
            return OKLCHConversion.oklch(fromDisplayRGB: hex.rgb, alpha: hex.alpha)
        }
        return nil
    }

    // MARK: - oklch()

    private static func parseOKLCHFunction(_ string: String) -> OKLCHColor? {
        guard let inner = functionBody(string, name: "oklch") else { return nil }
        let parts = splitComponents(inner)
        guard parts.count == 3 || parts.count == 4 else { return nil }
        guard let l = parseLightness(parts[0]),
              let c = parseNumber(parts[1]),
              let h = parseHue(parts[2]) else { return nil }
        let alpha = parts.count == 4 ? (parseAlpha(parts[3]) ?? 1) : 1
        guard c >= 0, (0...1).contains(alpha) else { return nil }
        // HDR: L > 1（基準白超）を許容。下限のみ 0。
        return OKLCHColor(
            lightness: max(l, 0),
            chroma: c,
            hue: h,
            alpha: alpha
        )
    }

    // MARK: - hex

    private static func parseHex(_ string: String) -> (rgb: DisplayRGB, alpha: Double)? {
        var s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.allSatisfy(\.isHexDigit) else { return nil }

        let expanded: String
        switch s.count {
        case 3, 4:
            expanded = s.map { "\($0)\($0)" }.joined()
        case 6, 8:
            expanded = s
        default:
            return nil
        }

        func byte(_ index: Int) -> Double {
            let start = expanded.index(expanded.startIndex, offsetBy: index * 2)
            let end = expanded.index(start, offsetBy: 2)
            return Double(Int(expanded[start..<end], radix: 16) ?? 0) / 255
        }

        let rgb = DisplayRGB(red: byte(0), green: byte(1), blue: byte(2))
        let alpha = expanded.count == 8 ? byte(3) : 1
        return (rgb, alpha)
    }

    // MARK: - rgb()

    private static func parseRGBFunction(_ string: String) -> OKLCHColor? {
        let name = string.lowercased().hasPrefix("rgba(") ? "rgba" : "rgb"
        guard let inner = functionBody(string, name: name) else { return nil }
        let parts = splitComponents(inner)
        guard parts.count == 3 || parts.count == 4 else { return nil }
        guard let rToken = parseRGBChannelToken(parts[0]),
              let gToken = parseRGBChannelToken(parts[1]),
              let bToken = parseRGBChannelToken(parts[2]) else { return nil }
        let alpha = parts.count == 4 ? (parseAlpha(parts[3]) ?? 1) : 1
        guard (0...1).contains(alpha) else { return nil }
        let channels = scaleRGBChannels([rToken, gToken, bToken])
        return OKLCHConversion.oklch(
            fromDisplayRGB: DisplayRGB(red: channels[0], green: channels[1], blue: channels[2]),
            alpha: alpha
        )
    }

    // MARK: - hsl()

    private static func parseHSLFunction(_ string: String) -> OKLCHColor? {
        let name = string.lowercased().hasPrefix("hsla(") ? "hsla" : "hsl"
        guard let inner = functionBody(string, name: name) else { return nil }
        let parts = splitComponents(inner)
        guard parts.count == 3 || parts.count == 4 else { return nil }
        guard let h = parseHue(parts[0]),
              let s = parsePercentage01(parts[1]),
              let l = parsePercentage01(parts[2]) else { return nil }
        let alpha = parts.count == 4 ? (parseAlpha(parts[3]) ?? 1) : 1
        guard (0...1).contains(alpha) else { return nil }
        let rgb = hslToRGB(h: CyclicDegrees.phase(h), s: s, l: l)
        var color = OKLCHConversion.oklch(fromDisplayRGB: rgb, alpha: alpha)
        color.hue += CyclicDegrees.turnOffset(of: h)
        return color
    }

    // MARK: - hsb() / hsv()

    private static func parseHSBFunction(_ string: String) -> OKLCHColor? {
        let lower = string.lowercased()
        let name = lower.hasPrefix("hsba(") ? "hsba"
            : lower.hasPrefix("hsva(") ? "hsva"
            : lower.hasPrefix("hsv(") ? "hsv"
            : "hsb"
        guard let inner = functionBody(string, name: name) else { return nil }
        let parts = splitComponents(inner)
        guard parts.count == 3 || parts.count == 4 else { return nil }
        guard let h = parseHue(parts[0]),
              let s = parsePercentage01(parts[1]),
              let b = parsePercentage01(parts[2]) else { return nil }
        let alpha = parts.count == 4 ? (parseAlpha(parts[3]) ?? 1) : 1
        guard (0...1).contains(alpha) else { return nil }
        return OKLCHColor(
            hsb: HSBColor(
                hue: h,
                saturation: s,
                brightness: b,
                alpha: alpha
            )
        )
    }

    // MARK: - helpers

    private static func functionBody(_ string: String, name: String) -> String? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("\(name)("), trimmed.hasSuffix(")") else { return nil }
        let start = trimmed.index(trimmed.startIndex, offsetBy: name.count + 1)
        let end = trimmed.index(before: trimmed.endIndex)
        return String(trimmed[start..<end])
    }

    /// 空白区切り、またはカンマ区切り。`/` の前後は alpha 区切り。
    private static func splitComponents(_ inner: String) -> [String] {
        let normalized = inner
            .replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: "/", with: " / ")
        let tokens = normalized.split(whereSeparator: \.isWhitespace).map(String.init)
        if let slash = tokens.firstIndex(of: "/") {
            let before = Array(tokens[..<slash])
            let after = Array(tokens[(slash + 1)...])
            guard after.count == 1 else { return tokens.filter { $0 != "/" } }
            return before + after
        }
        return tokens
    }

    private static func parseLightness(_ token: String) -> Double? {
        if token.hasSuffix("%") {
            guard let v = Double(token.dropLast()) else { return nil }
            return v / 100
        }
        return Double(token)
    }

    private static func parseNumber(_ token: String) -> Double? {
        Double(token)
    }

    private static func parseHue(_ token: String) -> Double? {
        let t = token.lowercased()
        if t.hasSuffix("deg") {
            return Double(t.dropLast(3))
        }
        if t.hasSuffix("turn") {
            guard let turns = Double(t.dropLast(4)) else { return nil }
            return turns * 360
        }
        if t.hasSuffix("rad") {
            guard let rad = Double(t.dropLast(3)) else { return nil }
            return rad * 180 / .pi
        }
        if t.hasSuffix("%") {
            // CSS: 1 周 = 100%（まれ）
            guard let p = Double(t.dropLast()) else { return nil }
            return p / 100 * 360
        }
        return Double(t)
    }

    private static func parseAlpha(_ token: String) -> Double? {
        if token.hasSuffix("%") {
            guard let v = Double(token.dropLast()) else { return nil }
            return v / 100
        }
        return Double(token)
    }

    private static func parseRGBChannelToken(_ token: String) -> (value: Double, isPercent: Bool)? {
        if token.hasSuffix("%") {
            guard let v = Double(token.dropLast()) else { return nil }
            return (min(max(v / 100, 0), 1), true)
        }
        guard let v = Double(token) else { return nil }
        return (v, false)
    }

    /// すべてが 0…1 なら単位区間、どれか > 1 なら 0…255 として解釈する。
    /// `rgb(1, 0, 0)` は赤、`rgb(1, 2, 3)` は 8-bit 近似黒になる。
    private static func scaleRGBChannels(_ tokens: [(value: Double, isPercent: Bool)]) -> [Double] {
        if tokens.contains(where: \.isPercent) {
            return tokens.map { min(max($0.value, 0), 1) }
        }
        let raw = tokens.map(\.value)
        if raw.allSatisfy({ (0...1).contains($0) }) {
            return raw
        }
        return raw.map { min(max($0 / 255, 0), 1) }
    }

    private static func parsePercentage01(_ token: String) -> Double? {
        if token.hasSuffix("%") {
            guard let v = Double(token.dropLast()) else { return nil }
            return min(max(v / 100, 0), 1)
        }
        guard let v = Double(token) else { return nil }
        // 単位なしは 0...1 とみなす
        return min(max(v, 0), 1)
    }

    /// CSS と同型の HSL → sRGB。
    private static func hslToRGB(h: Double, s: Double, l: Double) -> DisplayRGB {
        if s <= 1e-12 {
            return DisplayRGB(red: l, green: l, blue: l)
        }
        func hueToRGB(_ p: Double, _ q: Double, _ tIn: Double) -> Double {
            var t = tIn
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6 { return p + (q - p) * 6 * t }
            if t < 1.0 / 2 { return q }
            if t < 2.0 / 3 { return p + (q - p) * (2.0 / 3 - t) * 6 }
            return p
        }
        let q = l < 0.5 ? l * (1 + s) : l + s - l * s
        let p = 2 * l - q
        let hk = h / 360
        return DisplayRGB(
            red: hueToRGB(p, q, hk + 1.0 / 3),
            green: hueToRGB(p, q, hk),
            blue: hueToRGB(p, q, hk - 1.0 / 3)
        )
    }
}
