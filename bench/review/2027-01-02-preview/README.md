# Dense mesh export and indexed face recovery

Compared with `2af4ce3` on Windows x86-64, AMD Ryzen AI Max+ 395,
32 logical processors. Both builds used Zig 0.17.1 and `-Doptimize=fast`.
The [pinned corpus](../../corpus/README.md) has 249 project files and 30
buildingSMART scenes. Some projects share templates.

## What the viewer receives

| Across 278 exports | Base | Full detail | Display preview |
| --- | ---: | ---: | ---: |
| GLB bytes | 2,374,920,176 | 1,846,452,064 | 1,691,147,888 |
| Placed triangles | 190,374,253 | 190,378,341 | 175,849,809 |

Full detail reuses identical vertex, normal and index data. Of the 278
GLBs, 264 shrank and none grew. GNI 2026 model 5_structure went from
138.44 MB to 11.09 MB with all 3,974,604 placed triangles retained.
Outside the four files with newly recovered faces, decoded positions,
normals, local indices, materials, nodes and coverage reports matched the
base. The additional 4,088 placed triangles come from recovered faces.

With `--mesh-preview`, 411 meshes in 68 files changed. The other 210
exports were byte-identical to full detail. GNI 2025 model 16 went from
12,372,760 placed triangles to 7,588,276. No mesh gained open edges,
crowded edges or locally degenerate triangles. Local bounds were unchanged.
The largest relative change in local mesh area was 0.470% in GNI 2025
model 187. This is a corpus observation, not a global surface error bound.
The preview is lossy. Do not use it for measurement or clash detection.

[Placement replay](placed.jsonl) covers every instance of each changed mesh.
Columns are triangles, locally flat triangles, newly flat triangles after
placement and reversed triangles. Each row compares full detail with preview
using the same binary32 transform. No placement gained any of these defects.
The first version checked only local winding and regressed on 17 files.
The submitted version checks replacement triangle altitudes against the
worst rounding error across placements before accepting a collapse.

| Changed meshes after instancing | Full detail | Display preview |
| --- | ---: | ---: |
| Triangles | 54,349,114 | 39,820,582 |
| Locally flat | 131 | 131 |
| Newly flat after placement | 5,914 | 5,824 |
| Reversed after placement | 2,792 | 2,744 |

The [size records](sizes.jsonl) give byte counts in full, preview, base
order. Per-mesh triangle counts include each glTF mesh once, even when
another mesh shares its accessor data. Placed counts include all instances.
The full and preview geometry reports matched on every successful export.

## Geometry audit

Every file parsed and both builds exported 278 GLBs from the original
files and 278 after repair. The unsupported IFC4X3_RC2 road test still
exits with code 5. Repair was idempotent and the input hashes stayed
unchanged. No exported products disappeared. The full-detail comparisons
use product IDs, so repeated geometry contributes once per placement.

| Metric | Original, base | Original, new | Repaired, base | Repaired, new |
| --- | ---: | ---: | ---: | ---: |
| Exported products | 306,171 | 306,171 | 306,174 | 306,174 |
| Complete | 294,363 | 294,367 | 296,384 | 296,410 |
| Partial | 11,808 | 11,804 | 9,790 | 9,764 |
| Dropped self-intersecting loops | 401 | 364 | 330 | 293 |
| Non-planar faces | 2,777 | 2,777 | 1 | 0 |
| Open edges | 12,114,579 | 12,110,631 | 12,113,072 | 12,109,124 |
| Degenerate triangles | 769 | 769 | 605 | 605 |
| Render sliver diagnostics | 9,481 | 9,481 | 8,198 | 8,198 |

The comparison tool flags the following changes. Its thresholds were
left intact.

- Five placed products gained significant surface area in each run.
  GNI 2025 model 132 gained 956.92 m² on product #109077. Model 55 gained
  1.78 m² each on #133376 and #133463 and 2.07 m² on #162096. Model 6
  gained 79.10 m² on #618943. Model 204 had another 27 placements below
  the area alert threshold. All 32 products have fewer open edges.
  The [isolated checks](contacts.jsonl) compare the triangle area against
  the source rings' net vector area on all five affected face sets,
  including #68879 in model 204. Maximum relative difference was 0.000200%.
  This recovery requires one exact 3D point of contact. More complex
  intersections remain diagnosed.
- The repaired copy of GNI 2025 model 44 now contains 112,024 entities,
  up from 111,989. Face #32714 in set #32744 became 36 triangles that
  preserve all four holes. This was the only changed repair output.
  IfcOpenShell 0.9.0.post1 meshed each version of #32744 into 58 vertices
  and 128 triangles with identical bounds. Areas differed by less than
  2e-11 m². Signed volumes were 20.2468857434 and 20.2468784777 m³.
  The input was warped by about 29 µm. Wall #32749 still has six
  non-intersecting openings.

There are still 27 unsupported opening diagnostics in the repaired set.
A broader diagonal rewrite was dropped because it created additional
thin triangles on real geometry. The retained adjacency change pairs
opposite directions in a single sorted run and rejects edges with more
than two users, including users across face boundaries.

## Conversion cost

[Five runs per mode](timing.jsonl) on nine selected files. Each run
launches one process, exports the GLB and writes the geometry report.
The order alternates between full/preview/base and base/preview/full.
The arrays are in full, preview, base order. Repeated exports had stable
GLB and report hashes. All nine files had identical decoded full geometry
and reports between builds.

| Metric | Base | Full detail | Display preview |
| --- | ---: | ---: | ---: |
| Sum of per-file median wall times | 3.211 s | 3.333 s | 3.542 s |
| Sum of per-file median CPU times | 8.359 s | 8.172 s | 8.406 s |
| Largest per-file median peak RSS | 588.7 MB | 589.0 MB | 588.7 MB |
| Total output size | 378.3 MB | 159.3 MB | 133.8 MB |

The first run showed a 3.8% increase in wall time at full detail and
10.3% in preview compared with base. CPU time changed by −2.2% and
+0.6% respectively. Peak memory was effectively unchanged. These results
include file I/O. The file sizes and triangle counts measure storage and
potential viewer work. They do not measure frame rate. Parsing, tessellation
and placement checks still run before simplification, so preview cannot
rescue a file that already exceeds those limits.

An [11-run recheck](recheck.jsonl) covered the three largest timing
swings. Full-detail medians were 294 vs 286 ms on GNI 2025 model 94,
487 vs 547 ms on GNI 2026 model 5_structure and 572 vs 605 ms on
web-issue-102-m3d-con-cd (new vs base). The last file was slower on
the first run. There is no consistent conversion speedup. Both sets of
measurements are included separately. To repeat the recheck, substitute
`--runs 11 --only '^(gni-2025-94|gni-2026-5_structure|web-issue-102-m3d-con-cd)$'`
in the timing command below.

## Reproduce

Use the [corpus instructions](../../corpus/README.md) for the manifest,
environment variables, and original and repaired audits with `--reports`.
See [original](raw-changes.jsonl) and [repaired](repaired-changes.jsonl)
for the complete product comparisons, including every flagged change.

```bash
python bench/corpus/mesh_preview.py "$new" --jobs 4 > preview.jsonl
python bench/review/2027-01-02-preview/placed.py "$new" preview.jsonl > placed.jsonl
python bench/review/2027-01-02-preview/contacts.py "$new" > contacts.jsonl
python bench/corpus/mesh_preview.py "$new" --jobs 4 --reference "$base" \
  --only '^(?!gni-2025-(6|55|132|204)$)' > unchanged.jsonl
python bench/corpus/mesh_preview.py "$new" --runs 5 --reference "$base" \
  --only '^(gni-2025-(16|57|94|126|152|167)|gni-2026-(5_structure|2_arc)|web-issue-102-m3d-con-cd)$' > timing.jsonl
```

Run the base CLI separately on the four recovered models for the original
byte counts. The strict reference comparison on those files would reject
the intended geometry changes. The contact check uses NumPy and Shapely 2.

| SHA-256 | Digest |
| --- | --- |
| Manifest | `5979b991f626f37dc9a7eee89e35c18697b4c6ec4e42c3181d5d17a39ee08806` |
| Base CLI | `c25af435361c813307f6112a19708b6d8a388331bfd73bf3368b1d0c4d47cc06` |
| New CLI | `56b6b22fe1d758fca77f0c82987df5475b3d483b7c70cafe2ee4386dc6567c35` |
