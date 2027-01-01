"""Independently mesh every advanced solid in the two recovery fixtures."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile

import ifcopenshell
import ifcopenshell.geom
import numpy as np

from recovery import check, correct, digest


# Keep the original 13 probes and both extra bends found by the complete scan.
SOLIDS = {
    "ISSUE_159_kleine_Wohnung_R22.ifc": [151459, 155146, 160849, 164868, 172368, 207997],
    "FM_ARC_DigitalHub.ifc": [117939, 118516, 122004, 130735, 134348, 170814, 171347, 172762, 173295],
}


def inspect(settings, item):
    mesh = ifcopenshell.geom.create_shape(settings, item)
    vertices = np.asarray(mesh.verts).reshape((-1, 3))
    triangles = np.asarray(mesh.faces, dtype=np.int64).reshape((-1, 3))
    check(len(triangles) and np.isfinite(vertices).all(), (item.id(), "invalid mesh"))
    check(triangles.min() >= 0 and triangles.max() < len(vertices), "index range")

    # Match directed edge multiplicities as well as direction. Two identical
    # closed shells sharing vertices would pass a balance-only check.
    u = triangles.ravel()
    v = triangles[:, [1, 2, 0]].ravel()
    n = len(vertices)
    forward, counts = np.unique(u * n + v, return_counts=True)
    reverse = (forward % n) * n + forward // n
    slots = np.searchsorted(forward, reverse)
    counts_at_reverse = np.zeros_like(counts)
    inside = slots < len(forward)
    match = np.flatnonzero(inside)[forward[slots[inside]] == reverse[inside]]
    counts_at_reverse[match] = counts[slots[match]]
    a, b, c = (vertices[triangles] - vertices[0]).transpose(1, 0, 2)
    volume = float((a * np.cross(b, c)).sum() / 6)
    check(np.isfinite(volume), (item.id(), "invalid volume"))
    return dict(triangles=len(triangles), unbalanced_directions=int((counts != counts_at_reverse).sum()),
                repeated_directions=int((counts > 1).sum()), self_edges=int((u == v).sum()),
                signed_volume_m3=volume)


def scan(settings, model, samples, expected):
    ids = {b.id() for b in model.by_type("IfcAdvancedBrep")}
    check(ids == expected, "advanced solid IDs changed")
    rows = {}
    failures = []
    triangles = 0
    for i in sorted(ids):
        row = inspect(settings, model.by_id(i))
        triangles += row["triangles"]
        if i in samples:
            rows[i] = row
        if (row["unbalanced_directions"] or row["repeated_directions"] or
                row["self_edges"] or row["signed_volume_m3"] <= 0):
            failures.append(i)
    return dict(solids=len(ids), triangles=triangles, failed_ids=failures, samples=rows)


def finer_exports(exe, path):
    # Check the actual mapped occurrences too. A solid can pass in its
    # local frame and still lose precision when exported in a model.
    result = {}
    for chord in ("0.0001", "0.00001"):
        with tempfile.TemporaryDirectory() as tmp:
            report = Path(tmp) / "report.json"
            subprocess.run([exe, "convert", path, "-o", Path(tmp) / "check.obj",
                            "--geometry-report", report, "--diagnostic-capacity", "100000",
                            "--curve-chord-error-metres", chord],
                           capture_output=True, timeout=240, check=True)
            data = json.loads(report.read_bytes())
            check(not data["truncated"], (path, chord, "short report"))
            rows = data["records"]
            result[chord] = {
                "failed_items": data["counts"]["occurrences"]["failed_items"],
                "invalid_geometry": sorted([r["product_id"], r["sub_id"], r["detail"]]
                                           for r in rows if r["reason"] == "invalid_geometry"),
                "resource_limits": sorted([r["product_id"], r["sub_id"]]
                                          for r in rows if r["reason"] == "resource_limit"),
            }
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("--web", type=Path, required=True)
    parser.add_argument("--previous", type=Path, help="optional CLI at 037033d for the prior repair")
    args = parser.parse_args()
    settings = ifcopenshell.geom.settings()
    settings.set("weld-vertices", True)
    settings.set("mesher-linear-deflection", 0.00001)
    settings.set("mesher-angular-deflection", 0.1)
    manifest = Path(__file__).with_name("geometry.jsonl")
    sources = {r["model"]: r["sha256"] for r in map(json.loads, manifest.read_bytes().splitlines())}
    for name, samples in SOLIDS.items():
        source = args.web / name
        check(digest(source) == sources[name], (name, "unexpected input"))
        with tempfile.TemporaryDirectory() as tmp:
            original = ifcopenshell.open(str(source))
            ids = {b.id() for b in original.by_type("IfcAdvancedBrep")}
            check(set(samples) <= ids, (name, "missing sample"))
            row = dict(model=name, version=ifcopenshell.version,
                       original_samples={i: inspect(settings, original.by_id(i)) for i in samples})
            del original
            for key, exe in (("previous", args.previous), ("corrected", args.exe)):
                if exe is None:
                    continue
                fixed = Path(tmp) / (key + ".ifc")
                correct(exe.resolve(), source, fixed)
                model = ifcopenshell.open(str(fixed))
                row[key] = scan(settings, model, samples, ids)
                row[key]["sha256"] = digest(fixed)
                del model
                row[key]["finer_obj"] = finer_exports(exe.resolve(), fixed)
            print(json.dumps(row, allow_nan=False), flush=True)
            check(not row["corrected"]["failed_ids"], (name, row["corrected"]["failed_ids"]))
            if args.previous:
                for chord, now in row["corrected"]["finer_obj"].items():
                    prior = row["previous"]["finer_obj"][chord]
                    check(now["failed_items"] <= prior["failed_items"], (name, chord, now))
                    check(all(item in prior["invalid_geometry"] for item in now["invalid_geometry"]),
                          (name, chord, "new invalid occurrence", now))


if __name__ == "__main__":
    main()
