#!/usr/bin/env python3
"""Synthetic native parser scaling across type counts and ASCII spellings."""
from __future__ import annotations

import argparse
import hashlib
import sys
import time
from pathlib import Path

from lib import common

HEADER = b"ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('t','',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;"


def fixture(records: int, types: int, mixed_case: bool) -> bytes:
    names = [f"CUSTOMTYPE{i:04d}" for i in range(types)]
    return HEADER + b"".join(
        f"#{i + 1}={(names[i % types].lower() if mixed_case and (i // types) % 2 else names[i % types])}();".encode()
        for i in range(records)
    ) + b"ENDSEC;END-ISO-10303-21;"


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--repo", type=Path, default=common.REPO_ROOT, help="Isolated source/build checkout to measure")
    ap.add_argument("--records", type=int, default=100_000)
    ap.add_argument("--types", type=int, nargs="+", default=[1, 2, 4, 8, 32, 128, 256])
    ap.add_argument("--repeat", type=int, default=7)
    ap.add_argument("--warmup", action="store_true")
    ap.add_argument("--build-mode", required=True, help="Optimization mode used to build the loaded artifact")
    ap.add_argument("--out", type=Path, default=common.DEFAULT_RESULTS / "parse" / "python-type-diversity.json")
    args = ap.parse_args()
    if args.records <= 0 or args.repeat <= 0 or any(t <= 0 or t > min(args.records, 65536) for t in args.types):
        ap.error("records/repeat must be positive; types must be between 1 and min(records, 65536)")
    repo = args.repo.resolve()
    sys.path.insert(0, str(repo / "packages/python/src"))
    import slopifc

    library = Path(slopifc._lib._name).resolve()
    if not library.is_relative_to(repo):
        raise RuntimeError(f"Loaded native library outside the selected checkout: {library}")
    commit, dirty = common.git_info(repo)
    rows = []
    for mixed_case in (False, True):
        for types in args.types:
            data = fixture(args.records, types, mixed_case)

            def measure() -> tuple[float, int, str]:
                start = time.perf_counter_ns()
                model = slopifc.open_bytes(data)
                elapsed = (time.perf_counter_ns() - start) / 1_000_000
                try:
                    count, schema = len(model), model.schema
                    assert count == args.records and schema == "IFC4"
                    # Check one complete type bucket, including order and casing,
                    # outside the timed open. Native unit tests cover every u16 id.
                    ids = model.fast_by_type_ids("customtype0000", False)
                    assert list(ids) == list(range(1, args.records + 1, types))
                    assert model.by_id(1).type == "CUSTOMTYPE0000"
                finally:
                    model.close()
                return elapsed, count, schema

            if args.warmup:
                measure()
            samples = [measure()[0] for _ in range(args.repeat)]
            row = common.Row(
                path=f"synthetic/types-{types}/{'mixed' if mixed_case else 'upper'}",
                size_bytes=len(data), ok=True, samples_ms=samples,
                median_ms=common.median(samples), entity_count=args.records, schema="IFC4",
                extra={"type_count": types, "mixed_case": mixed_case, "fixture_sha256": hashlib.sha256(data).hexdigest()},
            )
            rows.append(row)
            print(f"types={types} mixed_case={mixed_case}: {row.median_ms:.3f} ms", flush=True)
    result = common.build_result(
        benchmark="parse.python-type-diversity",
        config={"records": args.records, "types": args.types, "repeat": args.repeat,
                "warmup": args.warmup, "timer_boundary": "slopifc.open_bytes(data)",
                "build_mode": args.build_mode, "slopifc_version": slopifc.version()},
        environment_extra={"git_commit": commit, "git_dirty": dirty, "source_root": str(repo),
                           "native_library": str(library), "native_library_sha256": sha256(library),
                           "interner_source_sha256": sha256(repo / "src/slopifc/parser/type_interner.zig"),
                           "harness_sha256": sha256(Path(__file__))},
        rows=rows,
    )
    common.write_json(args.out.resolve(), result)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
