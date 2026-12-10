import CoreGraphics
import Foundation

/// 現在実装を承認されている図形の種類。
public enum ShapeKind: String, Codable, Sendable, CaseIterable, Hashable {
    case background
    case rectangle
    case ellipse
    case polygon
    /// SVGの`<path d>`を線幅で輪郭化した線。
    case path
    /// 登録したSVGファイルの形だけを前景にする図形。色・不透明度は持たない。
    case svg

    public var displayName: String {
        switch self {
        case .background: return WStrings.background
        case .rectangle: return WStrings.rectangle
        case .ellipse: return WStrings.ellipse
        case .polygon: return WStrings.polygon
        case .path: return WStrings.shapePath
        case .svg: return WStrings.shapeSVG
        }
    }

    /// 幅・高さを利用者が決める種類。線とSVGの大きさは形から決まる。
    public var hasEditableSize: Bool {
        self == .rectangle || self == .ellipse || self == .polygon
    }

    /// 画面いっぱいに広がる種類。
    public var fillsProject: Bool {
        self == .background
    }
}

/// 登録したSVGの1つの領域。パスの内側か、線の領域（線幅・端・結合・破線つき）。色と不透明度は持たない。
public struct SVGRegion: Codable, Sendable, Equatable, Hashable {
    public enum Kind: String, Codable, Sendable, Hashable {
        /// パスの内側。
        case fill
        /// パスを線幅で輪郭化した線。
        case stroke
    }

    public var kind: Kind
    public var subpaths: [PathSubpath]
    public var stroke: StrokeStyle

    public init(kind: Kind, subpaths: [PathSubpath], stroke: StrokeStyle = StrokeStyle()) {
        self.kind = kind
        self.subpaths = subpaths
        self.stroke = stroke
    }
}

/// サイズ指定。
public enum SizeSpec: String, Codable, Sendable, CaseIterable, Hashable {
    case widthHeight  // 幅と高さ（既定）
    case aspectRatio  // 比率（1:1 換算サイズ + アスペクト比）

    public var displayName: String {
        switch self {
        case .widthHeight: return WStrings.widthAndHeight
        case .aspectRatio: return WStrings.ratio
        }
    }

}

/// 図形の形状指定。
public struct ShapeSpec: Codable, Sendable, Equatable, Hashable {
    public var kind: ShapeKind
    public var sizeSpec: SizeSpec
    /// 幅(px)。`sizeSpec == .widthHeight` のとき有効。
    /// `sizeSpec == .aspectRatio` のときは 1:1 換算の辺長（サイズ）として有効。
    public var width: Double
    /// 高さ(px)。`sizeSpec == .widthHeight` のとき有効。
    public var height: Double
    /// 幅÷高さ。`sizeSpec == .aspectRatio` のとき有効。
    /// 面積はサイズ²を保ち、短辺はサイズ未満・長辺はサイズ超になる。
    public var aspectRatio: Double
    /// 角丸半径(px)。`kind == .rectangle` のとき有効。`.path` は点ごとの `PathAnchor.cornerRadius`。
    public var cornerRadius: Double
    /// Use the four physical corner values instead of the shared radius.
    public var usesIndividualCornerRadii: Bool
    public var cornerRadiusTopLeft: Double
    public var cornerRadiusTopRight: Double
    public var cornerRadiusBottomLeft: Double
    public var cornerRadiusBottomRight: Double
    private var vertexCount: Int
    /// The integer count exposed through the common scalar editing and animation system.
    public var polygonSides: Double {
        get { Double(vertexCount) }
        set {
            guard let count = Int(exactly: newValue.rounded()) else { return }
            vertexCount = max(3, count)
        }
    }
    public var polygonVertexCount: Int { vertexCount }
    public var hasRoundedCorners: Bool {
        usesIndividualCornerRadii
            ? max(cornerRadiusTopLeft, cornerRadiusTopRight, cornerRadiusBottomLeft, cornerRadiusBottomRight) > 0
            : cornerRadius > 0
    }
    /// Legacy corner profile; this selects the curve shape, not a saved-format conversion.
    public var legacyCorner: Bool
    /// パスの線の列。`kind == .path` のとき有効。座標はpxで、図形の原点はパスの幾何学的な外接矩形の左上。
    public var subpaths: [PathSubpath]
    /// 線の描き方。`kind == .path` のとき有効。
    public var stroke: StrokeStyle
    /// 登録したSVGの領域。`kind == .svg` のとき有効。
    public var svgRegions: [SVGRegion]
    /// 登録したSVGファイル。表示と再選択用で、描画は `svgRegions` だけを使う。`kind == .svg` のとき有効。
    public var svgFile: MediaRef?

    public init(kind: ShapeKind = .rectangle,
                sizeSpec: SizeSpec = .widthHeight,
                width: Double = 400,
                height: Double = 300,
                aspectRatio: Double = 400 / 300,
                cornerRadius: Double = 0,
                legacyCorner: Bool = false,
                usesIndividualCornerRadii: Bool = false,
                cornerRadiusTopLeft: Double = 0,
                cornerRadiusTopRight: Double = 0,
                cornerRadiusBottomLeft: Double = 0,
                cornerRadiusBottomRight: Double = 0,
                polygonSides: Double = 5,

                subpaths: [PathSubpath] = [],
                stroke: StrokeStyle = StrokeStyle(),
                svgRegions: [SVGRegion] = [],
                svgFile: MediaRef? = nil) {
        self.kind = kind
        self.sizeSpec = sizeSpec
        self.width = width
        self.height = height
        self.aspectRatio = aspectRatio
        self.cornerRadius = cornerRadius
        self.legacyCorner = legacyCorner
        self.usesIndividualCornerRadii = usesIndividualCornerRadii
        self.cornerRadiusTopLeft = cornerRadiusTopLeft
        self.cornerRadiusTopRight = cornerRadiusTopRight
        self.cornerRadiusBottomLeft = cornerRadiusBottomLeft
        self.cornerRadiusBottomRight = cornerRadiusBottomRight
        self.vertexCount = 5

        self.subpaths = subpaths
        self.stroke = stroke
        self.svgRegions = svgRegions
        self.svgFile = svgFile
        self.polygonSides = polygonSides
    }

    /// `subpaths` を変換したパス。外接矩形の原点を (0, 0) へ移さない元の座標。
    public var pathGeometry: CGPath { SVGPathData.cgPath(subpaths) }

    /// 線幅・端・結合・破線と点ごとの太さを適用した、線の形(領域)の輪郭。座標は `pathGeometry` と同じ。
    public var strokeOutline: CGPath { strokeGeometry.outline }

    /// 前景になる領域。各領域は別々に塗って和集合にする(巻き方向が互いに打ち消さないため)。
    /// 線は輪郭化した線、SVGは登録した領域ごと。
    public var foregroundRegions: [CGPath] {
        switch kind {
        case .svg:
            return svgRegions.map { region in
                region.kind == .fill
                    ? SVGPathData.cgPath(region.subpaths)
                    : SVGPathData.strokeOutline(region.subpaths, style: region.stroke)
            }
        case .path:
            return [strokeGeometry.outline]
        case .background, .rectangle, .ellipse, .polygon:
            return []
        }
    }

    /// 図形の箱になる、中心線の外接矩形。線幅や端のはみ出しは含めない。
    public var geometryBox: CGRect {
        switch kind {
        case .svg:
            return svgRegions.reduce(CGRect.null) { $0.union(SVGPathData.cgPath($1.subpaths).boundingBoxOfPath) }
        default:
            return pathGeometry.boundingBoxOfPath
        }
    }

    /// 輪郭と、点ごとの不透明度を描くための断片。
    public var strokeGeometry: VariableStroke.Result {
        SVGPathData.strokeGeometry(subpaths, style: stroke)
    }

    /// 描画・配置計算用の解決済み幅 (px)。
    /// 比率モード: `size × √(aspect)`（面積 = size²）。
    public var resolvedWidth: Double {
        switch sizeSpec {
        case .widthHeight:
            return width
        case .aspectRatio:
            return width * Self.aspectScale(for: aspectRatio)
        }
    }

    /// 描画・配置計算用の解決済み高さ (px)。
    /// 比率モード: `size / √(aspect)`。
    public var resolvedHeight: Double {
        switch sizeSpec {
        case .widthHeight:
            return height
        case .aspectRatio:
            return width / Self.aspectScale(for: aspectRatio)
        }
    }

    /// √(幅÷高さ)。1:1 なら 1、横長なら >1、縦長なら <1。
    private static func aspectScale(for aspectRatio: Double) -> Double {
        sqrt(max(aspectRatio, .ulpOfOne))
    }
}
