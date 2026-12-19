"""Time native full snapshots and check each source occurrence after batching."""

from collections import Counter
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


def run(path, repeats):
    samples = [[] for _ in MODES]
    rows = []
    with slopifc.open(path) as f:
        for i, (workers, share) in enumerate(MODES):
            g = f.prepare_geometry(workers=workers, implicit_instancing=share)
            if i == 0:
                expected = fingerprint(g)
            else:
                assert fingerprint(g) == expected, (path, workers, share)
            rows.append(
                dict(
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
            for j in range(len(MODES)):
                i = (j + r) % len(MODES)
                workers, share = MODES[i]
                start = perf_counter()
                g = f.prepare_geometry(workers=workers, implicit_instancing=share)
                samples[i].append((perf_counter() - start) * 1000)
                del g
    for row, times in zip(rows, samples):
        row.update(ms=round(statistics.median(times), 3), samples_ms=times)
    print(json.dumps(dict(model=path.stem, rows=rows)), flush=True)


if __name__ == "__main__":
    for line in (ROOT / "bench/corpora/geometry-default.txt").read_text().splitlines():
        if line.startswith("samples/"):
            path = Path(sys.argv[1]) / line.split("/", 1)[1]
            if not sys.argv[3:] or path.stem.split("_")[-1] in sys.argv[3:]:
                run(path, int(sys.argv[2]))
