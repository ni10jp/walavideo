/*!
 * 軌道曲線 / Kido Curve v2.0.0
 * ──────────────────────────────────────────────────────────────
 * 曲率場の重ね合わせ (curvature-field superposition) による
 * コーナースムージング。
 *
 * 輪郭全体を、外周パラメータ u に沿った2つの場で定義する:
 *   κ(u) = Σᵢ bumpᵢ(u)   … 曲率の場(各角は符号付きの「山」を加算)
 *   σ(u) = 1 − Σᵢ dipᵢ(u) … 収縮の場(角を切る分だけ経路が縮む)
 * 曲線はこの場の積分 p(u) = ∫ σ·(cosθ, sinθ) du, θ = ∫κ du として
 * 一度に生成される。
 *
 * 角が孤立していれば古典的な角丸・クロソイド角丸と一致し、角同士が
 * 接近すると山が重なって「足し合わさり」(凹凸は打ち消し合い)、
 * 水が合流するように merged した滑らかな形が現れる。スムージングが
 * 消えることはなく、接合点が辺に固着することもない。全域 G2 連続。
 *
 * Each corner adds a signed curvature bump to a field along the
 * perimeter; the outline is the integral of the summed field. Crowded
 * corners superpose (opposite signs cancel), so shapes merge like
 * water instead of popping. G2 everywhere. Never breaks.
 *
 * MIT License — Kido Curve contributors
 */

const EPS = 1e-9;               // 幾何学的ゼロ判定
const PASS_PHI = 1e-6;          // これ未満の回転角は素通し
const MAX_PHI = Math.PI - 1e-9; // カスプのクランプ
const MAX_T = 1e9;              // 予算比の上限
const SIGMA_MIN = 0.002;        // 収縮場の下限(速度が 0 に潰れない)。
                                // 鋭利な角(針状)は本来 σ が非常に小さいのが
                                // 正しく、床が高いと着地が壊れて大きくはみ出す
const Q_MAX = 0.998;            // 収縮深さの上限(1 − σ 下限側の整合)
const PIN_BETA = 6;             // ソフトピンの重み減衰

const clamp = (v, lo, hi) => (v < lo ? lo : v > hi ? hi : v);

/**
 * C1 連続の多項式スムーズ最小値。|a−b| ≥ k では厳密に min(a,b)。
 */
function smin(a, b, k) {
  const h = Math.max(k - Math.abs(a - b), 0) / k;
  return Math.min(a, b) - h * h * k * 0.25;
}

/**
 * 台形プロファイル T(x), x ∈ [−1, 1]。ランプ幅は側別(流入 sIn・流出 sOut)。
 * ∫T dx = 2 − (sIn + sOut)/2。ランプ幅 0 の側は矩形(その分岐は到達不能)
 */
function profileT(x, sIn, sOut) {
  if (x <= -1 || x >= 1) return 0;
  if (x < -1 + sIn) return (x + 1) / sIn;
  if (x > 1 - sOut) return (1 - x) / sOut;
  return 1;
}

/**
 * クロソイド対応の 2 次精度サブステップ積分。
 * 区間内で κ が線形(θ が 2 次)でも、方向補正 −b·d²/8 と横方向項 b·d³/24、
 * 重み勾配の交差項により誤差は O(d⁵) に落ちる。κ 一定なら厳密な円弧。
 * @returns {[number, number]} 位置増分
 */
function stepIntegral(d, th1, th2, b, wMid, wSlope) {
  const km = (th2 - th1) / d;        // 平均曲率(θ の閉形式と厳密に整合)
  const thM = (th1 + th2) / 2 - (b * d * d) / 8; // 真の中点方向
  const hf = (th2 - th1) / 2;
  const sinc = Math.abs(hf) < 1e-8 ? 1 : Math.sin(hf) / hf;
  const cosM = Math.cos(thM), sinM = Math.sin(thM);
  // 基本項(平均曲率の弧)+ クロソイド横方向項
  const arc = d * sinc;
  const lat = (b * d * d * d) / 24;
  let dx = wMid * (arc * cosM - lat * sinM);
  let dy = wMid * (arc * sinM + lat * cosM);
  // 重み(σ or T)の線形変化との交差項: w'·∫τ·e^{iκτ}dτ
  if (wSlope !== 0) {
    const a = d / 2;
    const xk = km * a;
    const crs = Math.abs(xk) < 1e-4
      ? (2 * km * a * a * a) / 3
      : (2 / (km * km)) * (Math.sin(xk) - xk * Math.cos(xk));
    dx += wSlope * (-crs * sinM);
    dy += wSlope * (crs * cosM);
  }
  return [dx, dy];
}

/** θ_unit(x) = ∫₋₁ˣ h·T — 区分 2 次の閉形式(単位バンプの回転進行) */
function thetaUnit(x, sIn, sOut, h, phi) {
  if (x <= -1) return 0;
  if (x >= 1) return phi;
  if (x < -1 + sIn) return (h * (x + 1) * (x + 1)) / (2 * sIn);
  if (x <= 1 - sOut) return h * (x + 1 - sIn / 2);
  const u = 1 - x;
  return phi - (h * u * u) / (2 * sOut);
}

/**
 * 単位バンプ較正(サポート半幅 = 1)。
 * 曲率の山 κ(x) = h·T(x) に対し、収縮の山 σ(x) = 1 − q·T(x) の深さ q を
 * 「孤立した角の出口が出射エッジ上に厳密に乗る」よう閉形式で解く。
 * 端点は q に対してアフィンなので、∫e^{iθ} と ∫T·e^{iθ} の2つの積分から
 * q = cross(d, entry+P₀) / cross(d, P_T) で一意に決まる。
 * 同時にアペックス距離(頂点→曲線頂点)も得る。
 *
 * @param {number} phi  総回転角 (0, π)
 * @param {number} sIn  流入側スムージング [0, 1]
 * @param {number} sOut 流出側スムージング [0, 1]
 * @param {number} N    分割数(偶数)
 * @returns {{h:number, q:number, apexDist:number}}
 */
function unitBump(phi, sIn, sOut, N) {
  const h = phi / (2 - (sIn + sOut) / 2); // ∫κ dx = phi
  let p0x = 0, p0y = 0;    // ∫ e^{iθ} dx
  let pTx = 0, pTy = 0;    // ∫ T·e^{iθ} dx
  let a0x = 0, a0y = 0, aTx = 0, aTy = 0; // x=0 までの部分積分
  // 本積分と同一のブレークポイント分割・同一のサブステップ規則を使うことで、
  // 孤立コーナーの世界積分が較正と機械精度で一致する(着地誤差ゼロ)
  const maxStep = 1.6 / N;
  const xbps = [-1, -1 + sIn, 0, 1 - sOut, 1].sort((a, b) => a - b);
  const xbp = [];
  for (const x of xbps) {
    if (!xbp.length || x - xbp[xbp.length - 1] > 1e-12) xbp.push(x);
  }
  let xPrev = -1, thPrev = 0;
  for (let b = 1; b < xbp.length; b++) {
    const xa = xbp[b - 1], xb = xbp[b];
    if (xb - xa < 1e-12) continue;
    const thB = thetaUnit(xb, sIn, sOut, h, phi);
    // ceil は「ちょうど整数」の比になり得るため微小イプシロンで決定論化
    const m = clamp(Math.max(
      Math.ceil(Math.abs(thB - thetaUnit(xa, sIn, sOut, h, phi)) / maxStep - 1e-9),
      Math.ceil(((xb - xa) * N) / 2 - 1e-9),
    ), 1, 64);
    for (let j = 1; j <= m; j++) {
      const x = xa + ((xb - xa) * j) / m;
      const th = j === m ? thB : thetaUnit(x, sIn, sOut, h, phi);
      const dx = x - xPrev;
      // 区間内部の 1/4・3/4 点から線形評価(境界の不連続を拾わない)
      const t1q = profileT(xPrev + 0.25 * dx, sIn, sOut);
      const t3q = profileT(xPrev + 0.75 * dx, sIn, sOut);
      const b2 = (h * (t3q - t1q)) / (0.5 * dx); // 曲率勾配
      const [c0x, c0y] = stepIntegral(dx, thPrev, th, b2, 1, 0);
      const [cTx, cTy] = stepIntegral(dx, thPrev, th, b2,
        (t1q + t3q) / 2, (t3q - t1q) / (0.5 * dx));
      p0x += c0x; p0y += c0y;
      pTx += cTx; pTy += cTy;
      xPrev = x; thPrev = th;
    }
    if (Math.abs(xb) < 1e-12) { a0x = p0x; a0y = p0y; aTx = pTx; aTy = pTy; }
  }
  // 出射エッジ(頂点=原点、方向 d)上に端点が乗る q を解く
  const dxo = Math.cos(phi), dyo = Math.sin(phi);
  const e0x = -1 + p0x, e0y = p0y; // entry = (−1, 0)
  const num = dxo * e0y - dyo * e0x;   // cross(d, entry + P0)
  const den = dxo * pTy - dyo * pTx;   // cross(d, P_T)
  let q = Math.abs(den) < 1e-12 ? 0 : num / den;
  q = clamp(q, 0, Q_MAX);
  const apx = -1 + a0x - q * aTx;
  const apy = a0y - q * aTy;
  return { h, q, apexDist: Math.hypot(apx, apy) };
}

/**
 * 合成バンプ較正(飽和した同符号ペア用)。x ∈ [−1, 1]、総回転角 phi。
 * 端点とアペックス(θ = phi/2 の点)への基底積分(重み 1, T, T(1−T))を返す。
 * ペアの (q, g) は「出射エッジへの着地」と「共有エッジへの先端接触」の
 * 2 条件から 2×2 のアフィン連立で厳密に解ける。
 *
 * 被積分関数は世界の場と厳密に一致させる: 支持内に住む個別メンバーの
 * バンプは重み (1−β) で κ・θ・σ欠損に寄与し、ペア自身の台形は β で
 * 寄与する。こうすることで β の全域(遷移帯・スクワークル混合)で
 * 着地・先端接触が厳密に成立する。
 *
 * @param {number} phi  ペアの総回転角
 * @param {number} sIn  ペア台形の流入ランプ幅
 * @param {number} sOut ペア台形の流出ランプ幅
 * @param {number} N    分割密度
 * @param {number} beta ペアのブレンド重み(個別は 1−beta)
 * @param {Array} subs  個別メンバー [{x0, w, sIn, sOut, h, phi, q}, ...]
 *                      x0/w はペア x 空間での中心と半幅
 */
function pairCalib(phi, sIn, sOut, N, beta, subs) {
  const h = phi / (2 - (sIn + sOut) / 2);
  const w1 = 1 - beta;
  // ブレンドされた θ(x)(単調・閉形式の和)
  const thAt = (x) => {
    let th = beta * thetaUnit(x, sIn, sOut, h, phi);
    for (const S of subs) {
      th += w1 * thetaUnit((x - S.x0) / S.w, S.sIn, S.sOut, S.h, S.phi);
    }
    return th;
  };
  // ブレンドされた κ(x) と固定欠損 F(x)(個別分)
  const kapAt = (x) => {
    let k2 = beta * h * profileT(x, sIn, sOut);
    for (const S of subs) {
      k2 += (w1 * S.h * profileT((x - S.x0) / S.w, S.sIn, S.sOut)) / S.w;
    }
    return k2;
  };
  const defFix = (x) => {
    let f = 0;
    for (const S of subs) {
      f += w1 * S.q * profileT((x - S.x0) / S.w, S.sIn, S.sOut);
    }
    return f;
  };
  // アペックス位置 x*: θ(x*) = phi/2(単調なので二分法)
  let xApex;
  {
    const target = phi / 2;
    let lo = -1, hi = 1;
    for (let it = 0; it < 60; it++) {
      const mid = (lo + hi) / 2;
      if (thAt(mid) < target) lo = mid;
      else hi = mid;
    }
    xApex = (lo + hi) / 2;
  }
  const maxStep = 1.6 / N;
  // メンバーのランプ境界も分割点に含め、世界積分とグリッドを一致させる
  const xbps = [-1, -1 + sIn, xApex, 1 - sOut, 1];
  for (const S of subs) {
    for (const off of [-1, -1 + S.sIn, 0, 1 - S.sOut, 1]) {
      xbps.push(clamp(S.x0 + off * S.w, -1, 1));
    }
  }
  xbps.sort((a, b) => a - b);
  const xbp = [];
  for (const x of xbps) {
    if (!xbp.length || x - xbp[xbp.length - 1] > 1e-12) xbp.push(x);
  }
  let p0x = 0, p0y = 0, pTx = 0, pTy = 0, pGx = 0, pGy = 0;
  let a0x = 0, a0y = 0, aTx = 0, aTy = 0, aGx = 0, aGy = 0;
  let apexDone = false;
  const capture = () => {
    a0x = p0x; a0y = p0y; aTx = pTx; aTy = pTy; aGx = pGx; aGy = pGy;
    apexDone = true;
  };
  let xPrev = -1, thPrev = 0;
  for (let b = 1; b < xbp.length; b++) {
    const xa = xbp[b - 1], xb = xbp[b];
    if (xb - xa < 1e-12) continue;
    const thB = thAt(xb);
    // 補助基底 T(1−T) はランプ内で 2 次曲線のため、線形近似の
    // サブステップを通常の 4 倍密にする(世界積分のペア領域と同じ規則)
    const m = clamp(Math.max(
      Math.ceil(Math.abs(thB - thAt(xa)) / maxStep - 1e-9),
      Math.ceil((xb - xa) * N * 4 - 1e-9),
    ), 1, 256);
    for (let j = 1; j <= m; j++) {
      const x = xa + ((xb - xa) * j) / m;
      const th = j === m ? thB : thAt(x);
      const dx = x - xPrev;
      const x1 = xPrev + 0.25 * dx, x3 = xPrev + 0.75 * dx;
      const t1 = profileT(x1, sIn, sOut) * beta;
      const t3 = profileT(x3, sIn, sOut) * beta;
      const b2 = (kapAt(x3) - kapAt(x1)) / (0.5 * dx);
      const w01 = 1 - defFix(x1), w03 = 1 - defFix(x3);
      const [c0x, c0y] = stepIntegral(dx, thPrev, th, b2,
        (w01 + w03) / 2, (w03 - w01) / (0.5 * dx));
      const [cTx, cTy] = stepIntegral(dx, thPrev, th, b2,
        (t1 + t3) / 2, (t3 - t1) / (0.5 * dx));
      const tp1 = profileT(x1, sIn, sOut), tp3 = profileT(x3, sIn, sOut);
      const g1 = beta * tp1 * (1 - tp1), g3 = beta * tp3 * (1 - tp3);
      const [cGx, cGy] = stepIntegral(dx, thPrev, th, b2,
        (g1 + g3) / 2, (g3 - g1) / (0.5 * dx));
      p0x += c0x; p0y += c0y;
      pTx += cTx; pTy += cTy;
      pGx += cGx; pGy += cGy;
      xPrev = x; thPrev = th;
    }
    if (!apexDone && Math.abs(xb - xApex) < 1e-9) capture();
  }
  if (!apexDone) capture(); // xApex が端に張り付いた縮退ケース
  return {
    h, xApex,
    e0: [p0x, p0y], eT: [pTx, pTy], eG: [pGx, pGy],
    a0: [a0x, a0y], aT: [aTx, aTy], aG: [aGx, aGy],
    defFix,
  };
}

/**
 * 軌道曲線を生成する。
 * @param {object} options
 * @param {Array<[number,number]|{x:number,y:number}>} options.points 頂点列
 * @param {boolean} [options.closed=true] 閉パスか
 * @param {number|number[]} [options.radius=0] 見かけの角丸半径(頂点ごと可)
 * @param {number|number[]} [options.smoothing=0.6] スムージング 0..1(頂点ごと可)
 * @param {number} [options.tension=0.25] 水的合流の帯域幅 k(0 に近いほど硬い)
 * @param {number} [options.resolution=10] コーナーあたりの分割密度
 * @param {'contain'|'flow'} [options.mode='contain']
 *   contain: 元の多角形からはみ出さず、各辺のどこかが元の辺に接する。
 *   flow: 表面張力優勢 — 半径を上げると閉図形は内接円へ、開パスは
 *   一本の滑らかな曲線へ漸近する(枠には収まらない)
 * @returns {{svgPath:string, commands:object[], polyline:number[][],
 *            samples:object[], corners:object[], closed:boolean}}
 */
function kidoCurve(options) {
  const {
    points,
    closed = true,
    radius = 0,
    smoothing = 0.6,
    tension = 0.25,
    resolution = 10,
    mode = 'contain',
  } = options || {};
  // contain: 元の多角形からはみ出さず、各辺のどこかが元の辺に接する(既定)
  // flow:    表面張力優勢。バンプが自由に成長し、閉図形は内接円へ、
  //          開パスは一本の滑らかな曲線へ漸近する
  const isFlow = mode === 'flow';

  // ── 入力サニタイズ:非有限値と連続重複点を除去(元インデックスは保持)──
  const raw = [];
  if (Array.isArray(points)) {
    for (let idx = 0; idx < points.length; idx++) {
      const p = points[idx];
      let px, py;
      if (Array.isArray(p)) { px = +p[0]; py = +p[1]; }
      else if (p && typeof p === 'object') { px = +p.x; py = +p.y; }
      else continue;
      if (!Number.isFinite(px) || !Number.isFinite(py)) continue;
      const last = raw[raw.length - 1];
      if (last && Math.hypot(last[0] - px, last[1] - py) < EPS) continue;
      raw.push([px, py, idx]);
    }
  }
  let isClosed = !!closed;
  if (isClosed) {
    while (raw.length > 1 &&
      Math.hypot(raw[0][0] - raw[raw.length - 1][0], raw[0][1] - raw[raw.length - 1][1]) < EPS) {
      raw.pop();
    }
    if (raw.length < 3) isClosed = false;
  }
  const n = raw.length;
  const emptyRes = { svgPath: '', commands: [], polyline: [], samples: [], corners: [], closed: isClosed };
  if (n === 0) return emptyRes;
  if (n === 1) {
    return {
      ...emptyRes,
      svgPath: toSVGPath([{ type: 'M', x: raw[0][0], y: raw[0][1] }]),
      commands: [{ type: 'M', x: raw[0][0], y: raw[0][1] }],
      polyline: [[raw[0][0], raw[0][1]]],
    };
  }

  const k = Number.isFinite(+tension) ? clamp(+tension, 1e-4, 2) : 0.25;
  let N = Number.isFinite(+resolution) ? Math.round(+resolution) : 10;
  N = clamp(N, 4, 64);
  if (N % 2) N += 1;

  const getP = (p, i, def) => {
    let v;
    if (typeof p === 'number') v = p;
    else if (Array.isArray(p) && p.length) v = +p[i % p.length];
    else v = def;
    return Number.isFinite(v) ? v : def;
  };

  // ── 外周パラメータ:頂点位置 u とエッジ ──
  const nE = isClosed ? n : n - 1;
  const eLen = new Float64Array(nE);
  const eDir = new Float64Array(nE); // エッジの絶対方向角(atan2)
  const cDir = new Float64Array(nE); // 累積方向角(連続 — θ の基準)
  const vU = new Float64Array(n + 1); // 頂点の外周位置(vU[n] = U)
  for (let e = 0; e < nE; e++) {
    const A = raw[e], B = raw[(e + 1) % n];
    eLen[e] = Math.hypot(B[0] - A[0], B[1] - A[1]);
    eDir[e] = Math.atan2(B[1] - A[1], B[0] - A[0]);
    vU[e + 1] = vU[e] + eLen[e];
  }
  const U = vU[nE];
  if (U < EPS) return emptyRes;
  cDir[0] = eDir[0];
  for (let e = 1; e < nE; e++) {
    // 頂点 e の符号付き回転角を積み上げる(atan2 の ±π 巻き戻しを排除)
    const A = raw[(e - 1 + n) % n], B = raw[e], C2 = raw[(e + 1) % n];
    const ax = B[0] - A[0], ay = B[1] - A[1];
    const bx = C2[0] - B[0], by = C2[1] - B[1];
    cDir[e] = cDir[e - 1] + Math.atan2(ax * by - ay * bx, ax * bx + ay * by);
  }

  // ── コーナー解析:符号付き回転角 + 単位バンプ較正 + 見かけ半径の正規化 ──
  const corners = new Array(n).fill(null);
  const iLo = isClosed ? 0 : 1;
  const iHi = isClosed ? n - 1 : n - 2;
  for (let i = iLo; i <= iHi; i++) {
    const P = raw[i], Pp = raw[(i - 1 + n) % n], Pn = raw[(i + 1) % n];
    const ax = P[0] - Pp[0], ay = P[1] - Pp[1];
    const bx = Pn[0] - P[0], by = Pn[1] - P[1];
    const la = Math.hypot(ax, ay), lb = Math.hypot(bx, by);
    if (la < EPS || lb < EPS) continue;
    const cross = (ax * by - ay * bx) / (la * lb);
    const dot = (ax * bx + ay * by) / (la * lb);
    let phi = Math.atan2(Math.abs(cross), dot); // 総回転角 ∈ [0, π]
    if (phi < PASS_PHI) continue;               // 共線 → 素通し
    phi = Math.min(phi, MAX_PHI);               // カスプでも有限に

    const r = Math.max(0, getP(radius, P[2], 0));
    let s = clamp(getP(smoothing, P[2], 0.6), 0, 1);
    if (r <= 0) continue;

    let unit = unitBump(phi, s, s, N);
    // 実現可能性融解: 針状の角(Φ→π)では高いスムージングが幾何学的に
    // 成立しない(必要な収縮 q > 1)。着地が壊れて大きくズレるため、
    // その角度で成立する最大のスムージングまで連続的に引き下げる
    if (unit.q >= Q_MAX - 1e-9 && s > 0) {
      let lo = 0, hi = s;
      for (let it = 0; it < 20; it++) {
        const mid = (lo + hi) / 2;
        if (unitBump(phi, mid, mid, N).q >= Q_MAX - 1e-9) hi = mid;
        else lo = mid;
      }
      s = lo;
      unit = unitBump(phi, s, s, N);
    }
    if (!(unit.apexDist > 1e-300)) continue;
    // 見かけ半径の正規化: 円弧のアペックス距離 c(Φ) に一致させる。
    // 流動モードでは D = r(一様な広がり)— 針状の角で正規化が爆発して
    // 巨大バンプが混線し、裏返り・角ばりを生むのを防ぐ
    const sq = Math.sin(phi / 4);
    const cApex = (2 * sq * sq) / Math.cos(phi / 2);
    const D = isFlow ? r : (r * cApex) / unit.apexDist; // サポート半幅(u 空間)
    if (!Number.isFinite(D) || D <= 0) continue;

    corners[i] = {
      idx: P[2],
      u: vU[i],
      sign: cross >= 0 ? 1 : -1,
      phi, s, r,
      sIn: s, sOut: s,
      h: unit.h, q: unit.q,
      w: 1,       // 場への寄与重み(飽和ペアに合流すると 1−β に減る)
      D,          // 要求サポート半幅
      Deff: D,    // 予算配分後
      f: 1,
    };
  }

  // ── 水的予算配分・第1パス:融解判定用の余裕比 ──
  // 需要 d = D·(1 − s/2)(プラトー+ランプ半分)。対数空間 smin で C¹ 連続
  const lt = (t) => Math.log(clamp(t, 1e-12, MAX_T));
  const tEdge = new Float64Array(nE).fill(MAX_T);
  const calcTEdge = () => {
    for (let e = 0; e < nE; e++) {
      const cA = corners[e], cB = corners[(e + 1) % n];
      // 開パスの端点は「壁」: ランプも越えられないので需要はサポート全幅
      const wallA = !isClosed && e === 0;
      const wallB = !isClosed && e === nE - 1;
      if (isFlow && !wallA && !wallB) { tEdge[e] = MAX_T; continue; } // 流動: 壁以外無制約
      // contain: バンプの支持幅同士は決して重ならない(需要 = 支持幅全体)。
      // 重なりは事前解の封じ込め・着地厳密性を壊す。飽和時の先端接触は
      // 大域アンカー解が収縮基底の調整で実現する(スムージングは不変)
      const dA = cA ? cA.D : 0;
      const dB = cB ? cB.D : 0;
      const demand = dA + dB;
      tEdge[e] = demand < EPS ? MAX_T : Math.min(eLen[e] / demand, MAX_T);
    }
  };
  calcTEdge();

  // ── 水的予算配分・第2パス:スケール係数 f と実効サポート ──
  const activeCorners = [];
  for (let i = iLo; i <= iHi; i++) {
    const c = corners[i];
    if (!c) continue;
    const eIn = isClosed ? (i - 1 + nE) % nE : i - 1;
    const eOut = i;
    const tIn = tEdge[eIn];
    const tOut = tEdge[eOut];
    // 芯の予算(t)に加え、支持幅が隣の頂点を越えない制約(E/D)も課す。
    // 裾が隣の角の上まで届くと収縮場が二重に積み重なり、速度が潰れて
    // 曲率が集中(=尖って見える)するのを防ぐ — 表面張力の物理に一致
    // 支持幅制約には 20% の裾余裕(裾は T→0 なので僅かな越境は無害)。
    // s=1 で芯予算と同値になり smin が二重にくぼむのを避ける。
    // 流動モードでは芯予算・支持幅制約を課さない(バンプは自由に成長)
    const a = smin(lt(tIn), lt(tOut), k);
    let v = a;
    if (!isFlow) {
      const b = smin(lt((1.2 * eLen[eIn]) / c.D), lt((1.2 * eLen[eOut]) / c.D), k);
      v = smin(a, b, k);
    }
    c.f = clamp(Math.exp(smin(v, 0, k)), 0, 1);
    c.Deff = Math.min(c.D * c.f, 0.49 * U); // 安全網: 全周の半分は超えない
    if (c.Deff > 1e-12) activeCorners.push(c);
    else corners[i] = null;
  }

  // ── 飽和ペアの合成バンプ(contain のみ)──
  // 水の帯域を抜けて飽和したエッジの両端の同符号コーナーは、単一の
  // 「合成バンプ」(総回転角 φA+φB のひとつの山)へ β で連続ブレンドする。
  // 密着した2つの山の継ぎ目では曲率が 0 に落ちて角丸長方形に見えるが、
  // 合成バンプはキャップ全体が一つの連続した山になり、真のピルになる。
  // (q, g) は「出射エッジへの着地」と「共有エッジへの先端接触」の
  // 2 条件から局所的に厳密に解く。飽和後は幾何のみで決まり r 不変
  const pairsList = [];
  if (!isFlow) {
    const sstep = (x) => { const t = clamp(x, 0, 1); return t * t * (3 - 2 * t); };
    // β = 実効閉合度: 両端バンプの支持幅がエッジを実際に使い切った
    // (Deff_A + Deff_B → E)ときだけ合流する。需要(D)ベースだと、
    // 隣接エッジの予算で Deff が抑えられて支持が閉じていない角まで
    // 強制合流し、幾何学的に不成立なキャップを作ってしまう
    // (例: 十字の腕 — 正しくは弧+短い直線が残り、それが枠に接する)
    const betaE = new Float64Array(nE);
    for (let e = 0; e < nE; e++) {
      const cA = corners[e], cB = corners[(e + 1) % n];
      if (!cA || !cB) continue;
      const ratio = (cA.Deff + cB.Deff) / Math.max(eLen[e], EPS);
      betaE[e] = sstep((ratio - 0.95) / 0.05);
    }
    const used = new Array(n).fill(false);
    // 閉合度順(β 降順、同値はエッジ番号順 — 決定論)の貪欲ペアリング
    const order = [];
    for (let e = 0; e < nE; e++) {
      if (betaE[e] > 1e-4) order.push(e);
    }
    order.sort((a, b) => (betaE[b] - betaE[a]) || (a - b));
    for (const e of order) {
      const iA = e, iB = (e + 1) % n;
      const cA = corners[iA], cB = corners[iB];
      if (!cA || !cB || used[iA] || used[iB]) continue;
      if (cA.sign !== cB.sign) continue;
      const Phi = cA.phi + cB.phi;
      // 合成バンプは「ピル状キャップ」(概ね半回転)のときのみ意味を持つ。
      // Φ が π を大きく超えると着地条件が破綻し、逆に小さすぎると
      // (多角形近似円のような緩い連続曲率)個別コーナーの水的予算配分で
      // 十分かつより安定なので、あえて合成しない
      if (Phi < Math.PI / 2 || Phi >= Math.PI + 1e-6) continue;
      // s=0(円弧)では密着した2つの弧が既に完全なキャップを成すため、
      // 合成バンプはランプがあるときだけ形成する
      if (cA.s * cA.Deff + cB.s * cB.Deff < 1e-6) continue;
      const E = eLen[e];
      // スムージングの体現: 融合キャップは常に単一の凸の山(真のピル)。
      // s はキャップの支持を隣接エッジの奥へ s·Deff だけ「尾」として
      // 伸ばし、そこにクロソイドランプを置くことで表現する — キャップが
      // 直線部へ水のように溶け込む。先端は平らにならず円弧級の丸みを保つ。
      // 尾の伸長は同じエッジ上の他バンプの支持を侵さない範囲に制限
      // (較正は支持内に A・B 以外のバンプが無いことを仮定するため)
      const eInA = isClosed ? (iA - 1 + nE) % nE : iA - 1;
      const eOutB = isClosed ? iB % nE : iB;
      const farA = eInA >= 0 ? corners[eInA] : null;         // A の入射エッジの反対端
      const farB = eOutB < nE ? corners[(iB + 1) % n] : null; // B の出射エッジの反対端
      const availA = eInA >= 0
        ? Math.max(0, (eLen[eInA] - cA.Deff - (farA ? farA.Deff : 0)) / 2) : 0;
      const availB = eOutB < nE
        ? Math.max(0, (eLen[eOutB] - cB.Deff - (farB ? farB.Deff : 0)) / 2) : 0;
      const EA = Math.min(cA.s * cA.Deff, availA);
      const EB = Math.min(cB.s * cB.Deff, availB);
      const p0 = cA.u - cA.Deff - EA;
      const p1 = cA.u + E + cB.Deff + EB; // 継ぎ目を跨ぐ場合も非折返しで扱う
      const L = p1 - p0;
      if (L < EPS) continue;
      // ペアが全周に対して広すぎると、直線(被覆ゼロ)の残り部分が乏しくなり
      // ソフトピンの平行移動が不安定化する(重み付き平均のアンカーが乏しい)。
      // モーフ中に閾値をまたいでもポップしないよう連続フェードで抑制する
      const wide = sstep((0.5 - L / U) / 0.1); // L≤0.40U で 1 → L≥0.50U で 0
      const beta = betaE[e] * wide;
      if (beta < 1e-4) continue;
      const W = L / 2;
      // ランプ = 尾 + コーナー内側 s·Deff(s→0 で 0 = 厳密な円弧キャップ、
      // s=1 でランプがちょうどコーナー位置まで届き、キャップ全体がプラトー)
      const sIn0 = clamp((EA + cA.s * cA.Deff) / W, 0, 1);
      const sOut0 = clamp((EB + cB.s * cB.Deff) / W, 0, 1);
      const uc0 = (p0 + p1) / 2;
      const xAu = (cA.u - uc0) / W;
      const xBu = (cA.u + E - uc0) / W;
      // ローカル幾何(正回り基準・原点 = 入射点 = 支持の始端、方向 +x)
      const Ax = cA.Deff + EA, Ay = 0;
      const Bx = Ax + E * Math.cos(cA.phi), By = E * Math.sin(cA.phi);
      const dEx = Math.cos(cA.phi), dEy = Math.sin(cA.phi);
      const dOx = Math.cos(Phi), dOy = Math.sin(Phi);
      // 出射点(多角形上の正確な着地目標): B から出射エッジ方向へ支持の終端まで
      const Px = Bx + (cB.Deff + EB) * dOx, Py = By + (cB.Deff + EB) * dOy;
      // end = W·e0 − q·W·eT − g·W·eG(apex 同様)
      // 条件: (i) 着地の線 cross(dOut, end − P) = 0
      //       (ii) 先端接触 cross(dE, apex − A) = 0
      // の 2 条件を (q, g) で厳密に解く。O 基底(スリップ)は使わない —
      // Φ 対称に近いペアでは着地距離条件が縮退していて病的に敏感になる
      const subs = [
        { x0: xAu, w: cA.Deff / W, sIn: cA.sIn, sOut: cA.sOut,
          h: cA.h, phi: cA.phi, q: cA.q },
        { x0: xBu, w: cB.Deff / W, sIn: cB.sIn, sOut: cB.sOut,
          h: cB.h, phi: cB.phi, q: cB.q },
      ];
      const attempt = (m) => {
        const sI = sIn0 * m, sO = sOut0 * m;
        const cal = pairCalib(Phi, sI, sO, N, beta, subs);
        const bx = (v) => W * v[0];
        const by = (v) => W * v[1];
        const a11 = dOx * by(cal.eT) - dOy * bx(cal.eT);
        const a12 = dOx * by(cal.eG) - dOy * bx(cal.eG);
        const a21 = dEx * by(cal.aT) - dEy * bx(cal.aT);
        const a22 = dEx * by(cal.aG) - dEy * bx(cal.aG);
        const r1 = dOx * (by(cal.e0) - Py) - dOy * (bx(cal.e0) - Px);
        const r2 = dEx * (by(cal.a0) - Ay) - dEy * (bx(cal.a0) - Ax);
        const det = a11 * a22 - a12 * a21;
        let q, g;
        if (Math.abs(det) > 1e-9) {
          q = (r1 * a22 - a12 * r2) / det;
          g = (a11 * r2 - r1 * a21) / det;
        } else {
          q = Math.abs(a11) > 1e-12 ? r1 / a11 : 0;
          g = 0;
        }
        // 最大欠損: 固定分(個別 (1−β)q·T)+ ペア分 β(q·T + g·T(1−T))
        // をサンプルして σ ≥ 0 の実現可能性を判定
        // (整数カウンタ: 浮動小数の累積ループは言語間で反復数がズレ得る)
        let peak = 0;
        for (let i2 = 0; i2 <= 99; i2++) {
          const xs = -0.99 + i2 * 0.02;
          const Tv = profileT(xs, sI, sO);
          const d = cal.defFix(xs) + beta * (q * Tv + g * Tv * (1 - Tv));
          if (d > peak) peak = d;
        }
        return { cal, sI, sO, q, g, peak };
      };
      // 実現可能性融解: 厳密解が σ < 0 を要求する場合(peak > 0.98)、
      // ペアのスムージングを二分法で成立する最大値まで連続的に下げる
      // (針状コーナーの融解と同じ原理)。s → 0 の極限は円弧キャップで、
      // これはピル幾何では常に成立する(q_arc < 1)
      let at = attempt(1);
      if (at.peak > 0.98) {
        let lo = 0, hi = 1;
        let atLo = attempt(0);
        if (atLo.peak <= 0.98) {
          for (let it = 0; it < 16; it++) {
            const mid = (lo + hi) / 2;
            const am = attempt(mid);
            if (am.peak <= 0.98) { lo = mid; atLo = am; }
            else hi = mid;
          }
        }
        at = atLo;
        if (at.peak > 0.98) {
          // 弧ですら不成立(極端な幾何): 最後の砦として g を縮めて σ を守る
          const base = Math.min(at.q, 0.98);
          at.g *= Math.max(0, (0.98 - base) / Math.max(1e-9, at.peak - base));
        }
      }
      // q は負も許可(σ > 1 = 局所的な加速)。s → 1 で解が負になるのが
      // 正常で、0 で切ると着地・先端接触の両条件が壊れて図形全体が
      // 内側へ縮む(全周に隙間 = contain の契約違反)
      const pq = clamp(at.q, -2, Q_MAX);
      const pg = clamp(at.g, -16, 16);
      const uc = (p0 + p1) / 2;
      pairsList.push({
        beta, sign: cA.sign,
        h: at.cal.h, sIn: at.sI, sOut: at.sO, q: pq, g: pg,
        Phi, phiA: cA.phi, phiB: cB.phi,
        uc, halfW: W, xApex: at.cal.xApex,
        duA: cA.u - uc, duB: cA.u + E - uc,
      });
      used[iA] = true;
      used[iB] = true;
      cA.w = 1 - beta;
      cB.w = 1 - beta;
    }
  }

  // ── 場の評価(u 空間)──
  const wrap = (du) => {
    if (!isClosed) return du;
    let d = du % U;
    if (d > U / 2) d -= U;
    if (d < -U / 2) d += U;
    return d;
  };
  // κ(u) = Σ sign·(h/Deff)·T(x)
  // deficit(u) = Σ [q·T(x) + g·T(1−T)](第2基底はランプ集中形、s=0 で消滅)
  const field = (u) => {
    let kap = 0, def = 0, cov = 0;
    for (const c of activeCorners) {
      const x = wrap(u - c.u) / c.Deff;
      // 境界には 1e-9 マージン: 境界ちょうどのサンプルが言語間の
      // 超越関数 1ulp 差で内外に分かれるのを防ぐ(決定論化)
      if (x <= -1 + 1e-9 || x >= 1 - 1e-9) continue;
      const T = profileT(x, c.sIn, c.sOut);
      kap += (c.w * c.sign * c.h * T) / c.Deff;
      def += c.w * c.q * T;
      cov += c.w * T;
    }
    for (const P of pairsList) {
      const x = wrap(u - P.uc) / P.halfW;
      if (x <= -1 + 1e-9 || x >= 1 - 1e-9) continue;
      const T = profileT(x, P.sIn, P.sOut);
      kap += (P.beta * P.sign * P.h * T) / P.halfW;
      def += P.beta * (P.q * T + P.g * T * (1 - T));
      cov += P.beta * T;
    }
    // 流動モード: 深い重なりでは収縮を被覆で平均化(飽和)する。
    // 表面張力の極限で σ = 1 − q_local となり、正方形→厳密な内接円、
    // n角形→内接円に収束する(円周比 = 1 − q_arc が厳密に成立)
    if (isFlow && cov > 1) def /= cov;
    return { kap, def, cov };
  };
  // θ(u) = 累積エッジ方向 + Σ 山ごとの偏差(閉形式・積分定数不要・継ぎ目厳密)
  // atEnd: 区間の終端として(=左側のエッジで)評価するとき true。
  // 山の中心 u = 頂点ちょうど(du=0)では、参照エッジと「通過済み」判定を
  // 一致させないと θ が ±Φ/2 逆側に跳ぶ
  const thetaAt = (u, eIdx, atEnd) => {
    let th = cDir[eIdx];
    for (const c of activeCorners) {
      const du = wrap(u - c.u);
      const x = du / c.Deff;
      if (x <= -1 + 1e-9 || x >= 1 - 1e-9) {
        // サポート外: 偏差 0(通過済みの山はエッジ方向側に織込み済み)
        continue;
      }
      const prog = thetaUnit(x, c.sIn, c.sOut, c.h, c.phi);
      const passed = du > 0 || (du === 0 && !atEnd);
      th += c.w * c.sign * (prog - (passed ? c.phi : 0));
    }
    for (const P of pairsList) {
      const du = wrap(u - P.uc);
      const x = du / P.halfW;
      if (x <= -1 + 1e-9 || x >= 1 - 1e-9) continue;
      const prog = thetaUnit(x, P.sIn, P.sOut, P.h, P.Phi);
      let steps = 0;
      if (du > P.duA || (du === P.duA && !atEnd)) steps += P.phiA;
      if (du > P.duB || (du === P.duB && !atEnd)) steps += P.phiB;
      th += P.beta * P.sign * (prog - steps);
    }
    return th;
  };
  // σ(u): 収縮の合算を smin で滑らかに下限クランプ(欠損 0 なら厳密に 1)。
  // 流動モードは深い重なりが常態なので床を高くして曲率の暴発を防ぐ
  const sigmaOf = (def) =>
    isFlow ? 1 - smin(def, 1 - 0.15, 0.2) : 1 - smin(def, 1 - SIGMA_MIN, 0.02);

  // ── ブレークポイント収集 ──
  let bps = [];
  for (let i = 0; i < n; i++) bps.push(vU[i]);
  if (!isClosed) bps.push(U);
  for (const c of activeCorners) {
    const rIn = c.sIn * c.Deff, rOut = c.sOut * c.Deff;
    for (const off of [-c.Deff, -(c.Deff - rIn), c.Deff - rOut, c.Deff]) {
      bps.push(c.u + off);
    }
  }
  for (const P of pairsList) {
    const rIn = P.sIn * P.halfW, rOut = P.sOut * P.halfW;
    for (const off of [-P.halfW, -(P.halfW - rIn), P.xApex * P.halfW,
      P.halfW - rOut, P.halfW]) {
      bps.push(P.uc + off);
    }
  }
  // 範囲内の値は mod を通さない(mod の FP 誤差が頂点位置をずらし、
  // エッジ割当と山の通過判定の不整合 → θ の π 級のスパイクを生むため)
  if (isClosed) bps = bps.map((u) => (u >= 0 && u < U ? u : ((u % U) + U) % U));
  else bps = bps.map((u) => clamp(u, 0, U));
  bps.sort((a, b) => a - b);
  const bp = [];
  for (const u of bps) {
    if (!bp.length || u - bp[bp.length - 1] > 1e-9) bp.push(u);
  }
  // ブレークポイントを頂点位置へ厳密スナップ(同上の整合性保証)
  {
    let vi = 0;
    for (let j = 0; j < bp.length; j++) {
      while (vi < n && vU[vi] < bp[j] - 1e-9) vi++;
      if (vi < n && Math.abs(vU[vi] - bp[j]) <= 1e-9) bp[j] = vU[vi];
    }
  }
  if (isClosed) bp.push(U); // 一周して戻る
  else if (bp[bp.length - 1] < U - 1e-9) bp.push(U);

  // ── 大域積分:サンプル生成 ──
  const su = [], sx = [], sy = [], sth = [], ssig = [], skap = [], scov = [];
  const spx = [], spy = []; // 対応する多角形上の点(ピン用)
  // ステートレスな二分探索(評価は非単調に呼ばれる)
  const edgeIndexOf = (u) => {
    let lo = 0, hi = nE - 1;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (vU[mid] <= u + 1e-12) lo = mid;
      else hi = mid - 1;
    }
    return lo;
  };
  const polyAt = (u) => {
    const e = edgeIndexOf(u);
    const t = u - vU[e];
    const A = raw[e];
    return [A[0] + Math.cos(eDir[e]) * t, A[1] + Math.sin(eDir[e]) * t];
  };
  // 継ぎ目ガード: u = U ちょうどは wrap で「頂点0を通過済み」に化けるため僅かに手前で評価
  const uGuard = (u) => Math.min(u, U - 1e-9);

  const maxStep = 1.6 / N; // 1 サブステップあたりの最大回転角
  let px = 0, py = 0;
  {
    const th0 = thetaAt(0, edgeIndexOf(0), false);
    const f0 = field(0);
    const p0 = polyAt(0);
    su.push(0); sx.push(0); sy.push(0); sth.push(th0);
    ssig.push(sigmaOf(f0.def)); skap.push(f0.kap); scov.push(f0.cov);
    spx.push(p0[0]); spy.push(p0[1]);
  }
  for (let b = 1; b < bp.length; b++) {
    const ua = bp[b - 1], ub = bp[b];
    if (ub - ua < 1e-12) continue;
    // θ は「この区間が乗るエッジ」で評価する(区間は頂点を跨がない)。
    // バンプの無い鋭角頂点では θ が頂点で不連続に跳ぶのが正しく、
    // 前区間の値を持ち越すと角の回転が直線区間に塗り広げられてしまう
    const eInt = edgeIndexOf(uGuard(ua + (ub - ua) / 2));
    const thA = thetaAt(uGuard(ua), eInt, false); // 区間の始端(右側)として評価
    const thB = thetaAt(uGuard(ub), eInt, true);  // 区間の終端(左側)として評価
    // サブステップ密度: 回転角 と バンプ支持幅/N の両方で制限
    // (重なり域の残差が対称形状で幾何級数的に増幅されるのを防ぐ)
    let duMax = Infinity;
    let covers = 0;
    const uMid0 = (ua + ub) / 2;
    for (const c of activeCorners) {
      // 相対マージン: 「隣接バンプの中間の直線区間」は構成上ちょうど等号に
      // なるため、FP の 1ulp 差でフリップしないよう僅かに厳しく判定する
      if (Math.abs(wrap(uMid0 - c.u)) <= c.Deff + (ub - ua) / 2 - 1e-6 * c.Deff) {
        duMax = Math.min(duMax, (2 * c.Deff) / N);
        covers++;
      }
    }
    for (const P of pairsList) {
      if (Math.abs(wrap(uMid0 - P.uc)) <= P.halfW + (ub - ua) / 2 - 1e-6 * P.halfW) {
        // ペア領域は較正と同じ 4 倍密(補助基底の 2 次形状のため)
        duMax = Math.min(duMax, P.halfW / (4 * N));
        covers++;
      }
    }
    // 重なり域は残差が対称形状で増幅されるため 3 倍密にする
    if (covers >= 2) duMax /= 3;
    const m = clamp(Math.max(
      Math.ceil(Math.abs(thB - thA) / maxStep - 1e-9),
      duMax < Infinity ? Math.ceil((ub - ua) / duMax - 1e-9) : 1,
    ), 1, 256);
    let thPrev = thA;
    for (let j = 1; j <= m; j++) {
      const u1 = su[su.length - 1];
      const u2 = ua + ((ub - ua) * j) / m;
      const du = u2 - u1;
      const g2 = uGuard(u2);
      const th1 = thPrev;
      const th2 = j === m ? thB : thetaAt(g2, eInt, true);
      const f2 = field(g2);
      // 区間内部の 1/4・3/4 点から線形評価(境界の不連続を拾わない)
      const g1q = uGuard(u1 + 0.25 * du);
      const g3q = uGuard(u1 + 0.75 * du);
      const f1q = field(g1q);
      const f3q = field(g3q);
      const b2 = (f3q.kap - f1q.kap) / (0.5 * du); // 曲率勾配
      const sig1q = sigmaOf(f1q.def), sig3q = sigmaOf(f3q.def);
      const [dxp, dyp] = stepIntegral(du, th1, th2, b2,
        (sig1q + sig3q) / 2, (sig3q - sig1q) / (0.5 * du));
      px += dxp;
      py += dyp;
      const p2 = polyAt(g2);
      su.push(u2); sx.push(px); sy.push(py); sth.push(th2);
      ssig.push(sigmaOf(f2.def)); skap.push(f2.kap); scov.push(f2.cov);
      spx.push(p2[0]); spy.push(p2[1]);
      thPrev = th2;
    }
  }
  const M = su.length - 1;


  // ── 閉合補正とソフトピン ──
  // 山が重ならない限りドリフトは厳密に 0。重なりで生じる残差は
  // 全周に線形分配する(接線は一様にずれるだけなので G2 は保たれる)。
  let corrX = 0, corrY = 0; // 単位 u あたりの補正速度
  if (isClosed) {
    corrX = -(sx[M] - sx[0]) / U;
    corrY = -(sy[M] - sy[0]) / U;
  } else {
    // 開パス: 始点ピン(spx[0] − sx[0])適用後の座標系で終点残差を測る
    // (ピン前の生座標で測ると始点座標分だけ全体がズレる)
    corrX = (spx[M] - (sx[M] + (spx[0] - sx[0]))) / U;
    corrY = (spy[M] - (sy[M] + (spy[0] - sy[0]))) / U;
  }
  for (let j = 0; j <= M; j++) {
    sx[j] += corrX * su[j];
    sy[j] += corrY * su[j];
  }
  if (isClosed && isFlow) {
    // 流動: 水滴は質量の位置に留まる — 曲線の周長重心(実弧長重み)を
    // 多角形の周長重心に合わせる平行移動。被覆ベースのソフトピンは全周が
    // 深く覆われる流動では縮退し、指数重みが僅かな被覆差を増幅して任意の
    // 狭い領域に錨を下ろす(半径とともに図形が漂う原因)ため使わない
    let pw = 0, pcx = 0, pcy = 0; // 多角形: u = 弧長なので du 重み
    let cw = 0, ccx = 0, ccy = 0; // 曲線: 実チャープ長重み(σ で u と乖離)
    for (let j = 1; j <= M; j++) {
      const du = su[j] - su[j - 1];
      pw += du;
      pcx += (du * (spx[j] + spx[j - 1])) / 2;
      pcy += (du * (spy[j] + spy[j - 1])) / 2;
      const ch = Math.hypot(sx[j] - sx[j - 1], sy[j] - sy[j - 1]);
      cw += ch;
      ccx += (ch * (sx[j] + sx[j - 1])) / 2;
      ccy += (ch * (sy[j] + sy[j - 1])) / 2;
    }
    if (pw > 0 && cw > 0) {
      const tx = pcx / pw - ccx / cw;
      const ty = pcy / pw - ccy / cw;
      for (let j = 0; j <= M; j++) { sx[j] += tx; sy[j] += ty; }
    }
  } else if (isClosed) {
    // ソフトピン: 直線部(場のない所)を多角形エッジに厳密に一致させる平行移動。
    // 全域が場に覆われた形状では滑らかに「重心合わせ」へ移行する。
    let wSum = 0, wx = 0, wy = 0;
    for (let j = 1; j <= M; j++) {
      const w = Math.exp(-PIN_BETA * scov[j]) * (su[j] - su[j - 1]);
      wSum += w;
      wx += w * (spx[j] - sx[j]);
      wy += w * (spy[j] - sy[j]);
    }
    const tx = wSum > 0 ? wx / wSum : 0;
    const ty = wSum > 0 ? wy / wSum : 0;
    for (let j = 0; j <= M; j++) { sx[j] += tx; sy[j] += ty; }
  } else {
    // 開パス: 始点を厳密に一致させる平行移動
    const tx = spx[0] - sx[0], ty = spy[0] - sy[0];
    for (let j = 0; j <= M; j++) { sx[j] += tx; sy[j] += ty; }
  }

  // ── 流動モード: 面積保存(水の非圧縮性)──
  // 外周の縮みで面積が痩せないよう、生成曲線を面積中心まわりに一様スケール
  // して元の多角形と同じ面積に合わせる。角を切った分は辺の中央が外へ膨らむ
  // (水滴が等面積の円に丸まるのと同じ)。スケールは線形写像なので
  // 接線・閉合・G2 はすべて保たれる
  let areaScale = 1;
  if (isFlow && isClosed) {
    let aC = 0, aP = 0;
    for (let j = 0; j < M; j++) {
      aC += sx[j] * sy[j + 1] - sx[j + 1] * sy[j];
    }
    for (let i = 0; i < n; i++) {
      const A = raw[i], B = raw[(i + 1) % n];
      aP += A[0] * B[1] - B[0] * A[1];
    }
    if (Math.abs(aC) > 1e-9) {
      // スケール中心は周長重心(実弧長重み): 自己交差図形では符号付き面積が
      // ほぼ打ち消し合い、面積重心(÷面積)が発散して「遠点まわりのスケール
      // =平行移動」となり、半径とともに図形が漂ってしまう。周長重心は常に
      // 有限で、直前のピンで多角形の周長重心に一致済み — 位置が固定される
      let pl = 0, cx0 = 0, cy0 = 0;
      for (let j = 1; j <= M; j++) {
        const ch = Math.hypot(sx[j] - sx[j - 1], sy[j] - sy[j - 1]);
        pl += ch;
        cx0 += (ch * (sx[j] + sx[j - 1])) / 2;
        cy0 += (ch * (sy[j] + sy[j - 1])) / 2;
      }
      cx0 /= pl;
      cy0 /= pl;
      areaScale = Math.sqrt(clamp(aP / aC, 0.0625, 16)); // 安全網 [0.25, 4]
      for (let j = 0; j <= M; j++) {
        sx[j] = cx0 + (sx[j] - cx0) * areaScale;
        sy[j] = cy0 + (sy[j] - cy0) * areaScale;
      }
    }
  }

  // ── 出力: ベジェ列(補正後の実接線を使用 → G1 厳密)──
  const tanAng = new Float64Array(M + 1);
  for (let j = 0; j <= M; j++) {
    const vx = ssig[j] * Math.cos(sth[j]) + corrX;
    const vy = ssig[j] * Math.sin(sth[j]) + corrY;
    tanAng[j] = Math.atan2(vy, vx);
  }
  const cmds = [{ type: 'M', x: sx[0], y: sy[0] }];
  const poly = [[sx[0], sy[0]]];
  for (let j = 1; j <= M; j++) {
    const ax = sx[j - 1], ay = sy[j - 1], bx2 = sx[j], by2 = sy[j];
    const chord = Math.hypot(bx2 - ax, by2 - ay);
    if (chord < 1e-12) continue;
    let dth = tanAng[j] - tanAng[j - 1];
    while (dth > Math.PI) dth -= 2 * Math.PI;
    while (dth < -Math.PI) dth += 2 * Math.PI;
    const adth = Math.abs(dth);
    // 場が無い区間は厳密に直線(鋭角頂点では接線が跳ぶが、それは
    // L-L の角として正しい — ベジェで補間してはいけない)
    if (scov[j] < 1e-12 && scov[j - 1] < 1e-12) {
      cmds.push({ type: 'L', x: bx2, y: by2 });
    } else {
      // 円弧 → 3 次ベジェのハンドル比(小角では 1/3 に収束)
      const ratio = adth < 1e-6 ? 1 / 3 : (4 / 3) * Math.tan(adth / 4) / (2 * Math.sin(adth / 2));
      const hL = chord * ratio;
      cmds.push({
        type: 'C',
        x1: ax + hL * Math.cos(tanAng[j - 1]), y1: ay + hL * Math.sin(tanAng[j - 1]),
        x2: bx2 - hL * Math.cos(tanAng[j]), y2: by2 - hL * Math.sin(tanAng[j]),
        x: bx2, y: by2,
      });
    }
    poly.push([bx2, by2]);
  }
  if (isClosed) cmds.push({ type: 'Z' });

  // ── サンプルとコーナー情報 ──
  const samples = [];
  for (let j = 0; j <= M; j++) {
    samples.push({
      u: su[j], x: sx[j], y: sy[j],
      tangent: tanAng[j],
      kappa: ssig[j] > 1e-12 ? skap[j] / ssig[j] / areaScale : 0, // 実弧長基準の曲率
    });
  }
  const cornerOut = [];
  for (const c of activeCorners) {
    // アペックス = u = 頂点位置のサンプル(ブレークポイントなので必ず存在)
    let jA = 0, best = Infinity;
    for (let j = 0; j <= M; j++) {
      const d = Math.abs(wrap(su[j] - c.u));
      if (d < best) { best = d; jA = j; }
    }
    const kapA = Math.abs(samples[jA].kappa);
    cornerOut.push({
      index: c.idx,
      phi: c.sign * c.phi,
      radius: c.r,
      smoothing: c.s,
      f: c.f,
      Deff: c.Deff,
      rhoEff: kapA > 1e-12 ? 1 / kapA : Infinity, // アペックスの実曲率半径
      apex: [sx[jA], sy[jA]],
      samples: samples.filter((sm) => Math.abs(wrap(sm.u - c.u)) <= c.Deff + 1e-9),
    });
  }

  return {
    svgPath: toSVGPath(cmds),
    commands: cmds,
    polyline: poly,
    samples,
    corners: cornerOut,
    closed: isClosed,
  };
}

/**
 * commands 配列を SVG パス文字列に変換する。
 * @param {object[]} commands
 * @param {number} [precision=6]
 */
function toSVGPath(commands, precision = 6) {
  const f = (v) => {
    const s = v.toFixed(precision);
    return s.indexOf('.') >= 0 ? s.replace(/\.?0+$/, '') : s;
  };
  let d = '';
  for (const c of commands) {
    switch (c.type) {
      case 'M': d += `M${f(c.x)} ${f(c.y)}`; break;
      case 'L': d += `L${f(c.x)} ${f(c.y)}`; break;
      case 'C': d += `C${f(c.x1)} ${f(c.y1)} ${f(c.x2)} ${f(c.y2)} ${f(c.x)} ${f(c.y)}`; break;
      case 'Z': d += 'Z'; break;
    }
  }
  return d;
}

/* ────────────────────────────────────────────────────────────────
 * ここから下は Figma プラグイン本体のロジック。
 * 上の kidoCurve / smin / unitBump / toSVGPath は js/kido-curve.js を
 * ESM の export を外してそのまま埋め込んだもの(コアのロジックは変更なし)。
 * ──────────────────────────────────────────────────────────────── */

const DEFAULT_PARAMS = {
  radius: 24,
  smoothing: 0.6,
  tension: 0.25,
  resolution: 12,
  mode: 'contain',
  keepOriginal: false,
};

const SUPPORTED_TYPES = new Set(['RECTANGLE', 'LINE', 'POLYGON', 'STAR', 'VECTOR', 'BOOLEAN_OPERATION']);

let lastParams = { ...DEFAULT_PARAMS };

figma.showUI(__html__, { width: 320, height: 560 });

/**
 * SVG パス文字列(M/L/H/V/Z のみ)を頂点列の配列にパースする。
 * 曲線コマンド(C/Q/A/S/T)を含む場合は null を返す(非対応)。
 * @param {string} d
 * @returns {{points:number[][], closed:boolean}[] | null}
 */
function parseStraightSvgPath(d) {
  if (!d) return null;
  const tokens = d.match(/[MLHVZCQASTmlhvzcqast]|-?\d*\.?\d+(?:[eE][-+]?\d+)?/g);
  if (!tokens) return null;
  const subpaths = [];
  let cur = null;
  let x = 0, y = 0;
  let i = 0;
  let cmd = null;
  while (i < tokens.length) {
    const tok = tokens[i];
    if (/^[A-Za-z]$/.test(tok)) { cmd = tok; i++; }
    if (!cmd) return null;
    switch (cmd) {
      case 'M': case 'm': {
        if (i + 1 >= tokens.length) return null;
        const nx = parseFloat(tokens[i]), ny = parseFloat(tokens[i + 1]);
        i += 2;
        x = cmd === 'm' ? x + nx : nx;
        y = cmd === 'm' ? y + ny : ny;
        if (cur && cur.points.length > 1) subpaths.push(cur);
        cur = { points: [[x, y]], closed: false };
        cmd = cmd === 'm' ? 'l' : 'L'; // 以降の暗黙の座標対は lineto(SVG 仕様)
        break;
      }
      case 'L': case 'l': {
        if (i + 1 >= tokens.length) return null;
        const nx = parseFloat(tokens[i]), ny = parseFloat(tokens[i + 1]);
        i += 2;
        x = cmd === 'l' ? x + nx : nx;
        y = cmd === 'l' ? y + ny : ny;
        if (!cur) return null;
        cur.points.push([x, y]);
        break;
      }
      case 'H': case 'h': {
        if (i >= tokens.length) return null;
        const nx = parseFloat(tokens[i]); i += 1;
        x = cmd === 'h' ? x + nx : nx;
        if (!cur) return null;
        cur.points.push([x, y]);
        break;
      }
      case 'V': case 'v': {
        if (i >= tokens.length) return null;
        const ny = parseFloat(tokens[i]); i += 1;
        y = cmd === 'v' ? y + ny : ny;
        if (!cur) return null;
        cur.points.push([x, y]);
        break;
      }
      case 'Z': case 'z': {
        if (cur) cur.closed = true;
        cmd = null;
        break;
      }
      default:
        return null; // 曲線コマンドは非対応
    }
  }
  if (cur && cur.points.length > 1) subpaths.push(cur);
  return subpaths.length ? subpaths : null;
}

/**
 * 選択ノードから軌道曲線の入力となる頂点列(複数サブパス対応)を抽出する。
 * 矩形は直接、それ以外(直線頂点のみの形状)は clone→角丸解除→flatten
 * して SVG パスから頂点を読み取る。
 * @param {SceneNode} node
 * @returns {{subpaths:{points:number[][],closed:boolean}[]}|{error:string}}
 */
function extractSubpaths(node) {
  if (node.type === 'RECTANGLE') {
    const w = node.width, h = node.height;
    if (!(w > 0 && h > 0)) return { error: 'サイズが不正です' };
    return {
      subpaths: [{ points: [[0, 0], [w, 0], [w, h], [0, h]], closed: true }],
      parent: node.parent,
      transform: node.relativeTransform,
    };
  }
  if (!SUPPORTED_TYPES.has(node.type)) {
    return { error: `未対応のノード種類です(${node.type})` };
  }

  let clone;
  try {
    clone = node.clone();
  } catch (e) {
    return { error: '複製に失敗しました' };
  }
  for (const key of ['cornerRadius', 'topLeftRadius', 'topRightRadius', 'bottomLeftRadius', 'bottomRightRadius']) {
    if (key in clone) {
      try { clone[key] = 0; } catch (e) { /* mixed 値等は無視して続行 */ }
    }
  }

  let flattened = null;
  try {
    flattened = figma.flatten([clone]);
  } catch (e) {
    if (!clone.removed) clone.remove();
    return { error: '形状の平坦化に失敗しました' };
  }

  try {
    const paths = flattened.vectorPaths || [];
    if (!paths.length) return { error: '頂点を取得できませんでした' };
    const subpaths = [];
    for (const p of paths) {
      const parsed = parseStraightSvgPath(p.data);
      if (!parsed) return { error: '曲線を含む形状は非対応です(直線の頂点のみ対応)' };
      subpaths.push(...parsed);
    }
    if (!subpaths.length) return { error: '頂点を取得できませんでした' };
    // flatten 後の transform を使う: flatten は座標の局所原点をジオメトリの
    // bbox に正規化し直すことがあるため、元ノードの relativeTransform を
    // そのまま流用すると配置がずれる可能性がある。ここで実際に頂点を
    // 読み取った flattened ノード自身の transform を配置の基準にする
    return { subpaths, parent: flattened.parent, transform: flattened.relativeTransform };
  } finally {
    if (!flattened.removed) flattened.remove();
  }
}

/** 選択中ノードの対応状況サマリを作る(UI 表示用・ドキュメントは変更しない) */
function summarizeSelection() {
  const selection = figma.currentPage.selection;
  return selection.map((node) => {
    const supported = node.type === 'RECTANGLE' || SUPPORTED_TYPES.has(node.type);
    return { name: node.name, type: node.type, supported };
  });
}

/** 現在の選択の先頭ノードでプレビュー用の曲線を計算する(ドキュメント非変更) */
function computePreview(params) {
  const selection = figma.currentPage.selection;
  if (!selection.length) return null;
  const node = selection[0];
  const extracted = extractSubpaths(node);
  if (extracted.error) return { name: node.name, error: extracted.error };
  try {
    const paths = [];
    let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
    const outlinePaths = [];
    for (const sp of extracted.subpaths) {
      const res = kidoCurve({
        points: sp.points,
        closed: sp.closed,
        radius: params.radius,
        smoothing: params.smoothing,
        tension: params.tension,
        resolution: params.resolution,
        mode: params.mode,
      });
      if (res.svgPath) paths.push(res.svgPath);
      let outline = '';
      for (const [x, y] of sp.points) {
        outline += (outline ? 'L' : 'M') + x + ' ' + y;
        if (x < minX) minX = x; if (x > maxX) maxX = x;
        if (y < minY) minY = y; if (y > maxY) maxY = y;
      }
      if (sp.closed) outline += 'Z';
      outlinePaths.push(outline);
    }
    if (!Number.isFinite(minX)) return { name: node.name, error: '頂点がありません' };
    return {
      name: node.name,
      svgPath: paths.join(' '),
      outlinePath: outlinePaths.join(' '),
      bbox: { x: minX, y: minY, width: Math.max(1e-6, maxX - minX), height: Math.max(1e-6, maxY - minY) },
    };
  } catch (e) {
    return { name: node.name, error: '曲線の生成に失敗しました: ' + e.message };
  }
}

function pushSelectionAndPreview() {
  figma.ui.postMessage({ type: 'selection', items: summarizeSelection() });
  figma.ui.postMessage({ type: 'preview', preview: computePreview(lastParams) });
}

/** 実際にドキュメントへ適用する: 対応ノードを軌道曲線ベースの Vector に置き換える */
function applyToSelection(params) {
  const selection = [...figma.currentPage.selection];
  if (!selection.length) {
    return { ok: false, message: '図形を選択してください' };
  }
  const created = [];
  const errors = [];
  let successCount = 0;

  for (const node of selection) {
    const extracted = extractSubpaths(node);
    if (extracted.error) {
      errors.push(`${node.name}: ${extracted.error}`);
      continue;
    }
    try {
      const pathStrings = [];
      for (const sp of extracted.subpaths) {
        const res = kidoCurve({
          points: sp.points,
          closed: sp.closed,
          radius: params.radius,
          smoothing: params.smoothing,
          tension: params.tension,
          resolution: params.resolution,
          mode: params.mode,
        });
        if (res.svgPath) pathStrings.push(res.svgPath);
      }
      if (!pathStrings.length) {
        errors.push(`${node.name}: 曲線を生成できませんでした`);
        continue;
      }

      const vector = figma.createVector();
      vector.vectorPaths = pathStrings.map((d) => ({ windingRule: 'NONZERO', data: d }));
      vector.name = node.name;

      if ('fills' in node) { try { vector.fills = node.fills; } catch (e) {} }
      if ('strokes' in node) { try { vector.strokes = node.strokes; } catch (e) {} }
      if ('strokeWeight' in node) { try { vector.strokeWeight = node.strokeWeight; } catch (e) {} }
      if ('strokeAlign' in node) { try { vector.strokeAlign = node.strokeAlign; } catch (e) {} }
      if ('strokeCap' in node) { try { vector.strokeCap = node.strokeCap; } catch (e) {} }
      if ('strokeJoin' in node) { try { vector.strokeJoin = node.strokeJoin; } catch (e) {} }
      if ('dashPattern' in node) { try { vector.dashPattern = node.dashPattern; } catch (e) {} }
      if ('constraints' in node) { try { vector.constraints = node.constraints; } catch (e) {} }
      try { vector.opacity = node.opacity; } catch (e) {}
      try { vector.blendMode = node.blendMode; } catch (e) {}
      try { vector.effects = node.effects; } catch (e) {}

      const parent = node.parent;
      const index = parent.children.indexOf(node);
      parent.insertChild(index + 1, vector);
      // extractSubpaths が頂点を読み取った時点の transform をそのまま使う
      // (RECTANGLE は元ノード、それ以外は flatten 後のノードのもの)
      vector.relativeTransform = extracted.transform;

      if (params.keepOriginal) {
        node.visible = false;
        if (!node.name.endsWith('(元図形)')) node.name = node.name + ' (元図形)';
      } else {
        node.remove();
      }
      created.push(vector);
      successCount++;
    } catch (e) {
      errors.push(`${node.name}: ${e.message}`);
    }
  }

  if (created.length) figma.currentPage.selection = created;
  return { ok: true, successCount, total: selection.length, errors };
}

figma.on('selectionchange', () => pushSelectionAndPreview());

figma.ui.onmessage = (msg) => {
  if (!msg || typeof msg !== 'object') return;
  switch (msg.type) {
    case 'ui-ready':
      pushSelectionAndPreview();
      break;
    case 'params-change':
      lastParams = { ...lastParams, ...msg.params };
      figma.ui.postMessage({ type: 'preview', preview: computePreview(lastParams) });
      break;
    case 'apply': {
      lastParams = { ...lastParams, ...msg.params };
      const result = applyToSelection(lastParams);
      figma.ui.postMessage({ type: 'result', result });
      if (result.ok && result.successCount > 0) {
        figma.notify(`軌道曲線を ${result.successCount} 個の図形に適用しました`);
      }
      break;
    }
    case 'close':
      figma.closePlugin();
      break;
    default:
      break;
  }
};
