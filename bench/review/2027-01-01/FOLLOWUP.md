# Geometry repair and native export

Compared with `1a9de559413d5132888c8e4b4b69c8699ef619ab` on Windows x64,
Ryzen AI Max+ 395 (32 logical processors), Zig 0.17.1 in fast mode.
The [original 23 files](slivers.jsonl) are a subset of the
[279-file corpus](../../corpus/README.md). Many files share templates.
Counts below refer to product occurrences, including instances.

## Default conversion

All 279 raw inputs parse. The same 278 export to GLB. The IFC4X3_RC2
road still reports `UnsupportedSchema`. All successful exports have
identical GLB bytes, reports and per-product mesh measurements. They
contain 306,171 products. Nothing in the new geometry repairs runs during
normal conversion.

## Opt-in repair

Both builds ran `repair-geometry` twice per file. A second pass gave the
same bytes for each of the 279 inputs. The two builds gave identical
first-pass bytes on 273. The [six changed records and run summary](followup-repairs.jsonl)
include both repair hashes and the product differences we reviewed. No previously
exported product disappeared. Three products gained a mesh, and 89 others
went from partial to complete in GLB.

| Corpus ID | Change | GLB result |
| --- | --- | --- |
| `gni-2026-1_arc` | Split 38 crossed prism definitions used by 54 plates. Kept 24 additional pieces of faces cut through by holes. | 89 to 31 partial |
| `web-advanced-model` | Split two crossed plate prisms. | 4 to 2 partial |
| `web-issue-034-housez` | Made the uniform scale positive and reversed three axes on each of 16 windows and 9 doors. | 25 to 0 partial |
| `web-issue-126-model` | Simplified 106 loops, removed 36 collapsed faces and split four crossed faces. | 4 to 0 partial |
| `web-ifcopenhouse-ifc4` | Closed 20 extrusion profiles once each. | 33 to 35 exported |
| `gni-2025-170` | Separated two disjoint ceiling regions and extended the indexed colour map. | 1 to 0 failed |

### Checks on changed shapes

- On the 40 split prisms, IfcOpenShell read 60 closed shells and 20
  connected face sets. Each component has positive signed volume and
  every directed STEP edge has one opposite by point ID. In the larger
  plate model, the 54 products lost all 728 unmatched GLB edges. Welding
  separate components by position within each product also finds **20
  more non-manifold edges** where the pieces touch along a line. Keep
  components separate for solid operations.
- On the 26 fixtures with holes reaching through the perimeter, the
  count of unmatched mesh edges rose by four or eight per instance.
  Their combined length per instance fell by about 28 or 74 mm depending
  on the shape. Retaining the separate pieces changes the triangulation.
  Nine fixtures still have a crossing whose correction would remove
  about 1.81% of a bound. The repair limit remains 1%.
- The furniture model lost 88 zero-area GLB triangles. One product
  (#119082) gained 0.202 m² of meshed area. For the 25 HouseZ mirrors,
  placed bounds agreed with IfcOpenShell to 0.34 µm. Six proxies with
  text or curves still have no supported surface.
- On both OpenHouse roof slabs (#189 and #190), IfcOpenShell measured
  the same 12 triangles, 93.096888 m² of surface and 10.648802 m³ of
  volume before and after correcting the closure. Ceiling #154402 has
  121.711536 and 104.160000 m² regions. Their sum agrees with the file's
  net and gross quantities to better than 0.000001 m². Model 169 has
  no such evidence. Models 138 and 175 have zero-length or zero-thickness
  geometry. These cases remain diagnosed.
- The [opening audit](OPENINGS.md) explains all 547 reported misses on
  428 hosts, including 48 possible existing voids and six ambiguous
  cases. It gives evidence for inspection. It never changes the file
  or suppresses a warning.

### Detailed checks on the 23 files

| Metric | GLB baseline | GLB new | OBJ baseline | OBJ new |
| --- | ---: | ---: | ---: | ---: |
| Products exported | 81,490 | 81,490 | 81,490 | 81,490 |
| Partial products | 539 | 450 | 555 | 449 |
| Items emitted | 162,088 | 162,124 | 162,088 | 162,124 |
| Triangles | 21,065,439 | 21,066,125 | 21,065,191 | 21,065,969 |
| Strict refusals | 17 | 16 | 17 | 17 |

The added items are from splitting crossed solids. No product, item ID or
material was lost. The number of zero-area triangles before GLB placement
fell from 244 to 156. Placement introduced no new flat triangles.

The [placement check](SLIVERS.md) still finds 17 reversals on 13
products in `model_1_arc.ifc` after binary32 placement. Removing those
triangles or widening them would change boundaries or neighbouring
faces. They remain reported. Strict GLB now accepts the bridge model
by storing an extrusion about its own position. The other five
precision-limited models still exceed their declared tolerance.

## Performance

The [12-model check](followup-memory.jsonl) sampled inputs evenly by
size, including the largest file. With one warm-up and six alternating
pairs per operation, all default time, CPU and memory limits passed.
The following sums use one median per model. Memory totals sum individual
process peaks and do not represent simultaneous memory use.

| Metric | Baseline | New | Change |
| --- | ---: | ---: | ---: |
| Parse wall time | 1,494.2 ms | 1,499.3 ms | +0.3% |
| GLB wall time | 3,316.5 ms | 2,923.2 ms | −11.9% |
| GLB CPU time | 4,867.2 ms | 4,835.9 ms | −0.6% |
| GLB peak working set | 2,312.5 MiB | 2,332.6 MiB | +0.9% |
| GLB peak commit | 5,081.2 MiB | 5,082.0 MiB | <0.1% |

An earlier implementation exceeded the memory limit on five models
by growing the scratch arena for a whole batch of meshes. Bounding
each batch by the space left after staging positions removed those
regressions. The median change in per-model GLB wall time was −8.9%.

On the original 23 inputs the CLI performed one warm-up and four measured
pairs per operation, alternating which executable went first. Times cover
process startup, reading, processing and writing. The exporters read the
original IFC, so their timings exclude the opt-in repair. A test process
ran during part of the measurement. Small differences are inconclusive.

| Sum of per-model medians | Baseline | New | Change | Faster on |
| --- | ---: | ---: | ---: | ---: |
| GLB | 5,209.7 ms | 4,644.5 ms | −10.8% | 22/23 |
| OBJ | 5,305.0 ms | 5,220.7 ms | −1.6% | 10/23 |
| Repair | 6,104.6 ms | 6,453.1 ms | +5.7% | 1/23 |

OBJ showed mixed results. Repair did more work even on files that needed
no changes. An [eight-pair repeat](followup-repeat.jsonl) after the test
suite finished checked the largest individual OBJ slowdown (S_Office),
a model with boundary repairs (ISSUE_126) and a large unchanged repair
(model_2_arc). The S_Office OBJ slowdown did not repeat. Repair still
took longer on all three, by 22, 8 and 60 ms respectively.

Native crease shading evaluates three corner angles together. Worker
threads prepare disjoint mesh ranges, then write to outputs allocated in
source order. Batches fit the initial scratch chunk whenever a single
mesh would. The wall intersection test reuses each triangle's plane
across candidate pairs. See the [engine comparison](ENGINES.md) for
independent reader measurements and limits.

## Reproduce

Build the two executables with `zig build -Doptimize=fast` at the revisions
under test. Use the [corpus commands](../../corpus/README.md) for the raw
audit, paired time and memory check, and two-pass repairs. The last command
exits 3 for the six changed files requiring review. Pass `--sample 12`
and `--repeat 6` to `corpus.py time` to repeat the memory check. For the smaller suite
use Python with NumPy and IfcOpenShell, and set `WEB` to the public
web-ifc model directory and `GNI` to the 2026 BIM projects directory.

```sh
cd bench/review/2027-01-01
python followup.py "$BEFORE" "$AFTER" --web "$WEB" --gni "$GNI" --jobs 5 > results.jsonl
python slivers.py "$BEFORE" "$AFTER" --web "$WEB" --gni "$GNI" --time-only 4 > times.jsonl
```

[followup.py](followup.py) requires the published input, baseline repair
and mesh hashes. It checks both export formats, material retention, product
and item coverage, strict refusals, repeated repairs, the narrower
`repair-faces` command and the plate shells. [Results](followup.jsonl)
and [paired times](followup-times.jsonl) contain the per-file records.
