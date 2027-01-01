# All nine remaining ordinary exports recovered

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
The rebuilt end and one other solid gained balanced edges. Three DigitalHub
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

Build both CLIs with `zig build -Doptimize=fast`. From this directory set
`BEFORE` to the executable at `da3d82e`, `AFTER` to the current executable,
and `WEB` and `GNI` to the directories used in the previous report.

```sh
python recovery.py "$BEFORE" "$AFTER" --web "$WEB" --gni "$GNI" > recovery.jsonl
python geometry.py "$BEFORE" "$AFTER" --web "$WEB" --gni "$GNI" --time-only 4 > recovery-times.jsonl
python reader_check.py "$AFTER" --web "$WEB" > readers.jsonl
```

Only the last command requires IfcOpenShell and NumPy. The coverage script
checks original hashes, repeated repair, ordinary exit codes, untruncated
reports, non-empty meshes, product IDs, GLB indices, material hashes and
preservation of previous files on strict refusals. It runs ordinary
conversion separately because requesting a report enables best-effort
output.
