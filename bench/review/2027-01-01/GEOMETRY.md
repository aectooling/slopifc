# Geometry recovery on the 23-model corpus

The [next pass](RECOVERY.md) covers all nine remaining default-mode failures
and adds the broader opt-in repair-geometry command.

This follow-up uses the [same inputs and machine](REAL-MODELS.md) and the
same compiler. The CLI comparison runs from `59a8fcc` to `331595b`.
The earlier byte-for-byte parity results apply through `59a8fcc`.
This pass intentionally changes geometry.

## Direct comparison with main

The final CLI ran against main at `7a79b54` in a separate four-pair run.
The table sums per-file median elapsed times. All 23 inputs were used except
the bridge GLB, which main could not export.

| Operation | Models | Main (ms) | Current (ms) | Time saved |
| --- | ---: | ---: | ---: | ---: |
| Parse | 23 | 3,642.32 | 2,703.91 | 25.8% |
| JSON | 23 | 6,640.83 | 3,531.28 | 46.8% |
| OBJ | 23 | 9,286.72 | 6,193.72 | 33.3% |
| GLB | 22 | 7,783.82 | 6,271.18 | 19.4% |

Medians fell on 90 of the 91 comparable cases. The exception was the
viaduct GLB (+7.2% with both guardrails present). This run overlapped
other tests and builds. Compare paired binaries within a run, as
host load and filesystem conditions varied between runs. Raw data covers
[parse and JSON](main-data.jsonl) and [geometry](main-meshes.jsonl).

## Coverage

| Measure across 23 models | Previous | Current | Current after optional repair |
| --- | ---: | ---: | ---: |
| OBJ product IDs with triangles | 81,391 | 81,490 | 81,490 |
| GLB product IDs with triangles | 81,227 | 81,490 | 81,490 |
| OBJ failed products / items | 255 / 258 | 0 / 0 | 0 / 0 |
| GLB failed products / items | 98 / 102 | 0 / 0 | 0 / 0 |
| OBJ partial products | 2,204 | 2,179 | 787 |
| GLB partial products | 2,446 | 2,431 | 1,032 |
| OBJ files returning IncompleteGeometry | 15 | 14 | 9 |
| GLB files returning IncompleteGeometry | 14 | 14 | 9 |
| OBJ non-planar records | 2,167 | 2,167 | 58 |
| GLB non-planar records | 2,154 | 2,167 | 58 |

The old GLB column covers 22 successful exports. The remaining input
failed with UnsupportedSchema. The new GLB counts include that bridge
and its 13 non-planar records. Counts sum distinct product IDs per
file. Multiple representation items on one product count once.

The original files gained 99 OBJ products and 263 GLB products.
Neither format lost any product or reduced its triangle count. The
remaining 156 OBJ failures were false positives from type templates.
The new outputs still report six unsupported products on HouseZ.
They contain 237 polyline sets and five text labels. Nine files still
return IncompleteGeometry after repair, including files with emitted
geometry that cannot be certified as exact. See [the per-model counts and hashes](geometry.jsonl).

## What changed

- In `model_2_arc.ifc`, 96 half-turn beams meet the revolution axis within
  coordinate rounding. All 517 products now export. The 96 added meshes
  are closed. Their volumes are about 0.152 m³ each compared with an ideal
  0.157 m³ due to default tessellation. The tests distinguish true bores
  and crossings from rounded contact, including slightly tilted axes.
- `Viadotto Acerno.ifc` gains two guardrails (IDs 194162 and 194315).
  If a sectioned solid hits the size limit under default sampling, one
  retry allows a larger angular step while preserving the 0.5 mm chord
  error. A trusted length unit is required. An explicit quality setting
  keeps the requested angle and the original failure policy. The two
  additional guardrails contribute 147,592 triangles.
- Four products in the kleine Wohnung file regain a missing concentric
  fitting. Only a generator anchored at a corrected endpoint can follow
  it, and its direction must still join both corrected ends. The original
  attribute issue remains visible. The four instances add 4,112 triangles.
- In the N1540 model a planar quad left a sliver whose normal changed
  during placement at survey coordinates. An alternative interior diagonal
  lets OBJ retain beam 328726. No precision check was relaxed.
- `ifcbridge-model01.ifc` now exports all 165 products in both formats,
  including eight bearings. The old GLB path rejected IFC4X2. The old OBJ
  path treated 156 type templates as failed products and included 4,443
  unrelated records as empty products. The geometry scope uses the
  IfcProduct and IfcElement hierarchy differences between the buildingSMART
  IFC4 ADD2 TC1 and IFC4X2 EXPRESS schemas. It does not supply IFC4X2
  attribute metadata or native ABI type indices.
- DigitalHub's 25 mapped footprint polylines accompany real bodies. They
  no longer count as missing surface items in default selection. A
  curve-only product, a mislabeled non-curve and an explicit selector
  still receive unsupported-item diagnostics.

## Repairing source faces

The [opt-in repair command](../../../docs/cli.md#repairing-warped-faces)
split 58,190 unique faces across 12 files. Eleven files were byte-for-byte
unchanged. GLBs matched byte for byte on all 23 files. The OBJ
writer renumbered vertices on seven files, with identical ordered
triangle coordinates, normals and materials. Every output reopened and was byte-identical after a second
pass. The diagnostic unit is a product and source solid, so multiple
warped polygons can contribute to one record. A mapped solid can also
contribute records on many products.

A separate check with IfcOpenShell reopened the 11 modified IFC2X3 files.
It compared original perimeter edges with the directed boundaries of each
repaired face, checked opposite interior edge pairing and verified that
point records were unchanged. This installation of IfcOpenShell did not
recognize IFC4X2. A separate STEP record comparison checked the bridge's
389 splits, and both GLBs retained all eight bearing IDs.

The repair is deliberately conservative. Of the 58 residual reports,
57 involve solids containing faces with holes. Other issues include
mismatched composite segments, damaged source attributes, placement or
precision problems, and items that have no surface to emit. An export
can retain every supported product and still be incomplete.

## Measured cost of the additional geometry

| Format | Paired models | Previous time | Current time | Change |
| --- | ---: | ---: | ---: | ---: |
| OBJ | 23 | 5,305.03 ms | 5,313.70 ms | +0.16% |
| GLB | 22 | 5,118.86 ms | 5,158.96 ms | +0.78% |

These are sums of per-model medians. Neither difference establishes a
speedup. The largest local cost was the viaduct. Adding two long
guardrails increased that GLB median from 366.58 to 440.50 ms (+20.2%).
In `model_2_arc.ifc`, restoring 96 beams increased the OBJ median from
344.92 to 379.94 ms (+10.2%). Small changes can reflect filesystem and
scheduling noise. Some timings overlapped the single-threaded WASI
test run. See [the four-pair geometry measurements](geometry-times.jsonl).

## Additional JSON improvements

The JSON writer reuses ordered workers for grouped entries and entities.
Number formatting writes directly to available output space, falling back to
a local buffer when needed. Error handling joins workers before releasing
their shared color index, even if the destination write fails.

Summing per-file median times, the command took 3,411.17 ms compared with
3,581.18 ms previously, a reduction of 4.75%. All 23 medians were lower
in this run. For the largest model, the median fell from 880.18 to
828.90 ms. Output bytes matched the previous build, main and a single
worker across all 23 files. See the [six-pair JSON measurements](json-times.jsonl).

## WebAssembly

The public JavaScript binding matched native exported product and emitted
item counts in all 12 OBJ and GLB conversions on six real inputs. These
include the bridge, both GNI models, the viaduct, kleine Wohnung and N1540.
Every report was untruncated with zero failed products or items. This check
compares coverage, not binary file identity across platforms.

The IFC4X2 mesh writers parse the original arguments in a temporary file
view, leaving the model's opaque records unchanged. A malformed record
can stop the full parse even for best effort. No other unregistered schema
is admitted by this path. The built WASM module is 9,408,781 bytes, up
19,228 bytes from 9,389,553 in the previous pass.

## Strict conversion checks

Across both mesh formats and both original and repaired inputs, 15 of 92
strict conversions succeeded. On the other 77, the CLI refused publication
and preserved pre-existing output and sidecar bytes. Strict mode also
enforces render precision. For example, the repaired bridge exports all
165 products in ordinary GLB mode, while strict GLB still reports
`render_precision` on product 2299, item 11815.

## Reproduction

Use Python 3.11 or newer on a little-endian machine. Build both CLIs with
`zig build -Doptimize=fast`. Set the input directories as in
[the corpus instructions](REAL-MODELS.md). Run these commands from this
directory, providing absolute paths to both executables.

```sh
python real_models.py "$MAIN" "$AFTER" --web "$WEB" --gni "$GNI" --formats parse json --repeat 4 > main-data.jsonl
python geometry.py "$MAIN" "$AFTER" --web "$WEB" --gni "$GNI" --time-only 4 > main-meshes.jsonl
python geometry.py "$BEFORE" "$AFTER" --web "$WEB" --gni "$GNI" > geometry.jsonl
python geometry.py "$BEFORE" "$AFTER" --web "$WEB" --gni "$GNI" --time-only 4 > geometry-times.jsonl
python real_models.py "$BEFORE" "$AFTER" --main "$MAIN" --web "$WEB" --gni "$GNI" --formats json --repeat 6 > json-times.jsonl
```

The coverage run checks input SHA-256 against the previous corpus manifest,
records default CLI statuses and also requests best-effort reports with
capacity 100,000. It rejects truncated reports, failed products or items,
out-of-range GLB indices and any drop in the number of triangles per
previously exported product. GLB counts include instances. For a repair
it compares complete GLB bytes, OBJ mesh data and material sidecars.
If OBJ vertex order changes, it checks the coordinates and normals of
each face corner in order, together with object and material assignments.
The OBJ source header and diagnostic footer can change.

Timing runs are separate. They use a warm-up and alternate the first
executable in each measured pair. Each timed call includes startup, file
I/O and conversion. Checksums are outside the timer. Each executable must
give stable results for each input. The JSON comparison also checks output
against main and a single worker. The old bridge GLB failure is excluded
from the paired timing. The timings use a limit of eight OBJ and JSON
workers. GLB selects its own thread count.

After building the WebAssembly package as in the [earlier report](REAL-MODELS.md),
run `bun wasm_geometry.mjs "$WEB" "$GNI"` from this directory. The script
compares the current public JS binding with the checked-in native results.
