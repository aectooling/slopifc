"""Compare triangle measurements on a common origin without altering either mesh."""

import argparse
from collections import defaultdict
import json
from pathlib import Path

import numpy as np


def measure(vertices, triangles, origin):
    """Report raw flux and, where possible, gross closed-component volume."""
    # Weld only exactly equal coordinates. Rounding here could close real gaps.
    points, indices = np.unique(np.asarray(vertices, dtype=np.float64)[triangles.reshape(-1)],
                                axis=0, return_inverse=True)
    faces = indices.reshape(-1, 3)
    a, b, c = (points[faces] - origin).transpose(1, 0, 2)
    normals = np.cross(b - a, c - a)
    twice_area = np.linalg.norm(normals, axis=1)
    terms = np.einsum("ij,ij->i", a, normals) / 6
    edges = defaultdict(list)
    for i, (x, y, z) in enumerate(faces.tolist()):
        for u, v in ((x, y), (y, z), (z, x)):
            edges[min(u, v), max(u, v)].append((i, u < v))
    result = {
        "triangles": len(faces),
        "degenerate_triangles": int(np.count_nonzero(twice_area == 0)),
        "area_m2": float(twice_area.sum() / 2),
        "signed_m3": float(terms.sum()),
        "boundary_edges": sum(len(e) == 1 for e in edges.values()),
        "overused_edges": sum(len(e) > 2 for e in edges.values()),
        "winding_conflicts": sum(len(e) == 2 and e[0][1] == e[1][1] for e in edges.values()),
        "gross_m3": None,
    }
    if result["boundary_edges"] or result["overused_edges"] or not np.all(twice_area > 0):
        return result

    # Adjacent faces must traverse the common edge in opposite directions.
    adjacency = [[] for _ in faces]
    for (i, fwd), (j, other) in edges.values():
        multiplier = -1 if fwd == other else 1
        adjacency[i].append((j, multiplier))
        adjacency[j].append((i, multiplier))
    signs = [0] * len(faces)
    volumes = []
    for seed in range(len(faces)):
        if signs[seed]:
            continue
        signs[seed] = 1
        component = [seed]
        for i in component:
            for j, multiplier in adjacency[i]:
                expected = signs[i] * multiplier
                if not signs[j]:
                    signs[j] = expected
                    component.append(j)
                elif signs[j] != expected:
                    return result
        # Rebase each disconnected component for numerical stability.
        anchor = a[seed]
        volume = np.einsum("ij,ij,i->", a[component] - anchor, normals[component],
                           [signs[i] for i in component]) / 6
        if not abs(volume) > 0:
            return result
        volumes.append(abs(float(volume)))
    if volumes:
        result.update(gross_m3=sum(volumes), components=len(volumes))
    return result


def aggregate(parts, origin):
    # Coincident parts can touch along complete edges. Do not weld across
    # instances or representation items, even when their positions agree.
    rows = [measure(v, t, origin) for v, t in parts]
    keys = ("triangles", "degenerate_triangles", "area_m2", "signed_m3",
            "boundary_edges", "overused_edges", "winding_conflicts")
    result = {key: sum(r[key] for r in rows) for key in keys}
    result["unmeasurable_parts"] = sum(r["gross_m3"] is None for r in rows)
    result["gross_m3"] = None
    if rows and not result["unmeasurable_parts"]:
        result["gross_m3"] = sum(r["gross_m3"] for r in rows)
        result["components"] = sum(r["components"] for r in rows)
    return result


def compare(path, ids):
    import ifcopenshell
    import ifcopenshell.geom
    import slopifc

    reference = ifcopenshell.open(str(path))
    settings = ifcopenshell.geom.settings()
    settings.set("use-world-coords", True)
    iterator = ifcopenshell.geom.iterator(settings, reference, 1, include=[reference[x] for x in ids])
    with slopifc.open(str(path)) as model:
        options = slopifc.GeometryOptions(express_ids=ids, coordinate_to_origin=True)
        geometry = model.prepare_geometry(options, workers=1)
        instances = defaultdict(list)
        for i, entity in enumerate(geometry.instances.entity_indices):
            instances[int(geometry.entities.express_ids[entity])].append(i)
        pending = set(ids)
        if iterator.initialize():
            while True:
                shape = iterator.get()
                key = shape.id
                pending.remove(key)
                ref = shape.geometry
                vertices = np.asarray(ref.verts).reshape(-1, 3)
                faces = np.asarray(ref.faces, dtype=np.int64).reshape(-1, 3)
                if not len(faces):
                    yield {"id": key, "missing": "ifcopenshell" if instances[key] else "both"}
                elif not instances[key]:
                    yield {"id": key, "missing": "slopifc"}
                else:
                    used = vertices[faces.ravel()]
                    origin = (used.min(axis=0) + used.max(axis=0)) / 2
                    groups = np.asarray(ref.item_ids)
                    if len(groups) != len(faces):
                        raise ValueError(f"Missing IfcOpenShell item IDs for #{key}")
                    parts = []
                    for i in instances[key]:
                        mesh = geometry.instance_mesh(i)
                        parts.append((mesh.vertices, mesh.triangles))
                    items = ((vertices, faces[groups == group]) for group in np.unique(groups))
                    yield {
                        "id": key,
                        "ifcopenshell": aggregate(items, origin),
                        "slopifc": aggregate(parts, origin),
                    }
                if not iterator.next():
                    break
        for key in sorted(pending):
            yield {"id": key, "missing": "ifcopenshell" if instances[key] else "both"}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file", type=Path)
    parser.add_argument("ids", nargs="+", type=int)
    parser.add_argument("--out", type=argparse.FileType("w", encoding="utf-8"), default="-")
    args = parser.parse_args()
    for row in compare(args.file, sorted(set(args.ids))):
        print(json.dumps(row, allow_nan=False), file=args.out)
