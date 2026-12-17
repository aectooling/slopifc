# Geometry diagnostic measurements

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/geometry-diagnostics/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

The JSON files retain the raw per-run observations behind PR #191. They were
measured on Windows x64 with Zig 0.16.0 ReleaseFast, **before** the main-branch
rebase. The baseline is `029418db8b42a6955f5aaed3958cc56069b502c9`; the candidate
was the diagnostics working tree at `720d65e`, subsequently committed as
`af4de55` and rebased to `09f5ca5`. The source and binary hashes in the JSON are
the original observations; they do not claim measurements of the rebased tree.
The candidate diff hash in the CLI artifact identifies its uncommitted delta.

`diagnostics-optin-perf.json` includes every driver output row, including the
bounded records from the first detail iteration. Separate JSONL copies would
duplicate that data. No model contents or executable binaries are included.

## Reproduction

Use two already-built lightweight worktrees, Python with NumPy, and the named
materialized fixtures. The CLI/native scripts use Windows process counters.
Set these environment variables to absolute paths:

- `SLOPIFC_BENCH_BASE`: baseline worktree
- `SLOPIFC_BENCH_CANDIDATE`: candidate worktree
- `SLOPIFC_BENCH_SAMPLES`: directory containing `model_190.ifc`, `model_109.ifc`,
  and `model_93.ifc`
- `SLOPIFC_BENCH_MAPPED`: generated 5,000-column repeated-layer-materials fixture
- `SLOPIFC_BENCH_OUTPUT`: existing writable directory for new outputs

Build the CLI and Python library in each worktree using
`zig build python -Doptimize=ReleaseFast -j1`; build the default CLI with
`zig build -Doptimize=ReleaseFast -j1`. The scripts use the compiled library in
each worktree. Run `review_cli_perf.py` and `review_native_perf.py` from this
directory with Python. Run `review_mapped_confirmation.py` for the 25-pair
mapped-model check. Generate the repeated fixture first with
`python generate_mapped.py`, then set `SLOPIFC_BENCH_MAPPED` to the resulting
`repeated-layer-materials.ifc` in the output directory. Script paths are configurable; the measurement logic is
unchanged from the original local scripts.

For the opt-in comparison, from the candidate worktree compile this driver:

```powershell
zig build-exe -O ReleaseFast --dep native -Mroot=docs/benchmarks/geometry-diagnostics/diagnostics_benchmark.zig -Mnative=src/slopifc/native_geometry.zig -lc -femit-bin=$env:SLOPIFC_BENCH_OUTPUT/diagnostics_benchmark.exe
python docs/benchmarks/geometry-diagnostics/review_optin_perf.py
```

Run comparisons sequentially while other builds/benchmarks are idle. The driver
uses flags `0x188`, two warmup rounds and 21 alternating off/summary/detail-128
rounds. It excludes parsing, result hashing and disposal from the build timer.
The CLI script includes process/file overhead; the native script includes the
Python-owned snapshot copy. Those timings measure different operations.

Real-model native changes were within approximately -1% to +2.3%; the targeted
mapped confirmation measured +0.114 ms (+2.6%) with overlapping sample ranges.
Optional reporting costs approximately 2–7% on the real models and 48% on the
small repeated-instance fixture. Matching hashes and unchanged retained bytes
are controls, not a claim of zero reporting or disabled-path overhead.

## Version-2 comparison

The [core documentation](../../geometry-diagnostics.md#v2-comparison-2026-11-08)
contains historical medians/ranges and geometry controls against main `3e6f8e0`.
Those medians are near the noise floor and do not establish parity. Independent
review found +2.4% mapped off-mode cost (slower in 10/16 pairs), while another
review found parity inconclusive. A small disabled-path cost remains possible.
Build `diagnostics_benchmark.zig` against each revision with the command above
(using `-O fast` for Zig 0.17.1). Use `generate_mapped.py` for the 5,000-column
fixture. Pass absolute paths to the paired-run harness:

```powershell
python "$env:SLOPIFC_BENCH_CANDIDATE/docs/benchmarks/geometry-diagnostics/report_v2_benchmark.py" `
  --baseline-driver "$env:SLOPIFC_BENCH_OUTPUT/baseline-benchmark.exe" `
  --candidate-driver "$env:SLOPIFC_BENCH_OUTPUT/candidate-benchmark.exe" `
  --arc "$env:SLOPIFC_BENCH_ARC" `
  --mapped "$env:SLOPIFC_BENCH_MAPPED" `
  --output "$env:SLOPIFC_BENCH_OUTPUT/v2-mapped" --repetitions 15 --iterations 21 --fixture mapped
```

For the Revit comparison, repeat with `--fixture arc --iterations 1` and a
separate output directory. Each child warms every mode twice and emits the
requested number of rotating timed rounds (315 samples per mapped mode and
15 per Revit mode across 15 pairs).
Executable order alternates between pairs. Run while builds/tests are idle.
Raw JSONL and `summary.json` go only to the chosen ignored output directory
or CI artifacts. Both revisions and all modes must produce identical native
payload fingerprints. Use identical OBJ/MTL basenames for byte-hash controls
because OBJ embeds its MTL filename.
