#!/usr/bin/env python3
"""Alternate base/candidate libraries on unchanged opening/preparation workloads.

Build both libraries with the same Zig version and -Doptimize=fast. The baseline
path is a built _slopifc_core library from origin/main, not another IFC dataset.
No analytic query is run. Timings exclude output hashing and Python imports.
"""
import argparse
import ctypes
import hashlib
import json
from pathlib import Path
import statistics
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "packages/python/src"))
import slopifc


def run(source, name):
    started = time.perf_counter_ns()
    model = slopifc.open_bytes(source, name=name)
    opened = time.perf_counter_ns()
    try:
        geometry = model.prepare_geometry(slopifc.GeometryOptions(coordinate_to_origin=False))
        prepared = time.perf_counter_ns()
    finally:
        model.close()
    digest = hashlib.sha256()
    for array in (*geometry.vertex_chunks, *geometry.index_chunks,
                  geometry.instances.geometry_indices, geometry.instances.entity_indices,
                  geometry.instances.matrices, geometry.materials.rgba, geometry.entities.express_ids,
                  geometry.model_bounds, geometry.world_from_model):
        digest.update(array.tobytes())
    return {"open_ms": (opened - started) / 1e6, "prepare_ms": (prepared - opened) / 1e6,
            "output_sha256": digest.hexdigest(), "geometries": len(geometry.geometries),
            "instances": len(geometry.instances)}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--output", type=Path, default=ROOT / "out/analytic/analytic-a1-native-controls.json")
    parser.add_argument("--pairs", type=int, default=25)
    parser.add_argument("--warmups", type=int, default=3)
    args = parser.parse_args()
    candidate_path = Path(slopifc._find_library())
    candidate = slopifc._lib
    base = ctypes.CDLL(str(args.baseline.resolve()))
    libraries = {"base": base, "candidate": candidate}
    # Configure each CDLL once, as normal imports do. Reconfiguring ctypes
    # on every trial changes GC/cache state differently for additive exports.
    for library in libraries.values():
        slopifc._lib = library
        slopifc._configure()
    report = {"pairs": args.pairs, "warmups": args.warmups, "base_sha256": hashlib.sha256(args.baseline.read_bytes()).hexdigest(),
              "candidate_sha256": hashlib.sha256(candidate_path.read_bytes()).hexdigest(), "configure_once": True, "samples": []}
    for name in ("src/slopifc/testing/geometry.ifc.txt", "samples/2025_BIMfundamentals/model_18.ifc",
                 "samples/2026_BIMprojects/model_1_structure.ifc"):
        source = (ROOT / name).read_bytes()
        rows = {"base": [], "candidate": []}
        for warmup in range(args.warmups):
            for variant in libraries:
                slopifc._lib = libraries[variant]
                run(source, name)
        for pair in range(args.pairs):
            for variant in (["base", "candidate"] if pair % 2 == 0 else ["candidate", "base"]):
                slopifc._lib = libraries[variant]
                rows[variant].append(run(source, name))
        hashes = {r["output_sha256"] for values in rows.values() for r in values}
        medians = {variant: {key: statistics.median(r[key] for r in values)
                             for key in ("open_ms", "prepare_ms")} for variant, values in rows.items()}
        changes = {key: (medians["candidate"][key] / medians["base"][key] - 1) * 100
                   for key in ("open_ms", "prepare_ms")}
        report["samples"].append({"sample": name, "rows": rows, "medians": medians,
                                  "change_percent": changes, "all_output_hashes_equal": len(hashes) == 1})
        print(name, changes, "matching output:", len(hashes) == 1, flush=True)
    slopifc._lib = candidate
    slopifc._configure()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + "\n")
