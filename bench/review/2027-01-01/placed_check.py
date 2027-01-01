"""Check the DigitalHub GLB after float32 placement, independently of the diagnostics."""
import argparse
import json
from pathlib import Path
import struct
import subprocess
import tempfile

import numpy as np

from geometry import check, digest, glb
from recovery import correct


MODEL = "FM_ARC_DigitalHub.ifc"
# Representation item IDs and number of placements of each closed solid.
SOLIDS = {121421: 13, 126660: 2, 129298: 2, 130735: 2, 135371: 2}


def normals(points):
    return np.cross(points[:, 1] - points[:, 0], points[:, 2] - points[:, 0])


def check_solid(vertices, indices):
    # The writer splits vertices at normal discontinuities. Weld by exact
    # rendered position and require one forward and one reverse use per edge.
    unique, ids = np.unique(vertices, axis=0, return_inverse=True)
    t = ids.ravel()[indices].astype(np.int64)
    u, v = t.ravel(), t[:, [1, 2, 0]].ravel()
    edges = u * len(unique) + v
    check((u != v).all() and len(np.unique(edges)) == len(edges), "collapsed or repeated edge")
    check(np.array_equal(np.sort(edges), np.sort(v * len(unique) + u)), "open edge")
    p = vertices[indices] - vertices[0]
    check((normals(p) * p[:, 0]).sum() > 0, "non-positive signed volume")
    longest = np.linalg.norm(p - p[:, [1, 2, 0]], axis=2).max(axis=1)
    return float((np.linalg.norm(normals(p), axis=1) / longest).min() * 1e6)


def inspect(data, verify):
    products, sha = glb(data)
    size = struct.unpack_from("<I", data, 12)[0]
    doc = json.loads(data[20:20 + size])

    def array(i):
        a = doc["accessors"][i]
        view = doc["bufferViews"][a["bufferView"]]
        offset = size + 28 + view.get("byteOffset", 0) + a.get("byteOffset", 0)
        dtype = np.dtype({5126: "<f4", 5125: "<u4", 5123: "<u2", 5121: "u1"}[a["componentType"]])
        width = {"VEC3": 3, "SCALAR": 1}[a["type"]]
        stride = view.get("byteStride", dtype.itemsize * width)
        return np.ndarray((a["count"], width), dtype, data, offset, (stride, dtype.itemsize))

    collapsed = reversed_count = 0
    affected = set()
    volumes = {}
    heights = {i: [] for i in SOLIDS}
    # Child matrices are the serialized render transforms. The scene root
    # separately restores the world origin and changes the up axis.
    nodes = doc["nodes"]
    check(set(nodes[0]["children"]) == set(range(1, len(nodes))), "unexpected hierarchy")
    for node in nodes[1:]:
        extra = node["extras"]
        item = int(extra.get("ifcRepresentationItemId", 0))
        m = np.asarray(node.get("matrix", np.eye(4)), dtype=np.float32).reshape(4, 4)[:, :3]
        for primitive in doc["meshes"][node["mesh"]]["primitives"]:
            v = array(primitive["attributes"]["POSITION"])
            t = array(primitive["indices"]).reshape(-1, 3)
            check(v.dtype == np.float32 and np.isfinite(v).all(), "invalid positions")
            # Keep all three multiplies and adds separate to reproduce the
            # canonical evaluation order without a fused multiply-add.
            placed = (v[:, :1] * m[0] + v[:, 1:2] * m[1] + v[:, 2:] * m[2] + m[3]).astype(np.float64)
            expected = normals((v.astype(np.float64) @ m[:3])[t])
            actual = normals(placed[t])
            check(np.isfinite(actual).all() and (expected != 0).any(axis=1).all(), "invalid source triangle")
            zero = (actual == 0).all(axis=1)
            flipped = ~zero & ((actual * expected).sum(axis=1) <= 0)
            collapsed += int(zero.sum())
            reversed_count += int(flipped.sum())
            if zero.any() or flipped.any():
                affected.add(int(extra["ifcExpressId"]))
            if item in SOLIDS:
                # Compare volume before placement so the old collapsed
                # triangles do not bias the comparison of the local meshes.
                tri = v.astype(np.float64)[t] - v[0]
                local = float((normals(tri) * tri[:, 0]).sum() / 6)
                check(local > 0 and volumes.setdefault(item, local) == local, "inconsistent solid")
            if verify and item in SOLIDS:
                heights[item].append(check_solid(placed, t))
    result = dict(sha256=sha, products=len(products), triangles=sum(products.values()),
                  collapsed=collapsed, reversed=reversed_count, affected=sorted(affected))
    result["local_volume_m3"] = volumes
    if verify:
        check(not affected, result)
        check({i: len(rows) for i, rows in heights.items()} == SOLIDS, "missing solid placements")
        result["min_altitude_um"] = {i: min(rows) for i, rows in heights.items()}
    return result, products.keys()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("--previous", type=Path)
    parser.add_argument("--web", required=True, type=Path)
    args = parser.parse_args()
    source = args.web / MODEL
    rows = Path(__file__).with_name("geometry.jsonl").read_bytes().splitlines()
    check(digest(source) == next(r["sha256"] for r in map(json.loads, rows) if r["model"] == MODEL),
          "unexpected source")
    expected_ids = previous_volumes = None
    with tempfile.TemporaryDirectory() as tmp:
        for previous, exe in ((True, args.previous), (False, args.exe)):
            if exe is None:
                continue
            fixed = Path(tmp) / ("previous.ifc" if previous else "current.ifc")
            correct(exe.resolve(), source, fixed)
            for chord in ([None] if previous else [None, "0.0001", "0.00001"]):
                path = fixed.with_name(f"{fixed.stem}-{chord}.glb")
                report = path.with_suffix(".json")
                quality = ["--curve-chord-error-metres", chord] if chord else []
                subprocess.run([exe.resolve(), "convert", fixed, "-o", path, "--geometry-report", report,
                                "--diagnostic-capacity", "10000", *quality],
                               capture_output=True, check=True, timeout=240)
                result, ids = inspect(path.read_bytes(), not previous)
                if expected_ids is None:
                    expected_ids = set(ids)
                check(ids == expected_ids, "product IDs changed")
                data = json.loads(report.read_bytes())
                check(not data["truncated"] and not data["counts"]["occurrences"]["failed_items"], "incomplete report")
                result.update(previous=previous, chord_metres=chord, repaired_sha256=digest(fixed),
                              partial_products=data["counts"]["products"]["partial"],
                              resource_limits=[r["sub_id"] for r in data["records"] if r["reason"] == "resource_limit"])
                if previous:
                    previous_volumes = result["local_volume_m3"]
                else:
                    retries = {"170739", "172689"} if chord == "0.00001" else set()
                    check(result["partial_products"] <= 8 + len(retries), "more partial products")
                    check(set(result["resource_limits"]) <= retries, "new coarsening")
                    check(not any(r["detail"] == "render_sliver" for r in data["records"]), "render loss")
                    if chord is None and previous_volumes is not None:
                        for i, volume in result["local_volume_m3"].items():
                            check(abs(volume / previous_volumes[i] - 1) < 0.001, (i, "volume drift"))
                print(json.dumps(result, allow_nan=False), flush=True)


if __name__ == "__main__":
    main()
