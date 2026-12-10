#!/usr/bin/env python3
"""Lists every default value in the app sources (read-only).

Categories:
  stored        a stored property with an initial value inside a type
  static        a static property (constants such as `default…`)
  init-param    a default argument of an `init`
  func-param    a default argument of a function
  decode        a fallback in a decoder (`decodeIfPresent(...) ?? value`)
  api-fallback  `request.x ?? value` in the API request handling
  view-state    `@State`/`@AppStorage`/`@SceneStorage` defaults in views (not project items)

The output is a rough first pass by line structure, not a Swift parse: the owner
type is the innermost enclosing type, and rows are not de-duplicated.
"""
import json
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCE_DIRS = ["Packages/WalavideoCore/Sources", "Packages/WalavideoUI/Sources",
               "Packages/WalavideoAudioSeparation/Sources", "App", "TachieSettings", "QuickLook"]
SKIP_PARTS = {"Resources", "Tests", ".build"}

TYPE_RE = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|open|final|indirect|nonisolated)\s+)*"
    r"(struct|class|enum|actor|extension|protocol)\s+([A-Za-z0-9_\.]+)")
PROP_RE = re.compile(
    r"^\s*((?:@[\w\.]+(?:\([^)]*\))?\s+)*)((?:(?:public|internal|private|fileprivate|open|final|lazy|nonisolated|static|class|weak|unowned|package)(?:\([a-z]+\))?\s+)*)"
    r"(var|let)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::\s*([^={]+?))?\s*=(?![=])\s*(\S.*)$")
FUNC_RE = re.compile(r"\b(init\??|func\s+[A-Za-z_][A-Za-z0-9_]*|subscript)\s*(?:<[^>]*>)?\s*\(")


def blank_strings(text, state):
    """Returns code with string and comment bodies blanked; `state` carries multi-line context."""
    out = []
    i = 0
    n = len(text)
    while i < n:
        if state["block"]:
            j = text.find("*/", i)
            if j < 0:
                return "".join(out)
            state["block"] = False
            i = j + 2
            continue
        if state["multi"]:
            j = text.find('"""', i)
            if j < 0:
                return "".join(out)
            state["multi"] = False
            out.append('""')
            i = j + 3
            continue
        c = text[i]
        if text.startswith("//", i):
            break
        if text.startswith("/*", i):
            state["block"] = True
            i += 2
            continue
        if text.startswith('"""', i):
            state["multi"] = True
            i += 3
            continue
        if c == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            out.append('""')
            i = j + 1
            continue
        out.append(c)
        i += 1
    return "".join(out)


def split_top_level(text):
    parts, depth, cur = [], 0, []
    for ch in text:
        if ch in "([{<" and not (ch == "<" and False):
            depth += 1 if ch != "<" else 0
        if ch in ")]}":
            depth -= 1
        if ch == "," and depth == 0:
            parts.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
    parts.append("".join(cur))
    return parts


def params_of(header_from_paren):
    """The text between the first `(` and its matching `)`."""
    depth = 0
    for k, ch in enumerate(header_from_paren):
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return header_from_paren[1:k]
    return header_from_paren[1:]


def scan(path):
    rel = str(path.relative_to(ROOT))
    raw = path.read_text(encoding="utf-8", errors="replace").splitlines()
    state = {"block": False, "multi": False}
    code = [blank_strings(line, state) for line in raw]
    is_view = rel.startswith("App/Views") or "/Views/" in rel
    stack = []  # (kind, name)
    rows = []
    i = 0
    while i < len(code):
        line = code[i]
        inner = stack[-1] if stack else ("file", "")
        owner_type = next((name for kind, name in reversed(stack) if kind == "type"), "")
        # Function headers (collect until the parentheses balance)
        m = FUNC_RE.search(line)
        if m and inner[0] in ("type", "file", "other"):
            header = line[m.start():]
            j = i
            while header.count("(") > header.count(")") and j + 1 < len(code) and j - i < 40:
                j += 1
                header += " " + code[j].strip()
            body = params_of(header[header.index("("):])
            kind = "init-param" if m.group(1).startswith("init") else "func-param"
            for p in split_top_level(body):
                if "=" in p and ":" in p.split("=")[0]:
                    left, right = p.split("=", 1)
                    name = left.split(":")[0].strip().split()[-1] if left.split(":")[0].strip() else ""
                    ty = left.split(":", 1)[1].strip()
                    rows.append({"file": rel, "line": i + 1, "type": owner_type, "name": name,
                                 "valueType": ty, "default": right.strip(), "category": kind,
                                 "context": m.group(1).strip()})
        # Properties with an initial value, directly inside a type
        if inner[0] == "type":
            pm = PROP_RE.match(line)
            if pm and not line.strip().startswith(("case ", "//")):
                attrs, mods, _, name, ty, expr = pm.groups()
                category = "stored"
                if "static" in mods or "class" in mods.split():
                    category = "static"
                if is_view and re.search(r"@(State|AppStorage|SceneStorage|FocusState|GestureState|Namespace|Bindable)", attrs):
                    category = "view-state"
                if re.search(r"@Environment", attrs):
                    category = None
                if category:
                    rows.append({"file": rel, "line": i + 1, "type": owner_type, "name": name,
                                 "valueType": (ty or "").strip(), "default": expr.strip().rstrip("{").strip(),
                                 "category": category, "context": (attrs + mods).strip()})
        # Decoder fallbacks and API fallbacks
        if "decodeIfPresent" in line and "??" in line:
            rows.append({"file": rel, "line": i + 1, "type": owner_type, "name": "",
                         "valueType": "", "default": line.split("??", 1)[1].strip(),
                         "category": "decode", "context": line.strip()[:120]})
        if rel.endswith("Model/WalavideoAPI.swift") and re.search(r"\brequest\.\w+\s*\?\?", line):
            rows.append({"file": rel, "line": i + 1, "type": owner_type, "name": "",
                         "valueType": "", "default": line.split("??", 1)[1].strip(),
                         "category": "api-fallback", "context": line.strip()[:120]})
        # Update scope stack with the braces of this line
        for k, ch in enumerate(line):
            if ch == "{":
                header = line[:k]
                j = i
                while header.count(")") > header.count("(") and j > 0 and i - j < 15:
                    j -= 1
                    header = code[j] + " " + header
                tm = TYPE_RE.match(header.strip()) or TYPE_RE.match(line.strip())
                if tm and not re.search(r"\b(func|init)\b", header):
                    stack.append(("type", tm.group(2)))
                else:
                    stack.append(("other", ""))
            elif ch == "}":
                if stack:
                    stack.pop()
        i += 1
    return rows


def domain(f):
    if f.startswith("Packages/WalavideoCore"):
        return "core"
    if f.startswith("Packages/"):
        return "packages"
    if f.startswith("App/Views") or "/Views/" in f:
        return "app/Views"
    for k in ("Rendering", "Export", "Audio", "Media", "Model", "AI"):
        if f.startswith("App/" + k):
            return "app/" + k
    return "app/other"


CATEGORY_LABEL = {
    "stored": "保存プロパティの初期値", "static": "静的な値・定数", "init-param": "初期化の引数の既定値",
    "func-param": "関数の引数の既定値", "decode": "読み込み時の補完", "api-fallback": "APIの要求の値なしの補完",
    "view-state": "ビューの状態（項目ではない）",
}


def write_markdown(rows, path):
    by_domain = defaultdict(list)
    for r in rows:
        by_domain[domain(r["file"])].append(r)
    order = ["core", "packages", "app/Model", "app/AI", "app/Views", "app/Rendering", "app/Export", "app/Audio", "app/Media", "app/other"]
    lines = ["# 既定値の一覧（2026-11-18、自動で拾った初回の版）", "",
             "`scripts/diagnostics/walavideo-default-values-inventory.py`で拾った。行の構造で読む近似で、Swiftの構文解析ではない。",
             "重複の除去、項目か内部の状態かの判定、例外の判断は**していない**。例外にする行は、本人が「例外」の列に付ける。", "",
             "## 集計", "", "| 領域 | " + " | ".join(CATEGORY_LABEL[c] for c in CATEGORY_LABEL) + " | 合計 |",
             "| :--- | " + " | ".join("---:" for _ in CATEGORY_LABEL) + " | ---: |"]
    for d in order:
        c = Counter(r["category"] for r in by_domain.get(d, []))
        lines.append(f"| {d} | " + " | ".join(str(c.get(k, 0)) for k in CATEGORY_LABEL) + f" | {sum(c.values())} |")
    total = Counter(r["category"] for r in rows)
    lines.append("| 合計 | " + " | ".join(str(total.get(k, 0)) for k in CATEGORY_LABEL) + f" | {len(rows)} |")
    lines += ["", "領域の読み方：`core`は保存される型（項目の持ち主の候補）。`app/Views`などはAppの内部で、多くは画面や処理の内部の状態だが、判断は本人。", ""]
    for d in order:
        group = by_domain.get(d, [])
        if not group:
            continue
        lines += [f"## {d}（{len(group)}）", ""]
        by_file = defaultdict(list)
        for r in group:
            by_file[r["file"]].append(r)
        for f in sorted(by_file):
            rs = sorted(by_file[f], key=lambda r: r["line"])
            lines += [f"### `{f}`（{len(rs)}）", "", "| 行 | 種類 | 型 | 名前 | 値の型 | 既定 | 例外 |", "| ---: | :--- | :--- | :--- | :--- | :--- | :--- |"]
            for r in rs:
                def cell(x):
                    return x.replace("|", "\\|").replace("`", "'")[:60]
                lines.append(f"| {r['line']} | {r['category']} | {cell(r['type'])} | {cell(r['name'])} | {cell(r['valueType'])} | `{cell(r['default'])}` | |")
            lines.append("")
    path.write_text("\n".join(lines), encoding="utf-8")


def main():
    rows = []
    for d in SOURCE_DIRS:
        base = ROOT / d
        if not base.exists():
            continue
        for path in sorted(base.rglob("*.swift")):
            if SKIP_PARTS & set(path.relative_to(ROOT).parts):
                continue
            rows.extend(scan(path))
    out_json = Path(sys.argv[1]) if len(sys.argv) > 1 else None
    if out_json:
        out_json.write_text(json.dumps(rows, ensure_ascii=False, indent=1), encoding="utf-8")
    if len(sys.argv) > 2:
        write_markdown(rows, Path(sys.argv[2]))
    counts = Counter(r["category"] for r in rows)
    print("total", len(rows), dict(counts))
    by_file = defaultdict(Counter)
    for r in rows:
        by_file[r["file"]][r["category"]] += 1
    for f, c in sorted(by_file.items(), key=lambda kv: -sum(kv[1].values()))[:25]:
        print(sum(c.values()), f, dict(c))


if __name__ == "__main__":
    main()
