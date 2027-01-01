"""Try adjacent float32 coordinates for each reversed face, without rewriting the GLB."""
import argparse
from collections import defaultdict
from itertools import product
import json
from pathlib import Path

import numpy as np

from geometry import check, digest
from placed_check import normals
from slivers import read_glb, replay


def angles(a, b):
    cross = np.linalg.norm(np.cross(a, b), axis=1)
    return np.degrees(np.arctan2(cross, (a * b).sum(axis=1)))


def probe(v, t, face, matrices):
    original = v[t[face]]
    reference = normals(original[None].astype(float))
    # Independently choose the preceding, current or following float at
    # each of the three coordinates on each of the three corners.
    steps = np.asarray(list(product((-1, 0, 1), repeat=9))).reshape(-1, 3, 3)
    candidates = np.broadcast_to(original, steps.shape).copy()
    directions = np.where(steps > 0, np.float32(np.inf), np.float32(-np.inf))
    np.nextafter(candidates, directions, out=candidates, where=steps != 0)
    order = np.arange(candidates.size // 3).reshape(-1, 3)
    valid = np.ones(len(order), dtype=bool)
    for m in matrices:
        expected, actual = replay(candidates.reshape(-1, 3), order, m)
        valid &= (actual * expected).sum(axis=1) > 0
    deviation = angles(normals(candidates.astype(float)), reference)
    result = dict(trials=len(order), positive=int(valid.sum()),
                  within_one_degree=int((valid & (deviation <= 1)).sum()),
                  best_degrees=round(float(deviation[valid].min()), 5) if valid.any() else None)

    # A second, deliberately invasive control moves every copy of the tip
    # in the plane of this face until its altitude reaches one micrometre.
    tri = original.astype(float)
    edge = np.linalg.norm(tri - np.roll(tri, -1, axis=0), axis=1).argmax()
    a, b, tip = np.roll(tri, -edge, axis=0)
    axis = b - a
    height = tip - a - axis * np.dot(tip - a, axis) / np.dot(axis, axis)
    length = np.linalg.norm(height)
    check(0 < length < 1e-6, "expected a sub-micrometre altitude")
    changed = v.copy()
    match = (v == tip).all(axis=1)
    changed[match] = tip + (1e-6 / length - 1) * height
    near = match[t].any(axis=1)
    losses = 0
    for m in matrices:
        expected, actual = replay(changed, t[near], m)
        losses += int(((actual * expected).sum(axis=1) <= 0).sum())
    near[face] = False
    old = normals(v[t[near]].astype(float))
    new = normals(changed[t[near]].astype(float))
    area = np.linalg.norm(new, axis=1) / np.linalg.norm(old, axis=1)
    result["widened"] = dict(losses=losses, neighbours=len(old),
                             max_degrees=round(float(angles(old, new).max()), 5),
                             max_area_change_percent=round(float(np.abs(area - 1).max() * 100), 5))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("glb", type=Path)
    args = parser.parse_args()
    records = Path(__file__).with_name("slivers.jsonl").read_bytes().splitlines()
    row = next(r for r in map(json.loads, records) if r["model"] == "model_1_arc.ifc")
    check(digest(args.glb) == row["glb"]["mesh_sha256"], "unexpected GLB")
    doc, array = read_glb(args.glb)
    instances = defaultdict(list)
    for node in doc["nodes"]:
        if "mesh" in node:
            instances[node["mesh"]].append(node)
    observed = defaultdict(int)
    for mid, nodes in instances.items():
        if not any(n["extras"]["ifcExpressId"] in row["remaining"] for n in nodes):
            continue
        matrices = [np.asarray(n["matrix"], dtype=np.float32).reshape(4, 4)[:, :3] for n in nodes]
        for index, primitive in enumerate(doc["meshes"][mid]["primitives"]):
            v = array(primitive["attributes"]["POSITION"])
            t = array(primitive["indices"]).reshape(-1, 3)
            affected = defaultdict(list)
            for node, matrix in zip(nodes, matrices):
                expected, actual = replay(v, t, matrix)
                bad = (expected != 0).any(axis=1) & ((expected * actual).sum(axis=1) <= 0)
                for face in np.flatnonzero(bad):
                    key = node["extras"]["ifcExpressId"]
                    affected[int(face)].append(key)
                    observed[key] += 1
            for face, products in sorted(affected.items()):
                print(json.dumps(dict(mesh=mid, primitive=index, triangle=face, products=products,
                                      placements=len(matrices), **probe(v, t, face, matrices))))
    check(observed == row["remaining"], "different losses from the full audit")


if __name__ == "__main__":
    main()
