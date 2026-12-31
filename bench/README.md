# Benchmarks

Binding-separated harnesses under `bench/{cli,python,wasm}/`. Defaults are
repository-local: recursive discovery under `samples/` (224 IFC files) and JSON
artifacts under `bench/results/`. See the [dataset setup](../README.md#optional-benchmark-models).

| Binding | Orchestrator | Measured surface |
|---|---|---|
| [`cli/`](./cli/README.md) | Bun/TS | `slopifc` parse / convert |
| [`python/`](./python/README.md) | uv | `slopifc.open_bytes` |
| [`wasm/`](./wasm/README.md) | Bun | `runtime.open` / render-first session / lazy element data |

## Setup (all bindings)

```bash
uv sync --project bench/python --locked
(cd bench/cli && bun install)
(cd packages/wasm && bun install --frozen-lockfile)
(cd bench/wasm && bun install --frozen-lockfile)

zig build -Doptimize=fast
zig build python -Doptimize=fast
zig build wasm -Dwasm-optimize=fast
(cd packages/wasm && bun run build)
```

## Quick recipes

```bash
(cd bench/cli && bun run parse -- --limit 3 --repeat 2 --warmup)
uv run --project bench/python python bench/python/run.py parse --limit 3 --repeat 2 --warmup
(cd bench/wasm && bun run open -- --limit 3 --repeat 2 --warmup)
(cd bench/wasm && bun run geometry -- --warmup --limit 1)
(cd bench/wasm && bun run lazy-element -- --repeat 3)
```

Per-binding flags, timing boundaries, and suite details live in each README.

The [2027-01-01 engine review](./review/2027-01-01/README.md) includes
reproducible comparisons for CLI output, clash detection and Python tables.

The [2026-09-05 roadmap review probes](./review/2026-09-05/README.md) preserve
synthetic fixtures and baseline summaries for binding and parser bottlenecks.
They document their own timing boundaries separately from the shared contract
below.

The [2026-09-06 load cleanup controls](./review/2026-09-06-load-cleanup/README.md)
compare real-file loading and synthetic access before and after type-ID
translation caching and tokenizer specialization, with samples and provenance.

The [2026-10-10 cross-binding performance review](./review/2026-10-10/README.md)
separates historical phase1 gains from incremental experiments and final
production-source `35ff285` controls. It records all seven real/small fixtures,
Python/.NET and Grasshopper workflows, allocation tradeoffs, neutral/regressed
workloads, rejected ideas and local package validation, with exact timing and
artifact boundaries. The [future IFC diff readiness review](./review/2026-10-10/DIFF-READINESS.md)
documents preserved comparison data and the remaining semantic/identity/snapshot
design decisions; the historical review did not implement or benchmark a complete diff tool.

## Shared timing contract

- In-process Python and WASM probes keep input reads, runtime construction,
  cleanup, reporting, and artifact inspection **outside** timers. CLI probes
  time the whole subprocess, including its input reads, startup and cleanup;
  export timings also include output writes.
- `--repeat N` means N measured runs; rows store `samples_ms` and `median_ms`.
- `--warmup` means one unmeasured run on the first selected file. Nothing warms
  implicitly.

The [CLI audit reference](./cli/README.md#reproducible-audit-reference) has its
own explicit contract: one warmup per case by default, preserved individual
samples and artifact hashes, OBJ first-output observations, and separate RSS runs.

## Results

Raw benchmark and audit output is not committed (including `docs/audits/` JSON). Commit human-written reports and small
summary tables; reference raw data by the commit that contains it or a CI artifact.
Write new dumps, logs and CPU profiles under ignored `bench/results/`. Historical
raw data is available in git history at `36f882c` (historical reference);
use `git show 36f882c:path/to/file` to inspect an individual artifact. Benchmark
harnesses, corpus manifests, and inputs required by builds or tests stay tracked.

Canonical outputs are JSON (`schema_version: 1`) under `bench/results/`:

```text
bench/results/
├── parse/{cli,python,wasm-open}.json
├── export/{convert.json,obj/,dxf/}
├── geometry/wasm-geometry.json
└── interaction/wasm-lazy-element.json
```

## Layout

```text
bench/
├── README.md
├── corpora/geometry-default.txt
├── results/
├── cli/      # see cli/README.md
├── python/   # see python/README.md
└── wasm/     # see wasm/README.md
```
