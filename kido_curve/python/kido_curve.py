"""軌道曲線 / Kido Curve v2.0.0
──────────────────────────────────────────────────────────────
曲率場の重ね合わせ (curvature-field superposition) による
コーナースムージング。

輪郭全体を、外周パラメータ u に沿った2つの場で定義する:
  κ(u) = Σᵢ bumpᵢ(u)   … 曲率の場(各角は符号付きの「山」を加算)
  σ(u) = 1 − Σᵢ dipᵢ(u) … 収縮の場(角を切る分だけ経路が縮む)
曲線はこの場の積分 p(u) = ∫ σ·(cosθ, sinθ) du, θ = ∫κ du として
一度に生成される。

角が孤立していれば古典的な角丸・クロソイド角丸と一致し、角同士が
接近すると山が重なって「足し合わさり」(凹凸は打ち消し合い)、
水が合流するように merged した滑らかな形が現れる。スムージングが
消えることはなく、接合点が辺に固着することもない。全域 G2 連続。

JS 版 (js/kido-curve.js) と同一アルゴリズム・同一出力。ゼロ依存。

MIT License — Kido Curve contributors
"""
from __future__ import annotations

import math
from bisect import bisect_right
from dataclasses import dataclass
from typing import Sequence

__all__ = ["kido_curve", "unit_bump", "smin", "to_svg_path", "KidoResult", "KidoCorner"]

_EPS = 1e-9            # 幾何学的ゼロ判定
_PASS_PHI = 1e-6       # これ未満の回転角は素通し
_MAX_PHI = math.pi - 1e-9  # カスプのクランプ
_MAX_T = 1e9           # 予算比の上限
_SIGMA_MIN = 0.002     # 収縮場の下限(針状の角は本来 σ が非常に小さい)
_Q_MAX = 0.998         # 収縮深さの上限
_PIN_BETA = 6.0        # ソフトピンの重み減衰


def _clamp(v: float, lo: float, hi: float) -> float:
    return lo if v < lo else hi if v > hi else v


def smin(a: float, b: float, k: float) -> float:
    """C1 連続の多項式スムーズ最小値。|a−b| ≥ k では厳密に min(a,b)。"""
    h = max(k - abs(a - b), 0.0) / k
    return min(a, b) - h * h * k * 0.25


def _profile_t(x: float, s_in: float, s_out: float) -> float:
    """台形プロファイル T(x), x ∈ [−1, 1]。ランプ幅は側別(流入/流出)。
    ∫T dx = 2 − (s_in + s_out)/2。ランプ幅 0 の側は矩形(分岐は到達不能)"""
    if x <= -1 or x >= 1:
        return 0.0
    if x < -1 + s_in:
        return (x + 1) / s_in
    if x > 1 - s_out:
        return (1 - x) / s_out
    return 1.0


def _theta_unit(x: float, s_in: float, s_out: float, h: float, phi: float) -> float:
    """θ_unit(x) = ∫₋₁ˣ h·T — 区分 2 次の閉形式(単位バンプの回転進行)"""
    if x <= -1:
        return 0.0
    if x >= 1:
        return phi
    if x < -1 + s_in:
        return h * (x + 1) * (x + 1) / (2 * s_in)
    if x <= 1 - s_out:
        return h * (x + 1 - s_in / 2)
    u = 1 - x
    return phi - h * u * u / (2 * s_out)


def _step_integral(d: float, th1: float, th2: float, b: float,
                   w_mid: float, w_slope: float) -> tuple[float, float]:
    """クロソイド対応の 2 次精度サブステップ積分。

    区間内で κ が線形(θ が 2 次)でも、方向補正 −b·d²/8 と横方向項 b·d³/24、
    重み勾配の交差項により誤差は O(d⁵) に落ちる。κ 一定なら厳密な円弧。
    """
    km = (th2 - th1) / d               # 平均曲率(θ の閉形式と厳密に整合)
    th_m = (th1 + th2) / 2 - b * d * d / 8  # 真の中点方向
    hf = (th2 - th1) / 2
    sinc = 1.0 if abs(hf) < 1e-8 else math.sin(hf) / hf
    cos_m, sin_m = math.cos(th_m), math.sin(th_m)
    arc = d * sinc
    lat = b * d * d * d / 24
    dx = w_mid * (arc * cos_m - lat * sin_m)
    dy = w_mid * (arc * sin_m + lat * cos_m)
    if w_slope != 0:
        a = d / 2
        xk = km * a
        if abs(xk) < 1e-4:
            crs = 2 * km * a * a * a / 3
        else:
            crs = (2 / (km * km)) * (math.sin(xk) - xk * math.cos(xk))
        dx += w_slope * (-crs * sin_m)
        dy += w_slope * (crs * cos_m)
    return dx, dy


@dataclass
class _Unit:
    h: float
    q: float
    apex_dist: float


def unit_bump(phi: float, s_in: float, s_out: float, n: int) -> _Unit:
    """単位バンプ較正(サポート半幅 = 1)。

    曲率の山 κ(x) = h·T(x) に対し、収縮の山 σ(x) = 1 − q·T(x) の深さ q を
    「孤立した角の出口が出射エッジ上に厳密に乗る」よう閉形式で解く
    (端点は q にアフィン)。同時にアペックス距離も得る。
    """
    h = phi / (2 - (s_in + s_out) / 2)  # ∫κ dx = phi
    p0x = p0y = 0.0    # ∫ e^{iθ} dx
    ptx = pty = 0.0    # ∫ T·e^{iθ} dx
    a0x = a0y = atx = aty = 0.0
    # 本積分と同一のブレークポイント分割・同一のサブステップ規則
    max_step = 1.6 / n
    xbps = sorted([-1.0, -1.0 + s_in, 0.0, 1.0 - s_out, 1.0])
    xbp: list[float] = []
    for x in xbps:
        if not xbp or x - xbp[-1] > 1e-12:
            xbp.append(x)
    x_prev, th_prev = -1.0, 0.0
    for bi in range(1, len(xbp)):
        xa, xb = xbp[bi - 1], xbp[bi]
        if xb - xa < 1e-12:
            continue
        th_b = _theta_unit(xb, s_in, s_out, h, phi)
        # ceil は「ちょうど整数」の比になり得るため微小イプシロンで決定論化
        m = int(_clamp(max(
            math.ceil(abs(th_b - _theta_unit(xa, s_in, s_out, h, phi)) / max_step - 1e-9),
            math.ceil((xb - xa) * n / 2 - 1e-9),
        ), 1, 64))
        for j in range(1, m + 1):
            x = xa + (xb - xa) * j / m
            th = th_b if j == m else _theta_unit(x, s_in, s_out, h, phi)
            dx = x - x_prev
            # 区間内部の 1/4・3/4 点から線形評価(境界の不連続を拾わない)
            t1q = _profile_t(x_prev + 0.25 * dx, s_in, s_out)
            t3q = _profile_t(x_prev + 0.75 * dx, s_in, s_out)
            b2 = h * (t3q - t1q) / (0.5 * dx)  # 曲率勾配
            c0x, c0y = _step_integral(dx, th_prev, th, b2, 1.0, 0.0)
            ctx, cty = _step_integral(dx, th_prev, th, b2,
                                      (t1q + t3q) / 2, (t3q - t1q) / (0.5 * dx))
            p0x += c0x
            p0y += c0y
            ptx += ctx
            pty += cty
            x_prev, th_prev = x, th
        if abs(xb) < 1e-12:
            a0x, a0y, atx, aty = p0x, p0y, ptx, pty
    # 出射エッジ(頂点=原点、方向 d)上に端点が乗る q を解く
    dxo, dyo = math.cos(phi), math.sin(phi)
    e0x, e0y = -1 + p0x, p0y  # entry = (−1, 0)
    num = dxo * e0y - dyo * e0x
    den = dxo * pty - dyo * ptx
    q = 0.0 if abs(den) < 1e-12 else num / den
    q = _clamp(q, 0.0, _Q_MAX)
    apx = -1 + a0x - q * atx
    apy = a0y - q * aty
    return _Unit(h, q, math.hypot(apx, apy))


@dataclass
class KidoCorner:
    index: int
    phi: float
    radius: float
    smoothing: float
    f: float
    d_eff: float
    rho_eff: float
    apex: tuple[float, float]
    samples: list[dict]


@dataclass
class KidoResult:
    svg_path: str
    commands: list[dict]
    polyline: list[tuple[float, float]]
    samples: list[dict]
    corners: list[KidoCorner]
    closed: bool


def _get_param(p, i: int, default: float) -> float:
    if isinstance(p, (int, float)) and not isinstance(p, bool):
        v = float(p)
    elif isinstance(p, (list, tuple)) and len(p) > 0:
        try:
            v = float(p[i % len(p)])
        except (TypeError, ValueError):
            return default
    else:
        return default
    return v if math.isfinite(v) else default


def kido_curve(
    points: Sequence,
    *,
    closed: bool = True,
    radius: float | Sequence[float] = 0.0,
    smoothing: float | Sequence[float] = 0.6,
    tension: float = 0.25,
    resolution: int = 10,
    mode: str = "contain",
) -> KidoResult:
    """軌道曲線を生成する。

    Args:
        points: 頂点列 [(x, y), ...]
        closed: 閉パスか(既定 True)
        radius: 見かけの角丸半径(頂点ごとの配列も可)
        smoothing: スムージング 0..1(既定 0.6、頂点ごとの配列も可)
        tension: 水的合流の帯域幅(既定 0.25)
        resolution: コーナーあたりの分割密度(既定 10、4..64)
        mode: "contain"(既定)= 元の多角形からはみ出さず各辺のどこかが元の
            辺に接する。"flow" = 表面張力優勢 — 半径を上げると閉図形は内接円
            へ、開パスは一本の滑らかな曲線へ漸近する(枠には収まらない)
    """
    is_flow = mode == "flow"
    # ── 入力サニタイズ ──
    raw: list[tuple[float, float, int]] = []
    if points is not None:
        for idx, p in enumerate(points):
            try:
                if isinstance(p, dict):
                    px, py = float(p["x"]), float(p["y"])
                else:
                    px, py = float(p[0]), float(p[1])
            except (TypeError, ValueError, KeyError, IndexError):
                continue
            if not (math.isfinite(px) and math.isfinite(py)):
                continue
            if raw and math.hypot(raw[-1][0] - px, raw[-1][1] - py) < _EPS:
                continue
            raw.append((px, py, idx))

    is_closed = bool(closed)
    if is_closed:
        while len(raw) > 1 and math.hypot(raw[0][0] - raw[-1][0], raw[0][1] - raw[-1][1]) < _EPS:
            raw.pop()
        if len(raw) < 3:
            is_closed = False
    n = len(raw)
    if n == 0:
        return KidoResult("", [], [], [], [], is_closed)
    if n == 1:
        cmd = [{"type": "M", "x": raw[0][0], "y": raw[0][1]}]
        return KidoResult(to_svg_path(cmd), cmd, [(raw[0][0], raw[0][1])], [], [], is_closed)

    try:
        k = _clamp(float(tension), 1e-4, 2.0)
        if not math.isfinite(k):
            k = 0.25
    except (TypeError, ValueError):
        k = 0.25
    try:
        nres = int(round(float(resolution)))
    except (TypeError, ValueError):
        nres = 10
    nres = int(_clamp(nres, 4, 64))
    if nres % 2:
        nres += 1

    # ── 外周パラメータ ──
    n_e = n if is_closed else n - 1
    e_len = [0.0] * n_e
    e_dir = [0.0] * n_e   # エッジの絶対方向角
    c_dir = [0.0] * n_e   # 累積方向角(連続 — θ の基準)
    v_u = [0.0] * (n + 1)
    for e in range(n_e):
        a, b = raw[e], raw[(e + 1) % n]
        e_len[e] = math.hypot(b[0] - a[0], b[1] - a[1])
        e_dir[e] = math.atan2(b[1] - a[1], b[0] - a[0])
        v_u[e + 1] = v_u[e] + e_len[e]
    big_u = v_u[n_e]
    if big_u < _EPS:
        return KidoResult("", [], [], [], [], is_closed)
    c_dir[0] = e_dir[0]
    for e in range(1, n_e):
        a, b, c2 = raw[(e - 1) % n], raw[e], raw[(e + 1) % n]
        ax, ay = b[0] - a[0], b[1] - a[1]
        bx, by = c2[0] - b[0], c2[1] - b[1]
        c_dir[e] = c_dir[e - 1] + math.atan2(ax * by - ay * bx, ax * bx + ay * by)

    # ── コーナー解析 ──
    corners: list[dict | None] = [None] * n
    i_lo = 0 if is_closed else 1
    i_hi = n - 1 if is_closed else n - 2
    for i in range(i_lo, i_hi + 1):
        p = raw[i]
        pp = raw[(i - 1) % n]
        pn = raw[(i + 1) % n]
        ax, ay = p[0] - pp[0], p[1] - pp[1]
        bx, by = pn[0] - p[0], pn[1] - p[1]
        la, lb = math.hypot(ax, ay), math.hypot(bx, by)
        if la < _EPS or lb < _EPS:
            continue
        cross = (ax * by - ay * bx) / (la * lb)
        dot = (ax * bx + ay * by) / (la * lb)
        phi = math.atan2(abs(cross), dot)
        if phi < _PASS_PHI:
            continue
        phi = min(phi, _MAX_PHI)
        r = max(0.0, _get_param(radius, p[2], 0.0))
        s = _clamp(_get_param(smoothing, p[2], 0.6), 0.0, 1.0)
        if r <= 0:
            continue
        unit = unit_bump(phi, s, s, nres)
        # 実現可能性融解: 針状の角(Φ→π)では高いスムージングが幾何学的に
        # 成立しない(必要な収縮 q > 1)。着地が壊れて大きくズレるため、
        # その角度で成立する最大のスムージングまで連続的に引き下げる
        if unit.q >= _Q_MAX - 1e-9 and s > 0:
            lo, hi = 0.0, s
            for _ in range(20):
                mid = (lo + hi) / 2
                if unit_bump(phi, mid, mid, nres).q >= _Q_MAX - 1e-9:
                    hi = mid
                else:
                    lo = mid
            s = lo
            unit = unit_bump(phi, s, s, nres)
        if not unit.apex_dist > 1e-300:
            continue
        sq = math.sin(phi / 4)
        c_apex = 2 * sq * sq / math.cos(phi / 2)
        # 流動モードでは D = r(一様な広がり)— 針状の角で正規化が爆発して
        # 巨大バンプが混線し、裏返り・角ばりを生むのを防ぐ
        d_sup = r if is_flow else r * c_apex / unit.apex_dist  # サポート半幅(u 空間)
        if not math.isfinite(d_sup) or d_sup <= 0:
            continue
        corners[i] = {
            "idx": p[2], "u": v_u[i],
            "sign": 1.0 if cross >= 0 else -1.0,
            "phi": phi, "s": s, "r": r,
            "s_in": s, "s_out": s,
            "h": unit.h, "q": unit.q,
            "g": 0.0,  # 第2収縮基底 T(1−T) の係数(大域アンカー解が決める)
            "o": 0.0,  # 第3収縮基底 T·x(奇関数)の係数(同上)
            "D": d_sup, "Deff": d_sup, "f": 1.0,
        }

    # ── 水的予算配分 ──
    def lt(t: float) -> float:
        return math.log(_clamp(t, 1e-12, _MAX_T))

    t_edge = [_MAX_T] * n_e

    def calc_t_edge() -> None:
        for e in range(n_e):
            c_a, c_b = corners[e], corners[(e + 1) % n]
            wall_a = (not is_closed) and e == 0
            wall_b = (not is_closed) and e == n_e - 1
            if is_flow and not wall_a and not wall_b:
                t_edge[e] = _MAX_T
                continue  # 流動モード: 壁以外は無制約
            # contain: バンプの支持幅同士は決して重ならない(需要 = 支持幅全体)。
            # 重なりは事前解の封じ込め・着地厳密性を壊す。飽和時の先端接触は
            # 大域アンカー解が収縮基底の調整で実現する(スムージングは不変)
            d_a = c_a["D"] if c_a else 0.0
            d_b = c_b["D"] if c_b else 0.0
            demand = d_a + d_b
            t_edge[e] = _MAX_T if demand < _EPS else min(e_len[e] / demand, _MAX_T)

    calc_t_edge()

    # ── 水的予算配分・第2パス:スケール係数 f と実効サポート ──
    active: list[dict] = []
    for i in range(i_lo, i_hi + 1):
        c = corners[i]
        if not c:
            continue
        e_in = (i - 1) % n_e if is_closed else i - 1
        e_out = i
        t_in = t_edge[e_in]
        t_out = t_edge[e_out]
        # 芯の予算(t)に加え、支持幅が隣の頂点を越えない制約(1.2·E/D)も課す。
        # 裾が隣の角の上まで届くと収縮場が二重に積み重なり、速度が潰れて
        # 曲率が集中(=尖って見える)するのを防ぐ — 表面張力の物理に一致。
        # 流動モードでは芯予算・支持幅制約を課さない(バンプは自由に成長)
        a = smin(lt(t_in), lt(t_out), k)
        v = a
        if not is_flow:
            b = smin(lt(1.2 * e_len[e_in] / c["D"]), lt(1.2 * e_len[e_out] / c["D"]), k)
            v = smin(a, b, k)
        c["f"] = _clamp(math.exp(smin(v, 0.0, k)), 0.0, 1.0)
        c["Deff"] = min(c["D"] * c["f"], 0.49 * big_u)
        if c["Deff"] > 1e-12:
            active.append(c)
        else:
            corners[i] = None

    # ── 場の評価 ──
    def wrap(du: float) -> float:
        if not is_closed:
            return du
        d = math.fmod(du, big_u)
        if d > big_u / 2:
            d -= big_u
        if d < -big_u / 2:
            d += big_u
        return d

    def field(u: float) -> tuple[float, float, float]:
        kap = deficit = cov = 0.0
        for c in active:
            x = wrap(u - c["u"]) / c["Deff"]
            # 境界には 1e-9 マージン: 境界ちょうどのサンプルが言語間の
            # 超越関数 1ulp 差で内外に分かれるのを防ぐ(決定論化)
            if x <= -1 + 1e-9 or x >= 1 - 1e-9:
                continue
            t = _profile_t(x, c["s_in"], c["s_out"])
            kap += c["sign"] * c["h"] * t / c["Deff"]
            deficit += c["q"] * t + c["g"] * t * (1 - t) + c["o"] * t * x
            cov += t
        # 流動モード: 深い重なりでは収縮を被覆で平均化(飽和)する。
        # 表面張力の極限で σ = 1 − q_local となり、n角形は内接円に収束する
        if is_flow and cov > 1:
            deficit /= cov
        return kap, deficit, cov

    def theta_at(u: float, e_idx: int, at_end: bool) -> float:
        # at_end: 区間の終端として(=左側のエッジで)評価するとき True。
        # 山の中心 u = 頂点ちょうど(du=0)では、参照エッジと「通過済み」判定を
        # 一致させないと θ が ±Φ/2 逆側に跳ぶ
        th = c_dir[e_idx]
        for c in active:
            du = wrap(u - c["u"])
            x = du / c["Deff"]
            if x <= -1 + 1e-9 or x >= 1 - 1e-9:
                continue
            prog = _theta_unit(x, c["s_in"], c["s_out"], c["h"], c["phi"])
            passed = du > 0 or (du == 0 and not at_end)
            th += c["sign"] * (prog - (c["phi"] if passed else 0.0))
        return th

    def sigma_of(deficit: float) -> float:
        # 流動モードは深い重なりが常態なので床を高くして曲率の暴発を防ぐ
        if is_flow:
            return 1 - smin(deficit, 1 - 0.15, 0.2)
        return 1 - smin(deficit, 1 - _SIGMA_MIN, 0.02)

    # ── ブレークポイント収集 ──
    bps: list[float] = [v_u[i] for i in range(n)]
    if not is_closed:
        bps.append(big_u)
    for c in active:
        r_in = c["s_in"] * c["Deff"]
        r_out = c["s_out"] * c["Deff"]
        for off in (-c["Deff"], -(c["Deff"] - r_in), c["Deff"] - r_out, c["Deff"]):
            bps.append(c["u"] + off)
    if is_closed:
        # 範囲内の値は mod を通さない(FP 誤差が頂点位置をずらすのを防ぐ)
        bps = [u if 0 <= u < big_u else math.fmod(math.fmod(u, big_u) + big_u, big_u) for u in bps]
    else:
        bps = [_clamp(u, 0.0, big_u) for u in bps]
    bps.sort()
    bp: list[float] = []
    for u in bps:
        if not bp or u - bp[-1] > 1e-9:
            bp.append(u)
    # ブレークポイントを頂点位置へ厳密スナップ
    vi = 0
    for j in range(len(bp)):
        while vi < n and v_u[vi] < bp[j] - 1e-9:
            vi += 1
        if vi < n and abs(v_u[vi] - bp[j]) <= 1e-9:
            bp[j] = v_u[vi]
    if is_closed:
        bp.append(big_u)
    elif bp[-1] < big_u - 1e-9:
        bp.append(big_u)

    # ── 大域積分 ──
    su: list[float] = []
    sx: list[float] = []
    sy: list[float] = []
    sth: list[float] = []
    ssig: list[float] = []
    skap: list[float] = []
    scov: list[float] = []
    spx: list[float] = []
    spy: list[float] = []

    def edge_index_of(u: float) -> int:
        return int(_clamp(bisect_right(v_u, u + 1e-12, 0, n_e) - 1, 0, n_e - 1))

    def poly_at(u: float) -> tuple[float, float]:
        e = edge_index_of(u)
        t = u - v_u[e]
        a = raw[e]
        return a[0] + math.cos(e_dir[e]) * t, a[1] + math.sin(e_dir[e]) * t

    def u_guard(u: float) -> float:
        return min(u, big_u - 1e-9)

    max_step = 1.6 / nres
    # contain: 位置は係数に対して厳密にアフィン
    #   p(u) = base(u) − Σᵢ [qᵢ·Bᵢ(u) + gᵢ·BRᵢ(u) + oᵢ·BOᵢ(u)]
    # 基底を分離して積算し、後段で「曲線が全エッジに接する」条件から解く。
    # flow は σ を直接積分する
    m_act = len(active)
    base_x: list[float] = [0.0]
    base_y: list[float] = [0.0]
    bas_x = [[0.0] for _ in range(m_act)] if not is_flow else []
    bas_y = [[0.0] for _ in range(m_act)] if not is_flow else []
    bas_rx = [[0.0] for _ in range(m_act)] if not is_flow else []
    bas_ry = [[0.0] for _ in range(m_act)] if not is_flow else []
    bas_ox = [[0.0] for _ in range(m_act)] if not is_flow else []
    bas_oy = [[0.0] for _ in range(m_act)] if not is_flow else []
    c_acc = [[0.0] * 6 for _ in range(m_act)]  # [Tx, Ty, Rx, Ry, Ox, Oy]

    def prof_of(uu: float, c: dict) -> tuple[float, float]:
        x = wrap(uu - c["u"]) / c["Deff"]
        if x <= -1 + 1e-9 or x >= 1 - 1e-9:
            return 0.0, 0.0
        return _profile_t(x, c["s_in"], c["s_out"]), x

    px = py = 0.0
    th0 = theta_at(0.0, edge_index_of(0.0), False)
    f0 = field(0.0)
    p0 = poly_at(0.0)
    su.append(0.0)
    sx.append(0.0)
    sy.append(0.0)
    sth.append(th0)
    ssig.append(sigma_of(f0[1]))
    skap.append(f0[0])
    scov.append(f0[2])
    spx.append(p0[0])
    spy.append(p0[1])
    for b in range(1, len(bp)):
        ua, ub = bp[b - 1], bp[b]
        if ub - ua < 1e-12:
            continue
        # θ は「この区間が乗るエッジ」で評価する(区間は頂点を跨がない)。
        # バンプの無い鋭角頂点では θ が頂点で不連続に跳ぶのが正しく、
        # 前区間の値を持ち越すと角の回転が直線区間に塗り広げられてしまう
        e_int = edge_index_of(u_guard(ua + (ub - ua) / 2))
        th_a = theta_at(u_guard(ua), e_int, False)  # 区間の始端(右側)として評価
        th_b = theta_at(u_guard(ub), e_int, True)   # 区間の終端(左側)として評価
        du_max = math.inf
        covers = 0
        u_mid0 = (ua + ub) / 2
        for c in active:
            # 相対マージン: 隣接バンプ中間の直線区間は構成上ちょうど等号に
            # なるため、FP の 1ulp 差でフリップしないよう僅かに厳しく判定
            if abs(wrap(u_mid0 - c["u"])) <= c["Deff"] + (ub - ua) / 2 - 1e-6 * c["Deff"]:
                du_max = min(du_max, 2 * c["Deff"] / nres)
                covers += 1
        if covers >= 2:
            du_max /= 3
        m = int(_clamp(max(
            math.ceil(abs(th_b - th_a) / max_step - 1e-9),
            math.ceil((ub - ua) / du_max - 1e-9) if du_max < math.inf else 1,
        ), 1, 64))
        th_prev = th_a
        for j in range(1, m + 1):
            u1 = su[-1]
            u2 = ua + (ub - ua) * j / m
            du = u2 - u1
            g2 = u_guard(u2)
            th1 = th_prev
            th2 = th_b if j == m else theta_at(g2, e_int, True)
            f2 = field(g2)
            g1q = u_guard(u1 + 0.25 * du)
            g3q = u_guard(u1 + 0.75 * du)
            f1q = field(g1q)
            f3q = field(g3q)
            b2 = (f3q[0] - f1q[0]) / (0.5 * du)
            if is_flow:
                sig1q, sig3q = sigma_of(f1q[1]), sigma_of(f3q[1])
                dxp, dyp = _step_integral(du, th1, th2, b2,
                                          (sig1q + sig3q) / 2, (sig3q - sig1q) / (0.5 * du))
                px += dxp
                py += dyp
            else:
                b0x, b0y = _step_integral(du, th1, th2, b2, 1.0, 0.0)
                px += b0x
                py += b0y
                for ci in range(m_act):
                    c = active[ci]
                    t1, x1 = prof_of(g1q, c)
                    t3, x3 = prof_of(g3q, c)
                    if t1 != 0 or t3 != 0:
                        acc = c_acc[ci]
                        bix, biy = _step_integral(du, th1, th2, b2,
                                                  (t1 + t3) / 2, (t3 - t1) / (0.5 * du))
                        acc[0] += bix
                        acc[1] += biy
                        r1, r3 = t1 * (1 - t1), t3 * (1 - t3)
                        rix, riy = _step_integral(du, th1, th2, b2,
                                                  (r1 + r3) / 2, (r3 - r1) / (0.5 * du))
                        acc[2] += rix
                        acc[3] += riy
                        o1, o3 = t1 * x1, t3 * x3
                        oix, oiy = _step_integral(du, th1, th2, b2,
                                                  (o1 + o3) / 2, (o3 - o1) / (0.5 * du))
                        acc[4] += oix
                        acc[5] += oiy
            p2 = poly_at(g2)
            su.append(u2)
            sx.append(px)
            sy.append(py)
            sth.append(th2)
            ssig.append(sigma_of(f2[1]))
            skap.append(f2[0])
            scov.append(f2[2])
            spx.append(p2[0])
            spy.append(p2[1])
            if not is_flow:
                base_x.append(px)
                base_y.append(py)
                for ci in range(m_act):
                    acc = c_acc[ci]
                    bas_x[ci].append(acc[0])
                    bas_y[ci].append(acc[1])
                    bas_rx[ci].append(acc[2])
                    bas_ry[ci].append(acc[3])
                    bas_ox[ci].append(acc[4])
                    bas_oy[ci].append(acc[5])
            th_prev = th2
    m_last = len(su) - 1

    # ── 大域アンカー解(contain)──
    # 各エッジの「被覆が最小のサンプル」がそのエッジの直線上に乗るよう、
    # 収縮基底の係数を正則化付き最小二乗で解く。孤立した角では従来の較正と
    # 同じ解になり、融合したキャップでは先端がエッジに接する係数が選ばれる
    if not is_flow and m_act > 0:
        a_j = 0
        for j in range(1, m_last + 1):
            if scov[j] < scov[a_j] - 1e-12:
                a_j = j
        best_j = [-1] * n_e
        for j in range(m_last + 1):
            e = edge_index_of(u_guard(max(su[j], 1e-12)))
            mid = (v_u[e] + v_u[e + 1]) / 2
            bj = best_j[e]
            if (bj < 0 or scov[j] < scov[bj] - 1e-12 or
                    (abs(scov[j] - scov[bj]) <= 1e-12 and
                     abs(su[j] - mid) < abs(su[bj] - mid))):
                best_j[e] = j
        n_unk = 3 * m_act
        ata = [[0.0] * n_unk for _ in range(n_unk)]
        atr = [0.0] * n_unk
        coeff = [0.0] * n_unk

        def add_row(rhs: float) -> None:
            mx = max(abs(v) for v in coeff)
            if mx < 1e-12:
                return
            r2 = rhs / mx
            for ci in range(n_unk):
                coeff[ci] /= mx
            for ci in range(n_unk):
                if coeff[ci] == 0:
                    continue
                atr[ci] += coeff[ci] * r2
                row = ata[ci]
                for cj in range(n_unk):
                    if coeff[cj] != 0:
                        row[cj] += coeff[ci] * coeff[cj]

        for e in range(n_e):
            je = best_j[e]
            if je < 0 or e_len[e] < _EPS:
                continue
            dxe, dye = math.cos(e_dir[e]), math.sin(e_dir[e])
            for ci in range(m_act):
                coeff[ci] = dxe * (bas_y[ci][je] - bas_y[ci][a_j]) - dye * (bas_x[ci][je] - bas_x[ci][a_j])
                coeff[m_act + ci] = dxe * (bas_ry[ci][je] - bas_ry[ci][a_j]) - dye * (bas_rx[ci][je] - bas_rx[ci][a_j])
                coeff[2 * m_act + ci] = dxe * (bas_oy[ci][je] - bas_oy[ci][a_j]) - dye * (bas_ox[ci][je] - bas_ox[ci][a_j])
            rx = (spx[a_j] - raw[e][0]) + (base_x[je] - base_x[a_j])
            ry = (spy[a_j] - raw[e][1]) + (base_y[je] - base_y[a_j])
            add_row(dxe * ry - dye * rx)
        if is_closed:
            for comp in (0, 1):
                for ci in range(m_act):
                    coeff[ci] = bas_x[ci][m_last] if comp == 0 else bas_y[ci][m_last]
                    coeff[m_act + ci] = bas_rx[ci][m_last] if comp == 0 else bas_ry[ci][m_last]
                    coeff[2 * m_act + ci] = bas_ox[ci][m_last] if comp == 0 else bas_oy[ci][m_last]
                add_row(base_x[m_last] if comp == 0 else base_y[m_last])
        lam_q, lam_g = 1e-4, 1e-3
        w_sol = [0.0] * n_unk
        for ci in range(m_act):
            ata[ci][ci] += lam_q
            atr[ci] += lam_q * active[ci]["q"]
            w_sol[ci] = active[ci]["q"]
            ata[m_act + ci][m_act + ci] += lam_g
            ata[2 * m_act + ci][2 * m_act + ci] += lam_g
        # ガウス消去(部分ピボット)
        a2 = [row[:] for row in ata]
        b2v = atr[:]
        ok_solve = True
        for col in range(n_unk):
            piv = col
            for r3 in range(col + 1, n_unk):
                if abs(a2[r3][col]) > abs(a2[piv][col]):
                    piv = r3
            if abs(a2[piv][col]) < 1e-14:
                ok_solve = False
                break
            if piv != col:
                a2[piv], a2[col] = a2[col], a2[piv]
                b2v[piv], b2v[col] = b2v[col], b2v[piv]
            for r3 in range(col + 1, n_unk):
                fmul = a2[r3][col] / a2[col][col]
                if fmul == 0:
                    continue
                for c3 in range(col, n_unk):
                    a2[r3][c3] -= fmul * a2[col][c3]
                b2v[r3] -= fmul * b2v[col]
        if ok_solve:
            for r3 in range(n_unk - 1, -1, -1):
                acc2 = b2v[r3]
                for c3 in range(r3 + 1, n_unk):
                    acc2 -= a2[r3][c3] * w_sol[c3]
                w_sol[r3] = acc2 / a2[r3][r3]
        # トラストリージョン: min σ ≥ 0.02 と封じ込め非悪化を満たす最大 α
        q_prior = [c["q"] for c in active]

        def apply_w(alpha: float) -> None:
            for ci in range(m_act):
                c = active[ci]
                qv = w_sol[ci] if math.isfinite(w_sol[ci]) else q_prior[ci]
                gv = w_sol[m_act + ci] if math.isfinite(w_sol[m_act + ci]) else 0.0
                ov = w_sol[2 * m_act + ci] if math.isfinite(w_sol[2 * m_act + ci]) else 0.0
                c["q"] = _clamp(q_prior[ci] + alpha * (qv - q_prior[ci]), 0.0, _Q_MAX)
                c["g"] = _clamp(alpha * gv, -2.0, 2.0)
                c["o"] = _clamp(alpha * ov, -2.0, 2.0)

        def pos_at(j: int, anchor: tuple[float, float]) -> tuple[float, float]:
            xx, yy = base_x[j], base_y[j]
            for ci in range(m_act):
                c = active[ci]
                xx -= c["q"] * bas_x[ci][j] + c["g"] * bas_rx[ci][j] + c["o"] * bas_ox[ci][j]
                yy -= c["q"] * bas_y[ci][j] + c["g"] * bas_ry[ci][j] + c["o"] * bas_oy[ci][j]
            return xx - anchor[0] + spx[a_j], yy - anchor[1] + spy[a_j]

        def raw_anchor() -> tuple[float, float]:
            xx, yy = base_x[a_j], base_y[a_j]
            for ci in range(m_act):
                c = active[ci]
                xx -= c["q"] * bas_x[ci][a_j] + c["g"] * bas_rx[ci][a_j] + c["o"] * bas_ox[ci][a_j]
                yy -= c["q"] * bas_y[ci][a_j] + c["g"] * bas_ry[ci][a_j] + c["o"] * bas_oy[ci][a_j]
            return xx, yy

        def max_outward() -> float:
            anchor = raw_anchor()
            worst = -math.inf
            for j in range(m_last + 1):
                ax2, ay2 = pos_at(j, anchor)
                inside = False
                min_d = math.inf
                j2 = n - 1
                for i2 in range(n):
                    xi, yi = raw[i2][0], raw[i2][1]
                    xj, yj = raw[j2][0], raw[j2][1]
                    if (yi > ay2) != (yj > ay2) and \
                            ax2 < (xj - xi) * (ay2 - yi) / (yj - yi) + xi:
                        inside = not inside
                    ddx, ddy = xj - xi, yj - yi
                    l2 = ddx * ddx + ddy * ddy
                    tt = _clamp(((ax2 - xi) * ddx + (ay2 - yi) * ddy) / l2 if l2 > 0 else 0.0, 0.0, 1.0)
                    min_d = min(min_d, math.hypot(ax2 - (xi + tt * ddx), ay2 - (yi + tt * ddy)))
                    j2 = i2
                d = -min_d if inside else min_d
                if d > worst:
                    worst = d
            return worst

        def min_sigma() -> float:
            mn = math.inf
            for j in range(m_last + 1):
                if scov[j] < 1e-12:
                    continue
                f = field(0.0 if j == 0 else u_guard(su[j]))
                mn = min(mn, 1 - f[1])
            return mn

        tol_out = max(0.05, 1e-4 * big_u)
        apply_w(0.0)
        out_prior = max_outward()

        def feasible() -> bool:
            return min_sigma() >= 0.02 and max_outward() <= max(out_prior, 0.0) + tol_out

        apply_w(1.0)
        if not feasible():
            lo2, hi2 = 0.0, 1.0
            for _ in range(12):
                mid2 = (lo2 + hi2) / 2
                apply_w(mid2)
                if feasible():
                    lo2 = mid2
                else:
                    hi2 = mid2
            apply_w(lo2)
        # 位置と σ を解いた係数で確定
        anchor_fin = raw_anchor()
        for j in range(m_last + 1):
            xx, yy = base_x[j], base_y[j]
            for ci in range(m_act):
                c = active[ci]
                xx -= c["q"] * bas_x[ci][j] + c["g"] * bas_rx[ci][j] + c["o"] * bas_ox[ci][j]
                yy -= c["q"] * bas_y[ci][j] + c["g"] * bas_ry[ci][j] + c["o"] * bas_oy[ci][j]
            sx[j] = xx
            sy[j] = yy
            f = field(0.0 if j == 0 else u_guard(su[j]))
            ssig[j] = max(1e-6, 1 - f[1])
        _ = anchor_fin
    elif not is_flow:
        for j in range(m_last + 1):
            sx[j] = base_x[j]
            sy[j] = base_y[j]

    # ── 閉合補正とソフトピン ──
    if is_closed:
        corr_x = -(sx[m_last] - sx[0]) / big_u
        corr_y = -(sy[m_last] - sy[0]) / big_u
    else:
        # 開パス: 始点ピン(spx[0] − sx[0])適用後の座標系で終点残差を測る
        # (ピン前の生座標で測ると始点座標分だけ全体がズレる)
        corr_x = (spx[m_last] - (sx[m_last] + (spx[0] - sx[0]))) / big_u
        corr_y = (spy[m_last] - (sy[m_last] + (spy[0] - sy[0]))) / big_u
    for j in range(m_last + 1):
        sx[j] += corr_x * su[j]
        sy[j] += corr_y * su[j]
    if is_closed:
        w_sum = wx = wy = 0.0
        for j in range(1, m_last + 1):
            w = math.exp(-_PIN_BETA * scov[j]) * (su[j] - su[j - 1])
            w_sum += w
            wx += w * (spx[j] - sx[j])
            wy += w * (spy[j] - sy[j])
        tx = wx / w_sum if w_sum > 0 else 0.0
        ty = wy / w_sum if w_sum > 0 else 0.0
    else:
        tx = spx[0] - sx[0]
        ty = spy[0] - sy[0]
    for j in range(m_last + 1):
        sx[j] += tx
        sy[j] += ty

    # ── 流動モード: 面積保存(水の非圧縮性)──
    # 外周の縮みで面積が痩せないよう、生成曲線を面積中心まわりに一様スケール
    # して元の多角形と同じ面積に合わせる。スケールは線形写像なので
    # 接線・閉合・G2 はすべて保たれる
    area_scale = 1.0
    if is_flow and is_closed:
        a_c = gx = gy = a_p = 0.0
        for j in range(m_last):
            cr = sx[j] * sy[j + 1] - sx[j + 1] * sy[j]
            a_c += cr
            gx += (sx[j] + sx[j + 1]) * cr
            gy += (sy[j] + sy[j + 1]) * cr
        for i in range(n):
            a, b2 = raw[i], raw[(i + 1) % n]
            a_p += a[0] * b2[1] - b2[0] * a[1]
        if abs(a_c) > 1e-9:
            cx0 = gx / (3 * a_c)
            cy0 = gy / (3 * a_c)
            area_scale = math.sqrt(_clamp(a_p / a_c, 0.0625, 16.0))  # 安全網 [0.25, 4]
            for j in range(m_last + 1):
                sx[j] = cx0 + (sx[j] - cx0) * area_scale
                sy[j] = cy0 + (sy[j] - cy0) * area_scale

    # ── 出力: ベジェ列(補正後の実接線を使用 → G1 厳密)──
    tan_ang = [0.0] * (m_last + 1)
    for j in range(m_last + 1):
        vx = ssig[j] * math.cos(sth[j]) + corr_x
        vy = ssig[j] * math.sin(sth[j]) + corr_y
        tan_ang[j] = math.atan2(vy, vx)
    cmds: list[dict] = [{"type": "M", "x": sx[0], "y": sy[0]}]
    poly: list[tuple[float, float]] = [(sx[0], sy[0])]
    for j in range(1, m_last + 1):
        ax, ay, bx2, by2 = sx[j - 1], sy[j - 1], sx[j], sy[j]
        chord = math.hypot(bx2 - ax, by2 - ay)
        if chord < 1e-12:
            continue
        dth = tan_ang[j] - tan_ang[j - 1]
        while dth > math.pi:
            dth -= 2 * math.pi
        while dth < -math.pi:
            dth += 2 * math.pi
        adth = abs(dth)
        # 場が無い区間は厳密に直線(鋭角頂点では接線が跳ぶが、それは
        # L-L の角として正しい — ベジェで補間してはいけない)
        if scov[j] < 1e-12 and scov[j - 1] < 1e-12:
            cmds.append({"type": "L", "x": bx2, "y": by2})
        else:
            ratio = 1 / 3 if adth < 1e-6 else (4 / 3) * math.tan(adth / 4) / (2 * math.sin(adth / 2))
            hl = chord * ratio
            cmds.append({
                "type": "C",
                "x1": ax + hl * math.cos(tan_ang[j - 1]), "y1": ay + hl * math.sin(tan_ang[j - 1]),
                "x2": bx2 - hl * math.cos(tan_ang[j]), "y2": by2 - hl * math.sin(tan_ang[j]),
                "x": bx2, "y": by2,
            })
        poly.append((bx2, by2))
    if is_closed:
        cmds.append({"type": "Z"})

    # ── サンプルとコーナー情報 ──
    samples = [
        {
            "u": su[j], "x": sx[j], "y": sy[j],
            "tangent": tan_ang[j],
            "kappa": skap[j] / ssig[j] / area_scale if ssig[j] > 1e-12 else 0.0,
        }
        for j in range(m_last + 1)
    ]
    corner_out: list[KidoCorner] = []
    for c in active:
        j_a, best = 0, math.inf
        for j in range(m_last + 1):
            d = abs(wrap(su[j] - c["u"]))
            if d < best:
                best, j_a = d, j
        kap_a = abs(samples[j_a]["kappa"])
        corner_out.append(KidoCorner(
            index=c["idx"], phi=c["sign"] * c["phi"], radius=c["r"], smoothing=c["s"],
            f=c["f"], d_eff=c["Deff"],
            rho_eff=(1 / kap_a) if kap_a > 1e-12 else math.inf,
            apex=(sx[j_a], sy[j_a]),
            samples=[sm for sm in samples if abs(wrap(sm["u"] - c["u"])) <= c["Deff"] + 1e-9],
        ))

    return KidoResult(to_svg_path(cmds), cmds, poly, samples, corner_out, is_closed)


def to_svg_path(commands: list[dict], precision: int = 6) -> str:
    """commands 配列を SVG パス文字列に変換する。"""
    def f(v: float) -> str:
        s = f"{v:.{precision}f}"
        return s.rstrip("0").rstrip(".") if "." in s else s

    parts: list[str] = []
    for c in commands:
        t = c["type"]
        if t == "M":
            parts.append(f'M{f(c["x"])} {f(c["y"])}')
        elif t == "L":
            parts.append(f'L{f(c["x"])} {f(c["y"])}')
        elif t == "C":
            parts.append(
                f'C{f(c["x1"])} {f(c["y1"])} {f(c["x2"])} {f(c["y2"])} {f(c["x"])} {f(c["y"])}'
            )
        elif t == "Z":
            parts.append("Z")
    return "".join(parts)
