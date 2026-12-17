#!/usr/bin/env python3
"""Synthetic Python attribute access, with entity construction outside timing."""
from __future__ import annotations

import argparse
import hashlib
from pathlib import Path
import sys

from lib import common


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--source-root", type=Path, default=common.REPO_ROOT)
    ap.add_argument("--sizes", type=int, nargs="+", default=[1000, 10000])
    ap.add_argument("--repeat", type=int, default=7)
    ap.add_argument("--out", type=Path, default=common.DEFAULT_RESULTS / "access/python-attributes.json")
    args = ap.parse_args()
    if args.repeat < 1 or any(n < 1 for n in args.sizes):
        ap.error("repeat and sizes must be positive")
    source = args.source_root.resolve()
    sys.path.insert(0, str(source / "packages/python/src"))
    import slopifc

    rows = []
    for n in args.sizes:
        data = (b"ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;"
                + b"".join(f"#{i}=IFCWALL($,$,'Wall {i}',$,$,$,$,$,$);".encode()
                           for i in range(1, n + 1))
                + b"ENDSEC;END-ISO-10303-21;")
        expected = [f"Wall {i}" for i in range(1, n + 1)]
        for label in ("first_read_entities", "warm_entities", "positional"):
            samples = []
            with slopifc.open_bytes(data) as model:
                entities = [model.by_id(i) for i in range(1, n + 1)]
                for rep in range(args.repeat + 1):
                    if label == "first_read_entities":
                        # Recreate views and start with a cold file-level map
                        # each repetition. Neither reset is timed.
                        entities = [model.by_id(i) for i in range(1, n + 1)]
                        maps = getattr(model, "_attribute_names", None)
                        if maps is not None:
                            maps.clear()
                    read = (lambda: [entity[2] for entity in entities]) if label == "positional" else (
                        lambda: [entity.Name for entity in entities])
                    values, elapsed = common.timed_ms(read)
                    assert values == expected, label
                    if rep:
                        samples.append(elapsed)
            rows.append(common.Row(
                path=f"synthetic/{label}/{n}", size_bytes=len(data), ok=True,
                samples_ms=samples, median_ms=common.median(samples),
                entity_count=n, schema="IFC4",
                extra={"result_count": len(expected), "input_sha256": hashlib.sha256(data).hexdigest(),
                       "result_sha256": hashlib.sha256("\n".join(expected).encode()).hexdigest()},
            ))
    artifact = Path(slopifc._find_library()).resolve()
    commit, dirty = common.git_info(source)
    result = common.build_result(
        benchmark="access.python.attributes", rows=rows,
        config={"sizes": args.sizes, "repeat": args.repeat, "warmup_per_case": 1,
                "timing": "attribute/value access and result list; excludes parsing, views, resets, validation"},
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
