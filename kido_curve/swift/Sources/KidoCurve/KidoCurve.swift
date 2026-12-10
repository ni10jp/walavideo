// 軌道曲線 / Kido Curve v2.0.0 — Swift port
// ──────────────────────────────────────────────────────────────
// 曲率場の重ね合わせ (curvature-field superposition) による
// コーナースムージング。ALGORITHM.md を正典仕様とし、JS/Python/Dart
// 実装と同一入力で一致する出力を生成する(fixtures/expected.json で検証)。
//
// この移植は kido_curve/js/kido-curve.js を Swift へ忠実に翻訳したもの。
// 純粋な計算コア(CoreGraphics 非依存)。CGPath 変換は CGPath+KidoCurve.swift。
//
// MIT License — Kido Curve contributors

import Foundation

private let EPS = 1e-9
private let PASS_PHI = 1e-6
private let MAX_PHI = Double.pi - 1e-9
private let MAX_T = 1e9
private let SIGMA_MIN = 0.002
private let Q_MAX = 0.998
private let PIN_BETA = 6.0

@inline(__always) private func clampD(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
    v < lo ? lo : (v > hi ? hi : v)
}

/// C1 連続の多項式スムーズ最小値。|a−b| ≥ k では厳密に min(a,b)。
public func smin(_ a: Double, _ b: Double, _ k: Double) -> Double {
    let h = max(k - abs(a - b), 0) / k
    return min(a, b) - h * h * k * 0.25
}

/// 台形プロファイル T(x), x ∈ [−1, 1]。ランプ幅は側別(流入 sIn・流出 sOut)。
private func profileT(_ x: Double, _ sIn: Double, _ sOut: Double) -> Double {
    if x <= -1 || x >= 1 { return 0 }
    if x < -1 + sIn { return (x + 1) / sIn }
    if x > 1 - sOut { return (1 - x) / sOut }
    return 1
}

/// クロソイド対応の 2 次精度サブステップ積分。位置増分を返す。
private func stepIntegral(_ d: Double, _ th1: Double, _ th2: Double, _ b: Double,
                          _ wMid: Double, _ wSlope: Double) -> (Double, Double) {
    let km = (th2 - th1) / d
    let thM = (th1 + th2) / 2 - (b * d * d) / 8
    let hf = (th2 - th1) / 2
    let sinc = abs(hf) < 1e-8 ? 1.0 : sin(hf) / hf
    let cosM = cos(thM), sinM = sin(thM)
    let arc = d * sinc
    let lat = (b * d * d * d) / 24
    var dx = wMid * (arc * cosM - lat * sinM)
    var dy = wMid * (arc * sinM + lat * cosM)
    if wSlope != 0 {
        let a = d / 2
        let xk = km * a
        let crs = abs(xk) < 1e-4
            ? (2 * km * a * a * a) / 3
            : (2 / (km * km)) * (sin(xk) - xk * cos(xk))
        dx += wSlope * (-crs * sinM)
        dy += wSlope * (crs * cosM)
    }
    return (dx, dy)
}

/// θ_unit(x) = ∫₋₁ˣ h·T — 区分 2 次の閉形式(単位バンプの回転進行)。
private func thetaUnit(_ x: Double, _ sIn: Double, _ sOut: Double, _ h: Double, _ phi: Double) -> Double {
    if x <= -1 { return 0 }
    if x >= 1 { return phi }
    if x < -1 + sIn { return h * (x + 1) * (x + 1) / (2 * sIn) }
    if x <= 1 - sOut { return h * (x + 1 - sIn / 2) }
    let u = 1 - x
    return phi - h * u * u / (2 * sOut)
}

/// 単位バンプ較正(サポート半幅 = 1)。h, q, apexDist を返す。
public func unitBump(_ phi: Double, _ sIn: Double, _ sOut: Double, _ N: Int) -> (h: Double, q: Double, apexDist: Double) {
    let h = phi / (2 - (sIn + sOut) / 2)
    var p0x = 0.0, p0y = 0.0
    var pTx = 0.0, pTy = 0.0
    var a0x = 0.0, a0y = 0.0, aTx = 0.0, aTy = 0.0
    let maxStep = 1.6 / Double(N)
    let xbps = [-1.0, -1 + sIn, 0, 1 - sOut, 1].sorted()
    var xbp: [Double] = []
    for x in xbps {
        if xbp.isEmpty || x - xbp[xbp.count - 1] > 1e-12 { xbp.append(x) }
    }
    var xPrev = -1.0, thPrev = 0.0
    var b = 1
    while b < xbp.count {
        let xa = xbp[b - 1], xb = xbp[b]
        b += 1
        if xb - xa < 1e-12 { continue }
        let thB = thetaUnit(xb, sIn, sOut, h, phi)
        let m = Int(clampD(max(
            (abs(thB - thetaUnit(xa, sIn, sOut, h, phi)) / maxStep - 1e-9).rounded(.up),
            ((xb - xa) * Double(N) / 2 - 1e-9).rounded(.up)
        ), 1, 64))
        var j = 1
        while j <= m {
            let x = xa + (xb - xa) * Double(j) / Double(m)
            let th = j == m ? thB : thetaUnit(x, sIn, sOut, h, phi)
            let dx = x - xPrev
            let t1q = profileT(xPrev + 0.25 * dx, sIn, sOut)
            let t3q = profileT(xPrev + 0.75 * dx, sIn, sOut)
            let b2 = (h * (t3q - t1q)) / (0.5 * dx)
            let (c0x, c0y) = stepIntegral(dx, thPrev, th, b2, 1, 0)
            let (cTx, cTy) = stepIntegral(dx, thPrev, th, b2, (t1q + t3q) / 2, (t3q - t1q) / (0.5 * dx))
            p0x += c0x; p0y += c0y
            pTx += cTx; pTy += cTy
            xPrev = x; thPrev = th
            j += 1
        }
        if abs(xb) < 1e-12 { a0x = p0x; a0y = p0y; aTx = pTx; aTy = pTy }
    }
    let dxo = cos(phi), dyo = sin(phi)
    let e0x = -1 + p0x, e0y = p0y
    let num = dxo * e0y - dyo * e0x
    let den = dxo * pTy - dyo * pTx
    var q = abs(den) < 1e-12 ? 0 : num / den
    q = clampD(q, 0, Q_MAX)
    let apx = -1 + a0x - q * aTx
    let apy = a0y - q * aTy
    return (h, q, (apx * apx + apy * apy).squareRoot())
}

// MARK: - 合成バンプ較正

private struct PairCal {
    let h: Double
    let xApex: Double
    let e0: (Double, Double), eT: (Double, Double), eG: (Double, Double)
    let a0: (Double, Double), aT: (Double, Double), aG: (Double, Double)
    let defFix: (Double) -> Double
}

private struct SubBump {
    let x0: Double, w: Double, sIn: Double, sOut: Double, h: Double, phi: Double, q: Double
}

private func pairCalib(_ phi: Double, _ sIn: Double, _ sOut: Double, _ N: Int,
                       _ beta: Double, _ subs: [SubBump]) -> PairCal {
    let h = phi / (2 - (sIn + sOut) / 2)
    let w1 = 1 - beta
    let thAt: (Double) -> Double = { x in
        var th = beta * thetaUnit(x, sIn, sOut, h, phi)
        for S in subs { th += w1 * thetaUnit((x - S.x0) / S.w, S.sIn, S.sOut, S.h, S.phi) }
        return th
    }
    let kapAt: (Double) -> Double = { x in
        var k2 = beta * h * profileT(x, sIn, sOut)
        for S in subs { k2 += (w1 * S.h * profileT((x - S.x0) / S.w, S.sIn, S.sOut)) / S.w }
        return k2
    }
    let defFix: (Double) -> Double = { x in
        var f = 0.0
        for S in subs { f += w1 * S.q * profileT((x - S.x0) / S.w, S.sIn, S.sOut) }
        return f
    }
    var xApex: Double
    do {
        let target = phi / 2
        var lo = -1.0, hi = 1.0
        var it = 0
        while it < 60 {
            let mid = (lo + hi) / 2
            if thAt(mid) < target { lo = mid } else { hi = mid }
            it += 1
        }
        xApex = (lo + hi) / 2
    }
    let maxStep = 1.6 / Double(N)
    var xbps = [-1.0, -1 + sIn, xApex, 1 - sOut, 1]
    for S in subs {
        for off in [-1.0, -1 + S.sIn, 0, 1 - S.sOut, 1] {
            xbps.append(clampD(S.x0 + off * S.w, -1, 1))
        }
    }
    xbps.sort()
    var xbp: [Double] = []
    for x in xbps {
        if xbp.isEmpty || x - xbp[xbp.count - 1] > 1e-12 { xbp.append(x) }
    }
    var p0x = 0.0, p0y = 0.0, pTx = 0.0, pTy = 0.0, pGx = 0.0, pGy = 0.0
    var a0x = 0.0, a0y = 0.0, aTx = 0.0, aTy = 0.0, aGx = 0.0, aGy = 0.0
    var apexDone = false
    func capture() {
        a0x = p0x; a0y = p0y; aTx = pTx; aTy = pTy; aGx = pGx; aGy = pGy
        apexDone = true
    }
    var xPrev = -1.0, thPrev = 0.0
    var bi = 1
    while bi < xbp.count {
        let xa = xbp[bi - 1], xb = xbp[bi]
        bi += 1
        if xb - xa < 1e-12 { continue }
        let thB = thAt(xb)
        let m = Int(clampD(max(
            (abs(thB - thAt(xa)) / maxStep - 1e-9).rounded(.up),
            ((xb - xa) * Double(N) * 4 - 1e-9).rounded(.up)
        ), 1, 256))
        var j = 1
        while j <= m {
            let x = xa + (xb - xa) * Double(j) / Double(m)
            let th = j == m ? thB : thAt(x)
            let dx = x - xPrev
            let x1 = xPrev + 0.25 * dx, x3 = xPrev + 0.75 * dx
            let t1 = profileT(x1, sIn, sOut) * beta
            let t3 = profileT(x3, sIn, sOut) * beta
            let b2 = (kapAt(x3) - kapAt(x1)) / (0.5 * dx)
            let w01 = 1 - defFix(x1), w03 = 1 - defFix(x3)
            let (c0x, c0y) = stepIntegral(dx, thPrev, th, b2, (w01 + w03) / 2, (w03 - w01) / (0.5 * dx))
            let (cTx, cTy) = stepIntegral(dx, thPrev, th, b2, (t1 + t3) / 2, (t3 - t1) / (0.5 * dx))
            let tp1 = profileT(x1, sIn, sOut), tp3 = profileT(x3, sIn, sOut)
            let g1 = beta * tp1 * (1 - tp1), g3 = beta * tp3 * (1 - tp3)
            let (cGx, cGy) = stepIntegral(dx, thPrev, th, b2, (g1 + g3) / 2, (g3 - g1) / (0.5 * dx))
            p0x += c0x; p0y += c0y
            pTx += cTx; pTy += cTy
            pGx += cGx; pGy += cGy
            xPrev = x; thPrev = th
            j += 1
        }
        if !apexDone && abs(xb - xApex) < 1e-9 { capture() }
    }
    if !apexDone { capture() }
    return PairCal(h: h, xApex: xApex,
                   e0: (p0x, p0y), eT: (pTx, pTy), eG: (pGx, pGy),
                   a0: (a0x, a0y), aT: (aTx, aTy), aG: (aGx, aGy),
                   defFix: defFix)
}

// MARK: - 公開型

public enum KidoMode: Sendable { case contain, flow }

public enum KidoParam: Sendable, ExpressibleByFloatLiteral, ExpressibleByIntegerLiteral, ExpressibleByArrayLiteral {
    case uniform(Double)
    case perVertex([Double])
    public init(floatLiteral v: Double) { self = .uniform(v) }
    public init(integerLiteral v: Int) { self = .uniform(Double(v)) }
    public init(arrayLiteral e: Double...) { self = .perVertex(e) }
}

public enum KidoCommand: Sendable, Equatable {
    case move(x: Double, y: Double)
    case line(x: Double, y: Double)
    case cubic(x1: Double, y1: Double, x2: Double, y2: Double, x: Double, y: Double)
    case close
}

public struct KidoCorner: Sendable {
    public let index: Int
    public let phi: Double
    public let radius: Double
    public let smoothing: Double
    public let f: Double
    public let Deff: Double
    public let rhoEff: Double
    public let apex: (Double, Double)
}

public struct KidoSample: Sendable {
    public let u: Double, x: Double, y: Double, tangent: Double, kappa: Double
}

public struct KidoResult: Sendable {
    public let commands: [KidoCommand]
    public let polyline: [[Double]]
    public let samples: [KidoSample]
    public let corners: [KidoCorner]
    public let closed: Bool

    /// commands から作る SVG パス文字列。描画に使わない呼び出しで文字列整形の費用を払わないよう、取得時に作る。
    public var svgPath: String { toSVGPath(commands) }
}

private final class Corner {
    let idx: Int
    let u: Double
    let sign: Double
    let phi: Double
    var s: Double
    let r: Double
    var sIn: Double
    var sOut: Double
    var h: Double
    var q: Double
    var w: Double = 1
    var D: Double
    var Deff: Double
    var f: Double = 1
    init(idx: Int, u: Double, sign: Double, phi: Double, s: Double, r: Double, h: Double, q: Double, D: Double) {
        self.idx = idx; self.u = u; self.sign = sign; self.phi = phi
        self.s = s; self.r = r; self.sIn = s; self.sOut = s
        self.h = h; self.q = q; self.D = D; self.Deff = D
    }
}

private struct Pair {
    let beta: Double, sign: Double, h: Double, sIn: Double, sOut: Double
    let q: Double, g: Double, Phi: Double, phiA: Double, phiB: Double
    let uc: Double, halfW: Double, xApex: Double, duA: Double, duB: Double
}

// MARK: - メイン

/// 軌道曲線を生成する。
public func kidoCurve(points: [[Double]], closed: Bool = true,
                      radius: KidoParam = 0, smoothing: KidoParam = 0.6,
                      tension: Double = 0.25, resolution: Int = 10,
                      mode: KidoMode = .contain) -> KidoResult {
    let isFlow = mode == .flow

    func getP(_ p: KidoParam, _ i: Int, _ def: Double) -> Double {
        switch p {
        case .uniform(let v): return v.isFinite ? v : def
        case .perVertex(let arr):
            if arr.isEmpty { return def }
            let v = arr[i % arr.count]
            return v.isFinite ? v : def
        }
    }

    // 入力サニタイズ
    var raw: [(x: Double, y: Double, idx: Int)] = []
    for idx in 0..<points.count {
        let p = points[idx]
        guard p.count >= 2 else { continue }
        let px = p[0], py = p[1]
        if !px.isFinite || !py.isFinite { continue }
        if let last = raw.last, hypot(last.x - px, last.y - py) < EPS { continue }
        raw.append((px, py, idx))
    }
    var isClosed = closed
    if isClosed {
        while raw.count > 1 && hypot(raw[0].x - raw[raw.count - 1].x, raw[0].y - raw[raw.count - 1].y) < EPS {
            raw.removeLast()
        }
        if raw.count < 3 { isClosed = false }
    }
    let n = raw.count
    func emptyResult() -> KidoResult {
        KidoResult(commands: [], polyline: [], samples: [], corners: [], closed: isClosed)
    }
    if n == 0 { return emptyResult() }
    if n == 1 {
        let cmds: [KidoCommand] = [.move(x: raw[0].x, y: raw[0].y)]
        return KidoResult(commands: cmds, polyline: [[raw[0].x, raw[0].y]],
                          samples: [], corners: [], closed: isClosed)
    }

    let k = tension.isFinite ? clampD(tension, 1e-4, 2) : 0.25
    var N = resolution
    N = Int(clampD(Double(N), 4, 64))
    if N % 2 != 0 { N += 1 }

    // 外周パラメータ
    let nE = isClosed ? n : n - 1
    var eLen = [Double](repeating: 0, count: nE)
    var eDir = [Double](repeating: 0, count: nE)
    var cDir = [Double](repeating: 0, count: nE)
    var vU = [Double](repeating: 0, count: n + 1)
    for e in 0..<nE {
        let A = raw[e], B = raw[(e + 1) % n]
        eLen[e] = hypot(B.x - A.x, B.y - A.y)
        eDir[e] = atan2(B.y - A.y, B.x - A.x)
        vU[e + 1] = vU[e] + eLen[e]
    }
    let U = vU[nE]
    if U < EPS { return emptyResult() }
    cDir[0] = eDir[0]
    for e in 1..<nE {
        let A = raw[(e - 1 + n) % n], B = raw[e], C2 = raw[(e + 1) % n]
        let ax = B.x - A.x, ay = B.y - A.y
        let bx = C2.x - B.x, by = C2.y - B.y
        cDir[e] = cDir[e - 1] + atan2(ax * by - ay * bx, ax * bx + ay * by)
    }

    // コーナー解析
    var corners = [Corner?](repeating: nil, count: n)
    let iLo = isClosed ? 0 : 1
    let iHi = isClosed ? n - 1 : n - 2
    var i = iLo
    while i <= iHi {
        defer { i += 1 }
        let P = raw[i], Pp = raw[(i - 1 + n) % n], Pn = raw[(i + 1) % n]
        let ax = P.x - Pp.x, ay = P.y - Pp.y
        let bx = Pn.x - P.x, by = Pn.y - P.y
        let la = hypot(ax, ay), lb = hypot(bx, by)
        if la < EPS || lb < EPS { continue }
        let cross = (ax * by - ay * bx) / (la * lb)
        let dot = (ax * bx + ay * by) / (la * lb)
        var phi = atan2(abs(cross), dot)
        if phi < PASS_PHI { continue }
        phi = min(phi, MAX_PHI)

        let r = max(0, getP(radius, P.idx, 0))
        var s = clampD(getP(smoothing, P.idx, 0.6), 0, 1)
        if r <= 0 { continue }

        var unit = unitBump(phi, s, s, N)
        if unit.q >= Q_MAX - 1e-9 && s > 0 {
            var lo = 0.0, hi = s
            var it = 0
            while it < 20 {
                let mid = (lo + hi) / 2
                if unitBump(phi, mid, mid, N).q >= Q_MAX - 1e-9 { hi = mid } else { lo = mid }
                it += 1
            }
            s = lo
            unit = unitBump(phi, s, s, N)
        }
        if !(unit.apexDist > 1e-300) { continue }
        let sq = sin(phi / 4)
        let cApex = (2 * sq * sq) / cos(phi / 2)
        let D = isFlow ? r : (r * cApex) / unit.apexDist
        if !D.isFinite || D <= 0 { continue }

        corners[i] = Corner(idx: P.idx, u: vU[i], sign: cross >= 0 ? 1 : -1,
                            phi: phi, s: s, r: r, h: unit.h, q: unit.q, D: D)
    }

    // 水的予算配分・第1パス
    let lt: (Double) -> Double = { t in Foundation.log(clampD(t, 1e-12, MAX_T)) }
    var tEdge = [Double](repeating: MAX_T, count: nE)
    func calcTEdge() {
        for e in 0..<nE {
            let cA = corners[e], cB = corners[(e + 1) % n]
            let wallA = !isClosed && e == 0
            let wallB = !isClosed && e == nE - 1
            if isFlow && !wallA && !wallB { tEdge[e] = MAX_T; continue }
            let dA = cA?.D ?? 0
            let dB = cB?.D ?? 0
            let demand = dA + dB
            tEdge[e] = demand < EPS ? MAX_T : min(eLen[e] / demand, MAX_T)
        }
    }
    calcTEdge()

    // 水的予算配分・第2パス
    var activeCorners: [Corner] = []
    var ii = iLo
    while ii <= iHi {
        defer { ii += 1 }
        guard let c = corners[ii] else { continue }
        let eIn = isClosed ? (ii - 1 + nE) % nE : ii - 1
        let eOut = ii
        let tIn = tEdge[eIn]
        let tOut = tEdge[eOut]
        let a = smin(lt(tIn), lt(tOut), k)
        var v = a
        if !isFlow {
            let b = smin(lt((1.2 * eLen[eIn]) / c.D), lt((1.2 * eLen[eOut]) / c.D), k)
            v = smin(a, b, k)
        }
        c.f = clampD(exp(smin(v, 0, k)), 0, 1)
        c.Deff = min(c.D * c.f, 0.49 * U)
        if c.Deff > 1e-12 { activeCorners.append(c) } else { corners[ii] = nil }
    }

    // 飽和ペアの合成バンプ(contain のみ)
    var pairsList: [Pair] = []
    if !isFlow {
        let sstep: (Double) -> Double = { x in let t = clampD(x, 0, 1); return t * t * (3 - 2 * t) }
        var betaE = [Double](repeating: 0, count: nE)
        for e in 0..<nE {
            guard let cA = corners[e], let cB = corners[(e + 1) % n] else { continue }
            let ratio = (cA.Deff + cB.Deff) / max(eLen[e], EPS)
            betaE[e] = sstep((ratio - 0.95) / 0.05)
        }
        var used = [Bool](repeating: false, count: n)
        var order: [Int] = []
        for e in 0..<nE where betaE[e] > 1e-4 { order.append(e) }
        order.sort { betaE[$0] != betaE[$1] ? betaE[$0] > betaE[$1] : $0 < $1 }
        for e in order {
            let iA = e, iB = (e + 1) % n
            guard let cA = corners[iA], let cB = corners[iB] else { continue }
            if used[iA] || used[iB] { continue }
            if cA.sign != cB.sign { continue }
            let Phi = cA.phi + cB.phi
            if Phi < Double.pi / 2 || Phi >= Double.pi + 1e-6 { continue }
            if cA.s * cA.Deff + cB.s * cB.Deff < 1e-6 { continue }
            let E = eLen[e]
            let eInA = isClosed ? (iA - 1 + nE) % nE : iA - 1
            let eOutB = isClosed ? iB % nE : iB
            let farA: Corner? = eInA >= 0 ? corners[eInA] : nil
            let farB: Corner? = eOutB < nE ? corners[(iB + 1) % n] : nil
            let availA = eInA >= 0 ? max(0, (eLen[eInA] - cA.Deff - (farA?.Deff ?? 0)) / 2) : 0
            let availB = eOutB < nE ? max(0, (eLen[eOutB] - cB.Deff - (farB?.Deff ?? 0)) / 2) : 0
            let EA = min(cA.s * cA.Deff, availA)
            let EB = min(cB.s * cB.Deff, availB)
            let p0 = cA.u - cA.Deff - EA
            let p1 = cA.u + E + cB.Deff + EB
            let L = p1 - p0
            if L < EPS { continue }
            let wide = sstep((0.5 - L / U) / 0.1)
            let beta = betaE[e] * wide
            if beta < 1e-4 { continue }
            let W = L / 2
            let sIn0 = clampD((EA + cA.s * cA.Deff) / W, 0, 1)
            let sOut0 = clampD((EB + cB.s * cB.Deff) / W, 0, 1)
            let uc0 = (p0 + p1) / 2
            let xAu = (cA.u - uc0) / W
            let xBu = (cA.u + E - uc0) / W
            let Ax = cA.Deff + EA, Ay = 0.0
            let Bx = Ax + E * cos(cA.phi), By = E * sin(cA.phi)
            let dEx = cos(cA.phi), dEy = sin(cA.phi)
            let dOx = cos(Phi), dOy = sin(Phi)
            let Px = Bx + (cB.Deff + EB) * dOx, Py = By + (cB.Deff + EB) * dOy
            let subs = [
                SubBump(x0: xAu, w: cA.Deff / W, sIn: cA.sIn, sOut: cA.sOut, h: cA.h, phi: cA.phi, q: cA.q),
                SubBump(x0: xBu, w: cB.Deff / W, sIn: cB.sIn, sOut: cB.sOut, h: cB.h, phi: cB.phi, q: cB.q),
            ]
            struct Attempt { let cal: PairCal; let sI: Double; let sO: Double; let q: Double; let g: Double; let peak: Double }
            func attempt(_ m: Double) -> Attempt {
                let sI = sIn0 * m, sO = sOut0 * m
                let cal = pairCalib(Phi, sI, sO, N, beta, subs)
                func bx(_ vv: (Double, Double)) -> Double { W * vv.0 }
                func by(_ vv: (Double, Double)) -> Double { W * vv.1 }
                let a11 = dOx * by(cal.eT) - dOy * bx(cal.eT)
                let a12 = dOx * by(cal.eG) - dOy * bx(cal.eG)
                let a21 = dEx * by(cal.aT) - dEy * bx(cal.aT)
                let a22 = dEx * by(cal.aG) - dEy * bx(cal.aG)
                let r1 = dOx * (by(cal.e0) - Py) - dOy * (bx(cal.e0) - Px)
                let r2 = dEx * (by(cal.a0) - Ay) - dEy * (bx(cal.a0) - Ax)
                let det = a11 * a22 - a12 * a21
                var q: Double, g: Double
                if abs(det) > 1e-9 {
                    q = (r1 * a22 - a12 * r2) / det
                    g = (a11 * r2 - r1 * a21) / det
                } else {
                    q = abs(a11) > 1e-12 ? r1 / a11 : 0
                    g = 0
                }
                var peak = 0.0
                var i2 = 0
                while i2 <= 99 {
                    let xs = -0.99 + Double(i2) * 0.02
                    let Tv = profileT(xs, sI, sO)
                    let dd = cal.defFix(xs) + beta * (q * Tv + g * Tv * (1 - Tv))
                    if dd > peak { peak = dd }
                    i2 += 1
                }
                return Attempt(cal: cal, sI: sI, sO: sO, q: q, g: g, peak: peak)
            }
            var at = attempt(1)
            if at.peak > 0.98 {
                var lo = 0.0, hi = 1.0
                var atLo = attempt(0)
                if atLo.peak <= 0.98 {
                    var it = 0
                    while it < 16 {
                        let mid = (lo + hi) / 2
                        let am = attempt(mid)
                        if am.peak <= 0.98 { lo = mid; atLo = am } else { hi = mid }
                        it += 1
                    }
                }
                at = atLo
                if at.peak > 0.98 {
                    let base = min(at.q, 0.98)
                    let newG = at.g * max(0, (0.98 - base) / max(1e-9, at.peak - base))
                    at = Attempt(cal: at.cal, sI: at.sI, sO: at.sO, q: at.q, g: newG, peak: at.peak)
                }
            }
            let pq = clampD(at.q, -2, Q_MAX)
            let pg = clampD(at.g, -16, 16)
            let uc = (p0 + p1) / 2
            pairsList.append(Pair(beta: beta, sign: cA.sign, h: at.cal.h, sIn: at.sI, sOut: at.sO,
                                  q: pq, g: pg, Phi: Phi, phiA: cA.phi, phiB: cB.phi,
                                  uc: uc, halfW: W, xApex: at.cal.xApex,
                                  duA: cA.u - uc, duB: cA.u + E - uc))
            used[iA] = true
            used[iB] = true
            cA.w = 1 - beta
            cB.w = 1 - beta
        }
    }

    // 場の評価
    func wrap(_ du: Double) -> Double {
        if !isClosed { return du }
        var d = du.truncatingRemainder(dividingBy: U)
        if d > U / 2 { d -= U }
        if d < -U / 2 { d += U }
        return d
    }
    // 角のサポート半幅は有限なので、評価位置の近くの角だけを順序どおりに調べる(u 昇順)。
    // 値型の配列へ写し、ループ内の参照カウント操作をなくす。
    struct CornerSnap {
        let u: Double, sign: Double, phi: Double, sIn: Double, sOut: Double
        let h: Double, q: Double, w: Double, Deff: Double
    }
    let snaps = activeCorners.map {
        CornerSnap(u: $0.u, sign: $0.sign, phi: $0.phi, sIn: $0.sIn, sOut: $0.sOut,
                   h: $0.h, q: $0.q, w: $0.w, Deff: $0.Deff)
    }
    let snapU = snaps.map(\.u)
    let maxCornerReach = snaps.reduce(0.0) { max($0, $1.Deff) }
    func lowerBoundU(_ x: Double) -> Int {
        var lo = 0, hi = snapU.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if snapU[mid] < x { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
    func upperBoundU(_ x: Double) -> Int {
        var lo = 0, hi = snapU.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if snapU[mid] <= x { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
    /// u から reach 以内にある角の添字範囲。閉パスで外周をまたぐときは、添字の小さい側を先に返す。
    func cornerRanges(_ u: Double, _ reach: Double) -> (Range<Int>, Range<Int>) {
        let count = snaps.count
        let r = reach + 1e-9
        if !isClosed { return (lowerBoundU(u - r)..<upperBoundU(u + r), 0..<0) }
        if 2 * r >= U { return (0..<count, 0..<0) }
        let a = u - r, b = u + r
        if a < 0 { return (0..<upperBoundU(b), lowerBoundU(a + U)..<count) }
        if b > U { return (0..<upperBoundU(b - U), lowerBoundU(a)..<count) }
        return (lowerBoundU(a)..<upperBoundU(b), 0..<0)
    }
    func field(_ u: Double) -> (kap: Double, def: Double, cov: Double) {
        var kap = 0.0, def = 0.0, cov = 0.0
        let (head, tail) = cornerRanges(u, maxCornerReach)
        for k in 0..<(head.count + tail.count) {
            let c = snaps[k < head.count ? head.lowerBound + k : tail.lowerBound + k - head.count]
            let x = wrap(u - c.u) / c.Deff
            if x <= -1 + 1e-9 || x >= 1 - 1e-9 { continue }
            let T = profileT(x, c.sIn, c.sOut)
            kap += (c.w * c.sign * c.h * T) / c.Deff
            def += c.w * c.q * T
            cov += c.w * T
        }
        for P in pairsList {
            let x = wrap(u - P.uc) / P.halfW
            if x <= -1 + 1e-9 || x >= 1 - 1e-9 { continue }
            let T = profileT(x, P.sIn, P.sOut)
            kap += (P.beta * P.sign * P.h * T) / P.halfW
            def += P.beta * (P.q * T + P.g * T * (1 - T))
            cov += P.beta * T
        }
        if isFlow && cov > 1 { def /= cov }
        return (kap, def, cov)
    }
    func thetaAt(_ u: Double, _ eIdx: Int, _ atEnd: Bool) -> Double {
        var th = cDir[eIdx]
        let (head, tail) = cornerRanges(u, maxCornerReach)
        for k in 0..<(head.count + tail.count) {
            let c = snaps[k < head.count ? head.lowerBound + k : tail.lowerBound + k - head.count]
            let du = wrap(u - c.u)
            let x = du / c.Deff
            if x <= -1 + 1e-9 || x >= 1 - 1e-9 { continue }
            let prog = thetaUnit(x, c.sIn, c.sOut, c.h, c.phi)
            let passed = du > 0 || (du == 0 && !atEnd)
            th += c.w * c.sign * (prog - (passed ? c.phi : 0))
        }
        for P in pairsList {
            let du = wrap(u - P.uc)
            let x = du / P.halfW
            if x <= -1 + 1e-9 || x >= 1 - 1e-9 { continue }
            let prog = thetaUnit(x, P.sIn, P.sOut, P.h, P.Phi)
            var steps = 0.0
            if du > P.duA || (du == P.duA && !atEnd) { steps += P.phiA }
            if du > P.duB || (du == P.duB && !atEnd) { steps += P.phiB }
            th += P.beta * P.sign * (prog - steps)
        }
        return th
    }
    func sigmaOf(_ def: Double) -> Double {
        isFlow ? 1 - smin(def, 1 - 0.15, 0.2) : 1 - smin(def, 1 - SIGMA_MIN, 0.02)
    }

    // ブレークポイント収集
    var bps: [Double] = []
    for idx in 0..<n { bps.append(vU[idx]) }
    if !isClosed { bps.append(U) }
    for c in activeCorners {
        let rIn = c.sIn * c.Deff, rOut = c.sOut * c.Deff
        for off in [-c.Deff, -(c.Deff - rIn), c.Deff - rOut, c.Deff] { bps.append(c.u + off) }
    }
    for P in pairsList {
        let rIn = P.sIn * P.halfW, rOut = P.sOut * P.halfW
        for off in [-P.halfW, -(P.halfW - rIn), P.xApex * P.halfW, P.halfW - rOut, P.halfW] {
            bps.append(P.uc + off)
        }
    }
    if isClosed {
        bps = bps.map { u in (u >= 0 && u < U) ? u : (u.truncatingRemainder(dividingBy: U) + U).truncatingRemainder(dividingBy: U) }
    } else {
        bps = bps.map { clampD($0, 0, U) }
    }
    bps.sort()
    var bp: [Double] = []
    for u in bps {
        if bp.isEmpty || u - bp[bp.count - 1] > 1e-9 { bp.append(u) }
    }
    do {
        var vi = 0
        for j in 0..<bp.count {
            while vi < n && vU[vi] < bp[j] - 1e-9 { vi += 1 }
            if vi < n && abs(vU[vi] - bp[j]) <= 1e-9 { bp[j] = vU[vi] }
        }
    }
    if isClosed { bp.append(U) }
    else if bp[bp.count - 1] < U - 1e-9 { bp.append(U) }

    // 大域積分
    var su: [Double] = [], sx: [Double] = [], sy: [Double] = [], sth: [Double] = []
    var ssig: [Double] = [], skap: [Double] = [], scov: [Double] = []
    var spx: [Double] = [], spy: [Double] = []
    func edgeIndexOf(_ u: Double) -> Int {
        var lo = 0, hi = nE - 1
        while lo < hi {
            let mid = (lo + hi + 1) >> 1
            if vU[mid] <= u + 1e-12 { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }
    func polyAt(_ u: Double) -> (Double, Double) {
        let e = edgeIndexOf(u)
        let t = u - vU[e]
        let A = raw[e]
        return (A.x + cos(eDir[e]) * t, A.y + sin(eDir[e]) * t)
    }
    func uGuard(_ u: Double) -> Double { min(u, U - 1e-9) }

    let maxStep = 1.6 / Double(N)
    var px = 0.0, py = 0.0
    do {
        let th0 = thetaAt(0, edgeIndexOf(0), false)
        let f0 = field(0)
        let p0 = polyAt(0)
        su.append(0); sx.append(0); sy.append(0); sth.append(th0)
        ssig.append(sigmaOf(f0.def)); skap.append(f0.kap); scov.append(f0.cov)
        spx.append(p0.0); spy.append(p0.1)
    }
    var bIdx = 1
    while bIdx < bp.count {
        let ua = bp[bIdx - 1], ub = bp[bIdx]
        bIdx += 1
        if ub - ua < 1e-12 { continue }
        let eInt = edgeIndexOf(uGuard(ua + (ub - ua) / 2))
        let thA = thetaAt(uGuard(ua), eInt, false)
        let thB = thetaAt(uGuard(ub), eInt, true)
        var duMax = Double.infinity
        var covers = 0
        let uMid0 = (ua + ub) / 2
        let (coverHead, coverTail) = cornerRanges(uMid0, maxCornerReach + (ub - ua) / 2)
        for k in 0..<(coverHead.count + coverTail.count) {
            let c = snaps[k < coverHead.count ? coverHead.lowerBound + k : coverTail.lowerBound + k - coverHead.count]
            if abs(wrap(uMid0 - c.u)) <= c.Deff + (ub - ua) / 2 - 1e-6 * c.Deff {
                duMax = min(duMax, (2 * c.Deff) / Double(N))
                covers += 1
            }
        }
        for P in pairsList {
            if abs(wrap(uMid0 - P.uc)) <= P.halfW + (ub - ua) / 2 - 1e-6 * P.halfW {
                duMax = min(duMax, P.halfW / (4 * Double(N)))
                covers += 1
            }
        }
        if covers >= 2 { duMax /= 3 }
        let m = Int(clampD(max(
            (abs(thB - thA) / maxStep - 1e-9).rounded(.up),
            duMax < Double.infinity ? ((ub - ua) / duMax - 1e-9).rounded(.up) : 1
        ), 1, 256))
        var thPrev = thA
        var j = 1
        while j <= m {
            let u1 = su[su.count - 1]
            let u2 = ua + (ub - ua) * Double(j) / Double(m)
            let du = u2 - u1
            let g2 = uGuard(u2)
            let th1 = thPrev
            let th2 = j == m ? thB : thetaAt(g2, eInt, true)
            let f2 = field(g2)
            let g1q = uGuard(u1 + 0.25 * du)
            let g3q = uGuard(u1 + 0.75 * du)
            let f1q = field(g1q)
            let f3q = field(g3q)
            let b2 = (f3q.kap - f1q.kap) / (0.5 * du)
            let sig1q = sigmaOf(f1q.def), sig3q = sigmaOf(f3q.def)
            let (dxp, dyp) = stepIntegral(du, th1, th2, b2, (sig1q + sig3q) / 2, (sig3q - sig1q) / (0.5 * du))
            px += dxp
            py += dyp
            let p2 = polyAt(g2)
            su.append(u2); sx.append(px); sy.append(py); sth.append(th2)
            ssig.append(sigmaOf(f2.def)); skap.append(f2.kap); scov.append(f2.cov)
            spx.append(p2.0); spy.append(p2.1)
            thPrev = th2
            j += 1
        }
    }
    let M = su.count - 1

    // 閉合補正とソフトピン
    var corrX = 0.0, corrY = 0.0
    if isClosed {
        corrX = -(sx[M] - sx[0]) / U
        corrY = -(sy[M] - sy[0]) / U
    } else {
        corrX = (spx[M] - (sx[M] + (spx[0] - sx[0]))) / U
        corrY = (spy[M] - (sy[M] + (spy[0] - sy[0]))) / U
    }
    for j in 0...M {
        sx[j] += corrX * su[j]
        sy[j] += corrY * su[j]
    }
    if isClosed && isFlow {
        var pw = 0.0, pcx = 0.0, pcy = 0.0
        var cw = 0.0, ccx = 0.0, ccy = 0.0
        for j in 1...M {
            let du = su[j] - su[j - 1]
            pw += du
            pcx += (du * (spx[j] + spx[j - 1])) / 2
            pcy += (du * (spy[j] + spy[j - 1])) / 2
            let ch = hypot(sx[j] - sx[j - 1], sy[j] - sy[j - 1])
            cw += ch
            ccx += (ch * (sx[j] + sx[j - 1])) / 2
            ccy += (ch * (sy[j] + sy[j - 1])) / 2
        }
        if pw > 0 && cw > 0 {
            let tx = pcx / pw - ccx / cw
            let ty = pcy / pw - ccy / cw
            for j in 0...M { sx[j] += tx; sy[j] += ty }
        }
    } else if isClosed {
        var wSum = 0.0, wx = 0.0, wy = 0.0
        for j in 1...M {
            let w = exp(-PIN_BETA * scov[j]) * (su[j] - su[j - 1])
            wSum += w
            wx += w * (spx[j] - sx[j])
            wy += w * (spy[j] - sy[j])
        }
        let tx = wSum > 0 ? wx / wSum : 0
        let ty = wSum > 0 ? wy / wSum : 0
        for j in 0...M { sx[j] += tx; sy[j] += ty }
    } else {
        let tx = spx[0] - sx[0], ty = spy[0] - sy[0]
        for j in 0...M { sx[j] += tx; sy[j] += ty }
    }

    // 流動モード: 面積保存
    var areaScale = 1.0
    if isFlow && isClosed {
        var aC = 0.0, aP = 0.0
        for j in 0..<M { aC += sx[j] * sy[j + 1] - sx[j + 1] * sy[j] }
        for idx in 0..<n {
            let A = raw[idx], B = raw[(idx + 1) % n]
            aP += A.x * B.y - B.x * A.y
        }
        if abs(aC) > 1e-9 {
            var pl = 0.0, cx0 = 0.0, cy0 = 0.0
            for j in 1...M {
                let ch = hypot(sx[j] - sx[j - 1], sy[j] - sy[j - 1])
                pl += ch
                cx0 += (ch * (sx[j] + sx[j - 1])) / 2
                cy0 += (ch * (sy[j] + sy[j - 1])) / 2
            }
            cx0 /= pl
            cy0 /= pl
            areaScale = clampD(aP / aC, 0.0625, 16).squareRoot()
            for j in 0...M {
                sx[j] = cx0 + (sx[j] - cx0) * areaScale
                sy[j] = cy0 + (sy[j] - cy0) * areaScale
            }
        }
    }

    // 出力: ベジェ列
    var tanAng = [Double](repeating: 0, count: M + 1)
    for j in 0...M {
        let vx = ssig[j] * cos(sth[j]) + corrX
        let vy = ssig[j] * sin(sth[j]) + corrY
        tanAng[j] = atan2(vy, vx)
    }
    var cmds: [KidoCommand] = [.move(x: sx[0], y: sy[0])]
    var poly: [[Double]] = [[sx[0], sy[0]]]
    if M >= 1 {
        for j in 1...M {
            let ax = sx[j - 1], ay = sy[j - 1], bx2 = sx[j], by2 = sy[j]
            let chord = hypot(bx2 - ax, by2 - ay)
            if chord < 1e-12 { continue }
            var dth = tanAng[j] - tanAng[j - 1]
            while dth > Double.pi { dth -= 2 * Double.pi }
            while dth < -Double.pi { dth += 2 * Double.pi }
            let adth = abs(dth)
            if scov[j] < 1e-12 && scov[j - 1] < 1e-12 {
                cmds.append(.line(x: bx2, y: by2))
            } else {
                let ratio = adth < 1e-6 ? 1.0 / 3.0 : (4.0 / 3.0) * tan(adth / 4) / (2 * sin(adth / 2))
                let hL = chord * ratio
                cmds.append(.cubic(
                    x1: ax + hL * cos(tanAng[j - 1]), y1: ay + hL * sin(tanAng[j - 1]),
                    x2: bx2 - hL * cos(tanAng[j]), y2: by2 - hL * sin(tanAng[j]),
                    x: bx2, y: by2))
            }
            poly.append([bx2, by2])
        }
    }
    if isClosed { cmds.append(.close) }

    // サンプルとコーナー情報
    var samples: [KidoSample] = []
    samples.reserveCapacity(M + 1)
    for j in 0...M {
        let kappa = ssig[j] > 1e-12 ? skap[j] / ssig[j] / areaScale : 0
        samples.append(KidoSample(u: su[j], x: sx[j], y: sy[j], tangent: tanAng[j], kappa: kappa))
    }
    var cornerOut: [KidoCorner] = []
    for c in activeCorners {
        // su は昇順なので、c.u の前後と外周の両端だけが最近傍の候補になる。
        var lo = 0, hi = M + 1
        while lo < hi {
            let mid = (lo + hi) >> 1
            if su[mid] < c.u { lo = mid + 1 } else { hi = mid }
        }
        var jA = 0
        var best = Double.infinity
        for j in Set([0, max(lo - 1, 0), min(lo, M), M]).sorted() {
            let d = abs(wrap(su[j] - c.u))
            if d < best { best = d; jA = j }
        }
        let kapA = abs(samples[jA].kappa)
        cornerOut.append(KidoCorner(index: c.idx, phi: c.sign * c.phi, radius: c.r, smoothing: c.s,
                                    f: c.f, Deff: c.Deff, rhoEff: kapA > 1e-12 ? 1 / kapA : Double.infinity,
                                    apex: (sx[jA], sy[jA])))
    }

    return KidoResult(commands: cmds, polyline: poly,
                      samples: samples, corners: cornerOut, closed: isClosed)
}

/// commands 配列を SVG パス文字列に変換する。
public func toSVGPath(_ commands: [KidoCommand], precision: Int = 6) -> String {
    func f(_ v: Double) -> String {
        var s = String(format: "%.\(precision)f", v)
        if s.contains(".") {
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
        }
        return s
    }
    var d = ""
    for c in commands {
        switch c {
        case .move(let x, let y): d += "M\(f(x)) \(f(y))"
        case .line(let x, let y): d += "L\(f(x)) \(f(y))"
        case .cubic(let x1, let y1, let x2, let y2, let x, let y):
            d += "C\(f(x1)) \(f(y1)) \(f(x2)) \(f(y2)) \(f(x)) \(f(y))"
        case .close: d += "Z"
        }
    }
    return d
}
