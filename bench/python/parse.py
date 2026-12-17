#!/usr/bin/env python3
"""In-process Python parse benchmark — times ``slopifc.open_bytes`` only."""
from __future__ import annotations

import argparse
import sys
import time
from pathlib import Path

_PYTHON_ROOT = Path(__file__).resolve().parent
if str(_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(_PYTHON_ROOT))

from lib import common, corpus


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--corpus", default=None)
    ap.add_argument("--limit", type=int, default=None)
    ap.add_argument("--repeat", type=int, default=1)
    ap.add_argument("--warmup", action="store_true")
    ap.add_argument("--results-dir", default=None)
    ap.add_argument("--out", default=None)
    args = ap.parse_args(argv)

    try:
        repeat = common.parse_positive_int(args.repeat, "--repeat")
        if args.limit is not None and args.limit < 0:
            raise SystemExit("error: --limit must be >= 0")
        corpus_root = common.resolve_corpus(args.corpus)
        files = corpus.discover_ifc_files(corpus_root, limit=args.limit)
        if not files:
            raise SystemExit(f"error: no .ifc files under {corpus_root}")
        results_dir = common.resolve_results_dir(args.results_dir)
        out_path = Path(args.out).expanduser().resolve() if args.out else results_dir / "parse" / "python.json"
    except FileNotFoundError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    except SystemExit as e:
        msg = str(e)
        if msg:
            print(msg, file=sys.stderr)
        return 2

    common.ensure_slopifc_on_path()
    try:
        import slopifc
    except ImportError as e:
        print(
            f"error: could not import slopifc: {e}\n"
            "  build with: zig build python -Doptimize=ReleaseFast",
            file=sys.stderr,
        )
        return 2

    try:
        _ = slopifc.version()
    except Exception as e:  # noqa: BLE001
        print(
            f"error: slopifc native library unavailable: {e}\n"
            "  build with: zig build python -Doptimize=ReleaseFast",
            file=sys.stderr,
        )
        return 2

    common.print_run_banner(
        title="parse.python",
        corpus_root=corpus_root,
        files=files,
        surfaces=["slopifc.open_bytes"],
        repeat=repeat,
        warmup=args.warmup,
        results_dir=results_dir,
    )

    def measure(data: bytes) -> tuple[float, int, str]:
        t0 = time.perf_counter_ns()
        model = slopifc.open_bytes(data)
        dt_ms = (time.perf_counter_ns() - t0) / 1_000_000.0
        try:
            schema = model.schema
            count = len(model)
        finally:
            model.close()
        return dt_ms, count, schema

    if args.warmup:
        data = files[0].read_bytes()
        try:
            measure(data)
        except Exception:  # noqa: BLE001
            pass
        del data

    rows: list[common.Row] = []
    for i, path in enumerate(files, 1):
        rel = corpus.relative_posix(path, corpus_root)
        size = path.stat().st_size
        data = path.read_bytes()
        samples: list[float] = []
        schema: str | None = None
        count: int | None = None
        err: str | None = None
        fingerprints: set[tuple[str, int]] = set()
        try:
            for _ in range(repeat):
                dt_ms, entity_count, file_schema = measure(data)
                samples.append(dt_ms)
                fingerprints.add((file_schema, entity_count))
                schema = file_schema
                count = entity_count
            if len(fingerprints) > 1:
                err = "inconsistent schema/entity_count across repeats"
        except Exception as e:  # noqa: BLE001
            err = common.bound_error(f"{type(e).__name__}: {e}")
        finally:
            del data

        ok = err is None and len(samples) == repeat
        row = common.Row(
            path=rel,
            size_bytes=size,
            ok=ok,
            samples_ms=samples,
            median_ms=common.median(samples) if samples else None,
            entity_count=count,
            schema=schema,
            error=err,
            extra={"stage": None if ok else "open_bytes"},
        )
        rows.append(row)
        tag = common.fmt_ms(row.median_ms or 0) if row.ok else f"✗({row.error})"
        if i <= 5 or i % 25 == 0 or i == len(files):
            print(f"[{i:>3}/{len(files)}] {common.fmt_bytes(size):>10}  {tag:>14}  {rel}", flush=True)

    result = common.build_result(
        benchmark="parse.python",
        config={
            "corpus_root": str(corpus_root),
            "repeat": repeat,
            "warmup": args.warmup,
            "limit": args.limit,
            "timer_boundary": "slopifc.open_bytes(data)",
            "slopifc_version": slopifc.version(),
        },
        rows=rows,
    )
    common.write_json(out_path, result)
    print(f"wrote {out_path}")
    agg = result["aggregate"]
    print(
        f"ok={agg['succeeded']}/{agg['attempted']}  "
        f"geomean={common.fmt_ms(agg['geomean_ms'])}  "
        f"throughput={agg['throughput_mib_s']:.1f} MiB/s"
    )
    return common.exit_code_for_rows(rows)


if __name__ == "__main__":
    raise SystemExit(main())
