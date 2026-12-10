import importlib.util, re, sys, json, statistics
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("inv", ROOT / "scripts/diagnostics/walavideo-default-values-inventory.py")
inv = importlib.util.module_from_spec(spec); spec.loader.exec_module(inv)
STORED = re.compile(r"^\s*((?:@[\w\.]+(?:\([^)]*\))?\s+)*)((?:(?:public|internal|private|fileprivate|open|final|lazy|nonisolated|static|class|weak|unowned|package)(?:\([a-z]+\))?\s+)*)(var|let)\s+([A-Za-z_]\w*)\s*(?::\s*([^={]+?))?\s*(=(?!=)\s*(\S.*))?$")
def scan(path):
    raw = path.read_text(encoding="utf-8", errors="replace").splitlines()
    st = {"block": False, "multi": False}
    code = [inv.blank_strings(l, st) for l in raw]
    stack = []; out = []
    for i, line in enumerate(code):
        inner = stack[-1] if stack else ("file", "")
        owner = next((n for k, n in reversed(stack) if k == "type"), "")
        if inner[0] == "type":
            m = STORED.match(line)
            if m and "static" not in m.group(2) and "class" not in m.group(2).split() and "private" not in m.group(2) and not line.rstrip().endswith("{"):
                out.append((owner, m.group(4), m.group(5) or "", bool(m.group(6))))
        for k, ch in enumerate(line):
            if ch == "{":
                h = line[:k]; j = i
                while h.count(")") > h.count("(") and j > 0 and i - j < 15:
                    j -= 1; h = code[j] + " " + h
                tm = inv.TYPE_RE.match(h.strip()) or inv.TYPE_RE.match(line.strip())
                stack.append(("type", tm.group(2)) if tm and not re.search(r"\b(func|init)\b", h) else ("other", ""))
            elif ch == "}" and stack: stack.pop()
    return out
types = {}
for p in sorted((ROOT / "Packages/WalavideoCore/Sources/WalavideoCore").glob("*.swift")):
    for owner, name, ty, has_default in scan(p):
        types.setdefault((p.name, owner), {})[name] = (ty.strip(), has_default)
rows = sorted(((len(v), sum(1 for _, d in v.values() if d), f, t) for (f, t), v in types.items()), reverse=True)
print("types:", len(rows))
print("top 15 by stored fields (fields, with default, file, type):")
for r in rows[:15]: print(r)
counts = [r[0] for r in rows if r[0] > 0]
print("median fields per type:", statistics.median(counts), "types with >=10 fields:", sum(1 for c in counts if c >= 10), "with >=20:", sum(1 for c in counts if c >= 20))
json.dump({f"{f}:{t}": v for (f, t), v in types.items()}, open("walavideo-item-fields.json", "w"), ensure_ascii=False, indent=1)
