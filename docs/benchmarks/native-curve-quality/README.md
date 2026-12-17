# Native curve-quality adapter verification

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/native-curve-quality/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

Runtime `44bac41` adds optional curve sampling to C, Python and .NET full and
batch preparation. The exact default-control baseline is integration merge
`48b595e`, containing quality core `68cba57` and managed/native batch APIs
`6aec0b5`. This isolates the adapter changes from earlier sampling and batch
work. The merge retains quality initialization in `PreparationContext` and
the batch refactor's result ownership inside `buildWithContext`.

The new 32-byte versioned descriptor and additive entrypoints leave existing
layouts unchanged. Null quality retains legacy sampling. Python and .NET call
their existing entrypoints when quality is omitted. Quality is resolved once
for a batch iterator and cannot change during its cache lifetime. Geometry,
reports, parser leases, cancellation and copied snapshots retain their existing
ownership contracts. The [shared contract](../../native-geometry.md#optional-curve-sampling-in-the-zig-core)
defines physical curve sampling, not a certified final-mesh distance bound.

## Validation

- Zig 0.16.0 ReleaseSafe: 740 passed, one existing Windows hard-link test skipped
  (421 core, 308 native ABI, 10 CLI, one downstream API).
- Python: 64 tests and six subtests passed with NumPy; the focused quality
  test also passed against the final ReleaseFast library.
- .NET: 140 managed contract checks passed against both Safe and Fast libraries.
- PE export-table inspection matches the existing Python allowlist plus its two
  additive symbols exactly: 35 symbols. The native DLL matches the combined
  C/native headers and allowlist exactly: 61 symbols. No missing/extra exports.
- Two independent adversarial source reviews are clean, including the merge
  seam, descriptor validation, status/report cleanup, immutable cache options,
  Python interrupted-call cleanup and managed parser leases.

The exact shared millimetre circle fixture is
[`curve-quality.ifc.txt`](../../../src/slopifc/testing/curve-quality.ifc.txt).
Coarse/fine quality changes tessellation while retaining metre conversion;
full and batch vertices, triangles and coverage match. ID/type intersection and
empty selection remain effective. Invalid descriptors/options fail before
output allocation; cap failures retain resource diagnostics, also fail with
diagnostics off, and make batch iteration terminal. The native test mutates the
caller's descriptor after iterator creation to verify copied quality ownership.
Existing core safety tests cover sampler allocation-failure cleanup.

## Default-path controls

Raw samples (raw data in git history, 36f882c) (historical reference) preserve all nine pairs, fixture and binary hashes.
Controls use the existing
[`native_copied.py`](../geometry-report-bindings/native_copied.py) driver with
nine alternating pairs of fresh Python children, one warmup per child and flags
`0x188` (opening subtraction disabled). The timer includes native preparation
and owned NumPy copies; parsing, imports and hashing are excluded. Process peak
working sets cover the whole child. These controls measure omitted quality;
the core's separate opt-in measurements do not establish adapter performance.

| Fixture | Base ms | Candidate ms | Change |
| --- | ---: | ---: | ---: |
| Model190 | 1.2761 | 1.2650 | −0.87% |
| Model109 | 37.8798 | 37.5254 | −0.94% |
| Model93 | 107.9467 | 108.1733 | +0.21% |
| 5,000 mapped rectangles | 4.6509 | 4.6890 | +0.82% |

Every full output hash and entity/geometry/instance count matches. Native median
process peak differences range from −0.008 to +0.125 MiB. These controls
found no material default-path regression in these workloads; they do not imply
identical performance for every platform or model. Requested finer sampling can
increase geometry size and work, as documented in the core's separate controls.
The host was otherwise idle throughout this comparison.

[Binary provenance](artifacts.json) records both DLL hashes and sizes:

| Binary | Base bytes | Candidate bytes | Change |
| --- | ---: | ---: | ---: |
| python DLL | 1,654,784 | 1,661,952 | +7,168 (+0.43%) |
| native DLL | 1,682,432 | 1,690,624 | +8,192 (+0.49%) |

Reproduce with both revisions built using
`zig build python native -Doptimize=ReleaseFast -j1`. Set `SLOPIFC_BASE` and
`SLOPIFC_CAND` to those worktrees, `SLOPIFC_SAMPLES` to the materialized
`2025_BIMfundamentals` directory, `SLOPIFC_MAPPED` to the existing 5,000-product
repeated-layer-materials fixture, and `SLOPIFC_OUTPUT` to a separate directory.
Run the driver sequentially on an otherwise idle host. No performance claim
uses safety/debug builds or comparisons across different geometry coverage.
