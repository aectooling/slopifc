"""Run once per engine with a samples/ directory and optional model numbers."""

import gc
import hashlib
import json
from pathlib import Path
import sys
from time import perf_counter

root = Path(__file__).resolve().parents[2]
ours = sys.argv[1] == "slopifc"
if ours:
    sys.path.insert(0, str(root / "packages/python/src"))
    import slopifc as api
    from slopifc.geometry import prepare_geometry
else:
    import ifcopenshell as api
    import ifcopenshell.geom as geom


def timed(fn, *args):
    start = perf_counter()
    value = fn(*args)
    return value, round((perf_counter() - start) * 1000, 5)


def names(products):
    return [p.Name for p in products]


def mesh(model):
    if ours:
        return prepare_geometry(model)
    iterator = geom.iterator(geom.settings(), model, 1)
    return [(s.id, len(s.geometry.faces_buffer) // 12) for s in iterator]


def sample(path, geometry):
    gc.collect()
    model, opening = timed(api.open, str(path))
    products, query = timed(model.by_type, "IfcProduct")
    values, read = timed(names, products)
    row = dict(open_ms=opening, query_ms=query, names_ms=read, products=len(products))
    if geometry:
        shapes, row["mesh_ms"] = timed(mesh, model)
        if ours:
            ids = shapes.entities.express_ids[shapes.instances.entity_indices].tolist()
            triangles = (
                int(
                    shapes.geometries.index_counts[
                        shapes.instances.geometry_indices
                    ].sum()
                )
                // 3
            )
        else:
            ids = [s[0] for s in shapes]
            triangles = sum(s[1] for s in shapes)
        row.update(rendered=sorted(set(ids)), triangles=triangles)
    pairs = sorted((p.id if ours else p.id(), n) for p, n in zip(products, values))
    row["digest"] = hashlib.sha256(json.dumps(pairs).encode()).hexdigest()
    row["entities"] = (
        len(model)
        if ours
        else len(getattr(model, "wrapped_data", model).entity_names())
    )
    if ours:
        model.close()
    return row


for line in (root / "bench/corpora/geometry-default.txt").read_text().splitlines():
    if not line.startswith("samples/"):
        continue
    path = Path(sys.argv[2]) / line.split("/", 1)[1]
    number = path.stem.split("_")[-1]
    if sys.argv[3:] and number not in sys.argv[3:]:
        continue
    path.read_bytes()
    for run in range(4):
        result = sample(path, number in {"190", "188"})
        print(
            json.dumps(
                dict(
                    engine="slopifc" if ours else api.version,
                    model=number,
                    size=path.stat().st_size,
                    run=run,
                    **result,
                )
            ),
            flush=True,
        )
