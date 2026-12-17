# WASM and CLI curve sampling adapters

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/wasm-cli-curve-quality/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

Runtime `b46871a` exposes the optional sampler from core `68cba57` through
WASM render preparation and CLI OBJ/GLB/STEP/DXF conversion. The baseline
`4474e4a` adds only audit documentation to that core revision. The same sampler,
unit resolver, diagnostic policy and fatal segment cap are reused; default
sampling stays unchanged. No runtime dependency or scheduling layer is added.

WASM validates and copies `render.curveQuality`, configures it only while the
model is open, and freezes it for preparation. Snapshot/session/worker option
forwarding uses the existing paths. Browser `convert()` does not expose this
option. CLI limits without a chord error, invalid values, and quality options
for IFC/JSON output fail before opening the output file. Product-free export
fallbacks receive the same sampling controls as products.

These are physical curve sampling controls, not a certified final-mesh
distance bound. Finer sampling can cost more time and memory. The core audit
describes supported curve families, units, transforms and cleanup limitations.

## Correctness and review

- Zig 0.16.0 ReleaseSafe: 730 checks passed, one existing Windows hard-link
  check skipped (417 core, 302 native ABI, 10 CLI, one downstream API).
- WASM: 189 tests passed against the Safe artifact; typecheck, package build
  and pack passed. Both Safe and Fast CLI/WASM artifacts build successfully.
- Actual WASM tests cover finer sampling, strict coverage, invalid options,
  and fatal cap handling even in best-effort mode, retaining the failure report.
- 26 CLI smoke checks (raw data in git history, 36f882c) (historical reference) cover default/fine/capped products in
  OBJ/GLB/STEP/DXF, and product-free solids in OBJ/STEP/DXF. Finer mesh exports
  grow; STEP recognizes the cylinder analytically and need not grow. Every cap
  case exits with status 3 and `resource_limit` in the report. Five invalid
  option cases reject before creating output. Run
  `python cli-smoke.py <checkout>` against a newly built CLI.
- Two independent adversarial source reviews found no remaining issues in
  option validation, state/lifetimes, worker forwarding, export fallback or
  resource-error propagation. Real browser worker quality was source-reviewed;
  this audit does not claim a new browser/GPU run.

## Default-path performance

Both revisions use ReleaseFast with Zig 0.16.0. Measurements ran sequentially
without concurrent builds/tests. Full geometry hashes match throughout; every
reported WASM memory counter matches. These comparisons isolate the adapters,
not cumulative roadmap performance or opt-in finer sampling cost.

WASM uses Node 22.22.3 and the **same candidate JS wrapper for both binaries**,
whose new raw export is looked up only when quality is requested. Parsing and
hashing are outside the preparation timer. Opening subtraction is disabled in
both versions (`render: { subtractOpenings: false }`). Raw samples (raw data in git history, 36f882c) (historical reference)
include five warmups, 25 alternating pairs with `--no-liftoff`, source/artifact
hashes, memory counters and output hashes.

| Fixture | Base ms | Candidate ms | Change |
| --- | ---: | ---: | ---: |
| Model190 | 4.9151 | 4.9348 | +0.40% |
| Model109 | 150.2508 | 149.8442 | -0.27% |
| Model93 | 500.7815 | 504.9747 | +0.84% |
| 5,000 mapped rectangles | 19.2819 | 19.6479 | +1.90% |

The mapped case's paired-change interquartile range was -2.58% to +5.26%.
A confirmation with reversed roles (raw data in git history, 36f882c) (historical reference),
15 warmups and 25 pairs measured 16.1276 to 16.2514 ms (+0.77% for the adapter).
That file labels the adapter `base` and core `candidate`; its displayed
-0.76% comparison therefore runs in the opposite direction. Its paired
interquartile range also crosses zero. These samples do not establish a
slowdown beyond observed variation; the small positive medians remain recorded.
Default V8 tiering (raw data in git history, 36f882c) (historical reference), 30 warmups and
25 pairs on Model190, measured 5.0527 to 4.9552 ms (-1.93%).

WASM artifact size grows 5,779,302 to 5,810,860 bytes (+0.55%, including debug
sections). The separate package debug-section removal is outside this branch.

CLI controls (raw data in git history, 36f882c) (historical reference) use 25 alternating fresh-process pairs after three
warmups. Timings include process startup, parsing, conversion and OBJ/MTL file
writing. Each revision writes the same path; every complete OBJ+MTL hash matches.

| Fixture | Base ms | Candidate ms | Change |
| --- | ---: | ---: | ---: |
| Model190 | 16.5408 | 16.5228 | -0.11% |
| Model109 | 169.1855 | 169.7049 | +0.31% |

CLI size grows 2,342,912 to 2,351,104 bytes (+0.35%). No material regression was
established in these controls; they are not a guarantee for every model/host.

## Reproduction

Build each checkout with `zig build wasm -Doptimize=ReleaseFast -j1` and
`zig build -Doptimize=ReleaseFast -j1`. Build the candidate JS package with
`SLOPIFC_SKIP_ZIG_BUILD=1 bun run build` in `packages/wasm`.

For `wasm.mjs`, set `SLOPIFC_BASE`, `SLOPIFC_CAND`, `SLOPIFC_WRAPPER` (candidate),
`SLOPIFC_SAMPLES` (materialized `2025_BIMfundamentals` directory),
`SLOPIFC_MAPPED` (the existing 5,000-product repeated-layer-materials fixture),
and `SLOPIFC_OUTPUT` (existing output directory). Run
`node --expose-gc --no-liftoff wasm.mjs --repeat25` with `SLOPIFC_WARMUPS=5`.
The confirmation sets `SLOPIFC_CASE=mapped5000` and exchanges base/candidate;
the default-tiering run omits `--no-liftoff`, sets `SLOPIFC_CASE=model_190`
and `SLOPIFC_WARMUPS=30`.

For the CLI: `python cli.py <base> <candidate> <samples> <output-directory>`.
