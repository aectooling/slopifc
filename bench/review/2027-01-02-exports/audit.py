"""Record deterministic outputs and process peaks. Run once per build."""
import argparse
import json
import os
from pathlib import Path
import sys
import tempfile

review = Path(__file__).resolve().parent
sys.path[:0] = [str(review.parents[1] / "corpus"), str(review.parent / "2027-01-02-early")]
import corpus
from grid import write_grid


def check(exe, src, name, fmt, temp):
    output = temp / ("export." + fmt)
    report = temp / "geometry.json"
    files = [output]
    args = [exe, "convert", src, "-o", output]
    if fmt == "obj":
        files.append(output.with_suffix(".mtl"))
    if fmt not in ("ifc", "json"):
        args.extend(["--geometry-report", report, "--diagnostic-capacity", "32768"])
        files.append(report)
    for path in files:
        path.unlink(missing_ok=True)
    row = corpus.launch(args, temp)
    if (row["exit"] == 5 and fmt == "glb" and name == "web-kit-simple-road-test-web-ifc4x3-rc2"
            and b"UnsupportedSchema" in (temp / "stderr").read_bytes()):
        return dict(id=name, format=fmt, **row, hashes=[])
    if row["exit"] != 0:
        raise ValueError((name, fmt, row, (temp / "stderr").read_text(errors="replace")[-500:]))
    result = dict(id=name, format=fmt, **row, size=output.stat().st_size,
                  hashes=[corpus.sha256(path) for path in files])
    if report in files:
        counts = json.loads(report.read_bytes())["counts"]
        result["exported"] = counts["exported_products"]
        if name == "grid" and counts["products"]["complete"] != 512:
            raise ValueError(counts)
    for path in files:
        path.unlink()
    return result


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("exe", type=Path)
    p.add_argument("--only", default="^(gni-2025-(115|5|18)|web-schependomlaan|web-office-a-20110811)$")
    p.add_argument("--gni", type=Path, default=os.environ.get("IFC_GNI"))
    p.add_argument("--corpora", type=Path, default=os.environ.get("IFC_CORPORA"))
    p.add_argument("--compare", type=Path)
    p.add_argument("--skip-grid", action="store_true")
    args = p.parse_args()
    old = {}
    if args.compare:
        old = {(r["id"], r["format"]): r for r in map(json.loads, args.compare.read_text().splitlines())}

    def run(src, name, formats):
        for fmt in formats:
            row = check(args.exe.resolve(), src, name, fmt, temp)
            if args.compare:
                baseline = old.pop((name, fmt))
                if any(row.get(k) != baseline.get(k) for k in ("exit", "size", "hashes", "exported")):
                    raise ValueError(("bytes or diagnostics changed", name, fmt))
            print(json.dumps(row), flush=True)

    with tempfile.TemporaryDirectory() as tmp:
        temp = Path(tmp)
        grid = temp / "grid.ifc"
        if not args.skip_grid:
            write_grid(grid, 512)
            run(Path(grid.name), "grid", ("obj", "dxf"))
        for model, path in corpus.resolve(corpus.load_manifest(args.only), args):
            if corpus.sha256(path) != model["sha256"]:
                raise ValueError(model["id"])
            run(path.resolve(), model["id"], ("ifc", "json", "glb", "obj", "dxf", "step"))
    if old:
        raise ValueError(("missing cases", list(old)))
