#!/usr/bin/env python3
"""Synthetic Python type-query benchmarks, with parsing outside the timer."""
from __future__ import annotations

import argparse
import hashlib
from pathlib import Path
import sys

from lib import common


def document(records: bytes) -> bytes:
    return (b"ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;"
            + records + b"ENDSEC;END-ISO-10303-21;")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--source-root", type=Path, default=common.REPO_ROOT)
    ap.add_argument("--sizes", type=int, nargs="+", default=[1000, 100000])
    ap.add_argument("--repeat", type=int, default=7)
    ap.add_argument("--out", type=Path, default=common.DEFAULT_RESULTS / "access/python-type-queries.json")
    args = ap.parse_args()
    if args.repeat < 1 or any(n < 1 for n in args.sizes):
        ap.error("repeat and sizes must be positive")
    source = args.source_root.resolve()
    sys.path.insert(0, str(source / "packages/python/src"))
    import slopifc

    rows = []
    for n in args.sizes:
        points = document(b"".join(f"#{i}=IFCCARTESIANPOINT((1.,2.,3.));".encode()
                                   for i in range(1, n + 1)))
        mixed = document(b"".join(
            f"#{i}={'IFCWALL' if i % 2 else 'IFCWALLSTANDARDCASE'}();".encode()
            for i in range(1, n + 1)))
        sparse = document(b"#4294967298=IFCWALLSTANDARDCASE();" + b"".join(
            f"#{i}=MYCUSTOMENTITY();".encode() for i in range(1, n + 1))
            + b"#4294967297=IFCWALL();")
        cases = [
            ("points_exact", points, "IfcCartesianPoint", False, list(range(1, n + 1))),
            ("points_parent", points, "IfcGeometricRepresentationItem", True, list(range(1, n + 1))),
            ("dense_multi_parent", mixed, "IfcWall", True, list(range(1, n + 1))),
            ("sparse_multi_parent", sparse, "IfcWall", True, [4294967298, 4294967297]),
        ]
        for label, data, query, subtypes, expected in cases:
            samples = []
            with slopifc.open_bytes(data) as model:
                for rep in range(args.repeat + 1):
                    result, elapsed = common.timed_ms(lambda: model.fast_by_type_ids(query, subtypes))
                    assert list(result) == expected, label
                    if rep:
                        samples.append(elapsed)
                count = len(model)
            rows.append(common.Row(
                path=f"synthetic/{label}/{n}", size_bytes=len(data), ok=True,
                samples_ms=samples, median_ms=common.median(samples),
                entity_count=count, schema="IFC4",
                extra={"query": query, "include_subtypes": subtypes, "result_count": len(expected),
                       "result_id_sum": sum(expected), "input_sha256": hashlib.sha256(data).hexdigest()},
            ))
    artifact = Path(slopifc._find_library()).resolve()
    commit, dirty = common.git_info(source)
    result = common.build_result(
        benchmark="access.python.type_queries",
        rows=rows,
        config={"sizes": args.sizes, "repeat": args.repeat, "warmup_per_case": 1,
                "timing": "two ABI calls and output construction; excludes parsing and validation"},
        environment_extra={"measured_source_root": str(source), "measured_git_commit": commit,
                           "measured_git_dirty": dirty, "native_artifact": str(artifact),
                           "native_sha256": hashlib.sha256(artifact.read_bytes()).hexdigest(),
                           "numpy": getattr(slopifc._NUMPY, "__version__", None)},
    )
    common.write_json(args.out, result)
    for row in rows:
        print(f"{row.path}: {row.median_ms:.4f} ms")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
