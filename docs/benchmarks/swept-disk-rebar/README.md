# Swept-disk reinforcement coverage and cost

Windows x64, Zig 0.17.1 ReleaseFast, baseline `71e995a` (fetched origin/main),
2026-11-08. The final change is rebased onto A1 `765256c`; the combined-head
suite and all eight corpus files were rerun, preserving the counts and six
control hashes below. Native flags `0x1e8`: building, opening subtraction, origin rebasing,
bounds and normals. Python uses best-effort diagnostics with 20,000 detail slots;
all reports fit without truncation. Counts below are final published geometry,
not meshes merely produced during the walk. Triangles count unique uploads.

## Corpus

| Model | Instances before / after | Products before / after | Meshes before / after | Triangles before / after |
| --- | ---: | ---: | ---: | ---: |
| model_5_structure | 469 / 10,675 | 469 / 843 | 469 / 10,675 | 29,744 / 3,837,624 |
| model_1_structure | 249 / 249 | 249 / 249 | 236 / 236 | 4,382 / 4,382 |
| model_3_structure | 175 / 175 | 175 / 175 | 175 / 175 | 7,344 / 7,344 |
| model_7_structure | 1,230 / 1,230 | 537 / 537 | 1,205 / 1,205 | 21,966 / 21,966 |
| model_8_structure | 225 / 225 | 188 / 188 | 225 / 225 | 31,514 / 31,514 |
| model_3_arc | 4,318 / 4,318 | 1,402 / 1,402 | 1,401 / 1,401 | 74,447 / 74,447 |
| model_2_arc | 15,099 / 15,099 | 481 / 481 | 13,787 / 13,787 | 676,894 / 676,894 |
| model_126 | 10,937 / 10,993 | 962 / 1,018 | 3,108 / 3,164 | 965,369 / 1,031,705 |

In model_5_structure, swept disks go from **0 emitted / 10,206 omitted** to
**10,206 emitted / 0 omitted**. This includes 9,922 straight and 284 arc-bearing
rails, across 144 IfcReinforcingBar and 230 IfcReinforcingMesh products. Every
swept disk remains partial with `invalid_composite_closure` (10,206 occurrences
aggregated into 374 product records); strict preparation still rejects the file.
Other failed geometry in the file remains failed. A partial closure declaration
alone never caused whole-product exclusion: the previous final precision proof
failed after early world-coordinate float casts.

In model_126, swept disks go from **16 emitted / 56 omitted** to **72 emitted /
0 omitted**. Baseline reasons for the omitted occurrences are 48 final
`precision_loss` and eight `unsupported_curve` (long indexed line paths with
explicit parameter trimming). There are no swept-disk diagnostics after the
change. The source contains indexed lines, not indexed arcs.

All six 2026 controls preserve byte-identical hashes of position/normal chunks,
indices, source item IDs, instance geometry/entity IDs and matrices. Their
products and mesh counts are unchanged. The four suggested structure controls
contain neither swept disks nor reinforcing entities. Only the eight files
in this table were inspected; most of the 224 samples are unmaterialized LFS pointers,
so this report does not establish how many other samples contain reinforcement.

## Preparation and memory

The standalone `prepare.zig` measures native preparation only (parsing and
cleanup excluded), three alternating process pairs, each with one warmup and
nine measured runs (27 per version). On model_5_structure:

| Metric | Before | After |
| --- | ---: | ---: |
| Median native preparation | 223.04 ms | 383.57 ms |
| Range | 194.44–284.72 ms | 321.00–533.42 ms |
| Scratch high-water | 4,521,844 B | 6,515,664 B |
| Retained mesh cache | 0 B | 0 B |
| Used render payload | 811,182 B | 94,224,857 B |
| Reserved render capacity | 20,971,200 B | 100,661,760 B |

The additional 160.53 ms (72%) emits 10,206 previously absent rails and 3,807,880
additional triangles: about 15.7 microseconds per recovered rail. Output storage
accounts for most added memory; scratch rises by 1.90 MiB. This is increased work
for increased coverage, not a same-output performance regression claim. Concurrent builds on the host affect
absolute times: an earlier nine-run observation was 139.47 / 238.23 ms (71%
additional time), with identical output and memory counts.

The following independent-process observations include Python snapshot copying.
Each process parses one file, warms once and measures three preparations. Peak
working set includes parsing, Python/NumPy, diagnostics and the owned snapshot.
Host load varies; these short samples are not evidence of control speedups or
slowdowns. Native-only preparation above isolates the main workload.

| Model | Prepare + copy median ms before / after | Process peak MiB before / after |
| --- | ---: | ---: |
| model_5_structure | 155.23 / 298.58 | 137.67 / 254.90 |
| model_1_structure | 8.35 / 5.93 | 42.11 / 42.32 |
| model_3_structure | 6.38 / 5.91 | 41.29 / 41.23 |
| model_7_structure | 93.75 / 115.11 | 63.98 / 63.59 |
| model_8_structure | 16.18 / 19.92 | 52.17 / 52.16 |
| model_3_arc | 104.46 / 108.59 | 129.96 / 129.86 |
| model_2_arc | 274.74 / 332.16 | 646.82 / 647.00 |
| model_126 | 859.79 / 729.66 | 579.59 / 580.86 |

## Rhino / Grasshopper

Installed Rhino 8.36.26296.17001, Release, default metre output and 0.001 m
document tolerance. `--brep-benchmark-file model_5_structure.ifc`, single pass,
600 s cap (all work finishes, with no budget fallback):

- Native preparation + snapshot copy: 347.9 ms; mesh adaptation: 916.0 ms.
- Best-effort Breps: 23,711.6 ms; 10,671 exact, four exact+booleans, zero
  planar/mesh fallbacks. All **10,206 swept-disk instances become exact**.
- Finer witness acceptances: **0**; finer preparations: **0**.
- Cache: 10,675 entries, 39,936,374 bytes.

“Exact” describes the Rhino analytic construction verified against the native
mesh; it does not erase the model's partial closure diagnostics. The old file's
469-instance snapshot converted in the documented B2 run, but contained no swept
disks. No Rhino constructor/verifier relaxation was needed here. An earlier full pass
took 19.47 s with identical acceptance counts; host load varies.

Validation: 1,330 native/core/CLI Zig tests passed (three skipped), Python (249 passed, one skipped), WASM bindings
(414 passed, eight skipped), .NET (106,243 checks), installed Rhino (748 checks)
and Grasshopper host/examples (905 checks). Fixtures exercise both trimmed and
indexed arc senses, native composite trimming, hollow/closed rails, tight bends,
quality caps, gaps/crossings, rigid sharing, partial siblings and strict precision.

## Reproduction

Build Python with `zig build python -Doptimize=fast`, set
`PYTHONPATH=packages/python/src`, and run `corpus.py` with model stems or IFC paths.
Run each file in a separate process for meaningful per-file peak working set.
The memory probe uses Windows GetProcessMemoryInfo.

Compile the native timer against the desired checkout (quote `-M` arguments in
PowerShell):

```powershell
zig build-exe -Ofast --dep native `
  '-Mroot=docs/benchmarks/swept-disk-rebar/prepare.zig' `
  '-Mnative=src/slopifc/native_geometry.zig' -lc '-femit-bin=prepare.exe'
./prepare.exe samples/2026_BIMprojects/model_5_structure.ifc
```

Only source scripts and this summary are committed; raw logs are temporary.
