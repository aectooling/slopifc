# Benchmarks

Harnesses are split by binding under [`bench/`](../bench/): `cli/`, `python/`,
and `wasm/`. Recipes, methodology, and result schema live in
[`bench/README.md`](../bench/README.md).

## Preserved evidence

The **2026-09-26 fixed control**, measured at `73b14450`, is a preserved
CLI reference. The later [2026-10-10 cross-binding review](../bench/review/2026-10-10/README.md)
includes additional CLI and geometry controls. Neither is a fresh benchmark of
the current tree; compare only the workloads, revisions and timer boundaries
recorded with each result.

| Evidence | Workload and limits |
| --- | --- |
| [Engine performance review](../bench/review/2027-01-01/README.md) | Paired CLI exports, complete clash findings and Python table allocations on Windows x64. Includes synthetic controls and reproduction commands. |
| [Grasshopper audit](../bench/review/2026-10-08/grasshopper/README.md) | Managed/native crossing, Rhino mesh creation, preview and inspector controls, plus installed-host workflow comparisons; CPU timings are separate from viewport drawing. |
| [CLI audit reference](../bench/review/2026-09-26/README.md) | Parse and OBJ, seven samples per control case, four export workers, first-output upper bounds and separate RSS runs; raw JSON and hashes preserved in git history. |
| [Lazy semantic sessions](../bench/review/2026-09-21/lazy-semantic/README.md) | Render-first sessions and lazy element data; inspect the recorded timer boundaries separately from browser paint. |
| [Load cleanup controls](../bench/review/2026-09-06-load-cleanup/README.md) | Type translation/tokenizer changes with real-file and synthetic controls. |
| [Aggregate decoding](../bench/review/2026-09-05/aggregate-review-fixes/README.md) | Forward traversal of large lists, with small-value and nested controls. |
| [Convex profile triangulation](../bench/review/2026-09-05-convex-profile/README.md) | Synthetic convex/concave preparation and render-buffer parity. |

The older **8.01×** comparison with IfcOpenShell on 258 external-corpus files
is historical context. It is not the current 224-file sample corpus, a current
head-to-head measurement, or a geometry/export speed claim. The
[performance explainer](performance.html) distinguishes current mechanisms from
these measurements. Preserve new runs separately from the archived results.

## Quick start

```bash
uv sync --project bench/python --locked
(cd bench/cli && bun install)
(cd packages/wasm && bun install --frozen-lockfile)
(cd bench/wasm && bun install --frozen-lockfile)

zig build -Doptimize=fast
zig build python -Doptimize=fast
zig build wasm -Dwasm-optimize=fast
(cd packages/wasm && bun run build)

(cd bench/cli && bun run parse -- --limit 3 --repeat 2 --warmup)
uv run --project bench/python python bench/python/run.py parse --limit 3 --repeat 2 --warmup
(cd bench/wasm && bun run open -- --limit 3 --repeat 2 --warmup)
(cd bench/wasm && bun run geometry -- --limit 1 --repeat 2 --warmup)
```

Defaults use the recursive corpus under `samples/` (224 tracked IFC files)
and write JSON under `bench/results/`. The IFC files are LFS-backed; materialize
only the fixtures needed for a run, as described in [AGENTS.md](../AGENTS.md).

See [`bench/README.md`](../bench/README.md) for timer boundaries, Bun/uv
tooling, and the canonical result schema.
