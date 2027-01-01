"""Compare geometry coverage and check repair invariants on the pinned IFC corpus."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import statistics
import struct
import subprocess
import sys
import tempfile

from real_models import digest, run


def check(ok, message):
    if not ok:
        raise ValueError(message)


def glb(data):
    check(sys.byteorder == "little", "GLB index check needs a little-endian host")
    check(struct.unpack_from("<4sII", data) == (b"glTF", 2, len(data)), "GLB header")
    length, tag = struct.unpack_from("<I4s", data, 12)
    check(tag == b"JSON", "JSON chunk")
    doc = json.loads(data[20:20 + length])
    size, tag = struct.unpack_from("<I4s", data, 20 + length)
    buf = memoryview(data)[28 + length:]
    check(tag == b"BIN\0" and size == len(buf), "BIN chunk")
    mesh_sizes = []
    for mesh in doc["meshes"]:
        count = 0
        for primitive in mesh["primitives"]:
            pos = doc["accessors"][primitive["attributes"]["POSITION"]]
            idx = doc["accessors"][primitive["indices"]]
            view = doc["bufferViews"][idx["bufferView"]]
            start = view.get("byteOffset", 0) + idx.get("byteOffset", 0)
            dtype, width = {5121: ("B", 1), 5123: ("H", 2), 5125: ("I", 4)}[idx["componentType"]]
            end = start + width * idx["count"]
            check(end <= view.get("byteOffset", 0) + view["byteLength"] <= len(buf), "index span")
            indices = buf[start:end].cast(dtype)
            check(primitive.get("mode", 4) == 4 and len(indices) % 3 == 0, "triangles")
            check(indices and max(indices) < pos["count"], "index range")
            count += len(indices) // 3
        mesh_sizes.append(count)
    objects = Counter()
    for node in doc["nodes"]:
        if "mesh" in node:
            objects[int(node["extras"]["ifcExpressId"])] += mesh_sizes[node["mesh"]]
    return objects, hashlib.sha256(data).hexdigest()


def obj(data):
    # The header includes the source instance count. The footer has diagnostics.
    start = data.index(b"\nmtllib ")
    end = data.find(b"\n#", start)
    body = memoryview(data)[start:end if end >= 0 else len(data)]
    objects = Counter()
    prev = None
    offset = start
    for line in re.finditer(rb"\no [^_\n]+_(\d+)(?:_\d+)*\r?\n", body):
        if prev is not None:
            objects[prev] += data.count(b"\nf ", offset, start + line.start())
        prev = int(line[1])
        offset = start + line.start()
    if prev is not None:
        objects[prev] += data.count(b"\nf ", offset, start + len(body))
    check(sum(objects.values()) == data.count(b"\nf "), "OBJ object boundaries")
    return objects, hashlib.sha256(body).hexdigest()


def ordered_triangles(path):
    # Splitting a polygon changes the order in which a vertex is encountered.
    # Resolve each OBJ corner to the actual vertex and normal strings. Keep
    # object, material, winding, triangle order and output precision significant.
    points, normals = [None], [None]
    sha = hashlib.sha256()
    with path.open("rb") as stream:
        for line in stream:
            if line.startswith(b"v "):
                points.append(line)
            elif line.startswith(b"vn "):
                normals.append(line)
            elif line.startswith(b"f "):
                corners = line.split()[1:]
                check(len(corners) == 3, "OBJ triangle")
                for corner in corners:
                    v, n = corner.split(b"//")
                    sha.update(points[int(v)])
                    sha.update(normals[int(n)])
            elif line.startswith((b"o ", b"usemtl ")):
                sha.update(line)
    return sha.hexdigest()


def export(exe, source, fmt, *, baseline=False):
    directory = source.parent
    args = [exe, "convert", source.name, "-o", "m." + fmt]
    report = directory / "report.json"
    target = directory / ("m." + fmt)
    target.unlink(missing_ok=True)
    report.unlink(missing_ok=True)
    p = subprocess.run(args + ["--geometry-report", report.name, "--diagnostic-capacity", "100000"],
                       cwd=directory, capture_output=True, timeout=180)
    if baseline and source.name == "ifcbridge-model01.ifc" and fmt == "glb":
        check(p.returncode == 5 and b"UnsupportedSchema" in p.stderr, "old IFC4X2 status")
        return {"error": "UnsupportedSchema"}, Counter()
    check(p.returncode == 0, (source.name, fmt, p.stderr[:200]))
    d = json.loads(report.read_bytes())
    check(not d["truncated"] and d["stored_count"] == d["observed_count"], "short report")
    objects, mesh_hash = (glb if fmt == "glb" else obj)(target.read_bytes())
    check(objects and min(objects.values()) > 0, "empty mesh")
    counts = d["counts"]
    occurrences = counts["occurrences"]
    if not baseline:
        check(not counts["products"]["failed"] and not occurrences["failed_items"],
              (source.name, fmt, "failed product or item"))
        if source.name == "ifcbridge-model01.ifc":
            bearings = set(map(int, re.findall(rb"#(\d+)\s*=\s*IFCBEARING\s*\(", source.read_bytes())))
            check(len(objects) == 165 and len(bearings) == 8 and bearings <= objects.keys(),
                  "IFC4X2 product selection")
    details = Counter(r["detail"] for r in d["records"] if r["reason"] != "absent_representation")
    out = {
        "objects": len(objects), "triangles": sum(objects.values()), "mesh_sha256": mesh_hash,
        "products": counts["products"], "items": {k: occurrences[k] for k in
            ("attempted_items", "emitted_items", "unsupported_items", "failed_items")},
        "details": details,
    }
    if fmt == "obj":
        out["mtl_sha256"] = digest(directory / "m.mtl")
    default = subprocess.run(args, cwd=directory, capture_output=True, timeout=180)
    check(default.returncode == 0 or (default.returncode == 3 and b"IncompleteGeometry" in default.stderr),
          (source.name, fmt, default.stderr[:200]))
    out["default_exit"] = default.returncode
    return out, objects


def repair(exe, source, dest):
    proc = subprocess.run([exe, "repair-faces", source, "-o", dest], check=True,
                          capture_output=True, timeout=180)
    return int(re.search(rb"Split (\d+)", proc.stdout)[1])


def strict_exit(exe, source, fmt):
    """Check that a refusal leaves pre-existing output intact."""
    destination = source.parent / ("strict." + fmt)
    sidecar = destination.with_suffix(".mtl")
    report = source.parent / "strict.json"
    report.unlink(missing_ok=True)
    for path in (destination, sidecar):
        path.write_bytes(b"previous")
    proc = subprocess.run([exe, "convert", source.name, "-o", destination.name,
                           "--geometry-mode", "strict", "--geometry-report", report.name,
                           "--diagnostic-capacity", "100000"], cwd=source.parent, capture_output=True,
                          timeout=180)
    data = json.loads(report.read_bytes())
    if proc.returncode == 0:
        check(not data["failure"] and destination.stat().st_size > 1000, "empty strict export")
    else:
        check(proc.returncode == 3 and data["failure"], (source.name, fmt, proc.stderr[:200]))
        check(all(path.read_bytes() == b"previous" for path in (destination, sidecar)),
              (source.name, fmt, "strict refusal replaced previous output"))
    return proc.returncode


def verify(before, after, original, folder):
    source = folder / original.name
    shutil.copyfile(original, source)
    repaired = folder / "repaired" / original.name
    repaired.parent.mkdir()
    split = repair(after, source, repaired)
    second = folder / "again.ifc"
    check(repair(after, repaired, second) == 0 and digest(repaired) == digest(second), "second pass")
    check(digest(original) == digest(source), "source changed")
    if not split:
        check(digest(source) == digest(repaired), "unexpected rewrite")
    result = {"model": source.name, "sha256": digest(source), "faces_split": split}
    for fmt in ("glb", "obj"):
        old, prior = export(before, source, fmt, baseline=True)
        new, current = export(after, source, fmt)
        fixed, final = export(after, repaired, fmt)
        check(not prior - current, (source.name, fmt, "lost triangles", (prior - current).most_common(3)))
        if fmt == "obj" and fixed["mesh_sha256"] != new["mesh_sha256"]:
            for entry, path in ((new, source), (fixed, repaired)):
                entry["ordered_triangles_sha256"] = ordered_triangles(path.parent / "m.obj")
            check(new["ordered_triangles_sha256"] == fixed["ordered_triangles_sha256"],
                  (source.name, "repair changed OBJ triangles"))
        check(final == current and (fmt == "obj" or fixed["mesh_sha256"] == new["mesh_sha256"]),
              (source.name, fmt, "repair changed mesh"))
        check(fixed.get("mtl_sha256") == new.get("mtl_sha256"), "repair changed materials")
        check(fixed["details"]["non_planar_face"] <= new["details"]["non_planar_face"], "more warps")
        new["strict_exit"] = strict_exit(after, source, fmt)
        fixed["strict_exit"] = strict_exit(after, repaired, fmt)
        result[fmt] = {"before": old, "after": new, "repaired": fixed}
    return result


def measure(before, after, original, folder, repeat, index):
    # Geometry changes intentionally. Require stable files and diagnostics
    # across repeats of each executable. Verify coverage in a separate run.
    source = folder / original.name
    shutil.copyfile(original, source)
    result = {"model": source.name, "sha256": digest(source)}
    for fmt in ("obj", "glb"):
        if fmt == "glb" and source.name == "ifcbridge-model01.ifc":
            continue  # no successful baseline
        samples = {"before": [], "after": []}
        signatures = {}
        programs = [("before", before), ("after", after)]
        for n in range(repeat + 1):
            for key, exe in programs[::(-1 if (n + index) % 2 else 1)]:
                ms, signature = run(exe, source, fmt, folder, os.environ)
                check(not signature["exit"], (source.name, fmt, key))
                check(signature == signatures.setdefault(key, signature), (source.name, fmt, "unstable"))
                if n:
                    samples[key].append(ms)
        result[fmt] = {"samples_ms": samples,
                       "median_ms": {key: round(statistics.median(v), 4) for key, v in samples.items()}}
    return result


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("before", type=Path)
    args.add_argument("after", type=Path)
    args.add_argument("--web", type=Path, required=True)
    args.add_argument("--gni", type=Path, required=True)
    args.add_argument("--models", nargs="+")
    args.add_argument("--time-only", type=int, default=0, metavar="REPEATS",
                      help="time comparable exports separately with an even number of measured pairs")
    options = args.parse_args()
    if options.time_only < 0 or options.time_only % 2:
        args.error("use a positive even repeat count for timing")
    os.environ["SLOPIFC_OBJ_THREADS"] = "8"
    files = [p for p in options.web.glob("*.ifc") if p.stat().st_size > 1_000_000]
    files.extend(options.gni / f"model_{i}_arc.ifc" for i in (1, 2))
    check(len(files) == 23, "check the corpus revision")
    manifest = Path(__file__).with_name("real-models.jsonl")
    identity = {r["model"]: r["sha256"] for r in map(json.loads, manifest.read_bytes().splitlines())}
    if options.models:
        files = [f for f in files if f.name in options.models]
        check(len(files) == len(set(options.models)), "unknown model")
    for i, original in enumerate(sorted(files, key=lambda p: (p.stat().st_size, p.name))):
        check(digest(original) == identity[original.name], (original.name, "input differs from corpus"))
        with tempfile.TemporaryDirectory() as temp:
            inputs = options.before.resolve(), options.after.resolve(), original, Path(temp)
            row = measure(*inputs, options.time_only, i) if options.time_only else verify(*inputs)
            print(json.dumps(row), flush=True)


if __name__ == "__main__":
    main()
