import CoreGraphics
import Foundation

/// 点の位置。`subpath` は線の番号、`index` はその線の中の点の番号。
public struct PathAddress: Hashable, Sendable, Comparable {
    public var subpath: Int
    public var index: Int

    public init(subpath: Int, index: Int) {
        self.subpath = subpath
        self.index = index
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.subpath, lhs.index) < (rhs.subpath, rhs.index)
    }
}

/// パスビューで掴める印。点か、点の入る側・出る側の制御点。
public struct PathHandle: Hashable, Sendable {
    public enum Role: Hashable, Sendable {
        case anchor
        /// この点へ入る区間の側の制御点。
        case handleIn
        /// この点から出る区間の側の制御点。
        case handleOut
    }

    public var address: PathAddress
    public var role: Role

    public init(address: PathAddress, role: Role) {
        self.address = address
        self.role = role
    }
}

/// 利用者が切り替えられる点の種類。制御点を持たない点は直線、持つ点は左右の制御点の関係で3つに分かれる。
public enum PathPointKind: CaseIterable, Hashable, Sendable {
    /// 制御点がない。
    case line
    /// 左右の制御点が、1本の接線の上で、点から等しい距離にある。
    case mirrored
    /// 左右の制御点が、1本の接線の上にあり、長さは別々。
    case aligned
    /// 左右の制御点が、別々に動く。
    case independent

    public var displayName: String {
        switch self {
        case .line: return WStrings.pointKindNone
        case .mirrored: return WStrings.pointKindMirrored
        case .aligned: return WStrings.pointKindAligned
        case .independent: return WStrings.pointKindIndependent
        }
    }

    var mode: PathHandleMode {
        switch self {
        case .mirrored: return .mirrored
        case .aligned: return .aligned
        case .line, .independent: return .independent
        }
    }
}

public extension Array where Element == PathSubpath {
    /// すべての点の位置。
    var addresses: [PathAddress] {
        indices.flatMap { subpath in self[subpath].anchors.indices.map { PathAddress(subpath: subpath, index: $0) } }
    }

    func anchor(at address: PathAddress) -> PathAnchor? {
        guard indices.contains(address.subpath), self[address.subpath].anchors.indices.contains(address.index) else { return nil }
        return self[address.subpath].anchors[address.index]
    }

    /// 点の値(角丸・太さ・不透明度など)を書き換える。
    @discardableResult
    mutating func editAnchor(at address: PathAddress, _ edit: (inout PathAnchor) -> Void) -> Bool {
        guard anchor(at: address) != nil else { return false }
        edit(&self[address.subpath].anchors[address.index])
        return true
    }

    /// 掴める印の位置。
    var handles: [(handle: PathHandle, point: PathPoint)] {
        var result: [(PathHandle, PathPoint)] = []
        for address in addresses {
            guard let anchor = anchor(at: address) else { continue }
            result.append((PathHandle(address: address, role: .anchor), anchor.point))
            if let point = anchor.handleInPoint { result.append((PathHandle(address: address, role: .handleIn), point)) }
            if let point = anchor.handleOutPoint { result.append((PathHandle(address: address, role: .handleOut), point)) }
        }
        return result
    }

    /// 印を `point` へ動かす。制御点は点からの相対で持つので、点を動かすと制御点もついてくる。
    @discardableResult
    mutating func move(_ handle: PathHandle, to point: PathPoint) -> Bool {
        guard let anchor = anchor(at: handle.address) else { return false }
        let offset = PathPoint(x: point.x - anchor.x, y: point.y - anchor.y)
        switch handle.role {
        case .anchor:
            return editAnchor(at: handle.address) { $0.x = point.x; $0.y = point.y }
        case .handleIn:
            guard anchor.handleIn != nil else { return false }
            return editAnchor(at: handle.address) { $0.handleIn = offset; $0.constrainHandles(keeping: .handleIn) }
        case .handleOut:
            guard anchor.handleOut != nil else { return false }
            return editAnchor(at: handle.address) { $0.handleOut = offset; $0.constrainHandles(keeping: .handleOut) }
        }
    }

    /// 制御点と、その制御点が属す点を結ぶ線。曲線の形を読み取るための補助線。
    var controlLines: [(control: PathPoint, anchor: PathPoint)] {
        flatMap { $0.anchors }.flatMap { anchor in
            [anchor.handleInPoint, anchor.handleOutPoint].compactMap { $0 }.map { (control: $0, anchor: anchor.point) }
        }
    }

    func kind(at address: PathAddress) -> PathPointKind? {
        guard let anchor = anchor(at: address) else { return nil }
        guard anchor.handleIn != nil || anchor.handleOut != nil else { return .line }
        // 片側だけに制御点がある点は、関係を持たない(別々に動く)。
        guard anchor.handleIn != nil, anchor.handleOut != nil else { return .independent }
        switch anchor.handleMode {
        case .mirrored: return .mirrored
        case .aligned: return .aligned
        case .independent: return .independent
        }
    }

    /// 点の種類を切り替える。点の値(角丸・太さ・不透明度など)は保つ。
    /// 制御点のない点を曲線にするときは、隣の点へ向かって3分の1に置き(形は変わらない)、
    /// 対称な接線と接線は、前後の点を結ぶ向きの接線に置く(滑らかな点になる)。
    /// 曲線の点は、開いた線の両端でも、両側に制御点を持つ(区間のない側の制御点は描画に使われない)。
    /// 制御点がある点の関係を変えるときは、前側の制御点を基準に、後ろ側をそろえる。
    @discardableResult
    mutating func convert(at address: PathAddress, to kind: PathPointKind) -> Bool {
        guard let current = self.kind(at: address), current != kind, let anchor = anchor(at: address) else { return false }
        if kind == .line {
            editAnchor(at: address) { $0.handleIn = nil; $0.handleOut = nil; $0.handleMode = .independent }
            return true
        }
        let line = self[address.subpath]
        let previous = address.index > 0 ? line.anchors[address.index - 1] : (line.isClosed ? line.anchors.last : nil)
        let next = address.index + 1 < line.anchors.count ? line.anchors[address.index + 1] : (line.isClosed ? line.anchors.first : nil)
        func vector(to neighbour: PathAnchor?) -> PathPoint? {
            neighbour.map { PathPoint(x: $0.x - anchor.x, y: $0.y - anchor.y) }
        }
        func length(_ v: PathPoint?) -> Double { v.map { hypot($0.x, $0.y) } ?? 0 }
        let toPrevious = vector(to: previous), toNext = vector(to: next)
        // 隣の点がない側は、反対側と同じ長さで、反対向きに置く。
        let fallbackNext = toNext ?? toPrevious.map { PathPoint(x: -$0.x, y: -$0.y) }
        let fallbackPrevious = toPrevious ?? toNext.map { PathPoint(x: -$0.x, y: -$0.y) }
        var handleIn = anchor.handleIn, handleOut = anchor.handleOut
        if kind == .independent {
            handleIn = handleIn ?? (fallbackPrevious ?? PathPoint(x: -90, y: 0)).scaled(1.0 / 3)
            handleOut = handleOut ?? (fallbackNext ?? PathPoint(x: 90, y: 0)).scaled(1.0 / 3)
        } else if handleIn == nil || handleOut == nil {
            // 前後の点を結ぶ向きの接線。対称は短いほうの距離の3分の1で両側、接線はそれぞれの隣の点までの距離の3分の1。
            let span: PathPoint
            if let toPrevious, let toNext {
                span = PathPoint(x: toNext.x - toPrevious.x, y: toNext.y - toPrevious.y)
            } else {
                span = fallbackNext ?? PathPoint(x: 1, y: 0)
            }
            let spanLength = hypot(span.x, span.y)
            let direction = spanLength > 0 ? PathPoint(x: span.x / spanLength, y: span.y / spanLength) : PathPoint(x: 1, y: 0)
            let outDistance = length(fallbackNext) > 0 ? length(fallbackNext) : 90
            let inDistance = length(fallbackPrevious) > 0 ? length(fallbackPrevious) : 90
            let outLength = (kind == .mirrored ? Swift.min(outDistance, inDistance) : outDistance) / 3
            let inLength = (kind == .mirrored ? Swift.min(outDistance, inDistance) : inDistance) / 3
            handleOut = handleOut ?? PathPoint(x: direction.x * outLength, y: direction.y * outLength)
            handleIn = handleIn ?? PathPoint(x: -direction.x * inLength, y: -direction.y * inLength)
        }
        editAnchor(at: address) {
            $0.handleIn = handleIn
            $0.handleOut = handleOut
            $0.handleMode = kind.mode
            $0.constrainHandles(keeping: .handleOut)
        }
        return true
    }

    /// 点を消す。線に点がなくなれば、その線も消す。
    @discardableResult
    mutating func removeAnchor(at address: PathAddress) -> Bool {
        guard anchor(at: address) != nil else { return false }
        self[address.subpath].anchors.remove(at: address.index)
        if self[address.subpath].anchors.isEmpty { remove(at: address.subpath) }
        return true
    }

    /// 線上で `point` にいちばん近い位置へ点を足す。足した点の位置を返す。
    @discardableResult
    mutating func insertAnchor(near point: PathPoint, transform: CGAffineTransform = .identity) -> PathAddress? {
        var best: (address: PathAddress, t: Double, distance: Double)?
        for subpath in indices {
            for index in self[subpath].anchors.indices {
                for step in 1..<512 {
                    let t = Double(step) / 512
                    guard let p = position(subpath: subpath, from: index, t: t) else { break }
                    let projected = CGPoint(x: p.x, y: p.y).applying(transform)
                    let distance = (projected.x - point.x) * (projected.x - point.x)
                        + (projected.y - point.y) * (projected.y - point.y)
                    if distance < (best?.distance ?? .infinity) { best = (PathAddress(subpath: subpath, index: index), t, distance) }
                }
            }
        }
        guard let best else { return nil }
        return splitSegment(from: best.address, t: best.t)
    }

    /// 点 `address` から次の点への区間を、位置 `t`(0...1) で2つに分け、形は変えない。
    /// 太さと不透明度は両隣の点から按分する。足した点の位置を返す。
    @discardableResult
    mutating func splitSegment(from address: PathAddress, t: Double) -> PathAddress? {
        guard indices.contains(address.subpath), let (a, b) = self[address.subpath].segment(from: address.index) else { return nil }
        let p0 = a.point, p3 = b.point
        let c1 = a.handleOutPoint ?? p0, c2 = b.handleInPoint ?? p3
        func lerp(_ u: PathPoint, _ v: PathPoint) -> PathPoint {
            PathPoint(x: u.x + (v.x - u.x) * t, y: u.y + (v.y - u.y) * t)
        }
        let q0 = lerp(p0, c1), q1 = lerp(c1, c2), q2 = lerp(c2, p3)
        let r0 = lerp(q0, q1), r1 = lerp(q1, q2)
        let s = lerp(r0, r1)
        func relative(_ target: PathPoint, from origin: PathPoint) -> PathPoint? {
            let offset = PathPoint(x: target.x - origin.x, y: target.y - origin.y)
            return abs(offset.x) < 1e-9 && abs(offset.y) < 1e-9 ? nil : offset
        }
        var inserted = PathAnchor(x: s.x, y: s.y)
        // 直線は、分けても直線のまま(制御点を足さない)。
        let isStraight = !PathSubpath.isCurve(a, b)
        if !isStraight {
            inserted.handleIn = relative(r0, from: s)
            inserted.handleOut = relative(r1, from: s)
        }
        inserted.leftWidth = a.leftWidth + (b.leftWidth - a.leftWidth) * t
        inserted.rightWidth = a.rightWidth + (b.rightWidth - a.rightWidth) * t
        inserted.opacity = a.opacity + (b.opacity - a.opacity) * t
        let count = self[address.subpath].anchors.count
        let endIndex = address.index + 1 < count ? address.index + 1 : 0
        if !isStraight {
            self[address.subpath].anchors[address.index].handleOut = relative(q0, from: p0)
            self[address.subpath].anchors[endIndex].handleIn = relative(q2, from: p3)
        }
        self[address.subpath].anchors.insert(inserted, at: address.index + 1)
        return PathAddress(subpath: address.subpath, index: address.index + 1)
    }

    /// 最後の線の終わりに点を足す。線がなければ、閉じていれば、新しい線を始める。足した点の位置を返す。
    @discardableResult
    mutating func appendAnchor(_ anchor: PathAnchor) -> PathAddress {
        if let last = indices.last, !self[last].isClosed {
            self[last].anchors.append(anchor)
            return PathAddress(subpath: last, index: self[last].anchors.count - 1)
        }
        append(PathSubpath(anchors: [anchor]))
        return PathAddress(subpath: count - 1, index: 0)
    }

    /// 点を、位置を指さずに足す。点がなければ `center` に置く。選んだ点(なければ最後の点)が線の最後でなければ、
    /// 次の点との間の中央に足す。最後なら、直前の区間と同じ向きと長さに伸ばす(点が1つなら右へ100px)。
    /// 足した点の位置を返す。
    @discardableResult
    mutating func addAnchor(after selected: PathAddress?, center: PathPoint) -> PathAddress {
        guard let last = addresses.last else {
            append(PathSubpath(anchors: [PathAnchor(center)]))
            return PathAddress(subpath: 0, index: 0)
        }
        let target = selected.flatMap { anchor(at: $0) != nil ? $0 : nil } ?? last
        let line = self[target.subpath]
        if target.index + 1 < line.anchors.count || (line.isClosed && line.anchors.count > 1),
           let inserted = splitSegment(from: target, t: 0.5) {
            return inserted
        }
        let end = line.anchors[target.index]
        var step = PathPoint(x: 100, y: 0)
        if target.index > 0 {
            let before = line.anchors[target.index - 1]
            if (end.x, end.y) != (before.x, before.y) { step = PathPoint(x: end.x - before.x, y: end.y - before.y) }
        }
        self[target.subpath].anchors.append(PathAnchor(x: end.x + step.x, y: end.y + step.y))
        return PathAddress(subpath: target.subpath, index: self[target.subpath].anchors.count - 1)
    }

    private func position(subpath: Int, from index: Int, t: Double) -> PathPoint? {
        guard let (a, b) = self[subpath].segment(from: index) else { return nil }
        func lerp(_ u: PathPoint, _ v: PathPoint) -> PathPoint {
            PathPoint(x: u.x + (v.x - u.x) * t, y: u.y + (v.y - u.y) * t)
        }
        let c1 = a.handleOutPoint ?? a.point, c2 = b.handleInPoint ?? b.point
        let q0 = lerp(a.point, c1), q1 = lerp(c1, c2), q2 = lerp(c2, b.point)
        return lerp(lerp(q0, q1), lerp(q1, q2))
    }
}

private extension PathPoint {
    func scaled(_ factor: Double) -> PathPoint { PathPoint(x: x * factor, y: y * factor) }
}
