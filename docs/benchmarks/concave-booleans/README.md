# Concave Boolean follow-up audit

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/concave-booleans/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

This audit compares the parent of #230 (`73f8f09`) with its merged result
(`faf1db7`), and separately checks the small allocation/write cleanup in
`06e14ea`. All native libraries use Zig 0.16.0 **ReleaseSafe** on Windows x64;
the managed harness uses .NET 8 Release with tiered compilation disabled.

## Native preparation

`results.json` contains five alternating baseline/candidate process pairs per
case. Each process opens one model, runs two untimed preparation/copy warmups,
then measures repeated preparations and snapshot copies separately. Reported
values are medians of the five per-process medians, in milliseconds.

| Case | Before #230 | Merged #230 | Change |
| --- | ---: | ---: | ---: |
| Reported 562 MB architectural model, all products | 453.194 | 455.324 | +0.47% |
| Same model, excluding the three repaired slabs, diagnostics off | 543.128 | 537.319 | -1.07% |
| Same selection, diagnostics best effort | 548.969 | 549.627 | +0.12% |
| Model 0 architecture | 25.821 | 26.211 | +1.51% |
| Model 0 structure | 13.209 | 13.058 | -1.15% |
| Column fixture | 2.903 | 2.900 | -0.10% |
| Wall with opening fixture | 2.923 | 2.949 | +0.90% |

No material warm-preparation slowdown was observed on these cases. The full
model now returns 856 products / 1,897 instances, versus 853 / 1,894 before.
This is not identical work: cap fixes also change triangulation in some already
supported products. The column and structure controls have unchanged output
fingerprints; raw counts and fingerprints are retained for every case.

`final-results.json` compares merged #230 with the cleanup (`06e14ea`) using
five more alternating process pairs. Output geometry fingerprints match in all
three cases. These small edits did not demonstrate a speedup; observed medians
were slightly higher in two cases, with overlapping sample ranges.

| Case | Merged #230 | Cleanup | Change |
| --- | ---: | ---: | ---: |
| Reported architectural model, all products | 449.708 | 457.742 | +1.79% |
| Model 0 architecture | 26.190 | 26.502 | +1.19% |
| Wall with opening fixture | 2.926 | 2.911 | -0.49% |

Diagnostic reporting has a cost. The merged build's selected-product best-effort
case is approximately 12 ms (2%) slower than its diagnostics-off case. These are
separate case runs, not alternating diagnostic-mode pairs, so this is an
indicative comparison rather than a precise isolated overhead estimate.

The preparation timer excludes parsing, snapshot copying, disposal, Rhino
conversion and Grasshopper publication. The reported CPU and managed allocation
totals include preparation, copying and disposal across the measurement loop.
Peak working set includes the whole process and parser; it does not isolate
native geometry memory. Small fixture timings include fixed API overhead.
File I/O is warm. These results do not establish cold-load, GPU, WebAssembly,
ReleaseFast, or all-model performance parity.

## Grasshopper workflow

The four `gh-*.json` files compare the exact pre-fix plugin (`73f8f09`) with the
cleanup (`06e14ea`) in Rhino 8.35.26251.13001. Fresh processes ran in
baseline/candidate/candidate/baseline order. Each process performed one warmup
and five measured fresh-model sessions on the 50.6 MB `model_93.ifc`, yielding
ten observations per variant. This supported model permits the old plugin's
default diagnostics-off workflow to finish; the originally reported model
cannot complete that old default workflow.
The table uses the pooled median of ten session observations per variant.

| Stage | Before #230 | Cleanup | Change |
| --- | ---: | ---: | ---: |
| Open and statistics | 292.599 | 299.357 | +2.31% |
| Geometry, Rhino conversion and publication | 281.952 | 280.964 | -0.35% |
| Preview CPU solve | 26.443 | 26.358 | -0.32% |
| Cached recompute and downstream Preview | 23.577 | 23.316 | -1.11% |
| Wall selection and geometry | 45.452 | 45.389 | -0.14% |

The workflow returned 5,356 meshes with matching output signatures (IDs, types,
counts, bounds and legend) and zero Preview errors for both revisions. These
workflow signatures do not hash every vertex and triangle index.
Geometry-stage managed allocation rose
from 61,687,848 to 61,806,756 bytes (+0.19%); cached recompute rose from 2,754,200
to 2,779,616 bytes (+0.92%, approximately 25 KB additional during cached publication).
This includes UI dispatch and all managed threads; it is not a native heap
measurement. No material geometry/recompute slowdown was observed. The open
stage was 2.31% slower despite unchanged parser source; the raw observations
remain included rather than discarded. GPU drawing was not measured.

## Code and test review

Three independently reviewed production changes remove redundant work without
changing the geometry algorithm: remove one initial full-mesh clone, release
the vertex remap before allocating normals, and skip identity index rewrites.
The clipping-boundary bookkeeping, polygon validation and work limits remain
necessary for correctness and bounded resource use.

The dense-cap regression now checks each original boundary segment once and
each interior edge twice, plus an independently expected area; it no longer
freezes a fan's triangle count. The WASM scratch regression validates its
geometric oracle once and fingerprints both layout metadata and buffers for
subsequent preparations and retained snapshots, avoiding six redundant full
validations without weakening corruption detection.

The .NET regression probes were retained: six analytic variants and three
actual slab fixtures use independently expected volumes, occupancy and surface
checks. The previously reported 112,036 assertions include looped probes across
API modes; they are not 112,036 independent test scenarios. Allocation-failure
and Grasshopper coverage/cache checks exercise distinct contracts and were also
retained.

## Reproduction

Build each exact revision in a lightweight worktree with
`zig build native -Doptimize=ReleaseSafe -j1`. Keep the resulting DLLs separate.
Build `Perf.csproj` with `dotnet build -c Release -o HARNESS_DIRECTORY`.

Set the environment variables documented at the top of `run.py`, pointing the
fixture root at a checkout with only the listed IFC files materialized. Use a
dedicated harness directory: the driver replaces its `slopifc_native.dll`
between child processes. Run `python run.py` with other builds and benchmarks
idle. No model contents or binary libraries are stored with these measurements.

For the Grasshopper comparison, build `SlopIfc.Grasshopper.Tests` in each exact
worktree, stage its matching native DLL, and run its compiled test harness with
`--benchmark workflow --benchmark-file MODEL_93.ifc --benchmark-output REPORT.json`.
Use `DOTNET_TieredCompilation=0` and reverse process order for the second pair.
The [plugin README](../../../packages/dotnet/SlopIfc.Grasshopper/README.md)
documents the isolated licensed Rhino host and stage boundaries.
