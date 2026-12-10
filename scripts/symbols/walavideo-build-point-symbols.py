#!/usr/bin/env python3
"""パスの点の種類(制御点なし・対称な接線・接線・独立)のカスタムシンボルを作る。

Appleの手順(HIG: SF Symbols「Custom symbols」)に従い、SF Symbolsアプリが書き出す v7 テンプレート
(`sfsymbols export beziercurve`)の注釈・ガイド・余白の構造をそのまま使い、3つのマスター
(Ultralight-S・Regular-S・Black-S)の輪郭だけを置き換える。Xcodeは、残りの6つのウェイトと
2つのスケールを、この3つの補間で作る。そのため、3つのマスターは同じ点・コマンドの構成にする。

見た目は、システムの `beziercurve` と同じ語彙(点＝輪の形、制御点＝塗りの丸、制御線＝丸い端の線)で、
点を通るパスそのものも描く。制御点のない点は直線の折れ、制御点のある点は、その制御点を持つ3次ベジェ曲線。
線幅は同じテンプレートのウェイトから取る。

使い方: python3 walavideo-build-point-symbols.py <出力先のAssets.xcassets>
"""
import math
import os
import re
import subprocess
import sys
import tempfile

SFSYMBOLS = "/Applications/SF Symbols.app/Contents/Executables/sfsymbols"
# 100ptのSmallでの、システムの `beziercurve` の各マスターから測った寸法。
# 点の輪の中心線の半径、線幅、制御点の丸の半径、曲線の端の正方形(外側と内側の半辺)。
MASTERS = {
    "Ultralight-S": {"stroke": 2.15, "ring": 7.07, "dot": 3.7},
    "Regular-S": {"stroke": 5.75, "ring": 7.1, "dot": 5.45},
    "Black-S": {"stroke": 9.55, "ring": 7.6, "dot": 8.0},
}
BEARING = 4.5          # 左右の余白
CENTER_Y = -35.2295    # Smallのcap heightの中央(baselineから上)
KAPPA = 0.5522847498307936

STEPS = 14             # 曲線を短い線に分ける数(どのマスターでも同じ)
# 名前: パスの片側ずつの3次ベジェ [(点, 制御点1, 制御点2, 先)] と、制御点の印を置く位置。
# 座標は点(輪の中心)が原点、yは下向き。制御点1が、その側の制御点そのもの。
SYMBOLS = {
    "walavideo.point.straight": {
        "pieces": [((0, 0), (-11, 7), (-21, 14), (-32, 21)), ((0, 0), (11, 7), (21, 14), (32, 21))],
        "dots": [],
    },
    "walavideo.point.mirrored": {
        "pieces": [((0, 0), (-30, 0), (-38, 8), (-38, 26)), ((0, 0), (30, 0), (38, 8), (38, 26))],
        "dots": [(-30, 0), (30, 0)],
    },
    "walavideo.point.aligned": {
        "pieces": [((0, 0), (-16, 0), (-30, 8), (-32, 26)), ((0, 0), (40, 0), (44, 8), (44, 26))],
        "dots": [(-16, 0), (40, 0)],
    },
    "walavideo.point.independent": {
        "pieces": [((0, 0), (-30, -12), (-40, 4), (-34, 26)), ((0, 0), (26, 24), (40, 22), (44, 8))],
        "dots": [(-30, -12), (26, 24)],
    },
}


def fmt(value):
    text = f"{value:.4f}".rstrip("0").rstrip(".")
    return "0" if text in ("-0", "") else text


def area(points):
    return sum(points[i][0] * points[(i + 1) % len(points)][1] - points[(i + 1) % len(points)][0] * points[i][1]
               for i in range(len(points))) / 2


def circle(cx, cy, r, reverse=False):
    k = KAPPA * r
    if not reverse:
        return (f"M{fmt(cx + r)} {fmt(cy)}"
                f"C{fmt(cx + r)} {fmt(cy + k)} {fmt(cx + k)} {fmt(cy + r)} {fmt(cx)} {fmt(cy + r)}"
                f"C{fmt(cx - k)} {fmt(cy + r)} {fmt(cx - r)} {fmt(cy + k)} {fmt(cx - r)} {fmt(cy)}"
                f"C{fmt(cx - r)} {fmt(cy - k)} {fmt(cx - k)} {fmt(cy - r)} {fmt(cx)} {fmt(cy - r)}"
                f"C{fmt(cx + k)} {fmt(cy - r)} {fmt(cx + r)} {fmt(cy - k)} {fmt(cx + r)} {fmt(cy)}Z")
    return (f"M{fmt(cx + r)} {fmt(cy)}"
            f"C{fmt(cx + r)} {fmt(cy - k)} {fmt(cx + k)} {fmt(cy - r)} {fmt(cx)} {fmt(cy - r)}"
            f"C{fmt(cx - k)} {fmt(cy - r)} {fmt(cx - r)} {fmt(cy - k)} {fmt(cx - r)} {fmt(cy)}"
            f"C{fmt(cx - r)} {fmt(cy + k)} {fmt(cx - k)} {fmt(cy + r)} {fmt(cx)} {fmt(cy + r)}"
            f"C{fmt(cx + k)} {fmt(cy + r)} {fmt(cx + r)} {fmt(cy + k)} {fmt(cx + r)} {fmt(cy)}Z")


def capsule(p, q, h):
    """p から q への、半幅 h の丸い端の線。輪郭は輪や丸と同じ向き(面積が正)。"""
    dx, dy = q[0] - p[0], q[1] - p[1]
    length = math.hypot(dx, dy)
    ux, uy = dx / length, dy / length
    nx, ny = -uy, ux
    if area([(p[0] + nx * h, p[1] + ny * h), (q[0] + nx * h, q[1] + ny * h),
             (q[0] - nx * h, q[1] - ny * h), (p[0] - nx * h, p[1] - ny * h)]) < 0:
        nx, ny = -nx, -ny
    k = KAPPA * h
    a, b = (q[0] + nx * h, q[1] + ny * h), (q[0] - nx * h, q[1] - ny * h)
    c, d = (p[0] - nx * h, p[1] - ny * h), (p[0] + nx * h, p[1] + ny * h)
    tip_q = (q[0] + ux * h, q[1] + uy * h)
    tip_p = (p[0] - ux * h, p[1] - uy * h)
    return (f"M{fmt(d[0])} {fmt(d[1])}L{fmt(a[0])} {fmt(a[1])}"
            f"C{fmt(a[0] + ux * k)} {fmt(a[1] + uy * k)} {fmt(tip_q[0] + nx * k)} {fmt(tip_q[1] + ny * k)} {fmt(tip_q[0])} {fmt(tip_q[1])}"
            f"C{fmt(tip_q[0] - nx * k)} {fmt(tip_q[1] - ny * k)} {fmt(b[0] + ux * k)} {fmt(b[1] + uy * k)} {fmt(b[0])} {fmt(b[1])}"
            f"L{fmt(c[0])} {fmt(c[1])}"
            f"C{fmt(c[0] - ux * k)} {fmt(c[1] - uy * k)} {fmt(tip_p[0] - nx * k)} {fmt(tip_p[1] - ny * k)} {fmt(tip_p[0])} {fmt(tip_p[1])}"
            f"C{fmt(tip_p[0] + nx * k)} {fmt(tip_p[1] + ny * k)} {fmt(d[0] - ux * k)} {fmt(d[1] - uy * k)} {fmt(d[0])} {fmt(d[1])}Z")


def bezier(piece, t):
    p0, p1, p2, p3 = piece
    u = 1 - t
    return tuple(u ** 3 * p0[i] + 3 * u * u * t * p1[i] + 3 * u * t * t * p2[i] + t ** 3 * p3[i] for i in range(2))


def stroke_points(piece, ring):
    """点の輪の外から先までを、同じ数の点で結ぶ折れ線にする。輪の中は、穴を残すため描かない。"""
    low, high = 0.0, 1.0
    for _ in range(40):
        mid = (low + high) / 2
        if math.hypot(*bezier(piece, mid)) < ring:
            low = mid
        else:
            high = mid
    return [bezier(piece, high + (1 - high) * i / STEPS) for i in range(STEPS + 1)]


def outline(master, symbol):
    """輪郭と、輪を原点にした外接矩形(左・上・右・下)を返す。"""
    size = MASTERS[master]
    h = size["stroke"] / 2
    ring = size["ring"]
    dot = size["dot"]
    parts = [circle(0, 0, ring + h), circle(0, 0, ring - h, reverse=True)]
    left = top = float("inf")
    right = bottom = float("-inf")

    def grow(x0, y0, x1, y1):
        nonlocal left, top, right, bottom
        left, top, right, bottom = min(left, x0), min(top, y0), max(right, x1), max(bottom, y1)

    grow(-ring - h, -ring - h, ring + h, ring + h)
    for piece in symbol["pieces"]:
        points = stroke_points(piece, ring)
        for p, q in zip(points, points[1:]):
            parts.append(capsule(p, q, h))
            grow(min(p[0], q[0]) - h, min(p[1], q[1]) - h, max(p[0], q[0]) + h, max(p[1], q[1]) + h)
    for end in symbol["dots"]:
        length = math.hypot(*end)
        parts.append(capsule((end[0] / length * ring, end[1] / length * ring), end, h))
        parts.append(circle(end[0], end[1], dot))
        grow(end[0] - dot, end[1] - dot, end[0] + dot, end[1] + dot)
    return parts, (left, top, right, bottom)


def build(skeleton, name, symbol):
    text = skeleton.replace("beziercurve", name)
    # 輪の中心から左右への最大の距離。4つのシンボルで同じ余白にそろえる。
    reach = max(abs(p[0]) for each in SYMBOLS.values() for piece in each["pieces"] for p in piece)
    for master in MASTERS:
        advance = 2 * (reach + MASTERS[master]["stroke"] / 2 + BEARING)
        parts, (_, top, _, bottom) = outline(master, symbol)
        # 左右は輪の中心を余白の中央に、上下は輪郭の外接矩形をcap heightの中央に置く。
        d = shift("".join(parts), advance / 2, CENTER_Y - (top + bottom) / 2)
        pattern = re.compile(r'(<g id="%s" transform="matrix\(1 0 0 1 [\d.]+ [\d.]+\)">\s*<path class="[^"]*" d=")[^"]+(")' % master)
        text, count = pattern.subn(lambda m: m.group(1) + d + m.group(2), text)
        assert count == 1, master
        # 余白の線: 左は書き出しの原点のまま、右は原点 + advance。
        base = float(re.search(r'<line id="left-margin-%s"[^>]*x1="([\d.]+)"' % master, text).group(1))
        right = fmt(base + advance)
        text, count = re.subn(r'(<line id="right-margin-%s"[^>]*x1=")[\d.]+(" x2=")[\d.]+(")' % master,
                              lambda m: m.group(1) + right + m.group(2) + right + m.group(3), text)
        assert count == 1, master
    return text


def shift(d, dx, dy):
    """絶対座標だけで書いたパスを平行移動する。"""
    tokens = re.findall(r"[MLCZ]|-?\d+\.?\d*(?:e-?\d+)?", d)
    out, index, command, axis = [], 0, "", 0
    for token in tokens:
        if token in "MLCZ":
            out.append(token)
            axis = 0
            continue
        value = float(token) + (dx if axis % 2 == 0 else dy)
        out.append((" " if out and out[-1] not in "MLCZ" else "") + fmt(value))
        axis += 1
    return "".join(out)


def main():
    assets = sys.argv[1]
    with tempfile.TemporaryDirectory() as folder:
        template = os.path.join(folder, "beziercurve.svg")
        subprocess.run([SFSYMBOLS, "export", "beziercurve", "--format", "svg", "--output", template],
                       capture_output=True, check=True)
        with open(template) as handle:
            skeleton = handle.read()
    for name, symbol in SYMBOLS.items():
        folder = os.path.join(assets, f"{name}.symbolset")
        os.makedirs(folder, exist_ok=True)
        with open(os.path.join(folder, f"{name}.svg"), "w") as handle:
            handle.write(build(skeleton, name, symbol))
        with open(os.path.join(folder, "Contents.json"), "w") as handle:
            handle.write('{\n  "symbols" : [\n    {\n      "filename" : "%s.svg",\n      "idiom" : "universal"\n    }\n  ],\n'
                         '  "info" : {\n    "author" : "xcode",\n    "version" : 1\n  }\n}\n' % name)


if __name__ == "__main__":
    main()
