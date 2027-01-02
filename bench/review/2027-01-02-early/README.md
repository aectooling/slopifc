# Earlier reuse and bounded memory for dense meshes

Compared with `03d504f` on Windows x86-64, AMD Ryzen AI Max+ 395,
32 logical processors. Both builds used Zig 0.17.1 and `-Doptimize=fast`.
The base CLI is the same binary as the [previous review](../2027-01-02-preview/README.md).

## What runs earlier

Triangulated face sets intern coordinates while reading them. The exporter
retains packed XYZ until shading and releases duplicate uploads before
placement checks. It compares the position bytes and ordered local indices
before sharing. Products retain their own identity, material and validation
results. If caching all face normals would exceed the shading budget, the
exporter recomputes them as needed.

Lossy reduction still requires `--mesh-preview`. Only surviving placements
count toward eligibility. Each material range uses the strictest rounding
constraint across its placements. Independent ranges can run concurrently.
Neither the 96 MiB product scratch limit nor the 512 MiB render data limit
changed. These are internal budgets, not total process memory limits.

## When main ran out of memory

[Repeated grid](stress.jsonl) creates an IFC with 4,096 products referencing
the same 8,192-triangle face set. The input is 1,486,334 bytes. The base
reached 2,605 products and returned a resource limit without a GLB in both
modes. The candidate preserved every product ID in both modes.

| Repeated grid | Peak working set, MB | Products completed | Placed triangles | GLB bytes |
| --- | ---: | ---: | ---: | ---: |
| Base full | 607.7 | 2,605 | No output | No output |
| Base preview | 608.3 | 2,605 | No output | No output |
| New full | 80.0 | 4,096 | 33,554,432 | 1,414,352 |
| New preview | 80.4 | 4,096 | 16,670,720 | 1,544,952 |

Here the preview reduces rendering work but increases file size. The
original triangle count and preview marker on each mesh cost more than
the savings on a single shared payload. Peak memory here includes the
whole process. MB means 1,000,000 bytes.

[Single large meshes](limits.jsonl) pair each dense product with a
four-triangle tetrahedron. On the four triangulated face sets the base
exited successfully but exported just the tetrahedron in both modes.
The polygonal face set hit a fatal resource limit in full detail. Its
preview succeeded on both builds. The new exporter kept both products in
all ten runs. The table counts only the dense product.

| Face set | Full triangles | Preview triangles |
| --- | ---: | ---: |
| Indexed grid | 999,698 | 396,724 |
| Larger indexed grid | 1,445,000 | 575,942 |
| Polygonal grid | 1,598,472 | 632,712 |
| Three separate point IDs per triangle | 781,250 | 319,238 |
| Disconnected triangles | 240,000 | 240,000 |

These generated cases exercise specific allocation limits. Larger inputs
can still exceed them. Disconnected triangles have no interior edges to
collapse.

The [palette test](colors.py) gives three independent items the same
geometry. The first and third assign opposite colours to the two halves.
After the first owner splits into material subsets, the plain middle item
still renders correctly. Only that item qualifies for preview. The test
checks the coloured halves, item IDs, coverage and full GLB equality.

## Real models

[Paired checks](compare.jsonl) cover all 279 [pinned files](../../corpus/README.md).
All 278 successful full GLBs matched the base byte for byte. Geometry
reports matched across both builds and both modes at a diagnostic capacity
of 1,000,000. The IFC4X3_RC2 road test still exited with code 5.

| All successful exports | Full, both builds | Prior preview | New preview |
| --- | ---: | ---: | ---: |
| GLB bytes | 1,846,452,064 | 1,691,147,888 | 1,686,786,596 |
| Placed triangles | 190,378,341 | 175,849,809 | 175,057,531 |

Five preview files shrank compared with the previous preview. The other
273 matched byte for byte. Four contained fewer placed triangles.
`web-issue-068-ark-nus-skolebygg` retained ten extra triangles under the
shared placement constraint. For unchanged previews the placed totals use
the [prior records](../2027-01-02-preview/sizes.jsonl).

Against its own full export, the new preview changed 879 glTF meshes in
71 files. Materials, node metadata and local bounds matched. No changed
mesh gained open edges, crowded edges or degenerate triangles. The largest
relative local area change was 0.470% on `gni-2025-187`. This is an
observation on these inputs. Use full detail for measurement.

[Placement replay](placed.jsonl) applies each instance's binary32 transform
to the changed meshes. No individual placement gained a flat or reversed
triangle. The totals include defects already present at full detail.

| Changed meshes across placements | Full | Preview |
| --- | ---: | ---: |
| Triangles | 57,170,332 | 41,849,522 |
| Locally flat | 131 | 131 |
| Newly flat after placement | 5,914 | 5,824 |
| Reversed after placement | 2,792 | 2,744 |

## Timings

[Five runs per build and mode](timing.jsonl) with one process at a time,
alternating execution order. Times below are median wall milliseconds
including process startup, conversion and report output. The sum of the
nine medians fell 3.4% in full detail and 6.6% in preview. Six full-detail
and eight preview medians improved. The model selection favours dense and
repeated geometry. It does not estimate a typical speedup across the corpus.

| Input | Full base | Full new | Preview base | Preview new |
| --- | ---: | ---: | ---: | ---: |
| `gni-2025-126` | 764.0 | 722.7 | 686.7 | 743.3 |
| `gni-2025-144` | 165.6 | 163.1 | 173.3 | 171.6 |
| `gni-2025-152` | 578.7 | 576.3 | 633.1 | 561.7 |
| `gni-2025-16` | 282.5 | 291.3 | 257.1 | 255.2 |
| `gni-2025-204` | 180.5 | 184.5 | 194.4 | 186.5 |
| `gni-2026-2_arc` | 452.7 | 443.0 | 446.6 | 428.8 |
| `gni-2026-5_structure` | 322.9 | 185.4 | 323.1 | 181.6 |
| `gni-2026-6_arc` | 2,711.2 | 2,778.0 | 2,832.8 | 2,708.8 |
| `web-issue-102-m3d-con-cd` | 379.7 | 296.9 | 382.7 | 303.4 |
| Sum | 5,837.8 | 5,641.2 | 5,929.9 | 5,540.8 |

On `gni-2026-5_structure`, median peak working set fell from 187.3 to
118.1 MB in full detail and from 186.2 to 117.8 MB in preview. Peak
memory for `gni-2026-6_arc` stayed around 1.68 GB. These changes do
not reduce the memory required to parse the IFC.

A [separate seven-run check](recheck.jsonl) repeated the two largest
slowdowns. Neither reproduced. Preview on `gni-2025-126` measured 643 vs
611 ms and full detail on `gni-2026-6_arc` measured 2,746 vs 2,733 ms
(base vs new). The original five-run results are retained above. Small
differences are sensitive to run conditions.

## Reproduce

Set `IFC_GNI` and `IFC_CORPORA` per the corpus instructions. Set `base` and
`new` to the two CLI paths. Run from the repository root. The synthetic
tests generate temporary IFCs locally and require no corpus files.

```bash
r=bench/review/2027-01-02-early
python "$r/compare.py" "$base" "$new" --jobs 4 > compare.jsonl
python bench/corpus/mesh_preview.py "$new" --jobs 4 > preview.jsonl
python bench/review/2027-01-02-preview/placed.py "$new" preview.jsonl --jobs 4 > placed.jsonl
python "$r/colors.py" "$base" "$new"
python "$r/grid.py" "$base" > grid-base.jsonl
python "$r/grid.py" "$new" --require-complete > grid-new.jsonl
python "$r/limits.py" "$base" "$new" --require-complete > limits.jsonl
python "$r/compare.py" "$base" "$new" --runs 5 --only '^(gni-2025-(16|126|144|152|204)|gni-2026-(2_arc|5_structure|6_arc)|web-issue-102-m3d-con-cd)$' > timing.jsonl
python "$r/compare.py" "$base" "$new" --runs 7 --only '^(gni-2025-126|gni-2026-6_arc) > recheck.jsonl
```

In the stress and limits records, build 0 is the base and build 1 is the
candidate. Combine the two grid outputs in that order, adding the build
number to each row. Arrays in the comparison and timing files list base
full, candidate full, base preview and candidate preview, in that order.

| SHA-256 | Digest |
| --- | --- |
| Base CLI | `56b6b22fe1d758fca77f0c82987df5475b3d483b7c70cafe2ee4386dc6567c35` |
| Candidate CLI | `0da996fd9f430ac710f1f61de9adb88d063403cabc80ca552ccc1a811883178d` |
 > recheck.jsonl
```

In the stress and limits records, build 0 is the base and build 1 is the
candidate. Combine the two grid outputs in that order, adding the build
number to each row. Arrays in the comparison and timing files list base
full, candidate full, base preview and candidate preview, in that order.

| SHA-256 | Digest |
| --- | --- |
| Base CLI | `56b6b22fe1d758fca77f0c82987df5475b3d483b7c70cafe2ee4386dc6567c35` |
| Candidate CLI | `0da996fd9f430ac710f1f61de9adb88d063403cabc80ca552ccc1a811883178d` |
