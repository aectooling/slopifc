"""Compare full and display-only GLBs of the same pinned IFC inputs.

Run from the repository root with IFC_GNI and IFC_CORPORA set. Use --runs 5
on a quiet host for timing. Each pair alternates which mode goes first.
"""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
from statistics import median
import tempfile

import numpy as np

import corpus


def check(condition, label):
    if not condition:
        raise ValueError(label)


def inspect(paths, lossless=False):
    (a, av), (b, bv) = map(corpus.read_glb, paths)
    for doc, data in ((a, av), (b, bv)):
        check(len(data) == doc["buffers"][0]["byteLength"], "BIN length")
        for view in doc["bufferViews"]:
            offset = view["byteOffset"]
            check(offset % 4 == 0 and offset + view["byteLength"] <= len(data), "buffer bounds")
    for key in ("nodes", "scenes", "materials"):
        check(a[key] == b[key], f"{key} changed")
    check(len(a["meshes"]) == len(b["meshes"]), "mesh count")
    uses = Counter(n["mesh"] for n in a["nodes"] if "mesh" in n)
    # Several material/item rows may now share one upload. At full detail
    # its accessor triple is shared, so count placements across those rows.
    def payload(mesh):
        primitive, = mesh["primitives"]
        return (primitive["attributes"]["POSITION"], primitive["attributes"]["NORMAL"],
                primitive["indices"])

    placements = Counter()
    for i, mesh in enumerate(a["meshes"]):
        placements[payload(mesh)] += uses[i]
    result = dict(meshes=0, before=0, after=0, placed_before=0, placed_after=0,
                  max_area_delta=0., max_area_mesh=None)
    for i, (old, new) in enumerate(zip(a["meshes"], b["meshes"])):
        x, = old["primitives"]
        y, = new["primitives"]
        check(x["material"] == y["material"], f"mesh {i} material")
        index, index2 = x["indices"], y["indices"]
        pos, pos2 = x["attributes"]["POSITION"], y["attributes"]["POSITION"]
        normal, normal2 = x["attributes"]["NORMAL"], y["attributes"]["NORMAL"]
        ns = a["accessors"][index]["count"] // 3
        nt = b["accessors"][index2]["count"] // 3
        result["before"] += ns
        result["after"] += nt
        result["placed_before"] += uses[i] * ns
        result["placed_after"] += uses[i] * nt
        if ns == nt:
            check(old.get("extras") == new.get("extras"), f"mesh {i} unexpected marker")
            for attr, other in ((pos, pos2), (normal, normal2), (index, index2)):
                check(np.array_equal(corpus.array(a, av, attr), corpus.array(b, bv, other)),
                      f"mesh {i} unmarked geometry change")
            continue
        eligible = ns >= 8192 or (ns >= 2048 and placements[payload(old)] * ns >= 65536)
        check(not lossless and 0 < nt < ns and eligible, f"mesh {i} count")
        check(new["extras"] == {"slopifcMeshPreview": True, "originalTriangles": ns},
              f"mesh {i} provenance")
        check(np.isfinite(corpus.array(b, bv, normal2)).all(), f"mesh {i} normals")
        p, t, *before = corpus.mesh_shape(a, av, old)
        q, u, *after = corpus.mesh_shape(b, bv, new)
        check(all(y <= x for x, y in zip(before, after)), f"mesh {i} defects {before} -> {after}")
        for key, fn in (("min", np.min), ("max", np.max)):
            check(np.array_equal(fn(p, axis=0), fn(q, axis=0)), f"mesh {i} {key} changed")
            check(np.array_equal(fn(q, axis=0), np.array(b["accessors"][pos2][key], "f4")),
                  f"mesh {i} {key} accessor")

        def area(points, triangles):
            x, y, z = points[triangles.T]
            return np.linalg.norm(np.cross(y - x, z - x), axis=1).sum() / 2

        delta = abs(area(q, u) / area(p, t) - 1)
        check(delta < .01, f"mesh {i} area changed by {delta:.2%}")
        if delta > result["max_area_delta"]:
            result.update(max_area_delta=float(delta), max_area_mesh=i)
        result["meshes"] += 1
    if not lossless and result["meshes"] == 0:
        check(corpus.sha256(paths[0]) == corpus.sha256(paths[1]), "unexpected GLB changes")
    return result


def pair(exe, path, runs, reference=None):
    with tempfile.TemporaryDirectory() as temp:
        cwd = Path(temp)
        paths = [cwd / name for name in ("full.glb", "preview.glb")]
        if reference:
            paths.append(cwd / "reference.glb")
        stats = [[] for _ in paths]
        signatures = [None] * len(paths)
        for r in range(runs):
            for mode in (range(len(paths)) if r % 2 == 0 else reversed(range(len(paths)))):
                cmd = [reference if mode == 2 else exe, "convert", path, "-o", paths[mode], "--geometry-report", "report.json"]
                if mode == 1:
                    cmd.append("--mesh-preview")
                run = corpus.launch(cmd, cwd)
                stats[mode].append(run)
                if run["exit"] == 0:
                    signature = (corpus.sha256(paths[mode]), corpus.sha256(cwd / "report.json"))
                    if r:
                        check(signature == signatures[mode], "nondeterministic output")
                    signatures[mode] = signature
        codes = {s["exit"] for group in stats for s in group}
        check(len(codes) == 1, f"inconsistent exits {codes}")
        if codes != {0}:
            return {"exit": codes.pop()}
        check(signatures[0][1] == signatures[1][1], "geometry report changed")
        if reference:
            check(signatures[0][1] == signatures[2][1], "reference report changed")
            inspect([paths[2], paths[0]], lossless=True)
        result = inspect(paths[:2])
        result["full_sha256"] = signatures[0][0]
        result["bytes"] = [p.stat().st_size for p in paths]
        for key in ("ms", "cpu_ms", "peak_rss"):
            result[key] = [median(r[key] for r in group) for group in stats]
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("--corpora", type=Path, default=os.environ.get("IFC_CORPORA"))
    parser.add_argument("--gni", type=Path, default=os.environ.get("IFC_GNI"))
    parser.add_argument("--reference", type=Path, help="compare the full export with another executable")
    parser.add_argument("--only")
    parser.add_argument("--runs", type=int, default=1)
    parser.add_argument("--jobs", type=int, default=1, help="parallel file checks, timings include contention")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    if args.jobs < 1 or (args.runs > 1 and args.jobs > 1):
        parser.error("use --jobs 1 for timing runs")

    def run(entry):
        model, path = entry
        check(corpus.sha256(path) == model["sha256"], model["id"])
        try:
            result = pair(args.exe.resolve(), path.resolve(), args.runs,
                          args.reference.resolve() if args.reference else None)
        except ValueError as exc:
            raise ValueError(f"{model['id']}: {exc}") from exc
        return {"id": model["id"], **result}

    with ThreadPoolExecutor(args.jobs) as pool:
        for row in pool.map(run, corpus.resolve(corpus.load_manifest(args.only), args)):
            print(json.dumps(row), flush=True)


if __name__ == "__main__":
    main()
