# WASM benchmarks

Bun harnesses for `@aectooling/slopifc-wasm`.

| Command | Measured surface | Default selection | Output |
|---|---|---|---|
| `open` | `await runtime.open(bytes)` only | full `samples/` | `bench/results/parse/wasm-open.json` |
| `geometry` | `await runtime.prepareSnapshot(bytes, options)` | `corpora/geometry-default.txt` (10 files) | `bench/results/geometry/wasm-geometry.json` |
| `lazy-element` | render-first startup, first element request, and cached requests | viewer sample or `--file` | `bench/results/interaction/wasm-lazy-element.json` |

Use `--all` on geometry to expand to the full discovered corpus.

## Setup

```bash
(cd packages/wasm && bun install --frozen-lockfile)
(cd bench/wasm && bun install --frozen-lockfile)
zig build wasm -Dwasm-optimize=fast
(cd packages/wasm && bun run build)
```

Harnesses import `../../packages/wasm/dist/index.js` directly so they work even
when Bun's `file:` install omits the gitignored `dist/` directory.
`package.json` still declares `@aectooling/slopifc-wasm` as a local dependency for
lockfile/tooling continuity.

## Recipes

```bash
(cd bench/wasm && bun run open -- --limit 3 --repeat 2 --warmup)
(cd bench/wasm && bun run geometry -- --warmup --limit 1)
(cd bench/wasm && bun run geometry -- --all --limit 5 --warmup)
(cd bench/wasm && bun run lazy-element -- --repeat 3)
(cd bench/wasm && bun run lazy-element -- --file samples/2026_BIMprojects/model_1_arc.ifc --repeat 3)
(cd bench/wasm && bun run all -- --limit 1 --warmup)
```

Common flags: `--corpus`, `--limit`, `--repeat`, `--warmup`, `--results-dir`,
`--wasm`, `--out`. Geometry also accepts `--all`.

`lazy-element` accepts one IFC file. It measures `openSession` and the
render-first `prepareSnapshot` separately, then records the first and cached
`getElementData` calls. Pass `--express-id` to pin a known product. Without it,
an untimed discovery session probes up to 512 product rows, then the measured
sessions start with empty caches. The benchmark fails if the initial snapshot
contains eager element data or if repeated requests do not return the same
cached result object.

**Warning:** a full geometry corpus run can take hours. Prefer the default
manifest or `--limit` first.

## Timing

- Input reads, runtime construction, dispose/close, GC, and reporting stay
  **outside** timers.
- Run with `bun --expose-gc` (the orchestrator does this) so harnesses can
  collect between iterations.
- `--repeat N` means N measured runs; rows store `samples_ms` and `median_ms`.
- `--warmup` means one unmeasured run on the first selected file.
- Geometry records an untimed first `prepareSnapshot` as `first_ms`, then
  measured repeats, and fails the row on fingerprint/count drift.
- Geometry reports `snapshot_ok` separately from `viewer_load_ok`. Manifest
  rows default to `body`, which requires at least one instance and geometry;
  optional `| instances | geometries | body|snapshot` columns pin exact counts
  and representation expectations. A zero-geometry snapshot therefore cannot
  be reported as a viewer success for a supported Body case.
- Lazy-element input reads, WASM compilation, target discovery, disposal, and
  reporting stay outside timers. Each measured sample uses a fresh session.

## Layout

```text
bench/wasm/
├── README.md
├── package.json / bun.lock
├── run.mjs            # orchestrator
├── open.mjs           # parse/open harness
├── geometry.mjs       # prepareSnapshot harness
└── lazy-element.mjs   # render-first and selected-element harness
```

See [`../README.md`](../README.md) for shared result schema and other bindings.

### Selection access

```bash
bun bench/wasm/selection.mjs --build --optimize fast --warmup --repeat 7 --out /tmp/selection-candidate.json
```

This synthetic benchmark imports TypeScript source directly. No package build
is needed. `--build` runs `zig build wasm -Dwasm-optimize=fast` in the selected
checkout and records the invocation and compiler version. The harness accepts
`debug`, `safe`, `fast`, and `small` labels (legacy names remain accepted), normalized to short names in results.
`--optimize` remains required. Without
`--build`, the optimization mode is caller-declared and artifact build provenance
is unverified. Bun's embedded Zig version is not the WASM compiler version.

Use `--package-root /path/to/checkout` to measure another built revision with
the same fixtures, and separate `--out` paths to preserve each run. New outputs
use the shared `schema_version: 1`, `environment`, `rows`, and `aggregate`
envelope. Each metric has a row with `samples_ms` and `median_ms`; fixture,
WASM and relevant source hashes record the measured inputs. Historical JSON
files retain their original format and measurements.

Each fixture alternates indexed traversal and iterator order between rounds.
Each traversal starts with its own fresh selection. This keeps the iterator
control independent of the indexed cache. `--warmup` adds one untimed traversal
per fixture and metric; without it there is no warmup. Selection creation and
opening are outside timers. Indexed traversal includes the initial cache fill.
Iterator timings are controls and should not be advertised as an iterator
speedup. Run baseline and candidate separately on an otherwise idle machine;
repeat in reverse order to check run-order drift.

The first indexed access allocates four bytes per selected row, including an
`at(0)` request. Each live selection owns its cache. The benchmark measures full
traversals and does not measure peak memory or workloads with many live
selections. Streaming iteration already avoids this indexed-access cost.

### Aggregate access

```bash
bun bench/wasm/aggregate.mjs --build --optimize fast --warmup --repeat 7 --out /tmp/aggregate-candidate.json
bun bench/wasm/aggregate-small.mjs --optimize fast --warmup --repeat 11 --baseline-root /path/to/baseline --out /tmp/aggregate-small-comparison.json
```

These synthetic benchmarks import TypeScript source directly. No package build
is needed. `--build` runs `zig build wasm -Dwasm-optimize=fast` in the selected
checkout and records the invocation and compiler version. The harness accepts
`debug`, `safe`, `fast`, and `small` labels (legacy names remain accepted), normalized to short names in results.
`--optimize` remains required. Without
`--build`, the optimization mode is caller-declared and artifact build provenance
is unverified. Bun's embedded Zig version is not the WASM compiler version.

Use `--package-root /path/to/checkout` to measure another built revision with
the same fixtures, and separate `--out` paths to preserve each run. New outputs
use the shared `schema_version: 1`, `environment`, `rows`, and `aggregate`
envelope. Each metric has a row with `samples_ms` and `median_ms`; fixture,
WASM and relevant source hashes record the measured inputs. Historical JSON
files retain their original format and measurements.

`aggregate.mjs` measures complete decoding of 1k, 2k, 4k and 8k references.
`--warmup` adds one untimed decode per fixture; there is no implicit warmup.
Opening, entity lookup and complete output verification are outside timers.

`aggregate-small.mjs` measures scalar values and flat numeric lists of length
1, 2, 3, 4, 8 and 16. Nested cases include four single-child wrappers around
lists of 256 through 2048 values and chains of depth 4 through 256. These catch
both incorrect nested values and rescanning hidden behind small immediate
child counts. If the baseline rejects a deep case with its 32-index path limit,
the output records an unsupported row with no samples and a null median. The
candidate must still decode that case correctly and is timed. Unsupported rows
count as skipped, never as successful baseline decodes. Each row records the operation count, so compare only matching
rows. Flat cases default to 8192 getters, wide cases to 8, and deep cases to 64.
Use `--operations 1 --repeat 1` for a correctness smoke check only.

When `--baseline-root` is supplied, both entity-store implementations use the
target checkout's runtime adapter and exactly the same WASM artifact. This
isolates the JavaScript decoding algorithm, including its ABI call count. It
does not compare the two revisions' native implementations or package ABIs.
Use an ABI-compatible older store, such as the aggregate optimization's base.
Omit the option for a candidate-only run. The output records hashes for both
wrappers and the shared artifact.

This comparison alternates baseline/candidate execution order each round and
runs full Bun GC before each timed block. `--warmup` adds twice the row's
operation count per fixture and variant. Full decoded-value assertions always
run before timing and therefore prime the decoder even without `--warmup`.
The timer includes `get(0)` and traversal to the final numeric leaf for a
checksum. Opening, cached wrapper creation, GC and assertions are excluded.
Run timings on an idle machine with no parallel builds or benchmarks. Small
operation wins alone do not establish a whole-model improvement.

### Profile triangulation

The generated convex and concave profile suite needs no LFS corpus. It times
`model.prepare()` on fresh models with opening subtraction disabled; fixture
construction, open, output checks, hashing, and close are outside the timer.
Each case has one warmup. Results use schema version 1, preserve individual
samples, and include fixture, render, source revision, tracked source diff,
WASM artifact, and harness hashes. The command records the expected ReleaseFast
build configuration; build the target checkout first to establish provenance.

```sh
zig build wasm -Dwasm-optimize=fast
bun bench/wasm/profile-triangulation.ts --out bench/results/profile-candidate.json
# Build the baseline checkout separately, then use the same harness:
bun bench/wasm/profile-triangulation.ts --source-root /path/to/baseline --out bench/results/profile-baseline.json
```

Compare matching fixture and render hashes before timing differences. The
suite checks extrusion counts and repeated output stability. It measures the
whole WASM preparation path, so it does not isolate native triangulation cost.
The native tests separately compare the convex fan's triangles to ear clipping
for the tested profiles and verify closed meshes, winding, concavity, and profile
holes. The fan is deterministic, but exact triangle order can differ from ear
clipping for extremely ill-conditioned coordinates. These synthetic cases do
not establish a speedup on a representative building corpus.

### Lazy semantic sessions

```sh
# Build the package first, then run benchmarks serially without other builds.
node --expose-gc bench/wasm/lazy-element.mjs \
  --file samples/2026_BIMprojects/model_1_arc.ifc --eager \
  --sample-size 128 --seed 20260921 --out bench/results/lazy-ifc/model_1_arc.json
node --expose-gc bench/wasm/lazy-element.mjs \
  --file samples/2026_BIMprojects/model_6_arc.ifc \
  --out bench/results/lazy-ifc/model_6_arc.json
```

The benchmark samples products uniformly without replacement from the prepared
product, metadata, and render IDs. Sorting IDs before seeded Fisher-Yates
sampling makes the sample independent of discovery order. Products without
semantic data stay in the sample, with detail counts recorded per product.
`--express-id` is a diagnostic single-product mode, not a representative p95.

Each fresh session measures the first request for each sampled product, then
its cached requests. First requests share definition/material caches populated
by earlier selections, as an interactive session does. They are not isolated
empty-cache timings for every product. GC and diagnostic reads are outside the
query timers. Output preserves the sampled IDs, individual durations, p95,
phase boundaries, cache growth, independent semantic-only preparation timings,
and optional eager extraction timings. Eager structure timing includes grids,
levels, product structure, and element data, so it is an upper bound for element
extraction alone.

The command rejects Node runs without `--expose-gc`.
Memory checkpoints run after GC before open, after snapshot preparation, after
1, 32, 64, 96, and 128 selections, and after disposal. Process RSS includes
caller-owned source, runtime, native WASM capacity, snapshot, caches, and
allocator overhead. Native counters and snapshot bytes explain components;
they must not be summed with RSS. RSS is resident process memory, not exact
live allocation accounting, and allocators may retain freed pages after close.
JS cache bytes are not separately attributed; entry counts accompany heap/RSS
checkpoints. Node provides useful heap accounting; Bun's reported heap counters
can differ from V8 and should not be interpreted as exact live JS bytes.

These runs use in-process sessions. Browser workers add isolate overhead and
structured-cloned element results on the host. No browser memory claim follows
from these numbers. Keep session use opt-in outside the viewer until measuring
the target browser/device budget. The harness records runtime/CPU, revision,
fixture and WASM hashes, and its own hash so runs can be compared.

The viewer's structural gate accepts `SLOPIFC_PERF_FIXTURE` and
`SLOPIFC_STRUCTURE_MAX_MS`, defaulting to 2000 ms for explicit fixtures. It
measures the interval from `structure` to `copying`, excluding native geometry
preparation. The default tiny fixture has no wall-clock assertion.
