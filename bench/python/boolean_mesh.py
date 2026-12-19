"""Interleave two source builds. Pass samples/, baseline package directory, optional model numbers."""

from collections import defaultdict
from contextlib import ExitStack
import importlib.util
import json
import os
from pathlib import Path
from statistics import median
import sys
from time import perf_counter, perf_counter_ns

import numpy as np

root = Path(__file__).resolve().parents[2]


def load(name, package):
    spec = importlib.util.spec_from_file_location(name, package / "__init__.py")
    api = importlib.util.module_from_spec(spec)
    sys.modules[name] = api
    spec.loader.exec_module(api)
    return api


def metrics(g):
    counts = g.geometries.index_counts[g.instances.geometry_indices] // 3
    ids = g.entities.express_ids[g.instances.entity_indices]
    totals = defaultdict(int)
    for key, n in zip(ids, counts):
        totals[int(key)] += int(n)
    return totals


def measure(g, selected):
    results = defaultdict(lambda: np.zeros(2))
    ids = g.entities.express_ids[g.instances.entity_indices]
    for key, index in zip(ids, g.instances.geometry_indices):
        if key in selected:
            mesh = g.mesh(int(index))
            a, b, c = mesh.vertices.astype(float)[mesh.triangles].transpose(1, 0, 2)
            area = np.linalg.norm(np.cross(b - a, c - a), axis=1).sum() / 2
            volume = abs((np.cross(a, b) * c).sum() / 6)
            results[int(key)] += [area, volume]
    return results


def compare(models, selected=None, repeats=5):
    samples = [[], []]
    for i in range(repeats + 1):
        for k in (i % 2, 1 - i % 2):
            start = perf_counter()
            g = models[k].prepare_geometry(selected[k] if selected else None)
            if i:
                samples[k].append((perf_counter() - start) * 1000)
            del g
    return [round(median(s), 3) for s in samples]


def reference(path, changed, after):
    import ifcopenshell
    import ifcopenshell.geom as geom

    model = ifcopenshell.open(str(path))
    products = [model.by_id(key) for key in changed]
    times = []
    for _ in range(6):
        start = perf_counter()
        iterator = geom.iterator(geom.settings(), model, 1, include=products)
        counts = defaultdict(int)
        for shape in iterator:
            counts[shape.id] += len(shape.geometry.faces_buffer) // 12
        times.append((perf_counter() - start) * 1000)
        del iterator
    return dict(
        version=ifcopenshell.version,
        ms=median(times[1:]),
        triangles=sum(counts.values()),
        same_counts=counts == {k: after[k] for k in changed},
    )


def fixtures(apis):
    for label, positions in [
        ("window", [(0, 0.5)]),
        ("door", [(0, 0)]),
        ("two doors", [(1, 0), (-1, 0)]),
        ("mixed", [(-1, 0), (1, 0.5)]),
        ("overcut", [(0, -0.1)]),
        ("rotated", []),
        ("mitred", []),
        ("rotated-mitred", []),
    ]:

        def point(i):
            x, z = positions[i]
            return f"({x:.1f},0.,{z:.1f})"

        if positions:
            src = (root / "testdata/wall_with_opening.ifc").read_text()
            src = src.replace("(1.5,0.,0.5)", point(0))
        else:
            src = (root / "testdata/mitred_wall.ifc").read_text()
            if label == "rotated":
                src = src.replace("1.8,", "2.,")
            if label == "mitred":
                src = src.replace("0.8,0.6", "1.,0.").replace("-0.8,-0.6", "-1.,0.")
        if len(positions) == 2:
            src = src.replace(
                "#60=",
                f"""#51=IFCCARTESIANPOINT({point(1)});
    #52=IFCAXIS2PLACEMENT3D(#51,#1,#2);
    #53=IFCLOCALPLACEMENT(#5,#52);
    #54=IFCOPENINGELEMENT('GO2',$,'Opening',$,$,#53,#43,$,$);
    #55=IFCRELVOIDSELEMENT('GV2',$,$,$,#20,#54);
    #60=""",
            )
        ms = [api.open_bytes(src.encode()) for api in apis]
        times = [[], []]
        tris = [0, 0]
        for i in range(102):
            for k in (i % 2, 1 - i % 2):
                start = perf_counter_ns()
                g = ms[k].prepare_geometry()
                if i > 0:
                    times[k].append((perf_counter_ns() - start) / 1000)
                tris[k] = len(g.instance_mesh(0).triangles)
                del g
        print(
            json.dumps(dict(fixture=label, triangles=tris, us=list(map(median, times))))
        )
        for m in ms:
            m.close()


apis = [
    load("before", Path(sys.argv[2])),
    load("after", root / "packages/python/src/slopifc"),
]
assert apis[0]._lib._handle != apis[1]._lib._handle
if sys.argv[1] == "--fixtures":
    fixtures(apis)
    sys.exit(0)
lines = (root / "bench/corpora/geometry-default.txt").read_text().splitlines()
if sys.argv[3:]:
    lines = [f"samples/2025_BIMfundamentals/model_{int(i)}.ifc" for i in sys.argv[3:]]
for line in lines:
    if not line.startswith("samples/"):
        continue
    path = Path(sys.argv[1]) / line.split("/", 1)[1]
    number = path.stem.split("_")[-1]
    with ExitStack() as stack:
        models = [stack.enter_context(api.open(path)) for api in apis]
        gs = [m.prepare_geometry() for m in models]
        a, b = map(metrics, gs)
        assert a.keys() == b.keys(), (number, a.keys() ^ b.keys())
        changed = sorted(key for key in a if a[key] != b[key])
        row = dict(
            model=number,
            products=len(a),
            triangles=[sum(a.values()), sum(b.values())],
            changed=changed,
            ms=compare(models),
        )
        if changed:
            old, new = [measure(g, changed) for g in gs]
            delta = [abs(new[k] - old[k]) / np.maximum(old[k], 1e-12) for k in changed]
            row.update(
                max_relative_change=np.max(delta, axis=0).tolist(),
                changed_triangles=[sum(d[k] for k in changed) for d in (a, b)],
                selected_ms=compare(
                    models,
                    [api.GeometryOptions(express_ids=changed) for api in apis],
                    11,
                ),
            )
            if os.getenv("IFCOPENSHELL_REFERENCE") == "1":
                row["reference"] = reference(path, changed, b)
        print(json.dumps(row), flush=True)
