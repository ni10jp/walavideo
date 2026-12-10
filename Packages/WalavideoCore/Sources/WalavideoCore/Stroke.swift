import Foundation

public enum StrokePosition: String, Codable, Sendable, CaseIterable, Hashable {
    case outside
    case center
    case inside

    public var displayName: String {
        switch self {
        case .outside: return WStrings.outside
        case .center: return WStrings.centre
        case .inside: return WStrings.inside
        }
    }
}

public enum StrokeLineCap: String, Codable, Sendable, CaseIterable, Hashable {
    case butt
    case round
    case square

    public var displayName: String {
        switch self {
        case .butt: return WStrings.none
        case .round: return WStrings.capRound
        case .square: return WStrings.capSquare
        }
    }
}

/// 両端のあいだの描き方。破線かどうかは `StrokeStyle.dashArray` が空かどうかで決まり、別の状態を持たない。
public enum StrokeBody: CaseIterable, Hashable, Sendable {
    case standard
    case dashed

    public var displayName: String {
        switch self {
        case .standard: return WStrings.regular
        case .dashed: return WStrings.strokeDashed
        }
    }
}

public enum StrokeLineJoin: String, Codable, Sendable, CaseIterable, Hashable {
    case miter
    case round
    case bevel

    public var displayName: String {
        switch self {
        case .miter: return WStrings.miterJoin
        case .round: return WStrings.roundJoin
        case .bevel: return WStrings.bevelJoin
        }
    }
}

/// 線の描き方。線と、今後の手書きの図形で共有する。
public struct StrokeStyle: Codable, Sendable, Equatable, Hashable {
    /// `stroke-width`(px)。
    public var width: Double
    /// `stroke-linecap`。
    public var lineCap: StrokeLineCap
    /// `stroke-linejoin`。
    public var lineJoin: StrokeLineJoin
    /// `stroke-miterlimit`。
    public var miterLimit: Double
    /// `stroke-dasharray`(px)。
    public var dashArray: [Double]
    /// `stroke-dashoffset`(px)。
    public var dashOffset: Double
    /// 描画範囲(全体の長さに対する%)。始点・終点を動かして、線をだんだん伸ばす・縮める。
    public var trimStart: Double
    public var trimEnd: Double
    /// 描画範囲を、全体の長さに対する%だけずらす。閉じた線だけの図形では端で回り込む。
    public var trimOffset: Double

    public init(width: Double = 1,
                lineCap: StrokeLineCap = .butt,
                lineJoin: StrokeLineJoin = .miter,
                miterLimit: Double = 4,
                dashArray: [Double] = [],
                dashOffset: Double = 0,
                trimStart: Double = 0,
                trimEnd: Double = 100,
                trimOffset: Double = 0) {
        self.width = width
        self.lineCap = lineCap
        self.lineJoin = lineJoin
        self.miterLimit = miterLimit
        self.dashArray = dashArray
        self.dashOffset = dashOffset
        self.trimStart = trimStart
        self.trimEnd = trimEnd
        self.trimOffset = trimOffset
    }

    public var body: StrokeBody {
        get { dashArray.isEmpty ? .standard : .dashed }
        set {
            switch newValue {
            case .standard: dashArray = []
            case .dashed where dashArray.isEmpty:
                let unit = max(width, 1)
                dashArray = [3 * unit, 2 * unit]
            case .dashed: break
            }
        }
    }

    /// 画面で扱う、線の長さと空きの長さ。配列の先頭の2つで、残りは変えない。
    public var dashLength: Double {
        get { dashArray.first ?? 0 }
        set { setDash(at: 0, newValue) }
    }

    public var dashGap: Double {
        get { dashArray.count > 1 ? dashArray[1] : 0 }
        set { setDash(at: 1, newValue) }
    }

    private mutating func setDash(at index: Int, _ value: Double) {
        while dashArray.count <= index { dashArray.append(dashArray.last ?? value) }
        dashArray[index] = value
    }

    /// マイター限界を、縁取りと同じ角度(度)で表す。`stroke-miterlimit` の比 = 1 / sin(角度 / 2)。
    public var miterLimitAngleDegrees: Double {
        get { 2 * asin(1 / max(miterLimit, 1)) * 180 / .pi }
        set {
            let radians = min(max(newValue, 0.1), 179.9) * .pi / 180
            miterLimit = 1 / sin(radians / 2)
        }
    }

    /// SVGと同じく、負の値または合計0の配列は破線なし、奇数個は繰り返して偶数個にする。
    public var resolvedDashArray: [Double] {
        guard dashArray.allSatisfy({ $0 >= 0 }), dashArray.reduce(0, +) > 0 else { return [] }
        return dashArray.count.isMultiple(of: 2) ? dashArray : dashArray + dashArray
    }
}
