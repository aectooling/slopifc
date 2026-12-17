# Host opening subtraction: performance and compatibility

Repeated opening subtraction previously cloned and clipped the entire accumulated
host mesh for each opening. Infinite planes fragmented remote material and
subdivisions accumulated. The 200-opening audit wall took tens of seconds; 2,000
openings exceeded 125 seconds. GLB preparation was fatal from 80 openings onward.

## Algorithm and limits

Hosts with at most 32 openings retain the original `subtractPrism` semantics:
convex cuts have no work budget, while concave cuts get a fresh decomposition
budget per opening. Batch bookkeeping does not charge those legacy cuts.

Larger hosts retain closed fragments, cache conservative bounds and merge once.
Simple cutters, including concave profiles, are validated/decomposed once per cut;
disjoint fragments pass through without cloning or clipping. Certified axis-aligned
boxes with exact f32 cutter planes use at most six exact slabs. This prevents
subdivisions from accumulating on the long residual box. Certification checks all
corners, outward faces and directed-edge cancellation. Inexact, near-coincident or
uncertain endpoint arithmetic does not use the exact-box shortcut.

A fragment-local near-coincidence or capping failure can require the original
whole-solid context. Retrying a merged fast-path result is insufficient: its
internal cap topology already differs from the original loop. On the first such
retry, replay all recorded cutters from the original input, in original order,
including cuts that failed locally. Commit that rebuilt mesh only after replay
succeeds, then continue in legacy whole-solid mode. Oblique sweeps use this path.
Incomplete attribution is finalized from the legacy outcomes, so a speculative
local failure cannot make a successfully replayed strict product partial.

Fast-path work uses a 10M-unit host allowance. Whole-solid replay/continuation uses
a separate 100M-unit legacy allowance, including failed attempts, rather than
charging legacy-sized work to the local-cut allowance. Both are finite. Scratch
resets per cut and has a 16 MiB limit. The replay log is bounded to 64K points and
16K cutters, including empty invalid cutters. Metadata and recorded loops use the
freeing allocator. The original host is borrowed and must remain alive and unchanged
until the last subtraction; the opening walker keeps its owner alive through finish.

Cuts and replay are transactional. Algorithm limits retain the last committed mesh,
record `opening_fallback`, mark the item/product incomplete and stop processing.
Strict mode rejects incomplete results. Replay exhaustion cannot replace committed
fast-path geometry with a half-rebuilt mesh. Actual allocation/count errors retain
their resource behavior. The legacy allowance is cost-adjusted protection, not a
claim that arbitrary main-compatible CSG is unbounded or linear-time here.

## Reproduction

The Python standard-library harness reads LFS cache objects in place; it never
pulls or materializes sample objects. Manifest columns are relative name, byte
size and readable path, separated by tabs.

```text
python bench/review/opening_perf.py generate CASES
python bench/review/opening_perf.py time EXE CASES timing.jsonl
python bench/review/opening_perf.py corpus MAIN HEAD manifest.tsv corpus.json
python bench/review/opening_perf.py isolation HEAD ISOLATION_CASES
```

The isolation case checks that a 4,000-opening wall retains partial cuts beside an
unrelated complete wall, with two exported products, in best-effort OBJ/GLB. It
also checks strict rejection with attributed opening-fallback records.

## Measurements

Windows x64, Zig 0.17.1. Build time is excluded from conversion timings.

OBJ wall time, seconds:

| Openings | Fast before | Fast after | Safe before | Safe after | After outcome |
|---:|---:|---:|---:|---:|---|
| 10 | 0.173 | 0.039 | 0.066 | 0.023 | existing failed item |
| 20 | 0.080 | 0.040 | 0.071 | 0.047 | existing failed item |
| 40 | 0.295 | 0.015 | 0.355 | 0.015 | complete |
| 80 | 1.791 | 0.015 | 2.613 | 0.016 | complete |
| 120 | 5.777 | 0.215 | 7.724 | 0.213 | existing failed item |
| 160 | 16.458 | 0.023 | 17.945 | 0.019 | complete |
| 200 | 29.308 | 0.022 | 37.585 | 0.023 | complete |
| 2000 | >125 timeout | 0.365 | >125 timeout | 0.376 | complete |

GLB wall time, seconds:

| Openings | Fast before | Fast after | Safe before | Safe after | After outcome |
|---:|---:|---:|---:|---:|---|
| 10 | 0.057 | 0.017 | 0.034 | 0.025 | complete |
| 20 | 0.041 | 0.027 | 0.062 | 0.047 | complete |
| 40 | 0.143 | 0.016 | 0.276 | 0.022 | complete |
| 80 | 0.233 fatal | 0.015 | 0.451 fatal | 0.022 | complete |
| 120 | 0.255 fatal | 0.177 | 0.388 fatal | 0.162 | complete |
| 160 | 0.210 fatal | 0.022 | 0.362 fatal | 0.037 | complete |
| 200 | 0.214 fatal | 0.022 | 0.317 fatal | 0.036 | complete |
| 2000 | 0.252 fatal | 0.220 | 0.253 fatal | 1.076 | complete |

Before is the original b35d617 single-run audit baseline; after is a round-2
single local run. Times include startup, parsing, geometry, reporting and export.
The parser/CLI also changed on main between those revisions. Small cases are
startup/noise dominated. Every completed old synthetic OBJ run reported failed
wall geometry. The new exact-box 40/80/160/200/2000 cases emit it. The measured
GLBs, including n=80 through 2000, are complete; old GLB was fatal from n=80.
This is the exact-box scaling fixture, not a general rotated/inexact-wall claim.

Corpus comparison against current main `b6dc598`, paired four-job ReleaseSafe runs (sum of subprocess wall times):

| Format | Main seconds | Head seconds | Artifact/outcome hashes | Canonical reports | Raw report hashes |
|---|---:|---:|---:|---:|---:|
| OBJ | 79.78 | 78.63 | 224/224 | 224/224 | 2/224 |
| GLB | 58.80 | 58.74 | 224/224 | 224/224 | 224/224 |

These timings are parity evidence, not isolated corpus speedup claims. All 224 outcomes match, including the 222 nonempty OBJ exports, 103 GLBs and existing failed exports. Raw OBJ reports differ only in parallel record order, which also varies in baseline self-comparisons. Canonical comparison sorts only records and preserves multiplicity, IDs, counts, failures and truncation. GLB reports are byte-identical.

## Review round 2 evidence

Rebased onto main b6dc598 (including #295). Across 49 review case/format/mode
comparisons, 48 artifact/report pairs are identical to main. The sole difference
is rp_a17_n160 GLB: main fails fatally, while head retains an explicitly partial
result. Every case where main exports geometry matches its artifact and report
exactly, including degenerate_40 and both rp_a17/rp_a30 families at 20, 32, 33,
40, 80 and 160 openings. No successful-main case loses a cut.

| Repro | GLB triangles | Volume (m^3) | Outcome |
|---|---:|---:|---|
| flush_r0_40 | 36,460 | 59.04000359058 | complete in best_effort and strict |
| flush_r0_42 | 40,016 | 58.39200404978 | complete in best_effort and strict |
| flush_r30_40 | same artifact as main | same as main | complete in both modes |
| degenerate_40 | 29,142 | 68.53125004163 | same partial outcome as main |
| rp_a17_n33 | 9,422 | 72.89820966808 | same partial outcome as main |
| rp_a17_n40 | 15,144 | 72.51486977485 | same partial outcome as main |
| rp_a30_n33 | 9,848 | 73.02336084397 | same partial outcome as main |
| rp_a30_n40 | 8,936 | 73.09335324896 | same partial outcome as main |
| rp_a30_n160 | 6,958 | 73.20069305457 | same partial outcome as main |

Flush 41 and 43 also match main, including strict acceptance/rejection. The two
jittered 32-opening round-1 fixtures and tilt_40 retain their parity regressions.

Astra's two/33-opening strip case now has identical triangle/vertex/normal buffers,
not only an equivalent solid: 332 GLB triangles and volume 208.00048828125 m^3,
with matching bounds and stored area 472.000732421875 m^2. Both strict exports are
complete with no diagnostics. The strip probe has winding 1. The unit regression
also proves all faces lie on known cell-boundary planes, checks every cell's
occupancy, and derives exterior area 279.999755859375 m^2. Closed edges alone would
not detect the old missing material.

Permanent tests include 40/42-opening IFC fixtures, complete best-effort and strict
native GLB preparation/serialization, analytic volume checks, and byte parity with
the original subtraction loop. Previous concave culling, allocation-failure, strip,
oblique and budget tests remain. New tests cover replay exhaustion without losing
committed cuts and bounded logging of invalid empty cutters.

Validation on current main: `zig build test` — 1176 passed, 2 platform skips;
`zig build native-test` — 42 passed; `zig build wasm` — all three wasm32 build steps
succeeded. The existing LLD shared-library warning is unchanged.

## Remaining scope

The fast scaling result is specific to certified exact boxes. General fractional,
rotated or non-box geometry can still grow and reach a bounded partial result.
The 2,200/2,500/3,000 inexact cases are not claimed complete; existing export
precision checks can still reject OBJ or some placements. Bounds probes remain
quadratic under a hard quota, and legacy whole-solid work is intentionally more
expensive. This is not a per-triangle spatial index or a general linear CSG solver.
Closed fragments retain internal faces. Scratch byte limits can differ by platform.
PR #298 was still open at verification; rebase and rerun the gates after it merges.
