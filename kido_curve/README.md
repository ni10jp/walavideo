# 軌道曲線 / Kido Curve

**絶対に破綻しない、次世代のコーナースムージング。**
Next-generation corner smoothing that never breaks.

従来のスーパー楕円(Figma のコーナースムージング等)は「円弧+ベジェを角に貼り付ける」構造のため、
図形を大きく変形すると角同士の衝突で**カクついたり、スムージングが突然消えたり**します。
軌道曲線は輪郭全体を**曲率場の重ね合わせ**として定義します — 各角は外周に沿った「曲率の山」を
場に加算するだけで、曲線はその場の単一の積分として生成されます。角が接近すると山は
**足し合わさり**(凹凸は打ち消し合い)、水が合流するように滑らかな形が自然に現れます。

Conventional squircles paste an arc + bezier patch onto each corner, so heavy deformation
makes corners pop or lose their smoothing when they collide. Kido Curve instead defines the
whole outline as a *superposition of curvature bumps along the perimeter* — the curve is a
single integral of the summed field. Crowded corners simply *add* (opposite signs cancel),
so shapes merge like water instead of popping.

## 特徴 / Features

- 🌊 **水的合流** — 角同士が接近すると曲率の山が重なり合って融合。ピルは半円キャップ(s=0 なら数学的に厳密)に収束し、キャップ先端の曲率は途切れない
- 🫧 **表面張力** — 複雑な図形で半径を上げると、凸と凹の曲がりが打ち消し合って輪郭が滑らかな形に漸近する。接合点が辺に固着しない
- 🎯 **見かけ半径一定** — スムージング強度を変えても角の見た目の大きさが変わらない。スムージングは空間が不足しても消えない
- 💠 **全域 G2 連続** — 曲率が連続(クロソイド遷移)。ハイライトの折れが出ない
- 🔺 **あらゆる形状** — 長方形・ピル・多角形・星形(凹角)・円・開いた線画、頂点ごとの半径/スムージング指定
- 🛡️ **絶対に破綻しない** — NaN/重複点/共線点/スパイク/ゼロ面積、すべてガード済み(3言語×数千件のファズテストで担保)
- 📦 **ゼロ依存・純関数** — JavaScript / Python / Dart 公式実装。3実装の出力は 1e-9 で一致
- ⚙️ **移植可能** — [ALGORITHM.md](ALGORITHM.md) が正典仕様。Swift / Kotlin / Rust 等への移植は仕様書+fixtures で検証可能

## クイックスタート / Quick start

### JavaScript (Web)

```js
import { kidoCurve } from './js/kido-curve.js'; // zero-dependency ESM

const { svgPath } = kidoCurve({
  points: [[0, 0], [200, 0], [200, 100], [0, 100]],
  radius: 40,        // 見かけの角丸半径(頂点ごとの配列も可)
  smoothing: 0.6,    // 0 = 純円弧, 1 = 完全クロソイド
});
document.querySelector('path').setAttribute('d', svgPath);
```

### Python

```python
from kido_curve import kido_curve

res = kido_curve([(0, 0), (200, 0), (200, 100), (0, 100)],
                 radius=40, smoothing=0.6)
print(res.svg_path)        # SVG パス文字列
print(res.polyline)        # サンプル点列(matplotlib 等へ)
```

### Dart / Flutter

```dart
import 'package:kido_curve/kido_curve.dart';

final res = kidoCurve([[0, 0], [200, 0], [200, 100], [0, 100]],
    radius: 40, smoothing: 0.6);

// Flutter: commands をそのまま Path へ
final path = Path();
for (final c in res.commands) {
  switch (c.type) {
    case 'M': path.moveTo(c.x, c.y);
    case 'L': path.lineTo(c.x, c.y);
    case 'C': path.cubicTo(c.x1, c.y1, c.x2, c.y2, c.x, c.y);
    case 'Z': path.close();
  }
}
```

### Swift (macOS / Apple Silicon)

`swift/` に公式 Swift 実装(SwiftPM パッケージ `KidoCurve`)がある。JS フィクスチャと
最大偏差 1.1e-13 で一致(1e-9 保証を満たす)。WAlAVI のネイティブ描画で使う。

```swift
import KidoCurve
import CoreGraphics

// commands をそのまま CGPath へ
let path = kidoCGPath(
    points: [CGPoint(x: 0, y: 0), CGPoint(x: 200, y: 0),
             CGPoint(x: 200, y: 100), CGPoint(x: 0, y: 100)],
    radius: 40, smoothing: 0.6)

// もしくは中間表現(commands / svgPath / polyline / corners)を取得
let res = kidoCurve(points: [[0, 0], [200, 0], [200, 100], [0, 100]],
                    radius: 40, smoothing: 0.6)
let cg = res.cgPath
```

検証: `cd swift && swift run kido-validate`(fixtures/expected.json と照合)。

モバイル/デスクトップのネイティブ実装(Kotlin `Path`, Rust 等)も、
`commands`(M/L/C/Z)の中間表現と [ALGORITHM.md](ALGORITHM.md) に従えば同一出力を得られます。

## API

```
kidoCurve({ points, closed?, radius?, smoothing?, tension?, resolution? })
```

| オプション | 既定 | 説明 |
|---|---|---|
| `points` | — | 頂点列 `[[x,y], ...]`(JS は `{x,y}` も可) |
| `closed` | `true` | 閉パスか。`false` で線画(端点は丸めない) |
| `radius` | `0` | 見かけの角丸半径。頂点ごとの配列も可 |
| `smoothing` | `0.6` | 0 = 円弧のみ 〜 1 = 完全クロソイド。頂点ごとの配列も可 |
| `tension` | `0.25` | 水的合流の帯域幅。小さいほど硬く、大きいほど早くから柔らかく合流 |
| `resolution` | `10` | コーナーあたりのベジェ分割数(4–64) |
| `mode` | `'contain'` | `'contain'`: 元の多角形から絶対にはみ出さず、非飽和の辺は元の辺に密着(UI 向け)。`'flow'`: 表面張力優勢+**面積保存** — 半径を上げると閉図形は**等面積の円**へ、線は**一本の滑らかな曲線**へ漸近(表現向け。水滴のように辺の中央が膨らみ、枠には収まらない) |

戻り値: `svgPath`(d 文字列)/ `commands`(M/L/C/Z 配列)/ `polyline`(点列)/
`corners`(コーナーごとの実効半径・予算係数 f・apex・曲率サンプル)

## デモ / Demo

```
python -m http.server 8642      # リポジトリルートで
# → http://localhost:8642/demo/index.html
```

頂点ドラッグ、曲率コーム(G2 の可視化)、従来方式(硬い min)との比較、
高さをほぼ 0 まで潰す「圧縮アニメ(破綻テスト)」を搭載しています。

## Figma プラグイン / Figma plugin

[`figma-plugin/`](figma-plugin) に、選択した図形を軌道曲線ベースの Vector に
置き換えるローカル開発用プラグインがあります。Figma デスクトップで
**Plugins → Development → Import plugin from manifest…** から
`figma-plugin/manifest.json` を読み込んで使えます。詳細は
[figma-plugin/README.md](figma-plugin/README.md) を参照してください。

A local-dev Figma plugin lives in [`figma-plugin/`](figma-plugin) — it replaces
the selection with a Vector node outlined by Kido Curve. Load it via
**Plugins → Development → Import plugin from manifest…** in Figma desktop.
See [figma-plugin/README.md](figma-plugin/README.md) for details.

## 照合 / Validation

```
cd swift && swift run kido-validate  # JS フィクスチャと照合(maxΔ 1.1e-13)
```

## 仕組み(概要)/ How it works

1. **曲率場の重ね合わせ** — 各角は外周パラメータ u 上の「曲率の山」`κᵢ(u)`(台形プロファイル:
   クロソイド↑ → 円弧 → クロソイド↓)と「収縮の山」`σᵢ(u)`(角を切る分の経路短縮)を場に加算する。
   曲線は `p(u) = ∫ σ·e^{iθ} du, θ = ∫ Σκᵢ du` の単一積分。山が重なると曲率は加算され
   (凹凸は打ち消し)、水のように融合する
2. **閉形式の較正** — 孤立した角が出射エッジに厳密に着地するよう、収縮の深さ q を
   アフィン方程式で解く(s=0 では古典的円弧フィレットと厳密一致)。見かけ半径は
   円弧アペックス距離の閉形式 `c(Φ) = 2sin²(Φ/4)/cos(Φ/2)` に正規化
3. **対数空間 smin による予算配分** — 山の芯(プラトー+ランプ半分)がエッジを取り合うときだけ
   `f = exp(smin(smin(ln t_in, ln t_out, k), 0, k))` で C¹ 連続に縮む。飽和時は隣の山の
   ランプと厳密に補完し合い、ピルのキャップは曲率一定の円弧になる

詳細は [ALGORITHM.md](ALGORITHM.md) を参照。

## License

MIT
