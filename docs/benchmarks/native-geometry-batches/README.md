# Native and Python batch adapter controls

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/native-geometry-batches/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

These Windows controls compare ReleaseFast builds with Zig 0.16.0 on the same
Ryzen AI MAX+395 host. Base `ae1e44fbf2f71c127f932e35bbbefb68b3985114`
already includes the core iterator and report adapters; candidate runtime is
`2b696423b426f93ea646b6514ec3cfc74865fc75`. Timing windows ran without other
agents compiling or testing. Input files were shared with the original checkout.
Raw files retain fixture/binary hashes and every sample.

## Existing full-snapshot controls

| Fixture | Copied Python median | Raw native median |
|---|---:|---:|
| model190 | 1.339 → 1.294 ms | 1.214 → 1.204 ms |
| model109 | 37.323 → 37.369 ms | 36.061 → 36.403 ms |
| model93 | 108.225 → 108.410 ms | 94.120 → 94.548 ms |
| 5,000 mapped products | 4.855 → 4.862 ms | 4.108 → 4.221 ms |

Copied controls use one warmup followed by nine alternating base/candidate
subprocess pairs. All full geometry/material/identity hashes match. Raw controls
keep both DLLs and parsed input handles in one process, with five warmups and
51 alternating pairs. They exclude Python option validation and snapshot copying.
A 101-pair mapped-only repeat measured 4.591 → 4.767 ms (+0.176 ms, +3.83%).
Reversing DLL load order measured +2.47%. A same-process self-control using two
byte-identical baseline DLLs differed by -2.70%, showing that this harness has a
material library-placement effect. A separate confirmation using nine alternating
fresh process pairs, one DLL per child and 101 samples after five warmups, still
measured 4.497 → 4.630 ms (+0.133 ms, +2.95%). The ordinary copied Python API
measured +0.14% on this fixture. The small raw synthetic difference is disclosed;
these observations do not establish zero default-path cost or prove it is all
noise. No default preparation algorithm changed.

A trial compile-time null/pointer distinction at the shared builder produced
byte-identical executable `.text` and `.rdata` sections, so it was discarded.
There is no retained specialization or duplicated builder from that experiment.
The Python DLL grows from 1,565,696 to 1,625,600 bytes (+3.83%) as the previously
Zig-only iterator becomes reachable from exported native functions.

## Copied batch latency and memory

The Python controls compare a single 512 MiB-target batch against 1 MiB-target
batches with a 64 MiB hard output cap. Both retain the same scratch/context/cache
limits and flags `0x188`. Each subprocess warms up once; nine measured samples
rotate mode order. Geometry, instance transforms, material data and coverage
match across single, promptly released, and fully retained modes.

| Fixture | Single first / total | Released first / total | Process peak: single → released |
|---|---:|---:|---:|
| model109 | 38.46 / 40.50 ms | 5.20 / 42.18 ms | 199.17 → 193.70 MB |
| model93 | 107.28 / 114.19 ms | 11.77 / 129.06 ms | 442.50 → 411.98 MB |
| 5,000 mapped products | 7.31 / 7.36 ms | 4.37 / 7.39 ms | 49.84 → 49.42 MB |

Model93 produces 14 batches; retaining all NumPy outputs increases process peak
to 438.89 MB. Native consumer-pinned bytes return to zero after each Python pull,
because Python copies arrays before closing the native batch. Those NumPy
allocations are outside native counters. This API improves first-result latency
and can lower working memory at the cost of throughput and repeated packing.

Timing covers iterator construction, pull/copy and destruction. Parsing, output
hashing and explicit report/memory snapshots are excluded. Process peaks include
imports, source parsing, warmup and hash temporaries; they are not isolated
producer allocation peaks or GPU measurements. See the raw native capacity
counters for the separately bounded producer and cache storage.

## Borrowed Python views: profiling decision

A separate copy-only profile retained an existing native descriptor and measured
the current Python decoder with five warmups and 101 samples. Median copy and
object-construction times were 0.061 ms for model190 (0.237 MB of arrays),
0.663 ms for model109 (6.784 MB), and 2.001 ms for model93 (21.080 MB).
This excludes preparation/destruction and reuses warm source buffers; it is not
an end-to-end borrowed-view benchmark. The larger copy time is about 2% of the
separately measured full preparation. Batches already reduce the simultaneously
live native and copied payload.

These controls do not justify adding Python array-owner pinning, delayed native
batch destruction and view/slice lifetime rules now. Copied snapshots remain the
Python contract; native callers can retain owned batches through the C API.
Revisit borrowed Python views if a consumer profile shows material copy cost or
memory pressure beyond what bounded copied batches address.

## Reproduction and correctness

Build each checkout using `zig build native python -Doptimize=ReleaseFast -j1`.
Set `SLOPIFC_BASE`, `SLOPIFC_CAND`, `SLOPIFC_OUTPUT`, `SLOPIFC_SAMPLES` (the
2025_BIMfundamentals directory), and `SLOPIFC_MAPPED` (the generated 5,000-product
fixture from the earlier controls). Run the existing
[`native_raw.py`](../geometry-report-bindings/native_raw.py) and
[`native_copied.py`](../geometry-report-bindings/native_copied.py) with Python and
NumPy, then [`python_batches.py`](python_batches.py). Run sequentially on an idle
host. The mapped confirmation uses the same raw driver with only that fixture
and 101 alternating pairs. [`native_fresh_process.py`](native_fresh_process.py)
runs the isolated-process confirmation. The reversed control reverses the raw
driver's DLL load order; the self-control substitutes an exact baseline DLL copy
for the candidate. The raw files record the original absolute fixture
paths; the environment variables allow reproduction elsewhere.

ReleaseSafe verification passed 703 tests, with one unsupported Windows
hardlink test skipped. The Python suite passed 40 geometry/batch tests. Both
independent adversarial reviews are clean after fixing interruption during
native cleanup. Tests exercise actual retained batches/arrays, file leases,
strict/resource/cancellation errors, failed Python copying, and pending signals
after native destruction. Public PE export sets match the headers/allowlist, and
the C11 header layout assertions compile. Hosted platform CI is still required.
