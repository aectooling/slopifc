# Geometry recovery and Zig 0.17.1

Compared with `8abf5bb` on Windows x86-64, AMD Ryzen AI Max+ 395, 32 logical
processors. Both CLIs use Zig 0.17.1 and `-Doptimize=fast`. See the
[language and standard library review](ZIG.md) and [audit with executable
and manifest hashes](audit.json).

## What changed in the 279 files

The [pinned corpus](../../corpus/README.md) has 249 project files and 30
buildingSMART scenes. Some projects share a template. All 279 parsed,
and both builds exported 278 GLBs in each mode. The unsupported
`web-kit-simple-road-test-web-ifc4x3-rc2` still exits with code 5.
The original files were unchanged and a second repair produced identical
bytes for both builds. No existing exported product disappeared.

| Metric | Original IFC, base | Original IFC, new | Repaired IFC, base | Repaired IFC, new |
| --- | ---: | ---: | ---: | ---: |
| Exported products | 306,171 | 306,171 | 306,174 | 306,174 |
| Complete | 283,263 | 294,363 | 286,725 | 296,384 |
| Partial | 22,908 | 11,808 | 19,449 | 9,790 |
| Dropped topology due to engine triangulation failure | 1,007 | 0 | 1,007 | 0 |
| Engine classification limit | 10 | 0 | 10 | 0 |
| Non-planar face | 33,292 | 2,777 | 27,841 | 1 |
| Invalid composite closure | 10,238 | 10,238 | 10,206 | 0 |
| Unsupported opening | 125 | 27 | 125 | 27 |
| Opening without intersection | 22,611 | 22,848 | 22,611 | 22,848 |
| Render sliver | 29,337 | 9,481 | 27,705 | 8,198 |
| Open edges | 12,268,648 | 12,114,579 | 12,267,141 | 12,113,072 |
| Degenerate triangles | 3,767 | 769 | 3,597 | 605 |

Diagnostic rows count occurrences and can overlap. Open edges include
intentionally open surfaces. Both repaired runs also have 8,285 empty,
6 unsupported and 3 failed products. There is still a separate profile
void triangulation fallback. The last repaired non-planar face in
`gni-2025-44` has 14 corners and four holes. The opt-in splitter leaves
it in place. An inferred surface through these loops would change the
geometry without a reliable reference.

## Review of changes that trip the strict comparison

Both full comparisons return status 1. The [product-level flags](product-flags.jsonl)
are identical in the original and repaired comparisons. No product gained
open edges, crowded edges or degenerate triangles, or moved past the
bounds tolerance. The strict checks still report all of the following.

- **Area and volume.** Of 457 area changes over the comparison threshold,
  427 gain surface where a triangulation or classification failure had been
  reported. The other 30 lose area and volume on hosts with previously
  unsupported openings. For example, two thin layers in `gni-2025-43` each
  lose 0.054 m³, matching 0.01 × 2.0 × 2.7 m. Six walls in `gni-2025-116`
  each lose 1.2582 m³, matching 0.15 × 4.66 × 1.80 m. A successful opening
  cut may also remove a double-sided zero-volume flap from the host.
- **Independent check.** [Isolating 148 polygonal face sets](faces.jsonl)
  from 68 files avoids confusing a mapped instance or adjacent mesh with
  the item under test. Each set is exported on its own. The source area
  is the sum of outer loop vector areas less hole areas. The largest
  relative difference was 0.000445%. On `gni-2025-55` set #115154, two
  existing rejected loops, #114901 and #115111, account for 1.18829 m².
  Shapely independently reported both as self-intersecting. The check
  excludes those two faces and fails if the rejected set changes.
- **Openings.** Thirty files have more no-intersection occurrences. Newly
  testable openings can already be absent from a host, including stepped
  reveals in `gni-2025-78` and `gni-2025-152`. Those cases retain the host.
  Totals include 237 more no-intersection occurrences. Unsupported openings
  fell by 98. A miss is not counted as a successful cut.
- **Repair output.** The repaired bytes changed on 54 files. The standalone
  comparison flags 53 different parser summaries. Reproducing both repairs
  and running both parsers on each version yielded zero disagreements on
  identical inputs. The automated `check` step performs this cross-check.
- **Placement.** [The binary32 replay](winding.jsonl) includes the previous
  23-file sample and every file reporting slivers on either repaired run.
  Across 60 files, triangles without a reference normal fell from 1,462
  to 345. Placement collapsed 5,904 triangles (previously 6,502) and
  reversed 2,310 (previously 21,230). The replay counts the entire GLB,
  independently of the exporter's diagnostic filters.

The replay also returns status 1. In `gni-2025-99`, local flats fell from
282 to 18 but placement losses rose from 951 to 1,017. Products #153363,
#153382, #153400 and #153418 had more placement losses. In `gni-2025-158`,
#174232 gained 16 placement losses even though the model total fell from
356 to 352. These five instances each recovered 44 locally flat triangles.
No replayed product worsened on the sum of the two disjoint categories.
Keeping the individual checks exposes this tradeoff.

## Paired performance on original files

On the [23 models](paired.jsonl) used in the prior comparison, one warm-up
and four measured runs per build, file and operation alternated which
executable ran first. Each total sums the 23 per-file median wall times in
milliseconds. The CLI used the same settings for each build, including
eight OBJ threads. This measures raw export and the separate optional repair.

| Operation | Base ms | New ms | Change | Files faster |
| --- | ---: | ---: | ---: | ---: |
| Repair | 8,487 | 8,114 | −4.4% | 18 |
| GLB | 6,067 | 5,869 | −3.3% | 16 |
| OBJ | 6,567 | 6,565 | <0.1% | 10 |

The system also ran unrelated .NET tests. The small OBJ difference is
inconclusive. The repair result does not establish a full recovery of the
previous 5.7% overhead. No per-file speedup is guaranteed.

The [12-file sample](timed.jsonl), spaced by original file size, passed
the normal local limits over six alternating pairs per file. Median
per-file elapsed time fell 3.0% for parsing and 7.9% for GLB. Across the
12 medians, GLB CPU time fell 4.2%, peak resident memory was effectively
unchanged (−0.1%), and the sum of process peak commitments fell 7.0%.
These are independent process peaks. They are not concurrent memory use.

The largest model, `gni-2026-6_arc` (561 MB), dominates elapsed time.
Its six GLB runs took 3.2–7.1 s on the base build and 3.5–6.0 s on the
candidate. The apparent 30.6% drop in total time is highly sensitive to
this file. The per-file median better describes a typical result.

### Committed memory

The first version used the shared geometry arena for the adjacency tables.
A small overflow of the first 1 MiB could reserve another 99 MiB. The
final implementation uses at most 32 MiB of temporary mesh memory for the
optional recut and frees it before publishing the mesh. Shared geometry
can now use the rest of its original 4 MiB prefix before allocating the
large contiguous block. The existing scratch limit is unchanged.

[Before and after the memory changes](scratch.json), all original and
repaired outputs, parser summaries, repair hashes and full diagnostic
reports matched. This includes the 60 files in the winding replay. The
memory rows show the base, first version and final version in MiB for files
whose single-run increase exceeded 8 MiB at either stage. Single runs are
sensitive to overlapping worker lifetimes.

The [five-file repeat](outliers.jsonl) used six pairs. The increase in
committed memory on `gni-2025-47` disappeared (255.5 to 255.2 MiB).
The median fell from 297.6 to 215.3 MiB on `gni-2025-167`. This run **fails
the CPU guard**. Total GLB CPU time rose 17.9% while elapsed time fell
3.8%. On `gni-2025-167`, eliminating 15,615 sliver warnings cost 625 ms
of aggregate CPU time versus 398 ms on main. Elapsed time fell from
166 to 157 ms. The other four files' combined CPU time was nearly flat.
The check keeps the 5% CPU threshold.

The [repaired export repeat](repaired-memory.jsonl) covers all five
repaired inputs whose single-run peak rose by more than 8 MiB in either
memory metric. Each CLI exported its own hash-verified repair. After one
warm-up, six alternating pairs matched the expected GLB hashes. The
largest median increases were 3.61 MiB resident and 0.79 MiB committed.
None exceeded the absolute 8 MiB guard on repeat.

## Comparison with other engines

On the same two original IFC files, the three engines returned the same
886 product IDs. Against IfcOpenShell, all 886 passed both bounding box and
area checks. Against web-ifc all 886 passed the bounds check and 876 passed
the area check. All 10 differences were in the office model. IfcOpenShell
and web-ifc disagree on the same number there. See [geometry checks](engines-check.jsonl).
This is a screening test with 5 mm or 2% bounds tolerance and 1 mm² or 3%
area tolerance. It does not establish exact shape equivalence.

| Geometry, median ms | slopifc 1 worker | slopifc 8 | IfcOpenShell 1 | IfcOpenShell 8 | web-ifc 1 |
| --- | ---: | ---: | ---: | ---: | ---: |
| ISSUE_005_haus | 29.30 | 17.92 | 4,787.24 | 1,376.86 | 201.63 |
| Office_A_20110811 | 60.20 | 29.86 | 3,731.61 | 893.07 | 215.53 |

These [three-sample timings](engines.jsonl) include opening the model and
materializing geometry, after warming each runtime on a small file. They
compare different implementations, bindings and tessellation choices.
The [methodology](../2027-01-01/ENGINES.md) describes curve settings and
worker counts. Median CPU load just before samples ranged from
10% to 19%, peaking at 25%. Treat these as measurements of two examples.

## Verification

- The native Zig test, CLI process and API checks passed (1,436 tests).
  The WASI run passed 839 tests with 12 skips.
- The optimized Python bindings passed 2,084 tests, with one skip.
  1,987 passed in the main run and 97 in separate runs of the IFC wall
  and merge tests. The 64-opening test met its time limit in the optimized
  build. The same 15-second limit was exceeded on both debug builds.
- All 39 corpus tools tests, 14 release and randomized harness tests,
  Zig formatting, version agreement and the three generated schemas passed.
- The randomized run with seed 7 and three jobs passed 10,293 file cases
  and 2,667 edit sessions including 85,653 edits. The original checks had
  treated an unsupported schema as completed value validation and looked
  for project and group assignments in a product-only response. The new
  checks distinguish the explicit schema binding error and read the direct
  assignment relationship for non-product targets.
- The local run of the PR comparison passed on all 30 public scenes in
  both modes, including the performance and memory gates. On hosted
  runners that workflow uses only the small public subset. The 279-file
  comparison is a separate local audit.

## Reproduction

Set `IFC_CORPORA` and `IFC_GNI` as in the [corpus guide](../../corpus/README.md).
`BASE` and `NEW` below are the paths of the corresponding optimized CLIs.
Use a new output directory. The full check and replay deliberately signal
the changes discussed above. Run the following steps separately to retain
the remaining evidence.

```sh
zig build test native-test cli-process-test test-wasm32
zig build install native python -Doptimize=fast
python -m unittest discover -s tests
python -m unittest discover -s bench/corpus
zig build corpus-check -Doptimize=fast -- "$BASE" results --reports --sample 12 --repeat 6
python bench/review/2027-01-02/faces.py "$BASE" "$NEW" results/repaired-before \
  --corpora "$IFC_CORPORA" --gni "$IFC_GNI"
python bench/review/2027-01-02/replay.py "$BASE" "$NEW" results/repaired-before results/repaired-after \
  --corpora "$IFC_CORPORA" --gni "$IFC_GNI"
python scripts/fuzz --minutes 1.6 --seed 7 --jobs 3 --only files --only edit
WEB="$IFC_CORPORA/web-ifc-models/tests/ifcfiles/public"
GNI="$IFC_GNI/2026_BIMprojects"
python bench/review/2027-01-01/slivers.py "$BASE" "$NEW" --web "$WEB" --gni "$GNI" --time-only 4
python bench/review/2027-01-01/engines.py --build "head=$DLL,$NEW" --web "$WEB" --gni "$GNI" \
  --bench "$BENCH" --jobs geometry --models ISSUE_005_haus,Office_A_20110811 --repeat 3 --out timings.jsonl
```

The face check needs NumPy and Shapely 2. The engine comparison uses the
previous [benchmark environment](../2027-01-01/ENGINES.md), with `DLL` set to
the new native library and `BENCH` set to the ifc-bench checkout. Repeat
the last command with `--check` and a different output path to compare shapes.
