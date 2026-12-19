"""Time native full snapshots and check each source occurrence after batching."""

from collections import Counter
from contextlib import ExitStack
import importlib.util
import os
from hashlib import sha256
import json
from pathlib import Path
import statistics
import sys
from time import perf_counter

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "packages/python/src"))
import slopifc  # noqa: E402

MODES = [
    (1, False),
    (2, False),
    (4, False),
    (8, False),
    (1, True),
    (4, True),
    (8, True),
]


def fingerprint(g):
    meshes = []
    for i in range(len(g.geometries)):
        mesh = g.mesh(i)
        h = sha256(mesh.vertices.tobytes())
        h.update(mesh.triangles.tobytes())
        if mesh.normals is not None:
            h.update(mesh.normals.tobytes())
        h.update(g.geometries.bounds[i].tobytes())
        meshes.append(h.digest())
    inst = g.instances
    items = inst.representation_item_ids
    if items is None:
        items = g.geometries.representation_item_ids[inst.geometry_indices]
    occurrences = Counter(
        (
            int(g.entities.express_ids[e]),
            int(g.entities.type_ids[e]),
            int(item),
            meshes[k],
            mat.tobytes(),
            int(flag),
            g.materials.names[m],
            g.materials.rgba[m].tobytes(),
        )
        for e, item, k, mat, flag, m in zip(
            inst.entity_indices,
            items,
            inst.geometry_indices,
            inst.matrices,
            inst.flags,
            inst.material_indices,
        )
    )
    return (
        occurrences,
        g.model_origin.tobytes(),
        g.model_bounds.tobytes(),
        g.world_from_model.tobytes(),
    )


def builds():
    package = os.getenv("SLOPIFC_BASELINE_PACKAGE")
    if not package:
        return [("current", slopifc)]
    spec = importlib.util.spec_from_file_location("baseline", Path(package) / "__init__.py")
    baseline = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = baseline
    spec.loader.exec_module(baseline)
    return [("baseline", baseline), ("current", slopifc)]


def run(path, repeats, apis):
    rows = []
    with ExitStack() as stack:
        models = [(name, stack.enter_context(api.open(path))) for name, api in apis]
        modes = MODES if len(models) == 1 else [(1, False), (1, True), (8, False), (8, True)]
        cases = [(name, f, n, share) for n, share in modes for name, f in models]
        samples = [[] for _ in cases]
        for i, (name, f, workers, share) in enumerate(cases):
            g = f.prepare_geometry(workers=workers, implicit_instancing=share)
            if i == 0:
                expected = fingerprint(g)
            else:
                assert fingerprint(g) == expected, (path, workers, share)
            rows.append(
                dict(
                    build=name,
                    workers=workers,
                    share=share,
                    instances=len(g.instances),
                    geometries=len(g.geometries),
                    batches=len(g.batches),
                    bytes=sum(c.nbytes for c in g.vertex_chunks + g.index_chunks),
                )
            )
            del g
        for r in range(repeats):
            for j in range(len(cases)):
                i = (j + r) % len(cases)
                if r % 2:
                    i = len(cases) - 1 - i
                _, f, workers, share = cases[i]
                start = perf_counter()
                g = f.prepare_geometry(workers=workers, implicit_instancing=share)
                samples[i].append((perf_counter() - start) * 1000)
                del g
    for row, times in zip(rows, samples):
        row.update(ms=round(statistics.median(times), 3), samples_ms=times)
    print(json.dumps(dict(model=path.stem, rows=rows)), flush=True)


if __name__ == "__main__":
    apis = builds()
    for line in (ROOT / "bench/corpora/geometry-default.txt").read_text().splitlines():
        if line.startswith("samples/"):
            path = Path(sys.argv[1]) / line.split("/", 1)[1]
            if not sys.argv[3:] or path.stem.split("_")[-1] in sys.argv[3:]:
                run(path, int(sys.argv[2]), apis)
