"""Compare sampling policies on full Python snapshots, excluding file opening."""

from collections import Counter
import json
from pathlib import Path
from statistics import median
import sys
from time import perf_counter

from parallel_geometry import ROOT, fingerprint, slopifc


def benchmark(path, repeats):
    rows = []
    expected = None
    cases = []
    with slopifc.open(path) as model:
        for quality in (None, slopifc.CurveQuality.adaptive()):
            options = slopifc.GeometryOptions(
                analytical=True, void=True, curve_quality=quality
            )
            for workers in (1, 8):
                g = model.prepare_geometry(options, workers=workers)
                current = fingerprint(g)
                if workers == 1:
                    serial = current
                else:
                    assert current == serial, (path, quality, "parallel mismatch")
                occurrences = Counter()
                for (product, kind, item, _, *placement), count in current[0].items():
                    occurrences[(product, kind, item, *placement)] += count
                if expected is None:
                    expected = occurrences
                assert expected == occurrences, (path, quality, "occurrence mismatch")
                counts = g.geometries.index_counts[g.instances.geometry_indices]
                rows.append(
                    dict(
                        workers=workers,
                        adaptive=quality is not None,
                        products=len({key[0] for key in occurrences}),
                        triangles=int(counts.sum()) // 3,
                        bytes=sum(c.nbytes for c in g.vertex_chunks + g.index_chunks),
                        samples_ms=[],
                    )
                )
                cases.append((options, workers))
                del g
        for r in range(repeats):
            for offset in range(len(cases)):
                i = (r + offset) % len(cases)
                options, workers = cases[i]
                start = perf_counter()
                g = model.prepare_geometry(options, workers=workers)
                rows[i]["samples_ms"].append(1000 * (perf_counter() - start))
                del g
    for row in rows:
        row["ms"] = median(row["samples_ms"])
    print(json.dumps(dict(model=path.stem, rows=rows)), flush=True)


if __name__ == "__main__":
    for line in (ROOT / "bench/corpora/geometry-default.txt").read_text().splitlines():
        if line.startswith("samples/"):
            benchmark(Path(sys.argv[1]) / line.split("/", 1)[1], int(sys.argv[2]))
