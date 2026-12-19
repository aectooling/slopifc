"""Compare sampling policies on full Python snapshots, excluding file opening."""

import argparse
from collections import Counter
import json
from pathlib import Path
from statistics import median
from time import perf_counter

from parallel_geometry import ROOT, fingerprint, slopifc


def benchmark(path, repeats, rebase=False, explore=False):
    rows = []
    expected = None
    cases = []
    with slopifc.open(path) as model:
        for quality in (None, slopifc.GeometryOptions().curve_quality):
            options = slopifc.GeometryOptions(
                analytical=True,
                void=True,
                curve_quality=quality,
                coordinate_to_origin=rebase,
            )
            for workers in (1, 8):
                g = model.prepare_geometry(options, workers=workers)
                current = fingerprint(g)
                if workers == 1:
                    serial = current
                if not explore:
                    assert current == serial, (path, quality, "parallel mismatch")
                occurrences = Counter()
                for (product, kind, item, _, *placement), count in current[0].items():
                    occurrences[(product, kind, item, *placement)] += count
                if expected is None:
                    expected = occurrences
                if not explore:
                    assert expected == occurrences, (
                        path,
                        quality,
                        "occurrence mismatch",
                    )
                before = {key[0] for key in expected}
                after = {key[0] for key in occurrences}
                counts = g.geometries.index_counts[g.instances.geometry_indices]
                rows.append(
                    dict(
                        workers=workers,
                        adaptive=quality is not None,
                        matches_serial=current == serial,
                        products=len(after),
                        removed_products=sorted(before - after),
                        added_products=sorted(after - before),
                        removed_occurrences=(expected - occurrences).total(),
                        added_occurrences=(occurrences - expected).total(),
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
    print(
        json.dumps(
            dict(model=path.stem, size=path.stat().st_size, rebase=rebase, rows=rows)
        ),
        flush=True,
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("samples", type=Path)
    parser.add_argument("repeats", type=int)
    parser.add_argument("models", nargs="*")
    parser.add_argument(
        "--rebase", action="store_true", help="Move geometry to the model origin"
    )
    parser.add_argument(
        "--explore", action="store_true", help="Report mismatches instead of stopping"
    )
    args = parser.parse_args()
    paths = args.models or [
        line.split("/", 1)[1]
        for line in (ROOT / "bench/corpora/geometry-default.txt")
        .read_text()
        .splitlines()
        if line.startswith("samples/")
    ]
    for name in paths:
        benchmark(args.samples / name, args.repeats, args.rebase, args.explore)
