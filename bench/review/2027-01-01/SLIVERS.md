# Thin triangles in real IFC exports

This pass compares two optimized CLIs on the same 23 source files. The candidate is
[603d79a](https://github.com/aectooling/slopifc/commit/603d79a5498568f30a4e127194af9eb5651bea73).
The baseline is [443d164](https://github.com/aectooling/slopifc/commit/443d16453395323e0abeafb0d390489c3e823f4c).
The [previous results](recovery-placed.jsonl) pin each original IFC, the
repaired file and both mesh hashes. A separate prototype left 47 affected
products and 1,441 occurrences. The current build cleared 34 of those
47 products. The prototype was never part of the PR.

The number of GLB products with a `render_sliver` report fell from
**335 to 13**. The number of occurrences fell from **1,868 to 17**.
Six of the seven affected files now have no such reports.

| Repaired model | Products before | After | Occurrences before | After |
| --- | ---: | ---: | ---: | ---: |
| Viadotto Acerno | 244 | 0 | 379 | 0 |
| ISSUE_102 | 44 | 0 | 44 | 0 |
| model_1_arc | 26 | 13 | 1,374 | 17 |
| ISSUE_068 school | 9 | 0 | 33 | 0 |
| ISSUE_021 Mini Project | 6 | 0 | 32 | 0 |
| S_Office | 3 | 0 | 3 | 0 |
| schependomlaan | 3 | 0 | 3 | 0 |
| Other 16 models | 0 | 0 | 0 | 0 |

All 46 ordinary exports of the repaired inputs completed. Each format
retained 81,490 emitted products across the corpus. Repairing
the output a second time left every file byte-identical. The narrower
`repair-faces` command kept the same split counts on all 23 inputs.

| Repaired corpus | GLB before | GLB after | OBJ before | OBJ after |
| --- | ---: | ---: | ---: | ---: |
| Triangles | 21,087,681 | 21,065,439 | 21,087,077 | 21,065,191 |
| Partial products | 848 | 539 | 563 | 555 |
| Failed items | 0 | 0 | 0 | 0 |
| Strict refusals | 19 | 17 | 17 | 17 |

There were 0 collapsed and 17 reversed triangles after placement.
Triangles already flat in the local GLB fell from 252 to 244 across
all instances. OBJ zero-area diagnostic records fell from 54 to 24.
All diagnostic thresholds remain in force.

## What changed

- Conversion can recut a pair of triangles inside one polygon, retaining
  its vertices, oriented boundary and holes. The candidate has to be thin
  in 3D. A diagonal that already exists in the face is ineligible. The
  wider search on nearly flat pairs needs a 1,024-fold increase in the
  minimum altitude.
- Simple extrusion caps of up to 128 vertices get a bounded search for
  a higher minimum triangle altitude. When two fillets force a low ear,
  the fallback improves the worst aspect ratio while retaining the
  original minimum height to within rounding. Both stored caps and the
  original outline must admit the cut. The school oven panel needed this
  fallback. Its outline, arc samples and triangle count are unchanged.
- The opt-in [repair command](../../../docs/cli.md#repairing-geometry-in-a-separate-ifc-file)
  can also adjust authored connectivity. It changes diagonals on indexed
  and faceted faces, removes redundant indexed fins, shortens paired runs
  of straight subdivisions and contracts very short strip ends. On the
  school model two pairs of triangles now meet at existing samples along
  a crease. On Mini Project four notch cutters reach their host surfaces.
  This can change quantities or open a deliberately thin cover. Keep the
  source and inspect the affected solids.
- The repair pass now checks for thin faces during its first shell walk.
  Only shells with a candidate split or thin triangle need another look.
  Single triangles without holes skip the planar intersection search.
  They remain in the checks for matching edges and adjoining walls.

## Remaining cases

All 17 remaining placement losses are on 13 products in `model_1_arc.ifc`.
Each is an instance of one of three authored triangles. The
[raw audit](slivers.jsonl) lists every affected product and count in
`remaining`. These are geometric limits of the current repair rules.

| IFC face | Occurrences | Why it was retained |
| --- | ---: | --- |
| #1769373 | 4 | Open long edge and three faces meeting on each short edge |
| #2008445 | 9 | The three neighbours fold back by 158–160°. Every alternative diagonal inverts a triangle |
| #2252511 | 4 | Open long edge with a crease of about 104° on each short edge |

Removing these faces would change an authored boundary or fold. The
largest model also has self-intersecting loops and holes outside their
boundaries. A product can have more than one diagnostic. The number of
partial products therefore changes by less than the sliver count.

We tested two ways to eliminate the last warnings in memory. Neither
experiment writes an IFC or GLB. The [probe](sliver_limits.py) tries all
19,683 combinations of each local float32 coordinate and its two immediate
neighbours for each face. It requires the triangle to retain its winding
under every stored placement. No choice passed while staying within one
degree of the original local GLB normal. That one degree is a diagnostic
for this experiment, not a change to any exporter tolerance.

| GLB mesh / triangle | Placements | Choices with correct winding everywhere | Smallest local normal change |
| --- | ---: | ---: | ---: |
| 1903 / 70209 | 8 | 2,865 | 52.42° |
| 1904 / 30490 | 9 | 0 | — |
| 1904 / 102461 | 9 | 324 | 2.00° |

A second experiment widened each triangle to a one-micrometre altitude
by moving every copy of its tip in the plane of the face. That cleared
the 17 reversals in this file. It rotated one neighbouring triangle by
28.82° and changed another's area by 19.58%. This would distort the
surface to clear a diagnostic, so neither change is in the exporter.

## Checks

The [audit](slivers.py) starts with fresh copies of each source IFC. It
checks the baseline hashes, repeats the new repair for byte equality,
compares exported product IDs and item totals, checks OBJ material hashes,
and exercises default, reported and strict export. On refusal the CLI must
leave a pre-existing output intact. Every placed GLB triangle is checked
independently with separate float32 multiplies and adds using the serialized
child matrix. World origin restoration and alternative GPU evaluation orders
are outside this check.

The audit compares the narrower `repair-faces` outputs separately. They
were byte-identical on 22 inputs. On schependomlaan, both builds split
709 faces. The only changes were eight pairs of triangles that use
different diagonals. Each pair kept the same directed perimeter and point
coordinates and increased its minimum altitude. A second pass on the new
file produced identical bytes. With the new exporter, the old and new
narrow repairs both emitted 3,504 products. The number of GLB sliver
reports fell from three to one. The extended repair cleared the last one.

The baseline school beam (product 1320008, item 1319969) had four reversals
during conversion to metres before placement. These are included in the
reported count and tracked separately from losses visible in the GLB.
A locally flat triangle has no reference normal. The audit counts those
separately and checks for increases. It also checks that the counts of
unpaired directed edges and excess edge uses after exact position welding
do not increase in any primitive. Open source surfaces can already have
both conditions.

As a second check, IfcOpenShell 0.9.0.post1 meshed all 77 sampled items
in five files before and after repair. No item gained unpaired, repeated
or self edges. The number with balanced edge directions and no repeated
directions rose from 59 to 62. All 59 previously balanced meshes retained
positive signed volume. The largest relative volume change among those
59 was below 0.000008%. These are sample checks. They do not establish
that every surface model is a closed solid.

The [reader measurements](sliver-readers.jsonl) list the input names and
representation item IDs. To repeat them, use the two corrected IFC copies
for each model with the default `ifcopenshell.geom.settings()` and call
[`reader_check.inspect`](reader_check.py) on `model.by_id(item)`. The
IFCs used for this check matched the optimized runs by SHA-256.

The Zig 0.17.1 test suite passed 1,232 library tests, four CLI tests,
one root API contract test and 119 native ABI tests. The CLI process
checks passed. Wasmtime 50.0.1 ran the WASI test binary with 814 passed,
10 skipped and no failures.

## Performance

The [timing samples](sliver-times.jsonl) were taken on Windows x64 on
an AMD Ryzen AI Max+ 395 with Zig 0.17.1, `-Doptimize=fast` and
`SLOPIFC_OBJ_THREADS=8`. Each command ran on the **original** IFCs.
Both exporters wrote a geometry report. Each model and operation had
one warm-up per binary, then four measured pairs with alternating order.
Wall time includes CLI startup and file output. Hashing and comparison
were outside the timed interval. Each binary had to reproduce its own
output on every repeat.

| Sum of per-file medians | Previous PR | Current | Change |
| --- | ---: | ---: | ---: |
| IFC repair | 6.811 s | 6.185 s | -9.2% |
| GLB export | 5.914 s | 5.817 s | -1.6% |
| OBJ export | 5.855 s | 5.853 s | -0.04% |

| Selected repairs | Previous PR | Current |
| --- | ---: | ---: |
| ifcbridge-model01.ifc | 108.26 ms | 107.65 ms |
| Viadotto Acerno.ifc | 192.58 ms | 232.29 ms |
| model_1_arc.ifc | 1545.50 ms | 972.71 ms |

The main saving was on `model_1_arc.ifc`, where repair took 37% less
time. The model contains more than half a million triangular loops.
Viadotto took about 40 ms longer to repair and cleared 379 sliver
occurrences. The export totals moved less. GLB was faster for 10 of
23 inputs and OBJ for 12. With four pairs per input, treat small
differences as variation. These results describe this machine and corpus.

## Reproduce

Use Python 3.11 or later with NumPy. Run the commands here from this
directory. Set `BEFORE` and `AFTER` to the two Zig 0.17.1 fast builds.
`WEB` and `GNI` are the source directories described in the
[corpus notes](REAL-MODELS.md). The scripts reject missing or changed inputs.

```sh
python slivers.py "$BEFORE" "$AFTER" --web "$WEB" --gni "$GNI" > slivers.jsonl
python slivers.py "$BEFORE" "$AFTER" --web "$WEB" --gni "$GNI" --time-only 4 > sliver-times.jsonl
```

For the rounding experiment, use the new CLI to repair `model_1_arc.ifc`
and convert the repaired copy with default settings. Run
`python sliver_limits.py path/to/model.glb` in this directory. It checks
the GLB hash and the complete set of affected product IDs.
