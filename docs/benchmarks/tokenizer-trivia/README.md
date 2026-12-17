# Empty-aggregate correctness and tokenizer inlining

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/tokenizer-trivia/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

The original PR197 change, `e46b4e7`, accepts trivia in empty STEP aggregates
by calling the existing scanner before two raw-byte peeks. Its original CLI
controls remain in `original-cli.json`: three real-model parse medians changed
-0.76%, +0.17% and +0.86%, with unchanged signatures and OBJ output. Those
whole-process native controls did not reveal a later measured WASM cost.

An assembled roadmap control subsequently showed a sustained preparation
increase. The initial default-tier, two-warmup results and longer optimized,
default-tier and shared-wrapper confirmations are retained under
`initial-integration/`; none are discarded. Longer warmups reduced the initial
12.72% model190 increase but did not remove it. Using the same baseline wrapper
for both binaries still showed a 4.95% increase, locating that difference in
the WASM preparation path.

Two independent CPU profiles per artifact then attributed about 0.150 ms of
additional model190 work to geometry projection. The standalone `skipTrivia`
function appeared only in the integration and accounted for about 0.165 ms per
preparation. `Tokenizer.next` inclusive time also increased, so this was more
than a renamed profile frame. Profile metadata, function names and indices,
raw samples, the analysis script and sampling limitations are in `cpu-profile/`.

The isolated change adds `inline` to the existing scanner declaration. It
preserves every parsing operation and allocation. In the integrated Fast WASM,
the standalone 266-byte scanner disappears, `Tokenizer.next` returns to its
baseline 2,840-byte body, the function count falls from 664 to 663, and code
size grows by 377 bytes. There is no duplicated parser implementation.

## Matched controls

These measurements compare exact main `c78e547`, the assembled integration
`b2fdccd` (historical reference),
and that integration with only the inline keyword. The integration source is
published on a verification branch without a PR or merge. They are not
measurements of standalone PR197. All builds used Zig 0.16.0 ReleaseFast;
artifact hashes and source provenance are retained in the JSON files.

The WASM controls use Node 22.22.3, the same baseline JavaScript wrapper for all
three binaries, one compiled module per binary, fresh model instances,
explicit GC before opening, and six rotating triplet orders. Preparation
excludes open, hashing, statistics and close. Opening subtraction is disabled
in every version to exclude an intentional independent correctness change.
All full geometry hashes and every memory/cache counter match across all
artifacts and samples.

With `--no-liftoff --expose-gc`, five warmups and 25 measured triplets:

| Model | Main ms | Integration ms | Inline ms | Inline vs integration | Inline vs main |
|---|---:|---:|---:|---:|---:|
| 190 | 4.9689 | 5.1268 | 4.9665 | -3.13% | -0.05% |
| 109 | 150.2997 | 152.3021 | 149.2610 | -2.00% | -0.69% |
| 93 | 508.4125 | 512.8056 | 503.1090 | -1.89% | -1.04% |
| 5,000 mapped products | 16.5420 | 17.1095 | 16.9883 | -0.71% | +2.70% |

The default-tier model190 confirmation uses `--expose-gc`, 30 warmups and 25
triplets: 5.0914 / 5.2400 / 5.0697 ms, respectively. Inline improves on the
integration by 3.25% and is 0.43% below main. Both ratio-of-medians and paired
percentage summaries are retained with the raw samples; they can differ when
the larger-model timings fluctuate.

Nine alternating native copied-snapshot pairs compare the integration with
the isolated inline variant. Each sample uses a fresh Python subprocess, one
warmup, and the same disabled-opening option. Preparation includes the owned
snapshot copy; parsing, imports and hashing are excluded. Hashes match.

| Model | Integration ms | Inline ms | Change |
|---|---:|---:|---:|
| 190 | 1.3644 | 1.3737 | +0.68% |
| 109 | 37.4239 | 37.1757 | -0.66% |
| 93 | 107.7346 | 109.1215 | +1.29% |
| 5,000 mapped products | 4.6899 | 4.6987 | +0.19% |

The measured benefit is WASM projection. These controls do not resolve the
remaining mapped-model integration cost or establish that every roadmap
change is regression-free. Native peak memory is whole-process working set,
including imports and warmup; it is not a geometry allocation measurement.

## Reproduction

Keep the original commits and binaries separate. Build main `c78e547` and
integration `b2fdccd` with `zig build wasm python -Doptimize=ReleaseFast -j1`.
Build an isolated integration copy with the single inline change using the
same command. Retain unstripped WASM for profiles. The three-artifact driver
asserts the recorded binary hashes; rebuild differences must be investigated
and recorded before changing those assertions.

Set `SLOPIFC_BASE`, `SLOPIFC_INTEGRATION` and `SLOPIFC_CAND` to those three roots;
set `SLOPIFC_SAMPLES` to the materialized `2025_BIMfundamentals` directory,
`SLOPIFC_MAPPED` to the repeated-material fixture, and `SLOPIFC_OUTPUT` to a new
output directory. The mapped input is the original CLI driver's generated
fixture, SHA256 `57ec71471a83b194d561f5000b39b49ab8995be43a9ae4501918ec6632b1eb88`.
Build the baseline WASM JavaScript wrapper before running the driver.

Run `node --no-liftoff --expose-gc compare-wasm.mjs`. For the default-tier
confirmation, set `SLOPIFC_CASE=model_190`, `SLOPIFC_WARMUPS=30` and a different
output directory, then run `node --expose-gc compare-wasm.mjs`. The default
optimized settings are 25 repetitions and five warmups.

For native controls, set `SLOPIFC_BASE` to integration, `SLOPIFC_CAND` to inline,
`SLOPIFC_REPEATS=9`, and a fresh output directory. Ensure both package DLLs match
their respective built libraries. Run `uv run --no-project --with numpy python
native_copied.py` on Windows. The original CLI driver now accepts the same root,
sample and output environment variables; its timing and fixture-generation
body is unchanged. Run it against `c78e547` and `e46b4e7` to repeat the historical
controls, rather than treating its old results as measurements of this update.

All timings ran in coordinated quiet windows. No profiling or builds overlapped
the unprofiled comparisons. The revised standalone PR197 passes all 663
ReleaseSafe core, CLI and native checks, including the existing empty-list,
nested-list and malformed-boundary tests. No test merely checks an annotation.
Two independent adversarial reviews of the inline source and audit are clean
(`root` and `material_fix`); these are agent reviews, not GitHub human approvals.
