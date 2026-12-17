# Optional physical-unit curve sampling

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/curve-quality/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

The isolated runtime change is `68cba57`, measured against exact prerequisite
`7a210e5`. That prerequisite combines PR213's angle-unit/swept-disk stack with
the original PR210/212/214 resource-failure and count guards. Both sides use
Zig 0.16.0 ReleaseFast on Windows x64. The public PR targets PR213 and retains
that prerequisite ancestry; these measurements isolate the quality delta.

The candidate passed 729 ReleaseSafe checks (416 core, 302 native, 10 CLI,
1 downstream API), with one existing Windows hard-link test skipped. ReleaseSafe
WASM also compiled. Two independent adversarial source reviews are clean.
The [core contract](../../native-geometry.md#optional-curve-sampling-in-the-zig-core)
defines curve segment selection in physical units, not final-mesh Hausdorff
accuracy. Cleanup tolerances, triangulation and float32 storage keep their
existing limits.

## Default-path controls

Native raw samples (raw data in git history, 36f882c) (historical reference) measure nine alternating
pairs of fresh Python children. Each child parses and warms once before timing
native preparation plus the NumPy snapshot copy. Imports, parsing and hashing
are excluded. Flags are `0x188`. Process peak working sets include all child
work, not just the timed operation.

WASM raw samples (raw data in git history, 36f882c) (historical reference) use the same compiled JS wrapper
for both binaries, one reused runtime per binary, two warmups per case, explicit
GC outside timing, and nine alternating pairs. Node uses
`--no-liftoff --expose-gc`. Preparation uses the wrapper's default options;
runtime creation, open/parse, and output hashing are outside its prepare timer.
The two controls therefore measure different operations.

| Fixture | Native base → candidate ms | Native change | WASM base → candidate ms | WASM change |
|---|---:|---:|---:|---:|
| model190 | 1.3499 → 1.3641 | +1.05% | 5.0203 → 4.9915 | −0.57% |
| model109 | 37.2938 → 37.2148 | −0.21% | 154.7471 → 153.0959 | −1.07% |
| model93 | 108.0892 → 108.3567 | +0.25% | 500.2307 → 500.7327 | +0.10% |
| 5,000 mapped rectangles | 4.7182 → 4.6310 | −1.85% | 17.0535 → 16.7828 | −1.59% |

Every full output hash matches. All recorded WASM memory counters match too.
Native median process peaks differ by less than 0.2 MiB in each case. These
controls found no material default-path regression in the measured workloads;
they do not establish identical timing for every platform or model.

Binary provenance (raw data in git history, 36f882c) (historical reference) records exact source and SHA-256 values,
including the shared JS wrapper at `d974ae8`. The Python DLL grows from 1,580,544
to 1,593,344 bytes (+12,800; +0.81%). WASM grows from 5,736,581 to 5,779,302 bytes
(+42,721; +0.74%). Public quality binding adapters are outside this revision and
need their own default-path controls after their entrypoints are linked.

## Opt-in cost and output

The [core driver](quality_benchmark.zig) keeps one parsed file and rotates three
modes after two warmup rounds, retaining 21 samples per mode. All modes use
summary diagnostics and flags `0x188`; timers exclude parsing, hashing and
disposal. The requested quality modes use `max_angle_radians=0.5` and
`max_segments=4096`, with chord errors of 0.01 and 0.001 metres. These explicitly
chosen angles differ from the quality API's default 0.1-radian ceiling.

All samples and coverage counters (raw data in git history, 36f882c) (historical reference) are retained. No build or
other benchmark ran during any measurement window.

| Fixture | Default ms | 10 mm ms | 1 mm ms |
|---|---:|---:|---:|
| model190 | 1.2901 | 1.3284 | 1.3229 |
| model109 | 37.2047 | 36.8243 | 36.6901 |
| model93 | 98.6927 | 98.3902 | 98.6042 |
| 5,000 mapped rectangles | 6.6759 | 6.8092 | 6.8597 |
| 5,000 mapped circles | 12.8044 | 8.9779 | 13.9825 |

Coverage counters and instance/geometry counts match across all three modes in
every case. Model190, model93 and the mapped rectangles also retain identical
geometry hashes. Their opt-in controls still perform unit/transform checks:
model190 costs up to 0.0383 ms (+2.97%) and mapped rectangles up to 0.1838 ms
(+2.75%). Model109 changes sampled geometry, reducing render payload from
6,785,879 to 6,539,639/6,544,727 bytes, with unchanged reported coverage.

The affected circular fixture replaces the repeated rectangle profile with a
1,000 mm radius circle. Its retained master changes from 6,000 to 2,160/6,768
bytes. The 10 mm setting reduces preparation by 29.88%; the finer 1 mm setting
increases it by 9.20%. This is the cost of explicitly selected sampling, not a
default-path regression. A finer setting can increase tessellation and existing
triangulation work; segment caps and existing allocator budgets remain fatal
limits, including in best-effort mode.

## Reproduction

Build the two source revisions with `zig build python wasm -Doptimize=ReleaseFast
-j1`. Set `SLOPIFC_BASE` and `SLOPIFC_CAND` to those worktrees, `SLOPIFC_SAMPLES`
to the materialized `2025_BIMfundamentals` directory, `SLOPIFC_MAPPED` to the
5,000-column repeated-layer-materials fixture, and `SLOPIFC_OUTPUT` to a writable
output directory. Generate that fixture with
[generate_mapped.py](../geometry-diagnostics/generate_mapped.py), using its
`SLOPIFC_BENCH_BASE` and `SLOPIFC_BENCH_OUTPUT` variables. No additional large IFC
checkout is needed.

Run [native_copied.py](../geometry-report-bindings/native_copied.py). For WASM,
set `SLOPIFC_WRAPPER` to a checkout with the built wrapper at `d974ae8`, and run
`node --no-liftoff --expose-gc docs/benchmarks/geometry-report-bindings/wasm.mjs`.
Use one quiet host and run comparisons sequentially.

From the candidate checkout, create `.work` and compile the opt-in driver:

```powershell
zig build-exe -O ReleaseFast --dep native '-Mroot=docs/benchmarks/curve-quality/quality_benchmark.zig' '-Mnative=src/slopifc/native_geometry.zig' -lc '-femit-bin=.work/quality_benchmark.exe'
python docs/benchmarks/curve-quality/optin.py
```

The runner generates the circular variant, verifies stable per-mode geometry
and coverage, and records every input hash. Timing changes between quality
modes intentionally need not preserve geometry hashes.
