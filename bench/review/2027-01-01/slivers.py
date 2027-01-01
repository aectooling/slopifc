"""Compare two repair-geometry builds on the pinned corpus, including placed triangles."""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re
import shutil
import statistics
import struct
import time
import tempfile

import numpy as np

from geometry import check, digest, export, repair, strict_exit
from placed_check import normals
from recovery import correct
from real_models import run


def read_glb(path):
    data = path.read_bytes()
    size = struct.unpack_from("<I", data, 12)[0]
    doc = json.loads(data[20:20 + size])

    def array(i):
        a = doc["accessors"][i]
        view = doc["bufferViews"][a["bufferView"]]
        start = size + 28 + view.get("byteOffset", 0) + a.get("byteOffset", 0)
        dtype = np.dtype({5126: "<f4", 5125: "<u4", 5123: "<u2", 5121: "u1"}[a["componentType"]])
        width = {"VEC3": 3, "SCALAR": 1}[a["type"]]
        stride = view.get("byteStride", dtype.itemsize * width)
        return np.ndarray((a["count"], width), dtype, data, start, (stride, dtype.itemsize))

    return doc, array


def replay(v, t, m):
    placed = (v[:, :1] * m[0] + v[:, 1:2] * m[1] + v[:, 2:] * m[2] + m[3]).astype(float)
    expected = normals((v.astype(float) @ m[:3])[t])
    actual = normals(placed[t])
    return expected, actual


def inspect_glb(path):
    """Recompute winding after the serialized f32 transform, independent of diagnostic tags."""
    doc, array = read_glb(path)
    losses = Counter()
    flat = reversed_count = local_flat = 0
    topology = {}
    for node in doc["nodes"]:
        if "mesh" not in node:
            continue
        mid = node["mesh"]
        m = np.asarray(node["matrix"], dtype=np.float32).reshape(4, 4)[:, :3]
        for index, primitive in enumerate(doc["meshes"][mid]["primitives"]):
            v = array(primitive["attributes"]["POSITION"])
            t = array(primitive["indices"]).reshape(-1, 3)
            check(np.isfinite(v).all(), "non-finite positions")
            expected, actual = replay(v, t, m)
            check(np.isfinite(actual).all() and np.isfinite(expected).all(), "bad coordinates")
            # A face already flat before placement has no reference normal.
            # Track these separately and reject any increase.
            valid = (expected != 0).any(axis=1)
            local_flat += int((~valid).sum())
            zero = valid & (actual == 0).all(axis=1)
            flipped = valid & ~zero & ((actual * expected).sum(axis=1) <= 0)
            flat += int(zero.sum())
            reversed_count += int(flipped.sum())
            if zero.any() or flipped.any():
                losses[node["extras"]["ifcExpressId"]] += int(zero.sum() + flipped.sum())
            if (mid, index) in topology:
                continue
            # Weld normal seams by exact position. Count unmatched directed
            # edges and excess uses separately (many source surfaces are open).
            unique, ids = np.unique(v, axis=0, return_inverse=True)
            tri = ids.ravel()[t].astype(np.int64)
            a, b = tri.ravel(), tri[:, [1, 2, 0]].ravel()
            tags = np.minimum(a, b) * len(unique) + np.maximum(a, b)
            _, inverse, counts = np.unique(tags, return_inverse=True, return_counts=True)
            imbalance = np.bincount(inverse.ravel(), weights=np.where(a < b, 1, -1))
            topology[mid, index] = (int(abs(imbalance).sum()), int(np.maximum(counts - 2, 0).sum()))
    return dict(flat=flat, reversed=reversed_count, affected=len(losses), local_flat=local_flat), losses, topology


def check_splits(old, new):
    """Only accept a different split if each pair retains its oriented perimeter."""
    if digest(old) == digest(new):
        return []
    before, after = old.read_bytes(), new.read_bytes()
    pattern = re.compile(rb"#(\d+)=\s*IFCPOLYLOOP\(\(#(\d+),#(\d+),#(\d+)\)\);")
    changed = []
    for x, y in zip(before.splitlines(keepends=True), after.splitlines(keepends=True), strict=True):
        if x == y:
            continue
        a, b = pattern.fullmatch(x.rstrip()), pattern.fullmatch(y.rstrip())
        check(a and b and a[1] == b[1], "unexpected repair-faces edit")
        changed.append((int(a[1]), tuple(map(int, a.groups()[1:])), tuple(map(int, b.groups()[1:]))))
    check(changed and len(changed) % 2 == 0, "unpaired triangle")
    wanted = {i for _, tri, _ in changed for i in tri}
    points = {}
    for m in re.finditer(rb"#(\d+)=\s*IFCCARTESIANPOINT\(\(([^)]+)\)", before):
        key = int(m[1])
        if key in wanted:
            points[key] = list(map(float, m[2].split(b",")))

    def measure(tris):
        edges = Counter((a, b) for tri in tris for a, b in zip(tri, tri[1:] + tri[:1]))
        perimeter = edges - Counter({(b, a): n for (a, b), n in edges.items()})
        check(len(perimeter) == 4 and len({a for a, _ in perimeter}) == 4, "bad perimeter")
        p = np.array([[points[v] for v in tri] for tri in tris])
        n = normals(p)
        check((n @ n.sum(axis=0) > 0).all(), "inverted cut")
        longest = np.linalg.norm(p - p[:, [1, 2, 0]], axis=2).max(axis=1)
        return perimeter, float((np.linalg.norm(n, axis=1) / longest).min())

    result = []
    for i in range(0, len(changed), 2):
        loops, prior, current = zip(*changed[i:i + 2])
        boundary, low = measure(prior)
        updated, high = measure(current)
        check(boundary == updated and high > low > 0, (loops, "worse split", low, high))
        result.append(dict(loops=loops, before_height=low, after_height=high))
    return result


def audit(before, after, source, row, root):
    old, fixed = (root / name / source.name for name in ("before", "after"))
    for path in (old, fixed):
        path.parent.mkdir()
    original = root / source.name
    shutil.copyfile(source, original)
    narrow_old, narrow_new = (folder / "faces.ifc" for folder in (old.parent, fixed.parent))
    n = repair(before, original, narrow_old)
    check(repair(after, original, narrow_new) == n, (source.name, "different split count"))
    splits = check_splits(narrow_old, narrow_new)
    correct(before, original, old)
    check(digest(old) == row["repaired_sha256"], (source.name, "wrong baseline"))
    changes = correct(after, original, fixed)
    second = root / "again.ifc"
    correct(after, fixed, second)
    check(digest(original) == row["sha256"], "original changed")
    check(digest(fixed) == digest(second), (source.name, "unstable repair"))
    result = dict(model=source.name, sha256=row["sha256"], repaired_sha256=digest(fixed),
                  faces_sha256=digest(narrow_new), changes=changes)
    if splits:
        result["improved_splits"] = splits
    for fmt in ("obj", "glb"):
        prior, previous = export(before, old, fmt)
        current, products = export(after, fixed, fmt)
        info = source.name, fmt
        reference = row[fmt]["corrected"]
        check(prior["mesh_sha256"] == reference["mesh_sha256"], (info, "wrong baseline export"))
        check(previous.keys() == products.keys(), (info, "product IDs changed"))
        check(current["default_exit"] == 0, (info, "incomplete default export"))
        check(current["products"]["partial"] <= prior["products"]["partial"], (info, "more partial products"))
        check(current["items"] == prior["items"], (info, "item coverage changed"))
        check(not current["details"] - prior["details"], (info, "more diagnostics", current["details"] - prior["details"]))
        current["strict_exit"] = strict_exit(after, fixed, fmt)
        check(current["strict_exit"] <= reference["strict_exit"], (info, "strict regression"))
        if fmt == "obj":
            check(prior["mtl_sha256"] == current["mtl_sha256"], (info, "materials changed"))
            obj_ids = products.keys()
        else:
            check(products.keys() == obj_ids, (info, "format coverage differs"))
            states = []
            for name, path in (("before", old), ("after", fixed)):
                stats, losses, edges = inspect_glb(path.parent / "m.glb")
                report = json.loads((path.parent / "report.json").read_bytes())
                actual = Counter()
                for record in report["records"]:
                    if record["detail"] in ("render_sliver", "render_damage"):
                        actual[record["product_id"]] += record["occurrences"]
                # The GLB cannot reveal losses that occurred earlier, while
                # converting local coordinates to metres. Four such reversals
                # were traced on the baseline school beam, item 1319969.
                upload = Counter()
                if name == "before" and source.name == "ISSUE_068_ARK_NUS_skolebygg.ifc":
                    upload["1320008"] = 4
                check(losses + upload == actual, (info, "placement count mismatch", losses - actual, actual - losses))
                stats.update(upload=sum(upload.values()), reported=sum(actual.values()), products=len(actual))
                result[name] = stats
                states.append((losses, edges))
            (prior_loss, previous_edges), (loss, edges) = states
            check(result["after"]["local_flat"] <= result["before"]["local_flat"], (info, "more local degeneracy"))
            check(not loss - prior_loss, (info, "new slivers", loss - prior_loss))
            check(edges.keys() == previous_edges.keys(), (info, "mesh layout changed"))
            worse = [k for k, counts in edges.items() if any(x > y for x, y in zip(counts, previous_edges[k]))]
            check(not worse, (info, "more unpaired or non-manifold edges", worse[:10]))
            result["remaining"] = dict(sorted(loss.items()))
        result[fmt] = current
    return result


def measure(before, after, source, root, repeat, index):
    """Time the opt-in pass and both regular exporters on the original IFC."""
    raw = root / source.name
    shutil.copyfile(source, raw)
    result = dict(model=raw.name, sha256=digest(raw))
    for fmt in ("repair", "glb", "obj"):
        samples = {"before": [], "after": []}
        signatures = {}
        for iteration in range(repeat + 1):
            programs = [("before", before), ("after", after)]
            if (iteration + index) % 2:
                programs.reverse()
            for name, exe in programs:
                if fmt == "repair":
                    target = root / "fixed.ifc"
                    start = time.perf_counter_ns()
                    changes = correct(exe, raw, target)
                    ms = round((time.perf_counter_ns() - start) / 1e6, 3)
                    signature = changes, digest(target)
                    target.unlink()
                else:
                    ms, signature = run(exe, raw, fmt, root, os.environ)
                    check(signature["exit"] == 0, (raw.name, fmt, name))
                check(signature == signatures.setdefault(name, signature), (raw.name, fmt, name, "unstable"))
                if iteration:
                    samples[name].append(ms)
        result[fmt] = {"samples_ms": samples, "median_ms": {
            k: round(statistics.median(v), 4) for k, v in samples.items()}}
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--web", type=Path, required=True)
    parser.add_argument("--gni", type=Path, required=True)
    parser.add_argument("--models", nargs="+")
    parser.add_argument("--time-only", type=int, default=0, metavar="REPEATS")
    options = parser.parse_args()
    if options.time_only < 0 or options.time_only % 2:
        parser.error("timing needs an even positive repeat count")
    os.environ["SLOPIFC_OBJ_THREADS"] = "8"
    rows = list(map(json.loads, Path(__file__).with_name("recovery-placed.jsonl").read_bytes().splitlines()))
    check(len(rows) == len({r["model"] for r in rows}) == 23, "expected 23 models")
    if options.models:
        check(set(options.models) <= {r["model"] for r in rows}, "unknown model")
    for index, row in enumerate(rows):
        name = row["model"]
        if options.models and name not in options.models:
            continue
        source = options.web / name
        if not source.is_file():
            source = options.gni / name
        check(digest(source) == row["sha256"], (name, "unexpected input"))
        with tempfile.TemporaryDirectory() as tmp:
            inputs = options.before.resolve(), options.after.resolve(), source
            if options.time_only:
                record = measure(*inputs, Path(tmp), options.time_only, index)
            else:
                record = audit(*inputs, row, Path(tmp))
            print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
