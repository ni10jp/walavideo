import CoreGraphics
import Foundation
import KidoCurve

/// 点の位置、または点からの相対の向きと長さ。
public struct PathPoint: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

/// 両側に制御点があるときの、2つの制御点の関係。編集のときだけ効き、描画は読まない。
public enum PathHandleMode: String, Codable, Sendable, Hashable {
    /// 2つの制御点は、別々に動く。
    case independent
    /// 2つの制御点は、1本の接線の上にあり(向きは反対)、長さは別々。
    case aligned
    /// 2つの制御点は、1本の接線の上にあり、点から等しい距離にある。
    case mirrored
}

/// パスの点。入る側と出る側の制御点(点からの相対。なければ `nil`)、点ごとの角丸の半径(px)・
/// 太さの倍率・不透明度を持つ。隣り合う2つの点の間の区間は、どちらかに制御点があれば3次ベジェ、
/// どちらにもなければ直線になる。
///
/// `id` は点の識別子で、アニメーションの保存先を指す。値の比較とハッシュには含めない。
public struct PathAnchor: Codable, Sendable, Equatable, Hashable {
    public var id: UUID
    public var x: Double
    public var y: Double
    /// この点へ入る区間の側の制御点。点からの相対。
    public var handleIn: PathPoint?
    /// この点から出る区間の側の制御点。点からの相対。
    public var handleOut: PathPoint?
    /// 両側に制御点があるときの関係。片側だけ、またはどちらもなければ、意味を持たない。
    public var handleMode: PathHandleMode
    public var cornerRadius: Double
    /// この点での線幅に対する、進行方向の左・右側の太さの倍率。
    public var leftWidth: Double
    public var rightWidth: Double
    /// この点での不透明度(0...1)。
    public var opacity: Double
    /// レガシー角丸。オンはスムージング0(純円弧)、オフは0.6。
    public var legacyCorner: Bool

    public init(id: UUID = UUID(), x: Double, y: Double, handleIn: PathPoint? = nil, handleOut: PathPoint? = nil,
                handleMode: PathHandleMode = .independent, cornerRadius: Double = 0, leftWidth: Double = 1, rightWidth: Double = 1,
                opacity: Double = 1, legacyCorner: Bool = false) {
        self.id = id
        self.x = x
        self.y = y
        self.handleIn = handleIn
        self.handleOut = handleOut
        self.handleMode = handleMode
        self.cornerRadius = cornerRadius
        self.leftWidth = leftWidth
        self.rightWidth = rightWidth
        self.opacity = opacity
        self.legacyCorner = legacyCorner
    }

    init(_ point: PathPoint) {
        self.init(x: point.x, y: point.y)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.x == rhs.x && lhs.y == rhs.y && lhs.handleIn == rhs.handleIn && lhs.handleOut == rhs.handleOut
            && lhs.handleMode == rhs.handleMode && lhs.cornerRadius == rhs.cornerRadius && lhs.leftWidth == rhs.leftWidth
            && lhs.rightWidth == rhs.rightWidth && lhs.opacity == rhs.opacity && lhs.legacyCorner == rhs.legacyCorner
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(x); hasher.combine(y); hasher.combine(handleIn); hasher.combine(handleOut)
        hasher.combine(handleMode)
        hasher.combine(cornerRadius); hasher.combine(leftWidth)
        hasher.combine(rightWidth); hasher.combine(opacity); hasher.combine(legacyCorner)
    }

    public var point: PathPoint { PathPoint(x: x, y: y) }

    /// 片方の制御点(`master`)を基準に、もう片方を `handleMode` の関係にそろえる。
    /// 対称は反対向きの同じ長さ、角度だけ同じは反対向きで長さは保つ。独立や片側だけなら何もしない。
    public mutating func constrainHandles(keeping master: PathHandle.Role) {
        guard handleMode != .independent, let inHandle = handleIn, let outHandle = handleOut else { return }
        let fixed = master == .handleIn ? inHandle : outHandle
        let other = master == .handleIn ? outHandle : inHandle
        let fixedLength = hypot(fixed.x, fixed.y)
        guard fixedLength > 0 else { return }
        let length = handleMode == .mirrored ? fixedLength : hypot(other.x, other.y)
        // `+ 0` は、-0 を 0 にする。
        let target = PathPoint(x: -fixed.x / fixedLength * length + 0, y: -fixed.y / fixedLength * length + 0)
        if master == .handleIn { handleOut = target } else { handleIn = target }
    }
    /// 入る側の制御点の位置。
    var handleInPoint: PathPoint? { handleIn.map { PathPoint(x: x + $0.x, y: y + $0.y) } }
    /// 出る側の制御点の位置。
    var handleOutPoint: PathPoint? { handleOut.map { PathPoint(x: x + $0.x, y: y + $0.y) } }
    /// Kido Curve のスムージング(0=純円弧、1=完全クロソイド)。
    var smoothing: Double { legacyCorner ? 0 : 0.6 }
    var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

/// 1本のつながった線。点の列と、最後の点を最初の点へつなぐかどうか。
public struct PathSubpath: Codable, Sendable, Equatable, Hashable {
    public var anchors: [PathAnchor]
    public var isClosed: Bool

    public init(anchors: [PathAnchor], isClosed: Bool = false) {
        self.anchors = anchors
        self.isClosed = isClosed
    }

    /// 点 `index` から次の点へ向かう区間(閉じていれば最後の点から最初の点へ)。区間がなければ `nil`。
    func segment(from index: Int) -> (start: PathAnchor, end: PathAnchor)? {
        guard anchors.indices.contains(index) else { return nil }
        if index + 1 < anchors.count { return (anchors[index], anchors[index + 1]) }
        return isClosed && anchors.count > 1 ? (anchors[index], anchors[0]) : nil
    }
}

extension PathSubpath {
    /// 区間が曲線かどうか。どちらかの点に、区間へ向かう制御点があれば曲線。
    static func isCurve(_ start: PathAnchor, _ end: PathAnchor) -> Bool {
        start.handleOut != nil || end.handleIn != nil
    }
}

/// SVG 2 のパスデータ（`<path d>`）と `PathSubpath` の変換、および `CGPath` の生成。
///
/// 文字列は貼り付けにだけ使い、保存は `PathSubpath` の配列を正本にする。
/// 文法は `M L H V C S Q T A Z` と小文字の相対形、暗黙の繰り返し、フラグの連結に対応する。
/// SVG の規則どおり、文法エラーの位置の手前までを有効とする。
/// 2次ベジェ(`Q T`)は3次へ厳密に、円弧(`A`)は SVG 仕様の実装注記(F.6)で3次ベジェへ変換して読み込む。
/// 角丸は Kido Curve で作る。入力は直線だけでつながる頂点列なので、曲線に隣り合う頂点は丸めない。
public enum SVGPathData {
    public static func cgPath(_ subpaths: [PathSubpath]) -> CGPath {
        var builder = Builder()
        for subpath in subpaths { builder.add(subpath) }
        return builder.path
    }

    /// 線の輪郭。点ごとの太さの倍率は、最終的な線(角丸後)の上の位置へ置いて補間する。
    public static func strokeOutline(_ subpaths: [PathSubpath], style: StrokeStyle) -> CGPath {
        strokeGeometry(subpaths, style: style).outline
    }

    public static func strokeGeometry(_ subpaths: [PathSubpath], style: StrokeStyle) -> VariableStroke.Result {
        var flattened = VariableStroke.flatten(cgPath(subpaths))
        let anchorsBySubpath = subpaths.filter { !$0.anchors.isEmpty }.map(\.anchors)
        if anchorsBySubpath.count == flattened.count {
            for index in flattened.indices {
                flattened[index].stops = VariableStroke.stops(for: anchorsBySubpath[index], on: flattened[index])
            }
        }
        return VariableStroke.geometry(flattened, style: style)
    }

    private struct Builder {
        let path = CGMutablePath()
        var current = CGPoint.zero
        var start = CGPoint.zero
        /// 直線だけでつながる連続した頂点と、それぞれの角丸の半径。
        var run: [(point: CGPoint, radius: Double, smoothing: Double)] = []
        /// run の先頭が、まだ出力していない始点かどうか。
        var runStartsSubpath = false
        var subpathHasCurve = false

        mutating func add(_ subpath: PathSubpath) {
            guard let first = subpath.anchors.first else { return }
            run = [(first.cgPoint, first.cornerRadius, first.smoothing)]
            runStartsSubpath = true
            subpathHasCurve = false
            current = first.cgPoint
            start = current
            for index in subpath.anchors.indices.dropFirst() {
                add(from: subpath.anchors[index - 1], to: subpath.anchors[index])
            }
            guard subpath.isClosed, subpath.anchors.count > 1, let last = subpath.anchors.last else {
                finishRun(closed: false)
                return
            }
            // 最後の点から最初の点への線は、直線なら閉じる操作が引く。
            if PathSubpath.isCurve(last, first) { add(from: last, to: first) }
            finishRun(closed: !subpathHasCurve)
            if subpathHasCurve { path.closeSubpath() }
        }

        private mutating func add(from a: PathAnchor, to b: PathAnchor) {
            if PathSubpath.isCurve(a, b) {
                finishRun(closed: false)
                path.addCurve(to: b.cgPoint, control1: (a.handleOutPoint ?? a.point).cgPoint,
                              control2: (b.handleInPoint ?? b.point).cgPoint)
                subpathHasCurve = true
            } else {
                if run.isEmpty { run = [(current, 0, 0)] }
                run.append((b.cgPoint, b.cornerRadius, b.smoothing))
            }
            current = b.cgPoint
        }

        /// 溜めた頂点列を出力する。閉じるのは、サブパス全体が直線だけのときに限る。
        mutating func finishRun(closed: Bool) {
            defer {
                run = []
                runStartsSubpath = false
            }
            guard run.count > 1 else {
                if runStartsSubpath, let first = run.first { path.move(to: first.point) }
                return
            }
            // Kido Curve の出力は端点が1e-9ほどずれる。丸める頂点がなければ、頂点列をそのまま出力する。
            guard run.contains(where: { $0.radius > 0 }) else {
                for (index, element) in run.enumerated() {
                    if index == 0 {
                        if runStartsSubpath { path.move(to: element.point) }
                    } else {
                        path.addLine(to: element.point)
                    }
                }
                if closed && runStartsSubpath { path.closeSubpath() }
                return
            }
            let result = kidoCurve(
                points: run.map { [Double($0.point.x), Double($0.point.y)] },
                closed: closed && runStartsSubpath,
                radius: .perVertex(run.map(\.radius)),
                smoothing: .perVertex(run.map(\.smoothing))
            )
            for (index, command) in result.commands.enumerated() {
                switch command {
                case let .move(x, y):
                    if runStartsSubpath || index > 0 { path.move(to: CGPoint(x: x, y: y)) }
                case let .line(x, y): path.addLine(to: CGPoint(x: x, y: y))
                case let .cubic(x1, y1, x2, y2, x, y):
                    path.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: x1, y: y1),
                                  control2: CGPoint(x: x2, y: y2))
                case .close: path.closeSubpath()
                }
            }
        }
    }

    private enum Command {
        case move(PathPoint)
        case line(PathPoint)
        case quad(PathPoint, PathPoint)
        case cubic(PathPoint, PathPoint, PathPoint)
        case arc(Double, Double, Double, Bool, Bool, PathPoint)
        case close
    }

    public static func subpaths(_ data: String) -> [PathSubpath] {
        var result: [PathSubpath] = []
        var current: PathSubpath?
        var position = PathPoint(x: 0, y: 0)
        var startPoint = position

        func finish(closed: Bool) {
            guard var subpath = current else { return }
            // 最後の点が最初の点と同じ位置なら、2つの点を1つにする(入る側の制御点は最初の点へ移す)。
            if closed, subpath.anchors.count > 1, let last = subpath.anchors.last, let first = subpath.anchors.first,
               last.x == first.x, last.y == first.y {
                subpath.anchors.removeLast()
                subpath.anchors[0].handleIn = last.handleIn
            }
            subpath.isClosed = closed
            result.append(subpath)
            current = nil
        }
        func extend(from p0: PathPoint) {
            if current == nil { current = PathSubpath(anchors: [PathAnchor(p0)]) }
        }
        func append(_ p: PathPoint, handleOut: PathPoint? = nil, handleIn: PathPoint? = nil) {
            guard var subpath = current, let lastIndex = subpath.anchors.indices.last else { return }
            let from = subpath.anchors[lastIndex]
            subpath.anchors[lastIndex].handleOut = handleOut.map { PathPoint(x: $0.x - from.x, y: $0.y - from.y) }
            var anchor = PathAnchor(p)
            anchor.handleIn = handleIn.map { PathPoint(x: $0.x - p.x, y: $0.y - p.y) }
            subpath.anchors.append(anchor)
            current = subpath
            position = p
        }

        for command in commands(data) {
            switch command {
            case let .move(p):
                finish(closed: false)
                current = PathSubpath(anchors: [PathAnchor(p)])
                position = p
                startPoint = p
            case let .line(p):
                extend(from: position)
                append(p)
            case let .cubic(c1, c2, p):
                extend(from: position)
                append(p, handleOut: c1, handleIn: c2)
            case let .quad(c, p):
                // 2次ベジェは、制御点へ向かって3分の2の位置に2つの制御点を置く3次ベジェと厳密に等しい。
                extend(from: position)
                let p0 = position
                append(p, handleOut: PathPoint(x: p0.x + (c.x - p0.x) * 2 / 3, y: p0.y + (c.y - p0.y) * 2 / 3),
                       handleIn: PathPoint(x: p.x + (c.x - p.x) * 2 / 3, y: p.y + (c.y - p.y) * 2 / 3))
            case let .arc(rx, ry, rotation, large, sweep, p):
                extend(from: position)
                if let cubics = arcCubics(from: position.cgPoint, radii: CGSize(width: rx, height: ry),
                                          rotationDegrees: rotation, large: large, sweep: sweep, end: p.cgPoint) {
                    for cubic in cubics {
                        append(PathPoint(x: cubic.end.x, y: cubic.end.y),
                               handleOut: PathPoint(x: cubic.control1.x, y: cubic.control1.y),
                               handleIn: PathPoint(x: cubic.control2.x, y: cubic.control2.y))
                    }
                } else {
                    append(p)
                }
            case .close:
                finish(closed: true)
                position = startPoint
            }
        }
        finish(closed: false)
        return result
    }

    private static func commands(_ data: String) -> [Command] {
        var reader = Reader(Array(data.utf8))
        var result: [Command] = []
        var current = PathPoint(x: 0, y: 0)
        var start = current
        var lastCubicControl: PathPoint?
        var lastQuadControl: PathPoint?
        var command: UInt8 = 0

        func reflect(_ control: PathPoint?) -> PathPoint {
            control.map { PathPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
        }

        while true {
            reader.skipSeparators()
            guard !reader.atEnd else { break }
            if let next = reader.peekCommand() {
                command = next
                reader.advance()
            } else if command == 0 || command == UInt8(ascii: "Z") || command == UInt8(ascii: "z") {
                break
            } else if command == UInt8(ascii: "M") {
                command = UInt8(ascii: "L")
            } else if command == UInt8(ascii: "m") {
                command = UInt8(ascii: "l")
            }
            if result.isEmpty, command != UInt8(ascii: "M"), command != UInt8(ascii: "m") { break }

            let offset = command >= UInt8(ascii: "a") ? current : PathPoint(x: 0, y: 0)
            var newCubicControl: PathPoint?
            var newQuadControl: PathPoint?

            switch command {
            case UInt8(ascii: "Z"), UInt8(ascii: "z"):
                result.append(.close)
                current = start
            case UInt8(ascii: "M"), UInt8(ascii: "m"):
                guard let p = reader.point(offset: offset) else { return result }
                result.append(.move(p))
                current = p
                start = p
            case UInt8(ascii: "L"), UInt8(ascii: "l"):
                guard let p = reader.point(offset: offset) else { return result }
                result.append(.line(p))
                current = p
            case UInt8(ascii: "H"), UInt8(ascii: "h"):
                guard let x = reader.number() else { return result }
                current = PathPoint(x: x + offset.x, y: current.y)
                result.append(.line(current))
            case UInt8(ascii: "V"), UInt8(ascii: "v"):
                guard let y = reader.number() else { return result }
                current = PathPoint(x: current.x, y: y + offset.y)
                result.append(.line(current))
            case UInt8(ascii: "C"), UInt8(ascii: "c"):
                guard let c1 = reader.point(offset: offset), let c2 = reader.point(offset: offset),
                      let p = reader.point(offset: offset) else { return result }
                result.append(.cubic(c1, c2, p))
                newCubicControl = c2
                current = p
            case UInt8(ascii: "S"), UInt8(ascii: "s"):
                guard let c2 = reader.point(offset: offset), let p = reader.point(offset: offset)
                else { return result }
                result.append(.cubic(reflect(lastCubicControl), c2, p))
                newCubicControl = c2
                current = p
            case UInt8(ascii: "Q"), UInt8(ascii: "q"):
                guard let c = reader.point(offset: offset), let p = reader.point(offset: offset)
                else { return result }
                result.append(.quad(c, p))
                newQuadControl = c
                current = p
            case UInt8(ascii: "T"), UInt8(ascii: "t"):
                guard let p = reader.point(offset: offset) else { return result }
                let c = reflect(lastQuadControl)
                result.append(.quad(c, p))
                newQuadControl = c
                current = p
            default:
                guard let rx = reader.number(), let ry = reader.number(), let rotation = reader.number(),
                      let large = reader.flag(), let sweep = reader.flag(),
                      let p = reader.point(offset: offset) else { return result }
                result.append(.arc(rx, ry, rotation, large, sweep, p))
                current = p
            }
            lastCubicControl = newCubicControl
            lastQuadControl = newQuadControl
        }
        return result
    }

    /// 端点表記の円弧を中心表記へ直し、90°以下ごとの3次ベジェで近似する。
    /// 半径が0の円弧は直線なので `nil`。始点と終点が同じなら空。
    static func arcCubics(from p0: CGPoint, radii: CGSize, rotationDegrees: Double, large: Bool,
                          sweep: Bool, end p1: CGPoint) -> [(control1: CGPoint, control2: CGPoint, end: CGPoint)]? {
        guard p0 != p1 else { return [] }
        var rx = abs(radii.width)
        var ry = abs(radii.height)
        guard rx > 0, ry > 0 else { return nil }
        let phi = rotationDegrees * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1 = cosPhi * dx + sinPhi * dy
        let y1 = -sinPhi * dx + cosPhi * dy
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 {
            let scale = lambda.squareRoot()
            rx *= scale
            ry *= scale
        }
        let numerator = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var coefficient = (max(0, numerator / denominator)).squareRoot()
        if large == sweep { coefficient = -coefficient }
        let cx1 = coefficient * rx * y1 / ry
        let cy1 = -coefficient * ry * x1 / rx
        let cx = cosPhi * cx1 - sinPhi * cy1 + (p0.x + p1.x) / 2
        let cy = sinPhi * cx1 + cosPhi * cy1 + (p0.y + p1.y) / 2
        let theta1 = atan2((y1 - cy1) / ry, (x1 - cx1) / rx)
        let theta2 = atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx)
        var delta = theta2 - theta1
        if sweep, delta < 0 { delta += 2 * .pi } else if !sweep, delta > 0 { delta -= 2 * .pi }

        let segments = max(1, Int(ceil(abs(delta) / (.pi / 2) - 1e-9)))
        let step = delta / Double(segments)
        let handle = 4.0 / 3.0 * tan(step / 4)
        func point(_ angle: Double) -> CGPoint {
            CGPoint(x: cx + rx * cos(angle) * cosPhi - ry * sin(angle) * sinPhi,
                    y: cy + rx * cos(angle) * sinPhi + ry * sin(angle) * cosPhi)
        }
        func derivative(_ angle: Double) -> CGPoint {
            CGPoint(x: -rx * sin(angle) * cosPhi - ry * cos(angle) * sinPhi,
                    y: -rx * sin(angle) * sinPhi + ry * cos(angle) * cosPhi)
        }
        var result: [(control1: CGPoint, control2: CGPoint, end: CGPoint)] = []
        for index in 0..<segments {
            let a1 = theta1 + Double(index) * step
            let a2 = a1 + step
            let s = point(a1), e = index == segments - 1 ? p1 : point(a2)
            let d1 = derivative(a1), d2 = derivative(a2)
            result.append((CGPoint(x: s.x + handle * d1.x, y: s.y + handle * d1.y),
                           CGPoint(x: e.x - handle * d2.x, y: e.y - handle * d2.y), e))
        }
        return result
    }

    private struct Reader {
        let bytes: [UInt8]
        var index = 0

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        var atEnd: Bool { index >= bytes.count }

        mutating func advance() { index += 1 }

        mutating func skipSeparators() {
            while index < bytes.count {
                switch bytes[index] {
                case 0x20, 0x09, 0x0A, 0x0C, 0x0D, UInt8(ascii: ","): index += 1
                default: return
                }
            }
        }

        func peekCommand() -> UInt8? {
            guard index < bytes.count else { return nil }
            return "MmLlHhVvCcSsQqTtAaZz".utf8.contains(bytes[index]) ? bytes[index] : nil
        }

        mutating func flag() -> Bool? {
            skipSeparators()
            guard index < bytes.count, bytes[index] == UInt8(ascii: "0") || bytes[index] == UInt8(ascii: "1")
            else { return nil }
            defer { index += 1 }
            return bytes[index] == UInt8(ascii: "1")
        }

        mutating func point(offset: PathPoint) -> PathPoint? {
            guard let x = number(), let y = number() else { return nil }
            return PathPoint(x: x + offset.x, y: y + offset.y)
        }

        mutating func number() -> Double? {
            skipSeparators()
            let begin = index
            var cursor = index
            func digits() -> Int {
                let first = cursor
                while cursor < bytes.count, bytes[cursor] >= 0x30, bytes[cursor] <= 0x39 { cursor += 1 }
                return cursor - first
            }
            if cursor < bytes.count, bytes[cursor] == UInt8(ascii: "+") || bytes[cursor] == UInt8(ascii: "-") {
                cursor += 1
            }
            var count = digits()
            if cursor < bytes.count, bytes[cursor] == UInt8(ascii: ".") {
                cursor += 1
                count += digits()
            }
            guard count > 0 else { return nil }
            if cursor < bytes.count, bytes[cursor] == UInt8(ascii: "e") || bytes[cursor] == UInt8(ascii: "E") {
                var exponent = cursor + 1
                if exponent < bytes.count, bytes[exponent] == UInt8(ascii: "+") || bytes[exponent] == UInt8(ascii: "-") {
                    exponent += 1
                }
                let digitsStart = exponent
                while exponent < bytes.count, bytes[exponent] >= 0x30, bytes[exponent] <= 0x39 { exponent += 1 }
                if exponent > digitsStart { cursor = exponent }
            }
            guard let value = Double(String(decoding: bytes[begin..<cursor], as: UTF8.self)),
                  value.isFinite else { return nil }
            index = cursor
            return value
        }
    }
}
