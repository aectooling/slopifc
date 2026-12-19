"""Summarize compare_open.py JSONL files, checking model fingerprints."""

import json
from pathlib import Path
from statistics import median
import sys


def load(path):
    rows = {}
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        r = json.loads(line)
        r["workflow_ms"] = r["open_ms"] + r["query_ms"] + r["names_ms"]
        rows.setdefault(r["model"], []).append(r)
    return rows


runs = [load(path) for path in sys.argv[1:]]
if not runs or not runs[0] or any(d.keys() != runs[0].keys() for d in runs):
    raise ValueError("Supply JSONL files with the same nonempty model set")
for model in runs[0]:
    rows = [r for d in runs for r in d[model]]
    for key in ("size", "entities", "products", "digest"):
        if len({r[key] for r in rows}) != 1:
            raise ValueError(f"Model {model} differs on {key}")
    for d in runs:
        if [r["run"] for r in d[model]] != [0, 1, 2, 3]:
            raise ValueError(f"Incomplete samples for {model}")

for data in runs:
    totals = {}
    for model, rows in data.items():
        for key in rows[0]:
            if key.endswith("_ms"):
                totals[key] = totals.get(key, 0) + median(r[key] for r in rows[1:])
        if "rendered" in rows[0]:
            if any(
                (r["rendered"], r["triangles"])
                != (rows[0]["rendered"], rows[0]["triangles"])
                for r in rows
            ):
                raise ValueError(f"Unstable mesh counts or IDs on {model}")
            print(
                model,
                len(rows[0]["rendered"]),
                "rendered IDs,",
                rows[0]["triangles"],
                "triangles",
            )
    print(rows[0]["engine"], {k: round(v, 3) for k, v in totals.items()})
