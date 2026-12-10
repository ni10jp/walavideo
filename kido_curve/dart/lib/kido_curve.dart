/// 軌道曲線 / Kido Curve v2.0.0
/// ──────────────────────────────────────────────────────────────
/// 曲率場の重ね合わせ (curvature-field superposition) による
/// コーナースムージング。
///
/// 輪郭全体を、外周パラメータ u に沿った2つの場で定義する:
///   κ(u) = Σᵢ bumpᵢ(u)   … 曲率の場(各角は符号付きの「山」を加算)
///   σ(u) = 1 − Σᵢ dipᵢ(u) … 収縮の場(角を切る分だけ経路が縮む)
/// 曲線はこの場の積分として一度に生成される。角が孤立していれば古典的な
/// 角丸と一致し、接近すると山が重なって足し合わさり(凹凸は打ち消し合い)、
/// 水が合流するように merged した形になる。全域 G2 連続。
///
/// JS 版 (js/kido-curve.js) と同一アルゴリズム・同一出力。ゼロ依存。
/// Flutter では [KidoResult.commands] を Path にそのまま流し込める。
///
/// MIT License — Kido Curve contributors
library kido_curve;

import 'dart:math' as math;

const double _eps = 1e-9;
const double _passPhi = 1e-6;
const double _maxPhi = math.pi - 1e-9;
const double _maxT = 1e9;
const double _sigmaMin = 0.002; // 針状の角は本来 σ が非常に小さい
const double _qMax = 0.998;
const double _pinBeta = 6.0;

double _clamp(double v, double lo, double hi) => v < lo ? lo : (v > hi ? hi : v);
double _hypot(double a, double b) => math.sqrt(a * a + b * b);

/// C1 連続の多項式スムーズ最小値。|a−b| ≥ k では厳密に min(a,b)。
double smin(double a, double b, double k) {
  final h = math.max(k - (a - b).abs(), 0.0) / k;
  return math.min(a, b) - h * h * k * 0.25;
}

/// 台形プロファイル T(x), x ∈ [−1, 1]。ランプ幅は側別(流入 sIn・流出 sOut)。
/// ∫T dx = 2 − (sIn + sOut)/2
double _profileT(double x, double sIn, double sOut) {
  if (x <= -1 || x >= 1) return 0;
  if (x < -1 + sIn) return (x + 1) / sIn;
  if (x > 1 - sOut) return (1 - x) / sOut;
  return 1;
}

/// θ_unit(x) = ∫₋₁ˣ h·T — 区分 2 次の閉形式
double _thetaUnit(double x, double sIn, double sOut, double h, double phi) {
  if (x <= -1) return 0;
  if (x >= 1) return phi;
  if (x < -1 + sIn) return h * (x + 1) * (x + 1) / (2 * sIn);
  if (x <= 1 - sOut) return h * (x + 1 - sIn / 2);
  final u = 1 - x;
  return phi - h * u * u / (2 * sOut);
}

/// クロソイド対応の 2 次精度サブステップ積分。κ 一定なら厳密な円弧。
List<double> _stepIntegral(double d, double th1, double th2, double b,
    double wMid, double wSlope) {
  final km = (th2 - th1) / d;
  final thM = (th1 + th2) / 2 - b * d * d / 8;
  final hf = (th2 - th1) / 2;
  final sinc = hf.abs() < 1e-8 ? 1.0 : math.sin(hf) / hf;
  final cosM = math.cos(thM), sinM = math.sin(thM);
  final arc = d * sinc;
  final lat = b * d * d * d / 24;
  var dx = wMid * (arc * cosM - lat * sinM);
  var dy = wMid * (arc * sinM + lat * cosM);
  if (wSlope != 0) {
    final a = d / 2;
    final xk = km * a;
    final crs = xk.abs() < 1e-4
        ? 2 * km * a * a * a / 3
        : (2 / (km * km)) * (math.sin(xk) - xk * math.cos(xk));
    dx += wSlope * (-crs * sinM);
    dy += wSlope * (crs * cosM);
  }
  return [dx, dy];
}

/// 単位バンプ較正の結果。
class UnitBump {
  final double h, q, apexDist;
  const UnitBump(this.h, this.q, this.apexDist);
}

/// 単位バンプ較正(サポート半幅 = 1)。
/// σ の山の深さ q を「孤立した角の出口が出射エッジ上に乗る」よう
/// 閉形式(q に対するアフィン性)で解き、アペックス距離も得る。
UnitBump unitBump(double phi, double sIn, double sOut, int n) {
  final h = phi / (2 - (sIn + sOut) / 2);
  var p0x = 0.0, p0y = 0.0, pTx = 0.0, pTy = 0.0;
  var a0x = 0.0, a0y = 0.0, aTx = 0.0, aTy = 0.0;
  final maxStep = 1.6 / n;
  final xbps = [-1.0, -1.0 + sIn, 0.0, 1.0 - sOut, 1.0]..sort();
  final xbp = <double>[];
  for (final x in xbps) {
    if (xbp.isEmpty || x - xbp.last > 1e-12) xbp.add(x);
  }
  var xPrev = -1.0, thPrev = 0.0;
  for (var bi = 1; bi < xbp.length; bi++) {
    final xa = xbp[bi - 1], xb = xbp[bi];
    if (xb - xa < 1e-12) continue;
    final thB = _thetaUnit(xb, sIn, sOut, h, phi);
    // ceil は「ちょうど整数」の比になり得るため微小イプシロンで決定論化
    final m = _clamp(math.max(
      ((thB - _thetaUnit(xa, sIn, sOut, h, phi)).abs() / maxStep - 1e-9).ceil(),
      ((xb - xa) * n / 2 - 1e-9).ceil(),
    ).toDouble(), 1, 64).toInt();
    for (var j = 1; j <= m; j++) {
      final x = xa + (xb - xa) * j / m;
      final th = j == m ? thB : _thetaUnit(x, sIn, sOut, h, phi);
      final dx = x - xPrev;
      // 区間内部の 1/4・3/4 点から線形評価(境界の不連続を拾わない)
      final t1q = _profileT(xPrev + 0.25 * dx, sIn, sOut);
      final t3q = _profileT(xPrev + 0.75 * dx, sIn, sOut);
      final b2 = h * (t3q - t1q) / (0.5 * dx);
      final c0 = _stepIntegral(dx, thPrev, th, b2, 1, 0);
      final cT = _stepIntegral(dx, thPrev, th, b2,
          (t1q + t3q) / 2, (t3q - t1q) / (0.5 * dx));
      p0x += c0[0];
      p0y += c0[1];
      pTx += cT[0];
      pTy += cT[1];
      xPrev = x;
      thPrev = th;
    }
    if (xb.abs() < 1e-12) {
      a0x = p0x;
      a0y = p0y;
      aTx = pTx;
      aTy = pTy;
    }
  }
  final dxo = math.cos(phi), dyo = math.sin(phi);
  final e0x = -1 + p0x, e0y = p0y;
  final num = dxo * e0y - dyo * e0x;
  final den = dxo * pTy - dyo * pTx;
  var q = den.abs() < 1e-12 ? 0.0 : num / den;
  q = _clamp(q, 0, _qMax);
  final apx = -1 + a0x - q * aTx;
  final apy = a0y - q * aTy;
  return UnitBump(h, q, _hypot(apx, apy));
}

/// 描画コマンド(M / L / C / Z)。
class KidoCommand {
  final String type;
  final double x, y, x1, y1, x2, y2;
  const KidoCommand(this.type,
      {this.x = 0, this.y = 0, this.x1 = 0, this.y1 = 0, this.x2 = 0, this.y2 = 0});
}

/// 輪郭上のサンプル点。
class KidoSample {
  final double u, x, y, tangent, kappa;
  const KidoSample(this.u, this.x, this.y, this.tangent, this.kappa);
}

/// コーナーごとの詳細。
class KidoCorner {
  final int index;
  final double phi, radius, smoothing, f, dEff, rhoEff;
  final List<double> apex;
  final List<KidoSample> samples;
  const KidoCorner(this.index, this.phi, this.radius, this.smoothing, this.f,
      this.dEff, this.rhoEff, this.apex, this.samples);
}

/// 軌道曲線の生成結果。
class KidoResult {
  final String svgPath;
  final List<KidoCommand> commands;
  final List<List<double>> polyline;
  final List<KidoSample> samples;
  final List<KidoCorner> corners;
  final bool closed;
  const KidoResult(this.svgPath, this.commands, this.polyline, this.samples,
      this.corners, this.closed);
}

double _getParam(Object? p, int i, double def) {
  double v;
  if (p is num) {
    v = p.toDouble();
  } else if (p is List && p.isNotEmpty) {
    final e = p[i % p.length];
    if (e is num) {
      v = e.toDouble();
    } else {
      return def;
    }
  } else {
    return def;
  }
  return v.isFinite ? v : def;
}

/// 軌道曲線を生成する。
///
/// [mode]: `'contain'`(既定)= 元の多角形からはみ出さず各辺のどこかが元の
/// 辺に接する。`'flow'` = 表面張力優勢 — 半径を上げると閉図形は内接円へ、
/// 開パスは一本の滑らかな曲線へ漸近する(枠には収まらない)。
KidoResult kidoCurve(
  List<List<double>> points, {
  bool closed = true,
  Object radius = 0.0,
  Object smoothing = 0.6,
  double tension = 0.25,
  int resolution = 10,
  String mode = 'contain',
}) {
  final isFlow = mode == 'flow';
  // ── 入力サニタイズ ──
  final raw = <List<double>>[]; // [x, y, 元インデックス]
  for (var idx = 0; idx < points.length; idx++) {
    final p = points[idx];
    if (p.length < 2) continue;
    final px = p[0], py = p[1];
    if (!px.isFinite || !py.isFinite) continue;
    if (raw.isNotEmpty && _hypot(raw.last[0] - px, raw.last[1] - py) < _eps) continue;
    raw.add([px, py, idx.toDouble()]);
  }
  var isClosed = closed;
  if (isClosed) {
    while (raw.length > 1 &&
        _hypot(raw[0][0] - raw.last[0], raw[0][1] - raw.last[1]) < _eps) {
      raw.removeLast();
    }
    if (raw.length < 3) isClosed = false;
  }
  final n = raw.length;
  if (n == 0) return KidoResult('', const [], const [], const [], const [], false);
  if (n == 1) {
    final cmd = [KidoCommand('M', x: raw[0][0], y: raw[0][1])];
    return KidoResult(toSvgPath(cmd), cmd, [
      [raw[0][0], raw[0][1]]
    ], const [], const [], isClosed);
  }

  final k = tension.isFinite ? _clamp(tension, 1e-4, 2.0) : 0.25;
  var nres = resolution.clamp(4, 64);
  if (nres % 2 != 0) nres += 1;

  // ── 外周パラメータ ──
  final nE = isClosed ? n : n - 1;
  final eLen = List<double>.filled(nE, 0);
  final eDir = List<double>.filled(nE, 0);
  final cDirA = List<double>.filled(nE, 0); // 累積方向角(連続)
  final vU = List<double>.filled(n + 1, 0);
  for (var e = 0; e < nE; e++) {
    final a = raw[e], b = raw[(e + 1) % n];
    eLen[e] = _hypot(b[0] - a[0], b[1] - a[1]);
    eDir[e] = math.atan2(b[1] - a[1], b[0] - a[0]);
    vU[e + 1] = vU[e] + eLen[e];
  }
  final bigU = vU[nE];
  if (bigU < _eps) return KidoResult('', const [], const [], const [], const [], isClosed);
  cDirA[0] = eDir[0];
  for (var e = 1; e < nE; e++) {
    final a = raw[(e - 1 + n) % n], b = raw[e], c2 = raw[(e + 1) % n];
    final ax = b[0] - a[0], ay = b[1] - a[1];
    final bx = c2[0] - b[0], by = c2[1] - b[1];
    cDirA[e] = cDirA[e - 1] + math.atan2(ax * by - ay * bx, ax * bx + ay * by);
  }

  // ── コーナー解析 ──
  final corners = List<Map<String, double>?>.filled(n, null);
  final cornerIdx = List<int>.filled(n, 0);
  final iLo = isClosed ? 0 : 1;
  final iHi = isClosed ? n - 1 : n - 2;
  for (var i = iLo; i <= iHi; i++) {
    final p = raw[i], pp = raw[(i - 1 + n) % n], pn = raw[(i + 1) % n];
    final ax = p[0] - pp[0], ay = p[1] - pp[1];
    final bx = pn[0] - p[0], by = pn[1] - p[1];
    final la = _hypot(ax, ay), lb = _hypot(bx, by);
    if (la < _eps || lb < _eps) continue;
    final cross = (ax * by - ay * bx) / (la * lb);
    final dot = (ax * bx + ay * by) / (la * lb);
    var phi = math.atan2(cross.abs(), dot);
    if (phi < _passPhi) continue;
    phi = math.min(phi, _maxPhi);
    final r = math.max(0.0, _getParam(radius, p[2].toInt(), 0.0));
    var s = _clamp(_getParam(smoothing, p[2].toInt(), 0.6), 0.0, 1.0);
    if (r <= 0) continue;
    var unit = unitBump(phi, s, s, nres);
    // 実現可能性融解: 針状の角(Φ→π)では高いスムージングが幾何学的に
    // 成立しない(必要な収縮 q > 1)。その角度で成立する最大の
    // スムージングまで連続的に引き下げる
    if (unit.q >= _qMax - 1e-9 && s > 0) {
      var lo = 0.0, hi = s;
      for (var it = 0; it < 20; it++) {
        final mid = (lo + hi) / 2;
        if (unitBump(phi, mid, mid, nres).q >= _qMax - 1e-9) {
          hi = mid;
        } else {
          lo = mid;
        }
      }
      s = lo;
      unit = unitBump(phi, s, s, nres);
    }
    if (!(unit.apexDist > 1e-300)) continue;
    final sq = math.sin(phi / 4);
    final cApex = 2 * sq * sq / math.cos(phi / 2);
    // 流動モードでは D = r(一様な広がり)— 針状の角での正規化爆発を防ぐ
    final dSup = isFlow ? r : r * cApex / unit.apexDist;
    if (!dSup.isFinite || dSup <= 0) continue;
    cornerIdx[i] = p[2].toInt();
    corners[i] = {
      'u': vU[i],
      'sign': cross >= 0 ? 1.0 : -1.0,
      'phi': phi, 's': s, 'r': r,
      'sIn': s, 'sOut': s,
      'h': unit.h, 'q': unit.q,
      'g': 0.0, // 第2収縮基底 T(1−T) の係数(大域アンカー解が決める)
      'o': 0.0, // 第3収縮基底 T·x(奇関数)の係数(同上)
      'D': dSup, 'Deff': dSup, 'f': 1.0,
    };
  }

  // ── 水的予算配分・第1パス:融解判定用の余裕比 ──
  double lt(double t) => math.log(_clamp(t, 1e-12, _maxT));
  final tEdge = List<double>.filled(nE, _maxT);
  void calcTEdge() {
    for (var e = 0; e < nE; e++) {
      final cA = corners[e], cB = corners[(e + 1) % n];
      final wallA = !isClosed && e == 0;
      final wallB = !isClosed && e == nE - 1;
      if (isFlow && !wallA && !wallB) {
        tEdge[e] = _maxT;
        continue; // 流動モード: 壁以外は無制約
      }
      // contain: バンプの支持幅同士は決して重ならない(需要 = 支持幅全体)。
      // 飽和時の先端接触は大域アンカー解が実現する(スムージングは不変)
      final dA = cA != null ? cA['D']! : 0.0;
      final dB = cB != null ? cB['D']! : 0.0;
      final demand = dA + dB;
      tEdge[e] = demand < _eps ? _maxT : math.min(eLen[e] / demand, _maxT);
    }
  }

  calcTEdge();
  // スムージングは決して融解しない。飽和時の隙間ゼロ(全エッジ接触)は
  // 後段の「大域アンカー解」が収縮基底の調整で保証する

  // ── 水的予算配分・第2パス:スケール係数 f と実効サポート ──
  final active = <Map<String, double>>[];
  final activeIdx = <int>[];
  for (var i = iLo; i <= iHi; i++) {
    final c = corners[i];
    if (c == null) continue;
    final eIn = isClosed ? (i - 1 + nE) % nE : i - 1;
    final eOut = i;
    final tIn = tEdge[eIn];
    final tOut = tEdge[eOut];
    // 芯の予算(t)に加え、支持幅が隣の頂点を越えない制約(1.2·E/D)も課す。
    // 流動モードでは課さない
    final a = smin(lt(tIn), lt(tOut), k);
    var v = a;
    if (!isFlow) {
      final b = smin(
          lt(1.2 * eLen[eIn] / c['D']!), lt(1.2 * eLen[eOut] / c['D']!), k);
      v = smin(a, b, k);
    }
    c['f'] = _clamp(math.exp(smin(v, 0, k)), 0, 1);
    c['Deff'] = math.min(c['D']! * c['f']!, 0.49 * bigU);
    if (c['Deff']! > 1e-12) {
      active.add(c);
      activeIdx.add(cornerIdx[i]);
    } else {
      corners[i] = null;
    }
  }

  // ── 場の評価 ──
  double wrap(double du) {
    if (!isClosed) return du;
    var d = du.remainder(bigU);
    if (d > bigU / 2) d -= bigU;
    if (d < -bigU / 2) d += bigU;
    return d;
  }

  List<double> field(double u) {
    var kap = 0.0, deficit = 0.0, cov = 0.0;
    for (final c in active) {
      final x = wrap(u - c['u']!) / c['Deff']!;
      // 境界には 1e-9 マージン(言語間の超越関数 1ulp 差の決定論化)
      if (x <= -1 + 1e-9 || x >= 1 - 1e-9) continue;
      final t = _profileT(x, c['sIn']!, c['sOut']!);
      kap += c['sign']! * c['h']! * t / c['Deff']!;
      deficit += c['q']! * t + c['g']! * t * (1 - t) + c['o']! * t * x;
      cov += t;
    }
    // 流動モード: 深い重なりでは収縮を被覆で平均化(飽和)する
    if (isFlow && cov > 1) deficit /= cov;
    return [kap, deficit, cov];
  }

  // atEnd: 区間の終端として(=左側のエッジで)評価するとき true。
  // 山の中心 u = 頂点ちょうど(du=0)では、参照エッジと「通過済み」判定を
  // 一致させないと θ が ±Φ/2 逆側に跳ぶ
  double thetaAt(double u, int eIdx, bool atEnd) {
    var th = cDirA[eIdx];
    for (final c in active) {
      final du = wrap(u - c['u']!);
      final x = du / c['Deff']!;
      if (x <= -1 + 1e-9 || x >= 1 - 1e-9) continue;
      final prog = _thetaUnit(x, c['sIn']!, c['sOut']!, c['h']!, c['phi']!);
      final passed = du > 0 || (du == 0 && !atEnd);
      th += c['sign']! * (prog - (passed ? c['phi']! : 0));
    }
    return th;
  }

  // 流動モードは深い重なりが常態なので床を高くして曲率の暴発を防ぐ
  double sigmaOf(double deficit) => isFlow
      ? 1 - smin(deficit, 1 - 0.15, 0.2)
      : 1 - smin(deficit, 1 - _sigmaMin, 0.02);

  // ── ブレークポイント収集 ──
  var bps = <double>[for (var i = 0; i < n; i++) vU[i]];
  if (!isClosed) bps.add(bigU);
  for (final c in active) {
    final rIn = c['sIn']! * c['Deff']!;
    final rOut = c['sOut']! * c['Deff']!;
    for (final off in [-c['Deff']!, -(c['Deff']! - rIn), c['Deff']! - rOut, c['Deff']!]) {
      bps.add(c['u']! + off);
    }
  }
  if (isClosed) {
    // 範囲内の値は mod を通さない(FP 誤差が頂点位置をずらすのを防ぐ)
    bps = bps
        .map((u) => (u >= 0 && u < bigU) ? u : ((u.remainder(bigU)) + bigU).remainder(bigU))
        .toList();
  } else {
    bps = bps.map((u) => _clamp(u, 0, bigU)).toList();
  }
  bps.sort();
  final bp = <double>[];
  for (final u in bps) {
    if (bp.isEmpty || u - bp.last > 1e-9) bp.add(u);
  }
  // ブレークポイントを頂点位置へ厳密スナップ
  {
    var vi = 0;
    for (var j = 0; j < bp.length; j++) {
      while (vi < n && vU[vi] < bp[j] - 1e-9) {
        vi++;
      }
      if (vi < n && (vU[vi] - bp[j]).abs() <= 1e-9) bp[j] = vU[vi];
    }
  }
  if (isClosed) {
    bp.add(bigU);
  } else if (bp.last < bigU - 1e-9) {
    bp.add(bigU);
  }

  // ── 大域積分 ──
  final su = <double>[], sxA = <double>[], syA = <double>[];
  final sth = <double>[], ssig = <double>[], skap = <double>[], scov = <double>[];
  final spx = <double>[], spy = <double>[];

  int edgeIndexOf(double u) {
    var lo = 0, hi = nE - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (vU[mid] <= u + 1e-12) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  List<double> polyAt(double u) {
    final e = edgeIndexOf(u);
    final t = u - vU[e];
    final a = raw[e];
    return [a[0] + math.cos(eDir[e]) * t, a[1] + math.sin(eDir[e]) * t];
  }

  double uGuard(double u) => math.min(u, bigU - 1e-9);

  final maxStep = 1.6 / nres;
  // contain: 位置は係数に対して厳密にアフィン。基底を分離して積算し、
  // 後段で「曲線が全エッジに接する」条件から解く。flow は σ を直接積分
  final mAct = active.length;
  final baseX = <double>[0], baseY = <double>[0];
  final basX = <List<double>>[], basY = <List<double>>[];
  final basRX = <List<double>>[], basRY = <List<double>>[];
  final basOX = <List<double>>[], basOY = <List<double>>[];
  if (!isFlow) {
    for (var i = 0; i < mAct; i++) {
      basX.add([0]); basY.add([0]);
      basRX.add([0]); basRY.add([0]);
      basOX.add([0]); basOY.add([0]);
    }
  }
  final cAcc = List.generate(mAct, (_) => List<double>.filled(6, 0));
  List<double> profOf(double uu, Map<String, double> c) {
    final x = wrap(uu - c['u']!) / c['Deff']!;
    if (x <= -1 + 1e-9 || x >= 1 - 1e-9) return const [0, 0];
    return [_profileT(x, c['sIn']!, c['sOut']!), x];
  }

  var px = 0.0, py = 0.0;
  {
    final th0 = thetaAt(0, edgeIndexOf(0), false);
    final f0 = field(0);
    final p0 = polyAt(0);
    su.add(0);
    sxA.add(0);
    syA.add(0);
    sth.add(th0);
    ssig.add(sigmaOf(f0[1]));
    skap.add(f0[0]);
    scov.add(f0[2]);
    spx.add(p0[0]);
    spy.add(p0[1]);
  }
  for (var b = 1; b < bp.length; b++) {
    final ua = bp[b - 1], ub = bp[b];
    if (ub - ua < 1e-12) continue;
    // θ は「この区間が乗るエッジ」で評価する(区間は頂点を跨がない)。
    // バンプの無い鋭角頂点では θ が頂点で不連続に跳ぶのが正しい
    final eInt = edgeIndexOf(uGuard(ua + (ub - ua) / 2));
    final thA = thetaAt(uGuard(ua), eInt, false); // 区間の始端(右側)
    final thB = thetaAt(uGuard(ub), eInt, true);  // 区間の終端(左側)
    var duMax = double.infinity;
    var covers = 0;
    final uMid0 = (ua + ub) / 2;
    for (final c in active) {
      // 相対マージン: 隣接バンプ中間の直線区間は構成上ちょうど等号に
      // なるため、FP の 1ulp 差でフリップしないよう僅かに厳しく判定
      if (wrap(uMid0 - c['u']!).abs() <=
          c['Deff']! + (ub - ua) / 2 - 1e-6 * c['Deff']!) {
        duMax = math.min(duMax, 2 * c['Deff']! / nres);
        covers++;
      }
    }
    if (covers >= 2) duMax /= 3;
    final m = _clamp(math.max(
      ((thB - thA).abs() / maxStep - 1e-9).ceil(),
      duMax < double.infinity ? ((ub - ua) / duMax - 1e-9).ceil() : 1,
    ).toDouble(), 1, 64).toInt();
    var thPrev = thA;
    for (var j = 1; j <= m; j++) {
      final u1 = su.last;
      final u2 = ua + (ub - ua) * j / m;
      final du = u2 - u1;
      final g2 = uGuard(u2);
      final th1 = thPrev;
      final th2 = j == m ? thB : thetaAt(g2, eInt, true);
      final f2 = field(g2);
      final g1q = uGuard(u1 + 0.25 * du);
      final g3q = uGuard(u1 + 0.75 * du);
      final f1q = field(g1q);
      final f3q = field(g3q);
      final b2 = (f3q[0] - f1q[0]) / (0.5 * du);
      if (isFlow) {
        final sig1q = sigmaOf(f1q[1]), sig3q = sigmaOf(f3q[1]);
        final dp = _stepIntegral(du, th1, th2, b2,
            (sig1q + sig3q) / 2, (sig3q - sig1q) / (0.5 * du));
        px += dp[0];
        py += dp[1];
      } else {
        final b0 = _stepIntegral(du, th1, th2, b2, 1, 0);
        px += b0[0];
        py += b0[1];
        for (var ci = 0; ci < mAct; ci++) {
          final c = active[ci];
          final p1v = profOf(g1q, c);
          final p3v = profOf(g3q, c);
          final t1 = p1v[0], x1 = p1v[1];
          final t3 = p3v[0], x3 = p3v[1];
          if (t1 != 0 || t3 != 0) {
            final acc = cAcc[ci];
            final bi = _stepIntegral(du, th1, th2, b2,
                (t1 + t3) / 2, (t3 - t1) / (0.5 * du));
            acc[0] += bi[0];
            acc[1] += bi[1];
            final r1 = t1 * (1 - t1), r3 = t3 * (1 - t3);
            final ri = _stepIntegral(du, th1, th2, b2,
                (r1 + r3) / 2, (r3 - r1) / (0.5 * du));
            acc[2] += ri[0];
            acc[3] += ri[1];
            final o1 = t1 * x1, o3 = t3 * x3;
            final oi = _stepIntegral(du, th1, th2, b2,
                (o1 + o3) / 2, (o3 - o1) / (0.5 * du));
            acc[4] += oi[0];
            acc[5] += oi[1];
          }
        }
      }
      final p2 = polyAt(g2);
      su.add(u2);
      sxA.add(px);
      syA.add(py);
      sth.add(th2);
      ssig.add(sigmaOf(f2[1]));
      skap.add(f2[0]);
      scov.add(f2[2]);
      spx.add(p2[0]);
      spy.add(p2[1]);
      if (!isFlow) {
        baseX.add(px);
        baseY.add(py);
        for (var ci = 0; ci < mAct; ci++) {
          final acc = cAcc[ci];
          basX[ci].add(acc[0]);
          basY[ci].add(acc[1]);
          basRX[ci].add(acc[2]);
          basRY[ci].add(acc[3]);
          basOX[ci].add(acc[4]);
          basOY[ci].add(acc[5]);
        }
      }
      thPrev = th2;
    }
  }
  final mLast = su.length - 1;

  // ── 大域アンカー解(contain)──
  // 各エッジの「被覆が最小のサンプル」がそのエッジの直線上に乗るよう、
  // 収縮基底の係数を正則化付き最小二乗で解く
  if (!isFlow && mAct > 0) {
    var aJ = 0;
    for (var j = 1; j <= mLast; j++) {
      if (scov[j] < scov[aJ] - 1e-12) aJ = j;
    }
    final bestJ = List<int>.filled(nE, -1);
    for (var j = 0; j <= mLast; j++) {
      final e = edgeIndexOf(uGuard(math.max(su[j], 1e-12)));
      final mid = (vU[e] + vU[e + 1]) / 2;
      final bj = bestJ[e];
      if (bj < 0 ||
          scov[j] < scov[bj] - 1e-12 ||
          ((scov[j] - scov[bj]).abs() <= 1e-12 &&
              (su[j] - mid).abs() < (su[bj] - mid).abs())) {
        bestJ[e] = j;
      }
    }
    final nUnk = 3 * mAct;
    final ata = List.generate(nUnk, (_) => List<double>.filled(nUnk, 0));
    final atr = List<double>.filled(nUnk, 0);
    final coeff = List<double>.filled(nUnk, 0);
    void addRow(double rhs) {
      var mx = 0.0;
      for (var ci = 0; ci < nUnk; ci++) {
        mx = math.max(mx, coeff[ci].abs());
      }
      if (mx < 1e-12) return;
      final r2 = rhs / mx;
      for (var ci = 0; ci < nUnk; ci++) {
        coeff[ci] /= mx;
      }
      for (var ci = 0; ci < nUnk; ci++) {
        if (coeff[ci] == 0) continue;
        atr[ci] += coeff[ci] * r2;
        final row = ata[ci];
        for (var cj = 0; cj < nUnk; cj++) {
          if (coeff[cj] != 0) row[cj] += coeff[ci] * coeff[cj];
        }
      }
    }

    for (var e = 0; e < nE; e++) {
      final je = bestJ[e];
      if (je < 0 || eLen[e] < _eps) continue;
      final dxe = math.cos(eDir[e]), dye = math.sin(eDir[e]);
      for (var ci = 0; ci < mAct; ci++) {
        coeff[ci] = dxe * (basY[ci][je] - basY[ci][aJ]) -
            dye * (basX[ci][je] - basX[ci][aJ]);
        coeff[mAct + ci] = dxe * (basRY[ci][je] - basRY[ci][aJ]) -
            dye * (basRX[ci][je] - basRX[ci][aJ]);
        coeff[2 * mAct + ci] = dxe * (basOY[ci][je] - basOY[ci][aJ]) -
            dye * (basOX[ci][je] - basOX[ci][aJ]);
      }
      final rx = (spx[aJ] - raw[e][0]) + (baseX[je] - baseX[aJ]);
      final ry = (spy[aJ] - raw[e][1]) + (baseY[je] - baseY[aJ]);
      addRow(dxe * ry - dye * rx);
    }
    if (isClosed) {
      for (final comp in [0, 1]) {
        for (var ci = 0; ci < mAct; ci++) {
          coeff[ci] = comp == 0 ? basX[ci][mLast] : basY[ci][mLast];
          coeff[mAct + ci] = comp == 0 ? basRX[ci][mLast] : basRY[ci][mLast];
          coeff[2 * mAct + ci] = comp == 0 ? basOX[ci][mLast] : basOY[ci][mLast];
        }
        addRow(comp == 0 ? baseX[mLast] : baseY[mLast]);
      }
    }
    const lamQ = 1e-4, lamG = 1e-3;
    final wSol = List<double>.filled(nUnk, 0);
    for (var ci = 0; ci < mAct; ci++) {
      ata[ci][ci] += lamQ;
      atr[ci] += lamQ * active[ci]['q']!;
      wSol[ci] = active[ci]['q']!;
      ata[mAct + ci][mAct + ci] += lamG;
      ata[2 * mAct + ci][2 * mAct + ci] += lamG;
    }
    // ガウス消去(部分ピボット)
    {
      final a2 = ata.map((row) => List<double>.from(row)).toList();
      final b2v = List<double>.from(atr);
      var okSolve = true;
      for (var col = 0; col < nUnk; col++) {
        var piv = col;
        for (var r3 = col + 1; r3 < nUnk; r3++) {
          if (a2[r3][col].abs() > a2[piv][col].abs()) piv = r3;
        }
        if (a2[piv][col].abs() < 1e-14) {
          okSolve = false;
          break;
        }
        if (piv != col) {
          final tmp = a2[piv];
          a2[piv] = a2[col];
          a2[col] = tmp;
          final tb = b2v[piv];
          b2v[piv] = b2v[col];
          b2v[col] = tb;
        }
        for (var r3 = col + 1; r3 < nUnk; r3++) {
          final fmul = a2[r3][col] / a2[col][col];
          if (fmul == 0) continue;
          for (var c3 = col; c3 < nUnk; c3++) {
            a2[r3][c3] -= fmul * a2[col][c3];
          }
          b2v[r3] -= fmul * b2v[col];
        }
      }
      if (okSolve) {
        for (var r3 = nUnk - 1; r3 >= 0; r3--) {
          var acc2 = b2v[r3];
          for (var c3 = r3 + 1; c3 < nUnk; c3++) {
            acc2 -= a2[r3][c3] * wSol[c3];
          }
          wSol[r3] = acc2 / a2[r3][r3];
        }
      }
    }
    // トラストリージョン: min σ ≥ 0.02 と封じ込め非悪化を満たす最大 α
    final qPrior = [for (final c in active) c['q']!];
    void applyW(double alpha) {
      for (var ci = 0; ci < mAct; ci++) {
        final c = active[ci];
        final qv = wSol[ci].isFinite ? wSol[ci] : qPrior[ci];
        final gv = wSol[mAct + ci].isFinite ? wSol[mAct + ci] : 0.0;
        final ov = wSol[2 * mAct + ci].isFinite ? wSol[2 * mAct + ci] : 0.0;
        c['q'] = _clamp(qPrior[ci] + alpha * (qv - qPrior[ci]), 0, _qMax);
        c['g'] = _clamp(alpha * gv, -2, 2);
        c['o'] = _clamp(alpha * ov, -2, 2);
      }
    }

    List<double> rawAnchor() {
      var xx = baseX[aJ], yy = baseY[aJ];
      for (var ci = 0; ci < mAct; ci++) {
        final c = active[ci];
        xx -= c['q']! * basX[ci][aJ] + c['g']! * basRX[ci][aJ] + c['o']! * basOX[ci][aJ];
        yy -= c['q']! * basY[ci][aJ] + c['g']! * basRY[ci][aJ] + c['o']! * basOY[ci][aJ];
      }
      return [xx, yy];
    }

    double maxOutward() {
      final anchor = rawAnchor();
      var worst = -double.infinity;
      for (var j = 0; j <= mLast; j++) {
        var xx = baseX[j], yy = baseY[j];
        for (var ci = 0; ci < mAct; ci++) {
          final c = active[ci];
          xx -= c['q']! * basX[ci][j] + c['g']! * basRX[ci][j] + c['o']! * basOX[ci][j];
          yy -= c['q']! * basY[ci][j] + c['g']! * basRY[ci][j] + c['o']! * basOY[ci][j];
        }
        final ax2 = xx - anchor[0] + spx[aJ];
        final ay2 = yy - anchor[1] + spy[aJ];
        var inside = false;
        var minD = double.infinity;
        var j2 = n - 1;
        for (var i2 = 0; i2 < n; i2++) {
          final xi = raw[i2][0], yi = raw[i2][1];
          final xj = raw[j2][0], yj = raw[j2][1];
          if ((yi > ay2) != (yj > ay2) &&
              ax2 < (xj - xi) * (ay2 - yi) / (yj - yi) + xi) {
            inside = !inside;
          }
          final ddx = xj - xi, ddy = yj - yi;
          final l2 = ddx * ddx + ddy * ddy;
          final tt = _clamp(l2 > 0 ? ((ax2 - xi) * ddx + (ay2 - yi) * ddy) / l2 : 0, 0, 1);
          minD = math.min(minD, _hypot(ax2 - (xi + tt * ddx), ay2 - (yi + tt * ddy)));
          j2 = i2;
        }
        final d = inside ? -minD : minD;
        if (d > worst) worst = d;
      }
      return worst;
    }

    double minSigma() {
      var mn = double.infinity;
      for (var j = 0; j <= mLast; j++) {
        if (scov[j] < 1e-12) continue;
        final f = field(j == 0 ? 0 : uGuard(su[j]));
        mn = math.min(mn, 1 - f[1]);
      }
      return mn;
    }

    final tolOut = math.max(0.05, 1e-4 * bigU);
    applyW(0);
    final outPrior = maxOutward();
    bool feasible() =>
        minSigma() >= 0.02 && maxOutward() <= math.max(outPrior, 0) + tolOut;
    applyW(1);
    if (!feasible()) {
      var lo2 = 0.0, hi2 = 1.0;
      for (var it = 0; it < 12; it++) {
        final mid2 = (lo2 + hi2) / 2;
        applyW(mid2);
        if (feasible()) {
          lo2 = mid2;
        } else {
          hi2 = mid2;
        }
      }
      applyW(lo2);
    }
    // 位置と σ を解いた係数で確定
    for (var j = 0; j <= mLast; j++) {
      var xx = baseX[j], yy = baseY[j];
      for (var ci = 0; ci < mAct; ci++) {
        final c = active[ci];
        xx -= c['q']! * basX[ci][j] + c['g']! * basRX[ci][j] + c['o']! * basOX[ci][j];
        yy -= c['q']! * basY[ci][j] + c['g']! * basRY[ci][j] + c['o']! * basOY[ci][j];
      }
      sxA[j] = xx;
      syA[j] = yy;
      final f = field(j == 0 ? 0 : uGuard(su[j]));
      ssig[j] = math.max(1e-6, 1 - f[1]);
    }
  } else if (!isFlow) {
    for (var j = 0; j <= mLast; j++) {
      sxA[j] = baseX[j];
      syA[j] = baseY[j];
    }
  }

  // ── 閉合補正とソフトピン ──
  double corrX, corrY;
  if (isClosed) {
    corrX = -(sxA[mLast] - sxA[0]) / bigU;
    corrY = -(syA[mLast] - syA[0]) / bigU;
  } else {
    // 開パス: 始点ピン適用後の座標系で終点残差を測る
    corrX = (spx[mLast] - (sxA[mLast] + (spx[0] - sxA[0]))) / bigU;
    corrY = (spy[mLast] - (syA[mLast] + (spy[0] - syA[0]))) / bigU;
  }
  for (var j = 0; j <= mLast; j++) {
    sxA[j] += corrX * su[j];
    syA[j] += corrY * su[j];
  }
  double tx, ty;
  if (isClosed) {
    var wSum = 0.0, wx = 0.0, wy = 0.0;
    for (var j = 1; j <= mLast; j++) {
      final w = math.exp(-_pinBeta * scov[j]) * (su[j] - su[j - 1]);
      wSum += w;
      wx += w * (spx[j] - sxA[j]);
      wy += w * (spy[j] - syA[j]);
    }
    tx = wSum > 0 ? wx / wSum : 0.0;
    ty = wSum > 0 ? wy / wSum : 0.0;
  } else {
    tx = spx[0] - sxA[0];
    ty = spy[0] - syA[0];
  }
  for (var j = 0; j <= mLast; j++) {
    sxA[j] += tx;
    syA[j] += ty;
  }

  // ── 流動モード: 面積保存(水の非圧縮性)──
  // 外周の縮みで面積が痩せないよう、生成曲線を面積中心まわりに一様スケール
  // して元の多角形と同じ面積に合わせる。スケールは線形写像なので
  // 接線・閉合・G2 はすべて保たれる
  var areaScale = 1.0;
  if (isFlow && isClosed) {
    var aC = 0.0, gx = 0.0, gy = 0.0, aP = 0.0;
    for (var j = 0; j < mLast; j++) {
      final cr = sxA[j] * syA[j + 1] - sxA[j + 1] * syA[j];
      aC += cr;
      gx += (sxA[j] + sxA[j + 1]) * cr;
      gy += (syA[j] + syA[j + 1]) * cr;
    }
    for (var i = 0; i < n; i++) {
      final a = raw[i], b2 = raw[(i + 1) % n];
      aP += a[0] * b2[1] - b2[0] * a[1];
    }
    if (aC.abs() > 1e-9) {
      final cx0 = gx / (3 * aC);
      final cy0 = gy / (3 * aC);
      areaScale = math.sqrt(_clamp(aP / aC, 0.0625, 16)); // 安全網 [0.25, 4]
      for (var j = 0; j <= mLast; j++) {
        sxA[j] = cx0 + (sxA[j] - cx0) * areaScale;
        syA[j] = cy0 + (syA[j] - cy0) * areaScale;
      }
    }
  }

  // ── 出力: ベジェ列(補正後の実接線を使用 → G1 厳密)──
  final tanAng = List<double>.filled(mLast + 1, 0);
  for (var j = 0; j <= mLast; j++) {
    final vx = ssig[j] * math.cos(sth[j]) + corrX;
    final vy = ssig[j] * math.sin(sth[j]) + corrY;
    tanAng[j] = math.atan2(vy, vx);
  }
  final cmds = <KidoCommand>[KidoCommand('M', x: sxA[0], y: syA[0])];
  final poly = <List<double>>[
    [sxA[0], syA[0]]
  ];
  for (var j = 1; j <= mLast; j++) {
    final ax = sxA[j - 1], ay = syA[j - 1], bx2 = sxA[j], by2 = syA[j];
    final chord = _hypot(bx2 - ax, by2 - ay);
    if (chord < 1e-12) continue;
    var dth = tanAng[j] - tanAng[j - 1];
    while (dth > math.pi) {
      dth -= 2 * math.pi;
    }
    while (dth < -math.pi) {
      dth += 2 * math.pi;
    }
    final adth = dth.abs();
    // 場が無い区間は厳密に直線(鋭角頂点の接線ジャンプは L-L の角として正しい)
    if (scov[j] < 1e-12 && scov[j - 1] < 1e-12) {
      cmds.add(KidoCommand('L', x: bx2, y: by2));
    } else {
      final ratio =
          adth < 1e-6 ? 1 / 3 : (4 / 3) * math.tan(adth / 4) / (2 * math.sin(adth / 2));
      final hl = chord * ratio;
      cmds.add(KidoCommand('C',
          x1: ax + hl * math.cos(tanAng[j - 1]),
          y1: ay + hl * math.sin(tanAng[j - 1]),
          x2: bx2 - hl * math.cos(tanAng[j]),
          y2: by2 - hl * math.sin(tanAng[j]),
          x: bx2,
          y: by2));
    }
    poly.add([bx2, by2]);
  }
  if (isClosed) cmds.add(const KidoCommand('Z'));

  // ── サンプルとコーナー情報 ──
  final samples = <KidoSample>[
    for (var j = 0; j <= mLast; j++)
      KidoSample(su[j], sxA[j], syA[j], tanAng[j],
          ssig[j] > 1e-12 ? skap[j] / ssig[j] / areaScale : 0)
  ];
  final cornerOut = <KidoCorner>[];
  for (var ci = 0; ci < active.length; ci++) {
    final c = active[ci];
    var jA = 0;
    var best = double.infinity;
    for (var j = 0; j <= mLast; j++) {
      final d = wrap(su[j] - c['u']!).abs();
      if (d < best) {
        best = d;
        jA = j;
      }
    }
    final kapA = samples[jA].kappa.abs();
    cornerOut.add(KidoCorner(
      activeIdx[ci],
      c['sign']! * c['phi']!,
      c['r']!,
      c['s']!,
      c['f']!,
      c['Deff']!,
      kapA > 1e-12 ? 1 / kapA : double.infinity,
      [sxA[jA], syA[jA]],
      samples.where((sm) => wrap(sm.u - c['u']!).abs() <= c['Deff']! + 1e-9).toList(),
    ));
  }

  return KidoResult(toSvgPath(cmds), cmds, poly, samples, cornerOut, isClosed);
}

/// commands 配列を SVG パス文字列に変換する。
String toSvgPath(List<KidoCommand> commands, {int precision = 6}) {
  String f(double v) {
    var s = v.toStringAsFixed(precision);
    if (s.contains('.')) {
      s = s.replaceFirst(RegExp(r'\.?0+$'), '');
    }
    return s;
  }

  final sb = StringBuffer();
  for (final c in commands) {
    switch (c.type) {
      case 'M':
        sb.write('M${f(c.x)} ${f(c.y)}');
      case 'L':
        sb.write('L${f(c.x)} ${f(c.y)}');
      case 'C':
        sb.write('C${f(c.x1)} ${f(c.y1)} ${f(c.x2)} ${f(c.y2)} ${f(c.x)} ${f(c.y)}');
      case 'Z':
        sb.write('Z');
    }
  }
  return sb.toString();
}
