"""Print engines.py results as Markdown. Give several files to put a later run beside the first.

Cells are the median in ms, with the range in brackets. Rows from different files were
not interleaved, so compare builds with two --build options in one run instead.
"""
import json
from pathlib import Path
import sys

sys.stdout.reconfigure(encoding="utf-8")  # Windows redirects with the ANSI code page otherwise
rows, checks = [], []
for path in sys.argv[1:]:
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        row = json.loads(line)
        (rows if "job" in row else checks if "pairs" in row else []).append(row)


def number(ms):
    return f"{ms:,.0f}" if ms >= 100 else f"{ms:.1f}"


def cell(row):
    if row is None:
        return "–"
    if "median_ms" not in row:
        return "over " + row["error"].split()[2] + " s" if row["error"].startswith("timeout") else "failed"
    return f"{number(row['median_ms'])} ({number(row['min_ms'])}–{number(row['max_ms'])})"


models = list(dict.fromkeys(r["model"] for r in rows))
for job in dict.fromkeys(r["job"] for r in rows):
    these = {(r["model"], r["label"], r["threads"]): r for r in rows if r["job"] == job}
    columns = list(dict.fromkeys(key[1:] for key in these))
    threads = job in ("geometry", "glb")
    print(f"\n### {job}\n\n| Model | MB | " + " | ".join(f"{a}, {n}T" if threads else a for a, n in columns) + " |")
    print("| --- | ---: |" + " ---: |" * len(columns))
    for model in models:
        size = next(r["bytes"] for r in rows if r["model"] == model) / 1e6
        print(f"| {model} | {size:.1f} | " + " | ".join(cell(these.get((model, *c))) for c in columns) + " |")
    shared = [m for m in models if all("median_ms" in these.get((m, *c), {}) for c in columns)]
    if shared:
        print(f"| Sum over the {len(shared)} files every column finished | | " + " | ".join(
            number(sum(these[m, *c]["median_ms"] for m in shared)) for c in columns) + " |")
    different = [m for m in models if len({r["items"] for k, r in these.items() if k[0] == m and "items" in r}) > 1]
    if different:
        print("\nItem counts differ on: " + ", ".join(different))

if checks:
    print("\n### Shapes\n\n| Model | Products drawn | Pair | Both draw | Only one | Bounds agree | Bounds and area agree |\n| --- | --- | --- | ---: | ---: | ---: | ---: |")
    for row in checks:
        drawn = ", ".join(f"{k} {v.get('items', 'failed')}" for k, v in row["engines"].items())
        for pair, p in row["pairs"].items() or [("–", None)]:
            print(f"| {row['model']} | {drawn} | {pair} | " + (f"{p['both']} | {p['only_first'] + p['only_second']} | {p['bounds_agree']} | {p['bounds_and_area_agree']} |" if p else "– | – | – | – |"))
