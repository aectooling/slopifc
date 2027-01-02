"""Rotate fresh processes on identical files. Check every artifact including geometry reports."""
import argparse
import json
import os
from pathlib import Path
import sys
import tempfile
from statistics import median

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "2027-01-02-exports"))
from audit import check, corpus, write_grid


def compare(executables, path, name, fmt, folder, runs, threads):
    rows = [[] for _ in executables]
    n = len(executables)
    for i in range(runs):
        # Three builds over six rounds visit all six permutations.
        direction = -1 if (i // n) % 2 else 1
        for j in range(n):
            slot = (i + direction * j) % n
            if threads:
                os.environ["SLOPIFC_OBJ_THREADS"] = str(threads[slot])
            row = check(executables[slot], path, name, fmt, folder)
            if slot or i:
                for field in ["hashes", "size", "exported", "exit"]:
                    if row.get(field) != rows[0][0].get(field):
                        raise ValueError((name, fmt, slot, i, field))
            rows[slot].append(row)
    out = rows[0][0].copy()
    for key in ["ms", "peak_rss", "cpu_ms", "peak_commit"]:
        out[key] = [median(r[key] for r in group) if group[0][key] is not None else None for group in rows]
    out["samples_ms"] = [[r["ms"] for r in group] for group in rows]
    print(json.dumps(out, separators=(",", ":")), flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("exes", nargs="+", type=Path)
    p.add_argument("--runs", type=int, default=6)
    p.add_argument("--corpora", type=Path, default=os.environ.get("IFC_CORPORA"))
    p.add_argument("--gni", type=Path, default=os.environ.get("IFC_GNI"))
    p.add_argument("--only", default=(
        "^(web-(office-a-20110811|schependomlaan|ifcbridge-model01|issue-034-housez|"
        "s-office-integrated-design-archi|issue-126-model|viadotto-acerno)|gni-2025-(115|5|18))$"
    ))
    p.add_argument("--skip-grid", action="store_true")
    p.add_argument("--threads", type=int, nargs="+", help="one worker count per executable")
    p.add_argument("--formats", nargs="+", default=["obj", "dxf", "step"])
    args = p.parse_args()
    if args.runs < 1:
        p.error("runs must be positive")
    if args.threads and (min(args.threads) < 1 or len(args.threads) != len(args.exes)):
        p.error("supply one positive worker count per executable")
    exes = [exe.resolve(strict=True) for exe in args.exes]
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        if not args.skip_grid:
            write_grid(root / "grid.ifc", 512)
            for fmt in ("obj", "dxf"):
                compare(exes, Path("grid.ifc"), "grid", fmt, root, args.runs, args.threads)
        for model, source in corpus.resolve(corpus.load_manifest(args.only), args):
            if corpus.sha256(source) != model["sha256"]:
                raise ValueError(model["id"])
            for fmt in args.formats:
                compare(exes, source.resolve(), model["id"], fmt, root, args.runs, args.threads)
