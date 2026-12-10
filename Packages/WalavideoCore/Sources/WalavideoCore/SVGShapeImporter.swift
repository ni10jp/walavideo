import CoreGraphics
import Foundation

/// SVGファイルを、内側の領域と線の領域へ分けて読み込む。
///
/// 色と不透明度は読まない。形（内側の領域と線の領域）だけを返す。
/// 対応する要素：`svg` `g` `path` `rect` `circle` `ellipse` `line` `polyline` `polygon`、
/// `transform`、表示属性（属性と `style` 属性）。グラデーション・フィルタ・テキスト・`use`・クリップ・
/// `<style>` の規則は読まない。
public enum SVGShapeImporter {
    public struct Shape: Equatable, Sendable {
        public var kind: SVGRegion.Kind
        public var subpaths: [PathSubpath]
        /// 線のときの描き方。内側の領域では既定値。
        public var stroke: StrokeStyle
    }

    public struct Result: Equatable, Sendable {
        /// `viewBox` があればその幅・高さ、無ければ `width`/`height`。どちらも無ければ `nil`。
        public var size: CGSize?
        public var shapes: [Shape]
    }

    public static func shapes(from data: Data) -> Result {
        let parser = XMLParser(data: data)
        let delegate = Delegate()
        parser.delegate = delegate
        parser.parse()
        return Result(size: delegate.size, shapes: delegate.shapes)
    }

    /// SVGファイルを図形の前景のマスクとして登録する。色と不透明度は捨て、形（内側の領域と線の領域）だけを残す。
    public static func mask(from data: Data) -> ShapeSpec {
        ShapeSpec(kind: .svg, svgRegions: shapes(from: data).shapes.map {
            SVGRegion(kind: $0.kind, subpaths: $0.subpaths, stroke: $0.stroke)
        })
    }

    // MARK: 表示属性

    private struct Style {
        var fill: String? = "black"
        var stroke: String? = nil
        var strokeWidth = 1.0
        var lineCap = StrokeLineCap.butt
        var lineJoin = StrokeLineJoin.miter
        var miterLimit = 4.0
        var dashArray: [Double] = []
        var dashOffset = 0.0
        var transform = CGAffineTransform.identity

        /// 属性は親から継承する。`transform` は継承せず、積む。
        mutating func apply(_ attributes: [String: String]) {
            var merged = attributes
            if let style = attributes["style"] {
                for declaration in style.split(separator: ";") {
                    let parts = declaration.split(separator: ":", maxSplits: 1).map {
                        $0.trimmingCharacters(in: .whitespaces)
                    }
                    if parts.count == 2 { merged[parts[0]] = parts[1] }
                }
            }
            if let value = merged["fill"] { fill = value == "none" ? nil : value }
            if let value = merged["stroke"] { stroke = value == "none" ? nil : value }
            if let value = merged["stroke-width"].flatMap(number) { strokeWidth = value }
            switch merged["stroke-linecap"] {
            case "round": lineCap = .round
            case "square": lineCap = .square
            case "butt": lineCap = .butt
            default: break
            }
            switch merged["stroke-linejoin"] {
            case "round": lineJoin = .round
            case "bevel": lineJoin = .bevel
            case "miter": lineJoin = .miter
            default: break
            }
            if let value = merged["stroke-miterlimit"].flatMap(number) { miterLimit = value }
            if let value = merged["stroke-dasharray"] {
                dashArray = value == "none" ? [] : value.split(whereSeparator: { " ,".contains($0) }).compactMap {
                    Double($0.trimmingCharacters(in: .letters.union(.symbols)))
                }
            }
            if let value = merged["stroke-dashoffset"].flatMap(number) { dashOffset = value }
            if let value = merged["transform"] { transform = parseTransform(value).concatenating(transform) }
        }
    }

    private static func number(_ text: String) -> Double? {
        Double(text.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: .letters.union(CharacterSet(charactersIn: "%"))))
    }

    // MARK: 変形

    private static func parseTransform(_ text: String) -> CGAffineTransform {
        var result = CGAffineTransform.identity
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "("), let close = rest.firstIndex(of: ")") {
            let name = rest[..<open].trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
            let values = rest[rest.index(after: open)..<close]
                .split(whereSeparator: { ", \n\t".contains($0) }).compactMap { Double($0) }
            let next: CGAffineTransform?
            switch (name, values.count) {
            case ("matrix", 6):
                next = CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
            case ("translate", 1): next = CGAffineTransform(translationX: values[0], y: 0)
            case ("translate", 2): next = CGAffineTransform(translationX: values[0], y: values[1])
            case ("scale", 1): next = CGAffineTransform(scaleX: values[0], y: values[0])
            case ("scale", 2): next = CGAffineTransform(scaleX: values[0], y: values[1])
            case ("rotate", 1): next = CGAffineTransform(rotationAngle: values[0] * .pi / 180)
            case ("rotate", 3):
                next = CGAffineTransform(translationX: values[1], y: values[2])
                    .rotated(by: values[0] * .pi / 180).translatedBy(x: -values[1], y: -values[2])
            case ("skewX", 1): next = CGAffineTransform(a: 1, b: 0, c: tan(values[0] * .pi / 180), d: 1, tx: 0, ty: 0)
            case ("skewY", 1): next = CGAffineTransform(a: 1, b: tan(values[0] * .pi / 180), c: 0, d: 1, tx: 0, ty: 0)
            default: next = nil
            }
            // SVGの変形は左から右へ重ねる(右側が先に点へ掛かる)。
            if let next { result = next.concatenating(result) }
            rest = rest[rest.index(after: close)...]
        }
        return result
    }

    /// 全点と制御点を変形する。制御点は点からの相対なので、移動を除いた線形の部分だけを掛ける。
    private static func transformed(_ subpaths: [PathSubpath], by t: CGAffineTransform) -> [PathSubpath] {
        guard t != .identity else { return subpaths }
        func offset(_ p: PathPoint?) -> PathPoint? {
            p.map { PathPoint(x: t.a * $0.x + t.c * $0.y, y: t.b * $0.x + t.d * $0.y) }
        }
        return subpaths.map { subpath in
            var moved = subpath
            for index in moved.anchors.indices {
                var anchor = moved.anchors[index]
                let q = CGPoint(x: anchor.x, y: anchor.y).applying(t)
                anchor.x = q.x
                anchor.y = q.y
                anchor.handleIn = offset(anchor.handleIn)
                anchor.handleOut = offset(anchor.handleOut)
                moved.anchors[index] = anchor
            }
            return moved
        }
    }

    // MARK: 基本図形

    private static func rectangle(_ a: [String: String]) -> [PathSubpath]? {
        guard let width = a["width"].flatMap(number), let height = a["height"].flatMap(number),
              width > 0, height > 0 else { return nil }
        let x = a["x"].flatMap(number) ?? 0, y = a["y"].flatMap(number) ?? 0
        var rx = a["rx"].flatMap(number), ry = a["ry"].flatMap(number)
        rx = rx ?? ry
        ry = ry ?? rx
        // 角が楕円(rx != ry)のときは、小さいほうの半径の円弧で丸める。
        let radius = min(min(rx ?? 0, ry ?? 0), width / 2, height / 2)
        func corner(_ x: Double, _ y: Double) -> PathAnchor {
            PathAnchor(x: x, y: y, cornerRadius: max(radius, 0), legacyCorner: true)
        }
        return [PathSubpath(anchors: [corner(x, y), corner(x + width, y), corner(x + width, y + height),
                                      corner(x, y + height)], isClosed: true)]
    }

    private static func ellipse(cx: Double, cy: Double, rx: Double, ry: Double) -> [PathSubpath]? {
        guard rx > 0, ry > 0 else { return nil }
        let k = 0.5522847498307936
        // 4点それぞれの、時計回りに入る側と出る側の制御点(点からの相対)。
        func a(_ x: Double, _ y: Double, in handleIn: PathPoint, out handleOut: PathPoint) -> PathAnchor {
            PathAnchor(x: cx + x, y: cy + y, handleIn: handleIn, handleOut: handleOut)
        }
        return [PathSubpath(anchors: [
            a(rx, 0, in: PathPoint(x: 0, y: -ry * k), out: PathPoint(x: 0, y: ry * k)),
            a(0, ry, in: PathPoint(x: rx * k, y: 0), out: PathPoint(x: -rx * k, y: 0)),
            a(-rx, 0, in: PathPoint(x: 0, y: ry * k), out: PathPoint(x: 0, y: -ry * k)),
            a(0, -ry, in: PathPoint(x: -rx * k, y: 0), out: PathPoint(x: rx * k, y: 0)),
        ], isClosed: true)]
    }

    private static func points(_ text: String?, closed: Bool) -> [PathSubpath]? {
        guard let text else { return nil }
        let values = text.split(whereSeparator: { ", \n\t".contains($0) }).compactMap { Double($0) }
        guard values.count >= 4 else { return nil }
        var anchors: [PathAnchor] = []
        var index = 0
        while index + 1 < values.count {
            anchors.append(PathAnchor(x: values[index], y: values[index + 1]))
            index += 2
        }
        return [PathSubpath(anchors: anchors, isClosed: closed)]
    }

    // MARK: 読み込み

    private final class Delegate: NSObject, XMLParserDelegate {
        var shapes: [Shape] = []
        var size: CGSize?
        private var styles: [Style] = [Style()]
        private var skipDepth = 0

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName _: String?, attributes: [String: String] = [:]) {
            if skipDepth > 0 { skipDepth += 1; return }
            // 描画しない・読まない要素は、子ごと読み飛ばす。
            if ["defs", "clipPath", "mask", "symbol", "pattern", "marker", "linearGradient", "radialGradient",
                "filter", "text", "style", "title", "desc", "metadata"].contains(name) {
                skipDepth = 1
                return
            }
            var style = styles.last ?? Style()
            if name == "svg" {
                if styles.count == 1 { readSize(attributes) }
            }
            style.apply(attributes)
            styles.append(style)

            let subpaths: [PathSubpath]?
            switch name {
            case "path": subpaths = attributes["d"].map { SVGPathData.subpaths($0) }
            case "rect": subpaths = SVGShapeImporter.rectangle(attributes)
            case "circle":
                let r = attributes["r"].flatMap(SVGShapeImporter.number) ?? 0
                subpaths = SVGShapeImporter.ellipse(cx: attributes["cx"].flatMap(SVGShapeImporter.number) ?? 0,
                                                    cy: attributes["cy"].flatMap(SVGShapeImporter.number) ?? 0, rx: r, ry: r)
            case "ellipse":
                subpaths = SVGShapeImporter.ellipse(cx: attributes["cx"].flatMap(SVGShapeImporter.number) ?? 0,
                                                    cy: attributes["cy"].flatMap(SVGShapeImporter.number) ?? 0,
                                                    rx: attributes["rx"].flatMap(SVGShapeImporter.number) ?? 0,
                                                    ry: attributes["ry"].flatMap(SVGShapeImporter.number) ?? 0)
            case "line":
                let n = { (key: String) in attributes[key].flatMap(SVGShapeImporter.number) ?? 0 }
                subpaths = [PathSubpath(anchors: [PathAnchor(x: n("x1"), y: n("y1")), PathAnchor(x: n("x2"), y: n("y2"))])]
            case "polyline": subpaths = SVGShapeImporter.points(attributes["points"], closed: false)
            case "polygon": subpaths = SVGShapeImporter.points(attributes["points"], closed: true)
            default: subpaths = nil
            }
            // `line` は面積を持たないので塗らない。
            if let subpaths, !subpaths.isEmpty { emit(subpaths, style: style, fills: name != "line") }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName _: String?) {
            if skipDepth > 0 { skipDepth -= 1; return }
            if styles.count > 1 { styles.removeLast() }
        }

        private func readSize(_ a: [String: String]) {
            if let box = a["viewBox"]?.split(whereSeparator: { ", ".contains($0) }).compactMap({ Double($0) }),
               box.count == 4, box[2] > 0, box[3] > 0 {
                size = CGSize(width: box[2], height: box[3])
            } else if let w = a["width"].flatMap(SVGShapeImporter.number), let h = a["height"].flatMap(SVGShapeImporter.number),
                      w > 0, h > 0 {
                size = CGSize(width: w, height: h)
            }
        }

        private func emit(_ subpaths: [PathSubpath], style: Style, fills: Bool) {
            let moved = SVGShapeImporter.transformed(subpaths, by: style.transform)
            // 太さと破線は均一な倍率で変える。均一でない拡縮は、面積の平方根の倍率で近似する。
            let scale = abs(style.transform.a * style.transform.d - style.transform.b * style.transform.c).squareRoot()
            if fills, let fill = style.fill, !fill.hasPrefix("url(") {
                shapes.append(Shape(kind: .fill, subpaths: moved, stroke: StrokeStyle()))
            }
            if let strokeColor = style.stroke, !strokeColor.hasPrefix("url("), style.strokeWidth > 0 {
                let stroke = StrokeStyle(width: style.strokeWidth * scale, lineCap: style.lineCap, lineJoin: style.lineJoin,
                                         miterLimit: style.miterLimit, dashArray: style.dashArray.map { $0 * scale },
                                         dashOffset: style.dashOffset * scale)
                shapes.append(Shape(kind: .stroke, subpaths: moved, stroke: stroke))
            }
        }
    }
}
