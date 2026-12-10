import CoreGraphics
import Foundation

/// 線の輪郭を、位置ごとの左右の太さから作る。線と、今後の手書きの図形で共有する。
///
/// 輪郭は、線分ごとの台形・結合の多角形・端の多角形を、すべて同じ向きで1つのパスに重ねたもの。
/// 非ゼロ巻き数で塗れば和集合になるので、内側の重なりや自己交差を別に処理しない。
/// 「左」は進行方向に向かって画面（y下向き）の左側。
public enum VariableStroke {
    /// 位置 `distance`（サブパスの始点からの弧長）での左右の太さの倍率。
    public struct Stop: Equatable, Sendable {
        public var distance: Double
        public var left: Double
        public var right: Double
        public var opacity: Double

        public init(distance: Double, left: Double, right: Double, opacity: Double = 1) {
            self.distance = distance
            self.left = left
            self.right = right
            self.opacity = opacity
        }
    }

    /// 輪郭を作った1つの多角形と、その上の不透明度。`from`〜`to` の向きに `opacityFrom`〜`opacityTo` へ変わる。
    /// 結合と端は `from == to` で一定。
    public struct OpacityPiece: Sendable {
        public var polygon: [CGPoint]
        public var from: CGPoint
        public var to: CGPoint
        public var opacityFrom: Double
        public var opacityTo: Double
    }

    public struct Result {
        public var outline: CGPath
        /// 不透明度が1でない点があるときだけ記録する。
        public var pieces: [OpacityPiece]
    }

    /// 折れ線に直したサブパス。`stops` が空なら左右とも倍率1。
    public struct Subpath {
        public var points: [CGPoint]
        public var closed: Bool
        public var stops: [Stop]

        public init(points: [CGPoint], closed: Bool, stops: [Stop] = []) {
            self.points = points
            self.closed = closed
            self.stops = stops
        }
    }

    public static let flatness: CGFloat = 0.05

    // MARK: 折れ線化

    public static func flatten(_ path: CGPath) -> [Subpath] {
        var result: [Subpath] = []
        var points: [CGPoint] = []
        var closed = false
        var start = CGPoint.zero
        func finish() {
            if !points.isEmpty { result.append(Subpath(points: points, closed: closed)) }
            points = []
            closed = false
        }
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            let p = element.points
            switch element.type {
            case .moveToPoint:
                finish()
                start = p[0]
                points = [start]
            case .addLineToPoint:
                points.append(p[0])
            case .addQuadCurveToPoint:
                let p0 = points.last ?? start
                let dd = hypot(p0.x - 2 * p[0].x + p[1].x, p0.y - 2 * p[0].y + p[1].y)
                let n = max(2, min(200, Int((0.25 * dd / flatness).squareRoot().rounded(.up))))
                for i in 1...n {
                    let t = CGFloat(i) / CGFloat(n), u = 1 - t
                    points.append(CGPoint(x: u * u * p0.x + 2 * u * t * p[0].x + t * t * p[1].x,
                                          y: u * u * p0.y + 2 * u * t * p[0].y + t * t * p[1].y))
                }
            case .addCurveToPoint:
                let p0 = points.last ?? start
                let d1 = hypot(p0.x - 2 * p[0].x + p[1].x, p0.y - 2 * p[0].y + p[1].y)
                let d2 = hypot(p[0].x - 2 * p[1].x + p[2].x, p[0].y - 2 * p[1].y + p[2].y)
                let n = max(2, min(200, Int((0.75 * max(d1, d2) / flatness).squareRoot().rounded(.up))))
                for i in 1...n {
                    let t = CGFloat(i) / CGFloat(n), u = 1 - t
                    let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
                    points.append(CGPoint(x: a * p0.x + b * p[0].x + c * p[1].x + d * p[2].x,
                                          y: a * p0.y + b * p[0].y + c * p[1].y + d * p[2].y))
                }
            case .closeSubpath:
                closed = true
                finish()
                points = [start]
            @unknown default:
                break
            }
        }
        // closeSubpath 直後に始点だけが残った場合は、描画するものがない。
        if points.count > 1 || (points.count == 1 && result.isEmpty) { finish() }
        return result.map { sub in
            var sub = sub
            sub.points = removingRepeats(sub.points, closed: sub.closed)
            return sub
        }.filter { !$0.points.isEmpty }
    }

    private static func removingRepeats(_ points: [CGPoint], closed: Bool) -> [CGPoint] {
        var out: [CGPoint] = []
        for p in points where out.last.map({ hypot($0.x - p.x, $0.y - p.y) > 1e-9 }) ?? true { out.append(p) }
        if closed, out.count > 1, let first = out.first, let last = out.last,
           hypot(first.x - last.x, first.y - last.y) <= 1e-9 {
            out.removeLast()
        }
        return out
    }

    /// 点ごとの太さの倍率を、折れ線上の位置(弧長)へ置く。点は最終的な線(角丸後)の最も近い位置へ、前の点より先に進む向きで投影する。
    public static func stops(for anchors: [PathAnchor], on sub: Subpath) -> [Stop] {
        guard anchors.contains(where: { $0.leftWidth != 1 || $0.rightWidth != 1 || $0.opacity != 1 }),
              sub.points.count > 1 else { return [] }
        let distances = cumulative(sub.points, closed: sub.closed)
        let segmentCount = sub.closed ? sub.points.count : sub.points.count - 1
        var result: [Stop] = []
        var firstSegment = 0
        for anchor in anchors {
            var best = CGFloat.infinity
            var bestSegment = firstSegment
            var bestDistance = distances[firstSegment]
            for j in firstSegment..<segmentCount {
                let a = sub.points[j], b = sub.points[(j + 1) % sub.points.count]
                let dx = b.x - a.x, dy = b.y - a.y
                let l2 = max(dx * dx + dy * dy, 1e-18)
                let t = min(max(((anchor.cgPoint.x - a.x) * dx + (anchor.cgPoint.y - a.y) * dy) / l2, 0), 1)
                let d = hypot(a.x + dx * t - anchor.cgPoint.x, a.y + dy * t - anchor.cgPoint.y)
                if d < best {
                    best = d
                    bestSegment = j
                    bestDistance = distances[j] + t * (distances[j + 1] - distances[j])
                }
            }
            firstSegment = bestSegment
            result.append(Stop(distance: Double(bestDistance), left: anchor.leftWidth, right: anchor.rightWidth,
                                opacity: anchor.opacity))
        }
        if sub.closed, let first = anchors.first {
            result.append(Stop(distance: Double(distances[distances.count - 1]), left: first.leftWidth,
                                right: first.rightWidth, opacity: first.opacity))
        }
        return result
    }

    // MARK: 輪郭

    public static func geometry(_ subpaths: [Subpath], style: StrokeStyle) -> Result {
        let output = CGMutablePath()
        var pieces: [OpacityPiece] = []
        let recordsOpacity = subpaths.contains { $0.stops.contains { $0.opacity != 1 } }
        let half = max(0, style.width) / 2
        guard half > 0 else { return Result(outline: output, pieces: []) }
        let dashes = style.resolvedDashArray.map { CGFloat($0) }
        let usable = subpaths.filter { $0.points.count > 1 }
        let lengths = usable.map { cumulative($0.points, closed: $0.closed).last ?? 0 }
        let windows = trimWindows(style, totalLength: lengths.reduce(0, +), allClosed: usable.allSatisfy(\.closed))
        var base: CGFloat = 0
        for (sub, length) in zip(usable, lengths) {
            defer { base += length }
            guard length > 0 else { continue }
            let distances = cumulative(sub.points, closed: sub.closed)
            let loop = sub.closed ? sub.points + [sub.points[0]] : sub.points
            let intervals = dashes.isEmpty ? [(CGFloat(0), length)]
                : dashIntervals(total: length, dashes: dashes, offset: CGFloat(style.dashOffset))
            for interval in intervals {
                for window in windows {
                    let start = max(interval.0, window.0 - base), end = min(interval.1, window.1 - base)
                    guard end > start else { continue }
                    // 区切られていない閉じた線は、始点の結合を保つため閉じたまま描く。
                    let run = sub.closed && dashes.isEmpty && start <= 0 && end >= length
                        ? Run(points: sub.points, distances: distances, closed: true)
                        : slice(loop, distances, from: start, to: end)
                    addStroke(run, stops: sub.stops, half: half, style: style, to: output,
                              recordsOpacity: recordsOpacity, collect: &pieces)
                }
            }
        }
        return Result(outline: output, pieces: pieces)
    }

    /// 描画する範囲(全サブパスの弧長を続けた距離)。範囲外にあたる部分は描かない。
    /// 閉じた線だけの図形では、範囲が端をまたぐと反対側へ回り込む。
    private static func trimWindows(_ style: StrokeStyle, totalLength: CGFloat, allClosed: Bool) -> [(CGFloat, CGFloat)] {
        let everything = [(-CGFloat.infinity, CGFloat.infinity)]
        let start = style.trimStart + style.trimOffset, end = style.trimEnd + style.trimOffset
        let low = min(start, end), high = max(start, end)
        guard low.isFinite, high.isFinite, totalLength > 0, high - low < 100 else { return everything }
        var ranges: [(Double, Double)]
        if allClosed {
            var first = low.truncatingRemainder(dividingBy: 100)
            if first < 0 { first += 100 }
            let last = first + (high - low)
            ranges = last <= 100 ? [(first, last)] : [(first, 100), (0, last - 100)]
        } else {
            ranges = [(max(low, 0), min(high, 100))]
        }
        return ranges.filter { $0.1 > $0.0 }.map { (CGFloat($0.0) * totalLength / 100, CGFloat($0.1) * totalLength / 100) }
    }

    private struct Run {
        var points: [CGPoint]
        /// 各点のサブパス始点からの弧長。閉じたサブパスでは最後に始点へ戻る分を含む(`points.count + 1` 個)。
        var distances: [CGFloat]
        var closed: Bool
    }

    static func cumulative(_ points: [CGPoint], closed: Bool) -> [CGFloat] {
        var d: [CGFloat] = [0]
        for i in 1..<points.count { d.append(d[i - 1] + hypot(points[i].x - points[i - 1].x, points[i].y - points[i - 1].y)) }
        if closed, let first = points.first, let last = points.last {
            d.append(d[d.count - 1] + hypot(first.x - last.x, first.y - last.y))
        }
        return d
    }

    private static func scales(_ stops: [Stop], at distance: CGFloat) -> (left: CGFloat, right: CGFloat, opacity: CGFloat) {
        guard let first = stops.first, let last = stops.last else { return (1, 1, 1) }
        let s = Double(distance)
        if s <= first.distance { return (CGFloat(first.left), CGFloat(first.right), CGFloat(first.opacity)) }
        if s >= last.distance { return (CGFloat(last.left), CGFloat(last.right), CGFloat(last.opacity)) }
        var lo = 0, hi = stops.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if stops[mid].distance <= s { lo = mid } else { hi = mid }
        }
        let a = stops[lo], b = stops[hi]
        let t = (s - a.distance) / max(b.distance - a.distance, 1e-12)
        return (CGFloat(a.left + (b.left - a.left) * t), CGFloat(a.right + (b.right - a.right) * t),
                CGFloat(a.opacity + (b.opacity - a.opacity) * t))
    }

    // MARK: 破線

    /// 線の長さに沿って、描く区間(線の長さ)だけを順に返す。
    private static func dashIntervals(total: CGFloat, dashes: [CGFloat], offset: CGFloat) -> [(CGFloat, CGFloat)] {
        let cycle = dashes.reduce(0, +)
        guard total > 0, cycle > 0 else { return [] }
        var index = 0
        var phase = offset.truncatingRemainder(dividingBy: cycle)
        if phase < 0 { phase += cycle }
        while phase >= dashes[index] {
            phase -= dashes[index]
            index = (index + 1) % dashes.count
        }
        var remaining = dashes[index] - phase
        var position: CGFloat = 0
        var intervals: [(CGFloat, CGFloat)] = []
        while position < total {
            let end = min(position + remaining, total)
            if index % 2 == 0 { intervals.append((position, end)) }
            position = end
            index = (index + 1) % dashes.count
            remaining = dashes[index]
        }
        return intervals
    }

    private static func slice(_ points: [CGPoint], _ distances: [CGFloat], from s0: CGFloat, to s1: CGFloat) -> Run {
        func point(at s: CGFloat) -> CGPoint {
            var lo = 0, hi = distances.count - 1
            while hi - lo > 1 {
                let mid = (lo + hi) / 2
                if distances[mid] <= s { lo = mid } else { hi = mid }
            }
            let span = max(distances[hi] - distances[lo], 1e-12)
            let t = (s - distances[lo]) / span
            return CGPoint(x: points[lo].x + (points[hi].x - points[lo].x) * t,
                           y: points[lo].y + (points[hi].y - points[lo].y) * t)
        }
        var pts = [point(at: s0)]
        var ds = [s0]
        for i in 0..<distances.count where distances[i] > s0 && distances[i] < s1 {
            pts.append(points[i])
            ds.append(distances[i])
        }
        pts.append(point(at: s1))
        ds.append(s1)
        return Run(points: pts, distances: ds, closed: false)
    }

    // MARK: 1本の線

    private static func addStroke(_ run: Run, stops: [Stop], half: CGFloat, style: StrokeStyle, to output: CGMutablePath,
                                  recordsOpacity: Bool, collect: inout [OpacityPiece]) {
        let pts = run.points
        let count = pts.count
        let segmentCount = run.closed ? count : count - 1
        guard segmentCount > 0 else { return }

        func dir(_ i: Int) -> CGPoint {
            let a = pts[i], b = pts[(i + 1) % count]
            let l = max(hypot(b.x - a.x, b.y - a.y), 1e-12)
            return CGPoint(x: (b.x - a.x) / l, y: (b.y - a.y) / l)
        }
        // 進行方向の左(画面上)。
        func normal(_ t: CGPoint) -> CGPoint { CGPoint(x: t.y, y: -t.x) }
        func widths(_ i: Int) -> (l: CGFloat, r: CGFloat, o: CGFloat) {
            let s = scales(stops, at: run.distances[i])
            return (half * max(0, s.left), half * max(0, s.right), min(max(s.opacity, 0), 1))
        }
        var local: [OpacityPiece] = []
        func polygon(_ p: [CGPoint], from: CGPoint, to: CGPoint, _ o0: CGFloat, _ o1: CGFloat) {
            guard p.count > 2 else { return }
            var area: CGFloat = 0
            for i in 0..<p.count {
                let a = p[i], b = p[(i + 1) % p.count]
                area += a.x * b.y - b.x * a.y
            }
            let ordered = area < 0 ? p.reversed() : p
            output.move(to: ordered.first!)
            for q in ordered.dropFirst() { output.addLine(to: q) }
            output.closeSubpath()
            if recordsOpacity {
                local.append(OpacityPiece(polygon: Array(ordered), from: from, to: to,
                                          opacityFrom: Double(o0), opacityTo: Double(o1)))
            }
        }
        func add(_ a: CGPoint, _ k: CGFloat, _ n: CGPoint) -> CGPoint { CGPoint(x: a.x + n.x * k, y: a.y + n.y * k) }

        for i in 0..<segmentCount {
            let t = dir(i), n = normal(t)
            let w0 = widths(i)
            let nextIndex = (i + 1) % count
            let w1 = run.closed && i == segmentCount - 1 ? widths(0) : widths(i + 1)
            let a = pts[i], b = pts[nextIndex]
            polygon([add(a, w0.l, n), add(b, w1.l, n), add(b, -w1.r, n), add(a, -w0.r, n)],
                    from: a, to: b, w0.o, w1.o)
        }

        // 結合
        let joinRange = run.closed ? 0..<count : 1..<(count - 1)
        for i in joinRange {
            let prev = (i - 1 + segmentCount) % segmentCount
            let t0 = dir(prev), t1 = dir(i % segmentCount)
            let cross = t0.x * t1.y - t0.y * t1.x
            let dot = t0.x * t1.x + t0.y * t1.y
            guard abs(cross) > 1e-9 || dot < 0 else { continue }
            let w = widths(i)
            let v = pts[i]
            // 画面上で左へ曲がる(n側が内側)なら外側は右。
            let leftIsInner = cross < 0
            let sign: CGFloat = leftIsInner ? -1 : 1
            let r = leftIsInner ? w.r : w.l
            let n0 = normal(t0), n1 = normal(t1)
            let o0 = add(v, sign * r, n0), o1 = add(v, sign * r, n1)
            switch style.lineJoin {
            case .bevel:
                polygon([v, o0, o1], from: v, to: v, w.o, w.o)
            case .miter:
                let ratio = 1 / max(((1 + dot) / 2).squareRoot(), 1e-9)
                if Double(ratio) <= max(1, style.miterLimit) {
                    let bx = (o0.x - v.x) + (o1.x - v.x), by = (o0.y - v.y) + (o1.y - v.y)
                    let bl = max(hypot(bx, by), 1e-12)
                    let tip = CGPoint(x: v.x + bx / bl * r * ratio, y: v.y + by / bl * r * ratio)
                    polygon([v, o0, tip, o1], from: v, to: v, w.o, w.o)
                } else {
                    polygon([v, o0, o1], from: v, to: v, w.o, w.o)
                }
            case .round:
                let a0 = atan2(o0.y - v.y, o0.x - v.x)
                var delta = atan2(o1.y - v.y, o1.x - v.x) - a0
                while delta > .pi { delta -= 2 * .pi }
                while delta < -.pi { delta += 2 * .pi }
                let steps = max(2, Int(ceil(abs(delta) / (.pi / 12))))
                var fan = [v]
                for k in 0...steps {
                    let angle = a0 + delta * CGFloat(k) / CGFloat(steps)
                    fan.append(CGPoint(x: v.x + cos(angle) * r, y: v.y + sin(angle) * r))
                }
                polygon(fan, from: v, to: v, w.o, w.o)
            }
        }

        // 端
        defer { collect.append(contentsOf: local) }
        guard !run.closed, style.lineCap != .butt else { return }
        /// `t` は線の外へ向かう向き。`plus` は `normal(t)` 側、`minus` はその反対側の半幅。
        func cap(at p: CGPoint, t: CGPoint, plus: CGFloat, minus: CGFloat, opacity: CGFloat) {
            let n = normal(t)
            let extent = (plus + minus) / 2
            switch style.lineCap {
            case .butt:
                break
            case .square:
                let a = add(p, plus, n), d = add(p, -minus, n)
                polygon([a, add(a, extent, t), add(d, extent, t), d], from: p, to: p, opacity, opacity)
            case .round:
                var fan: [CGPoint] = []
                let steps = 12
                for k in 0...steps {
                    let u = .pi * CGFloat(k) / CGFloat(steps)
                    let side = cos(u) >= 0 ? plus : minus
                    fan.append(CGPoint(x: p.x + n.x * side * cos(u) + t.x * extent * sin(u),
                                       y: p.y + n.y * side * cos(u) + t.y * extent * sin(u)))
                }
                polygon(fan, from: p, to: p, opacity, opacity)
            }
        }
        // 始点では外向きが逆なので、normal は進行方向の右になる。
        let t0 = dir(0), tEnd = dir(segmentCount - 1)
        let startWidths = widths(0), endWidths = widths(count - 1)
        cap(at: pts[0], t: CGPoint(x: -t0.x, y: -t0.y), plus: startWidths.r, minus: startWidths.l, opacity: startWidths.o)
        cap(at: pts[count - 1], t: tEnd, plus: endWidths.l, minus: endWidths.r, opacity: endWidths.o)
    }
}
