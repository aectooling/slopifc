# All nine remaining ordinary exports recovered

The [thin triangle follow-up](SLIVERS.md) measures the next revision
against the repaired files and GLB diagnostics recorded here.

## DigitalHub placement follow-up

The [previous export audit](recovery-closed.jsonl) recorded 14 additional
partial products in the DigitalHub GLB. In total 15 products had render
loss. The 13 charging stations lost 14 triangles each after float32
placement and the two bike instances lost two each. All 186 triangles
had zero area after placement. The triangles were present in the GLB.

The [placement check](placed_check.py) starts with the original IFC for
each CLI. It decodes the GLB and applies each child transform with separate
float32 multiplies and adds in the engine's evaluation order. It compares
the resulting triangle normals with full precision transforms of the
same stored positions. The scene root changes the up axis and restores
the world origin separately. This check does not cover renderers that bake
the world origin into float32 vertex positions or reorder the arithmetic.

| DigitalHub GLB | Triangles | Collapsed | Reversed | Partial products |
| --- | ---: | ---: | ---: | ---: |
| `f8d3b16` default | 470,446 | 186 | 0 | 23 |
| New default | 427,056 | 0 | 0 | 8 |
| 0.1 mm chord error | 1,336,438 | 0 | 0 | 8 |
| 0.01 mm chord error | 7,644,054 | 0 | 0 | 10 |

[All four exports](placed.jsonl) contain the same 705 products. In each
new export, five solids across 21 placements have exactly one edge in
each direction after welding by rendered position, no self-edges and
positive signed volume. At default quality, minimum triangle altitude
after placement is 68.17 µm on #121421 and 12.39 µm on #130735.
The largest relative change in local signed volume among the five solids
at default quality is below 0.027%. Volume is a useful check but cannot
establish surface accuracy.

- The revolved surface grid keeps every required profile subdivision
  and knot. Supplementary rows now depend on local parameter spacing
  and the longitude change relative to column width. Sharp turns retain
  their rows. The side strips still use every shared boundary vertex.
- A ruled spline whose entire end coincides at one point can use a fan
  when the opposite rail is complete and monotone. Chord, normal and
  float32 checks guard that path. This avoids following a fictitious
  diagonal in parameter space to an apex with no unique parameter.
- The angular check for shared edges can remove a common offset to the
  incident surface after the absolute chord check succeeds. This avoids
  exhausting the subdivision budget on an offset that persists at all
  scales. The exported edge stays in place.

The eight remaining partial products have non-intersecting openings.
At 0.01 mm two cylinder faces (#170739 and #172689) also trigger coarser
sampling. The two invalid occurrences of #135371 at both finer settings
and the two retries on #126597 at 0.01 mm are resolved.

The new row spacing allows the repair's first choice of four rational
spans per semicircle on #130735. The previous copy used two. This changes
the IFC encoding while preserving the circle. In the [independent reader
check](readers-placed.jsonl) that solid grew from 177,788 to 181,150
triangles. All 2,089 advanced solids still have balanced, unique directed
edges and positive signed volume. Neither model had failed OBJ items at
either finer setting. The checks compare to `f8d3b16`. The earlier results
below refer to their own revisions.

The [23-model audit](recovery-placed.jsonl) at `4ef0820` completed all
46 ordinary exports after repair. Each format retained all 81,490 product
IDs with triangles. Compared with `f8d3b16`, each used 47,998 fewer
triangles across DigitalHub and kleine Wohnung. The other 21 repaired
models produced unchanged meshes. Every OBJ material file matched.
Repeated repair was byte-identical on all 23 files.

| Repaired corpus | OBJ | GLB |
| --- | ---: | ---: |
| Triangles | 21,087,077 | 21,087,681 |
| Partial products | 563 | 848 |
| Failed items | 0 | 0 |
| Strict refusals | 17 | 19 |

The GLB count fell from 863 partial products to 848. There are still 335
`render_sliver` records across seven other models. No diagnostic threshold
changed. Before repair, only DigitalHub's mesh hashes changed. Comparing
the GLB position triples after cyclic rotation of triangle indices showed
the same oriented triangles on the two affected #135371 instances.

The debug and optimized builds produced identical DigitalHub GLB hashes
at all three settings. The independent reader used the debug CLI for the
new repairs. The optimized CLI reproduced both IFC hashes. Sixty additional
control models stayed byte-identical through repair and retained their
original conversion exit codes.

Nine alternating timed pairs after one warm-up pair per format gave
[median conversion times](placed-times.json) of 212.6 and 204.3 ms
for DigitalHub GLB, and 213.4 and 214.9 ms for OBJ. Each optimized CLI
used its own repaired file. These are wall times including process start
and output, excluding repair. Run-to-run variation exceeds the difference
between medians. GLB shrank from 6,956,320 to 6,686,360 bytes. The OBJ
itself shrank from 37,360,467 to 33,483,733 bytes.

Zig 0.17.1 passed 1,325 native tests and the CLI process checks.
Wasmtime passed 802 tests with ten skips. The WebAssembly package passed
all 428 tests with one worker and the optional Python validators. A
two-worker run during concurrent builds took 176.7 ms on the shared
property edit test against a 150 ms limit. The limit was unchanged.

## Earlier follow-up on the six open solids

The previous repair at `037033d` left six of 13 sampled advanced solids
with unbalanced directed edges in IfcOpenShell 0.9.0.post1. They now pass.
Expanding the same check to **every IfcAdvancedBrep** in those two files
found 102 additional failures in the previous copies. All 2,089 solids in
the new copies passed the expanded check. Both runs use welded vertices,
0.00001 linear deflection and 0.1 angular deflection.

| Model | Solids | Previous failures | New failures | Previous triangles | New triangles |
| --- | ---: | ---: | ---: | ---: | ---: |
| kleine Wohnung | 775 | 64 | 0 | 278,398 | 286,108 |
| DigitalHub | 1,314 | 44 | 0 | 1,525,976 | 1,718,658 |

[The independent reader check](reader_check.py) requires exactly one edge
in each direction, no self-edges, finite coordinates, valid indices and
positive signed volume per solid. It checks the complete set of solid IDs
against the input. [Results](readers-closed.jsonl) include all previous
failure IDs, the 13 original probes and two extra bends. These checks
cannot rule out every self-intersection or prove that a repair matches the
designer's intent.

| Solid | Previous unbalanced directions | New | New signed volume (m³) |
| --- | ---: | ---: | ---: |
| Wohnung #164868 | 630 | 0 | 3.31276e-5 |
| Wohnung #172368 | 126 | 0 | 2.22882e-7 |
| DigitalHub #130735 | 282 | 0 | 1.33502e-5 |
| DigitalHub #170814 | 474 | 0 | 8.14596e-4 |
| DigitalHub #171347 | 202 | 0 | 8.14600e-4 |
| DigitalHub #172762 | 241 | 0 | 8.14596e-4 |

The optional repair now writes the same joins that the native strict
reader verifies for split plane and cylinder faces. A separate pass
refits stalled intersection splines between cylinders. On the eight
affected curves of #170814 and #172762 the largest sampled displacement
from the previous repair was 6.55 µm, and from the original 85.14 µm.
These are bidirectional nearest-sample estimates, using 8,193 evenly
spaced parameter samples against 131,073 on the other curve.

Revolved circular profiles become bounded rational arcs. A transition
edge on #134348 keeps its original path through knot insertion. The
changes increased the independent reader's triangle count by 11.1%
overall. In particular #130735 went from 70,970 to 177,788 triangles.
Those are IfcOpenShell counts. The native conversion uses a different
mesher. Each optional stage requires a successful native re-read and can
be skipped independently, including when another record shares a parent
of the geometry being changed.

On a mapped charging station, two almost coincident rows of the revolved
mesh rounded together on all 13 occurrences. The native mesher now merges
the three ordered lists of profile and boundary parameters in a single
pass. Profile samples keep priority. The stitch to the sides still uses
every boundary vertex. The reader check also exercises placed OBJ exports
at 0.1 mm and 0.01 mm chord errors and compares failed items and invalid
occurrences against the previous repair.

Both finer settings still report two failed DigitalHub instances of
#135371 (products #135409 and #135450), unchanged from the previous
repair. At 0.01 mm, the native mesher hits its resource limit and retries
at coarser sampling four times, up from two. The added retries are for
surface #126597 on the same two products. Neither issue occurs at default
quality. Wohnung had zero failed items at both finer settings.

The implementation is in `526dceb`. The [new export audit](recovery-closed.jsonl)
uses the same original files and previous face-only baseline as the
original recovery audit below. The debug CLI used for the independent
checks and the fast CLI used for the export audit produced identical
SHA-256 hashes for both repaired models.

| 23 repaired files | Previous OBJ | Current OBJ | Previous GLB | Current GLB |
| --- | ---: | ---: | ---: | ---: |
| Ordinary exports completed | 23 | 23 | 23 | 23 |
| Product IDs with triangles | 81,490 | 81,490 | 81,490 | 81,490 |
| Failed products or items | 0 | 0 | 0 | 0 |
| Partial products | 563 | 563 | 849 | 863 |
| Triangles | 21,031,149 | 21,135,075 | 21,031,753 | 21,135,679 |
| Strict refusals | 17 | 17 | 19 | 19 |

Only the two target files changed relative to the previous repair. The
additional 103,926 triangles per format amount to 0.49% over the corpus.
DigitalHub alone grew from 374,440 to 470,446 triangles per format. Its
GLB report marked 14 more products partial because of thin triangles
during render placement (`render_sliver`). Across all 23 models there
were 350 such records, up from 336. The ordinary and strict exit codes
were unchanged. Original-input results were identical. The second repair
preserved all 23 files byte for byte. Another 60 local control files
were unchanged.

Zig 0.17.1 passed 1,198 core tests, four CLI tests, 119 native ABI tests
and the root API test. The CLI process checks passed. Wasmtime passed 799
tests with ten skips. All 428 browser package tests passed with two
workers and the optional Python validators enabled. An earlier parallel
run during compilation exceeded the two query timing thresholds. Neither
threshold was changed.

## Original recovery audit

The [previous audit](GEOMETRY.md) had nine files that returned
`IncompleteGeometry` in each format after `repair-faces`. Starting with the
original files, `repair-geometry` produced copies that completed all 46
ordinary OBJ and GLB conversions. All 23 inputs retained their original
SHA-256. Eight copies were byte-identical to their inputs. Running the
same repair on each copy made no further changes in this corpus.

## What to run

```sh
slopifc repair-geometry source.ifc -o repaired.ifc
slopifc convert repaired.ifc -o model.obj
slopifc convert repaired.ifc -o model.glb
```

Choose a new IFC path. Review the changed geometry before using it for
quantities or fabrication. [The CLI guide](../../../docs/cli.md#repairing-geometry-in-a-separate-ifc-file)
describes the selection rules. Use `repair-faces` for the narrower operation
that keeps all point coordinates. Its outputs on all 23 files matched the
previous build byte for byte.

## Results

The repair implementation is in `88209a6`. The baseline is `da3d82e` with its narrow repair. The middle column uses
this build directly on the original inputs. The last column uses this
build after the new repair. Counts are per file, summed across 23 models.

| Measure | Earlier face repair | New build, original inputs | New build, repaired copies |
| --- | ---: | ---: | ---: |
| Ordinary OBJ / GLB refusals | 9 / 9 | 14 / 14 | **0 / 0** |
| OBJ / GLB product IDs with triangles | 81,490 / 81,490 | 81,490 / 81,490 | 81,490 / 81,490 |
| OBJ / GLB partial products | 787 / 1,032 | 2,119 / 2,371 | 563 / 849 |
| Failed products or items in either format | 0 | 0 | 0 |
| OBJ triangles | 21,029,146 | 21,029,142 | 21,031,149 |
| GLB triangles | 21,029,826 | 21,029,822 | 21,031,753 |

The set of product IDs matched on each model, including across formats.
All OBJ material files matched. Relative to the earlier repair, triangle
counts changed on 51 OBJ products and 53 GLB products. Counts fell on 21
and 23 respectively. Refitting curves, rebuilding a thin end and removing
zero-area shell members can all change tessellation. The [raw audit](recovery.jsonl)
includes each affected product ID and both counts.

### What changed in the nine models

| File | Relevant recovery |
| --- | --- |
| Mini Project | Split multiply bounded warped faces and aligned a plate with its cutting planes. |
| kleine Wohnung | Separated merged vertices and spline controls, realigned lines, and restored a collapsed end with circular and elliptical edges. One reused solid accounted for 15 occurrences. |
| N1540 | Corrected 75 conic records, repaired eight crossed face boundaries, and retried failed window triangulations. |
| DigitalHub | Refit trims against supporting planes and cylinders. Corrected 730 records without changing product IDs. |
| M3D-CON-CD | Split 39,170 warped faces, including the remaining faces with shared bounds or diagonal conflicts. |
| S_Office | Repaired 14 seams, subdivided adjacent edges and removed 12 collinear open-shell members. |
| Schependomlaan | Trimmed a folded tip, repaired a seam and aligned an opening with its wall. The filling follows the opening. |
| ARK | Corrected two conics and recognized joins already snapped by the half-space reader within file precision. |
| R8 | Rebuilt rounded boolean outlines within the geometry budget and rechecked float storage. This resolved 53 precision-loss reports. |

Of these changes, the triangulation retry, handling of already snapped
joins and boolean outline retry are part of conversion. The source changes
require the explicit command. The full pass split 58,264 faces into 128,874
triangles and corrected 77 conic records. On seven N1540 walls the restored
elliptical cuts reduced volume by about 0.1% to 0.3%. In four open N1540
face sets, preserving the walls adjoining a crossing avoided new open
vertical seams. The uncovered perimeter still grew by about 0.1 to 0.3 mm
per set at the trimmed tips.

## Limits and independent checks

Ordinary export accepts some diagnostics. Strict conversion still refused
17 OBJ and 19 GLB copies, down from 20 of each on the original files.
All 76 strict refusals across original and repaired inputs left existing
destinations intact. Reports still include 428 openings that do not
intersect their hosts, 59 self-intersecting loops and 52 holes outside the
boundary per format. Six HouseZ products contain 242 unsupported items.
GLB reports 336 render slivers. The experiment makes no claim of schema
validity or universal idempotence on other inputs.

The native advanced solid reader checks closed directed edges and positive
volume. An [independent triangulation](readers.jsonl) with IfcOpenShell
0.9.0.post1 also produced meshes for all 13 sampled solids. With welded
vertices and linear and angular deflections of 0.00001 and 0.1, the number
of meshes with unbalanced directed edge counts fell from eight to six.
The rebuilt end and one other solid gained balanced edges. In this earlier check three DigitalHub
solids still had more unbalanced directions than before. This check counts
directions whose reverse occurs a different number of times. It does not
establish that every third-party mesh is watertight.

## Additional controls

The final change reserves a subdivided edge only after every neighbouring
edge check succeeds. In an overlapping three-face example, only one of the
two competing cuts was accepted. The final debug CLI reproduced all 23
audited IFC hashes on both passes and all 18 ordinary mesh hashes on the
nine target inputs. Across another 60 local IFC controls, repair left all
60 byte-identical and no ordinary export status changed. These controls
are separate from the 23 benchmark inputs.

## Timings and reproduction

The conversion changes were timed separately from the opt-in repair on the
[same Windows x64 machine and corpus](REAL-MODELS.md) with Zig 0.17.1.
Four alternating measured pairs after warm-up gave sums of per-file medians
of 6.510 s before and 6.510 s after for OBJ, and 6.525 s before and 6.510 s
after for GLB. The timing harness excludes the bridge GLB to retain the
earlier comparable set. Compiles and tests overlapped the run. Treat these
[measurements](recovery-times.jsonl) as essentially flat. The repair time
is additional and depends on the file.

Build the CLIs with `zig build -Doptimize=fast`. From this directory set
`BEFORE` to the executable at `da3d82e`, `AFTER` to the executable at `f8d3b16`,
`PREVIOUS` to the executable at `037033d`, and `WEB` and `GNI` to the
directories used in the previous report.

```sh
python recovery.py "$BEFORE" "$AFTER" --web "$WEB" --gni "$GNI" > recovery-closed.jsonl
python geometry.py "$BEFORE" "$AFTER" --web "$WEB" --gni "$GNI" --time-only 4 > recovery-times.jsonl
python reader_check.py "$AFTER" --previous "$PREVIOUS" --web "$WEB" > readers-closed.jsonl
```

To reproduce the placement follow-up, set `AFTER`
to the current build and `PREVIOUS` to the CLI at `f8d3b16`. Keep the
same `BEFORE`, `WEB` and `GNI`.

```sh
python recovery.py "$BEFORE" "$AFTER" --web "$WEB" --gni "$GNI" > recovery-placed.jsonl
python reader_check.py "$AFTER" --previous "$PREVIOUS" --web "$WEB" > readers-placed.jsonl
python placed_check.py "$AFTER" --previous "$PREVIOUS" --web "$WEB" > placed.jsonl
```

The reader check requires IfcOpenShell and NumPy. The placement check
requires NumPy. The coverage script checks original hashes, repeated repair, ordinary exit codes, untruncated
reports, non-empty meshes, product IDs, GLB indices, material hashes and
preservation of previous files on strict refusals. It runs ordinary
conversion separately because requesting a report enables best-effort
output.
