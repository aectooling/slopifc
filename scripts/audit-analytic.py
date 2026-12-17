#!/usr/bin/env python3
"""Reproduce A1 coverage and independent mesh/Qto comparisons on named samples.

Build `zig build python -Doptimize=fast` first. No IFC files are downloaded.
Query timings include native extraction, JSON serialization and Python decoding.
Only the separate column-bound checks prepare meshes.
"""
import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import statistics
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "packages/python/src"))
import slopifc
import numpy as np

SAMPLES = [f"samples/2026_BIMprojects/model_{name}.ifc" for name in
           ("0_arc", "1_structure", "2_arc", "3_arc", "5_structure", "7_arc", "8_arc", "8_structure")]
SAMPLES += [f"samples/2025_BIMfundamentals/model_{i}.ifc" for i in (18, 49, 149, 62)]


def value(node, name):
    v = next((a["value"] for a in node["attributes"] if a["name"] == name), None)
    while v and v["kind"] == "typed":
        v = v["values"][0] if len(v["values"]) == 1 else None
    return v.get("value") if v else None


def unit_scale(node):
    if node["type_name"].upper() == "IFCSIUNIT":
        prefix = {None: 1, ".MILLI.": 1e-3, ".CENTI.": 1e-2, ".DECI.": 1e-1,
                  ".KILO.": 1e3}.get(value(node, "Prefix"))
        if prefix is None:
            return None
        return prefix ** (3 if value(node, "UnitType") == ".VOLUMEUNIT." else 1)
    return None  # Unsupported audit conversion is reported, never guessed.


def quantities(model, analytic):
    ids = [int(p["express_id"]) for p in analytic["products"]
           if any(r["kind"] == "prism" and r["status"] == "complete" for r in p["records"])
           and model.by_id(int(p["express_id"])).is_a("IfcSpace")]
    if not ids:
        return {"comparisons": [], "unresolved_units": 0}
    semantic = model.query_semantics(ids, include_type=False)
    units = {}
    for project in semantic["project_units"]:
        assigned = [c["node"] for c in project["assignment"]["children"]]
        volume = [u for u in assigned if value(u, "UnitType") == ".VOLUMEUNIT."]
        length = [u for u in assigned if value(u, "UnitType") == ".LENGTHUNIT."]
        if len(volume) == 1:
            units[project["project_id"]] = unit_scale(volume[0])
        elif len(length) == 1:
            scale = unit_scale(length[0])
            units[project["project_id"]] = scale**3 if scale else None
    by_id = {p["express_id"]: p for p in analytic["products"]}
    rows, unresolved = [], 0
    for product in semantic["products"]:
        for assignment in product["assignments"]:
            definition = assignment["definition"]
            if value(definition, "Name") != "Qto_SpaceBaseQuantities":
                continue
            for child in definition["children"]:
                node = child["node"]
                if node["type_name"].upper() != "IFCQUANTITYVOLUME":
                    continue
                explicit = [c["node"] for c in node["children"] if c["attribute"] == "Unit"]
                scale = unit_scale(explicit[0]) if len(explicit) == 1 else units.get(product["project"]["express_id"])
                raw = value(node, "VolumeValue")
                if scale is None or raw is None:
                    unresolved += 1
                    continue
                qto = float(raw) * scale
                for record in by_id[product["express_id"]]["records"]:
                    if record["kind"] == "prism" and record["status"] == "complete":
                        rows.append({"id": product["express_id"], "item": record["source_item_id"],
                                     "quantity": value(node, "Name"), "qto_m3": qto, "analytic_m3": record["volume"],
                                     "difference_m3": record["volume"] - qto,
                                     "relative_difference": (record["volume"] - qto) / qto if qto else None,
                                     "uncut": record["uncut"]})
    return {"comparisons": rows, "unresolved_units": unresolved}


def column_bounds(model, analytic):
    columns = set(map(int, model.fast_by_type_ids("IfcColumn")))
    selected = [p for p in analytic["products"] if int(p["express_id"]) in columns and
                any(r["kind"] == "axis" and r["source"] == "derived" and r["status"] == "complete" for r in p["records"])]
    rows = []
    for p in selected[:32]:
        eid = int(p["express_id"])
        try:
            geometry = model.prepare_geometry(slopifc.GeometryOptions(express_ids=[eid], include_normals=False))
            vertices = [geometry.instance_mesh(i).vertices for i in range(len(geometry.instances))]
            if not vertices:
                rows.append({"id": str(eid), "status": "no_native_mesh"})
                continue
            points = np.concatenate(vertices)
            lo, hi = points.min(axis=0), points.max(axis=0)
            for r in p["records"]:
                if r["kind"] != "axis" or r["source"] != "derived" or r["status"] != "complete":
                    continue
                for segment in r["curve"]["segments"]:
                    if segment["type"] != "line":
                        continue
                    endpoints = np.array([segment["a"], segment["b"]])
                    outside = float(np.maximum(np.maximum(lo - endpoints, endpoints - hi), 0).max())
                    rows.append({"id": str(eid), "item": r["source_item_id"], "status": "compared",
                                 "outside_bounds_m": outside, "within_1mm": outside <= 0.001, "uncut": r["uncut"]})
        except Exception as error:
            rows.append({"id": str(eid), "status": "mesh_error", "error": str(error)})
    return rows


def evaluate(path, repeats):
    source = path.read_bytes()
    if source.startswith(b"version https://git-lfs"):
        raise ValueError(f"materialize only this requested sample: {path}")
    with slopifc.open_bytes(source, name=path.name) as model:
        ids = model.fast_by_type_ids("IfcProduct")
        times = []
        for _ in range(repeats):
            started = time.perf_counter()
            batch = model.query_analytic(ids)
            times.append((time.perf_counter() - started) * 1000)
        classes = defaultdict(Counter)
        statuses = Counter()
        products_with = defaultdict(set)
        for p in batch["products"]:
            cls = model.by_id(int(p["express_id"])).is_a().upper()
            classes[cls]["products"] += 1
            for r in p["records"]:
                statuses[f'{r["status"]}:{r["reason"] or ""}'] += 1
                if r["status"] == "complete":
                    key = f'{r["source"]}_{r["kind"]}'
                    classes[cls][key + "_records"] += 1
                    products_with[(cls, key)].add(p["express_id"])
        for (cls, key), members in products_with.items():
            classes[cls][key + "_products"] = len(members)
        # Compact per-record signatures permit review-to-review type/status
        # comparisons without committing raw query batches.
        signatures = []
        for product in batch["products"]:
            for record in product["records"]:
                curves = [record["curve"]] if record.get("curve") else []
                if record.get("outline"):
                    curves += [record["outline"]["outer"], *record["outline"]["inner"]]
                signatures.append({"product": product["express_id"],
                                   **{key: record.get(key) for key in ("source_item_id", "representation_identifier", "kind", "source", "reference", "status", "reason")},
                                   "segment_types": [s["type"] for curve in curves for s in curve["segments"]]})
        return {"sample": path.relative_to(ROOT).as_posix(), "sha256": hashlib.sha256(source).hexdigest(),
                "products": len(ids), "query_all_ms": times, "query_all_median_ms": statistics.median(times),
                "classes": dict(sorted(classes.items())), "record_statuses": dict(statuses.most_common()),
                "record_signatures": signatures,
                "column_mesh_bounds": column_bounds(model, batch), "space_qto": quantities(model, batch)}


def compare_records(before, after):
    if {s["sample"]: s["sha256"] for s in before["samples"]} != {s["sample"]: s["sha256"] for s in after["samples"]}:
        raise ValueError("Record comparison requires identical sample files and source hashes")
    def indexed(report):
        records = {}
        occurrences = Counter()
        for sample in report["samples"]:
            for record in sample["record_signatures"]:
                key = (sample["sample"], *(record[k] for k in
                       ("product", "source_item_id", "representation_identifier", "kind", "source")))
                occurrences[key] += 1
                records[(*key, occurrences[key])] = record
        return records
    old, new = indexed(before), indexed(after)
    common = old.keys() & new.keys()
    status_changes = Counter(f'{old[k]["status"]} -> {new[k]["status"]}' for k in common
                             if old[k]["status"] != new[k]["status"])
    type_changes = Counter()
    type_records = 0
    for key in common:
        a, b = old[key]["segment_types"], new[key]["segment_types"]
        if a != b:
            type_records += 1
            if len(a) == len(b):
                type_changes.update(f"{x} -> {y}" for x, y in zip(a, b) if x != y)
    return {"matched_records": len(common), "removed_records": len(old.keys() - new.keys()),
            "added_records": len(new.keys() - old.keys()),
            "status_changed_records": sum(status_changes.values()), "status_transitions": dict(status_changes),
            "segment_type_changed_records": type_records, "segment_type_transitions": dict(type_changes)}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "out/analytic/analytic-a1-corpus.json")
    parser.add_argument("--repeats", type=int, default=5)
    parser.add_argument("--compare", type=Path, help="Prior report with per-record signatures")
    args = parser.parse_args()
    report = {"library_sha256": hashlib.sha256(Path(slopifc._find_library()).read_bytes()).hexdigest(), "samples": []}
    for sample in SAMPLES:
        result = evaluate(ROOT / sample, args.repeats)
        report["samples"].append(result)
        print(sample, result["products"], round(result["query_all_median_ms"], 2), "ms", flush=True)
    if args.compare:
        report["record_changes"] = compare_records(json.loads(args.compare.read_text()), report)
        print(json.dumps(report["record_changes"], indent=2), flush=True)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + "\n")
