# slopifc, IfcOpenShell and web-ifc on the same files

Measured on 2027-01-01 on a **busy** Windows x64 machine (AMD Ryzen AI Max+ 395, 32 logical
CPUs). Median CPU load just before the samples was 18–51% per model, with peaks near 100%.
Small differences are inconclusive. See the [final native comparison](#final-native-comparison) for the paired retest.

| Engine | Version | Called through |
| --- | --- | --- |
| slopifc `base` | merged baseline `1a9de55`, Zig 0.17.1 `-Doptimize=fast` | C ABI from Python 3.13.7 (ctypes), and the CLI |
| slopifc `bench1` | intermediate build before the final scratch allocation changes | the same |
| IfcOpenShell | 0.9.0.post1 wheel | Python 3.13.7 |
| web-ifc | 0.0.81, the single-threaded WebAssembly build | Node 22.22.3 |

Binary hashes are in the header rows of [engines.jsonl](engines.jsonl).

## Files

The 23 files pinned in [slivers.jsonl](slivers.jsonl), ordered by size, every third one
ending with the largest: 8 files, 2.5 to 187 MB. The rule was set before any timing.
Inputs are checked against their SHA-256 and are not included here.

## What is timed

| Job | From | To |
| --- | --- | --- |
| open | bytes in memory (a path for IfcOpenShell, so it also reads the cached file) | a model that can be queried |
| products | the same | type, GlobalId and Name of every IfcProduct as host strings, opening included |
| geometry | the same | triangles and normals of every product, readable by the host, opening included |
| glb | process start | a GLB on disk, process exit included |

- `open` is the weakest comparison: engines postpone different amounts of work.
  IfcOpenShell is shown with its default and its lazy mode. `products` is fairer.
- Curves: 0.5 mm chord error and 0.35 rad for slopifc and IfcOpenShell. web-ifc only takes
  a segment count, so it gets 18 per circle, which is the same angle.
- Openings are cut. Openings and spaces are not drawn.
- Every sample is a new process in a shuffled order. open, products and geometry first run
  the same job on a small file, untimed. glb has no warm-up and includes start-up, which
  costs IfcOpenShell its Python start and imports (`median_inner_ms` leaves those out).
  web-ifc has no GLB writer. The slopifc CLI also writes a geometry report here.
- T is the number of threads asked for. web-ifc still uses more than one core, because
  Node compiles and collects garbage on other threads (see `median_cpu_ms`).
- slopifc returns float32 meshes with shared instances. IfcOpenShell returns float64
  and builds exact solids first. Timing includes these differences in representation.

Five samples on the first two files, three on the others, two for open and products on
model_1_arc and for anything over 15 s. Cells are the median in ms and the range.
"over 20 s" is a lower bound from the time limit. "–" was not run: IfcOpenShell geometry
on the last two files (in the untimed check below, model_1_arc had not finished after 300 s
with 8 threads), and `bench1` on the first two. `base` and `bench1` were interleaved.

### open

| Model | MB | base | ifcopenshell | ifcopenshell-lazy | web-ifc | bench1 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| ISSUE_005_haus.ifc | 2.5 | 3.8 (3.7–4.1) | 119 (111–154) | 37.6 (23.8–40.9) | 31.2 (19.2–38.3) | – |
| Office_A_20110811.ifc | 4.1 | 4.6 (3.9–4.8) | 194 (190–204) | 57.5 (39.5–62.0) | 46.9 (37.7–50.7) | – |
| ISSUE_102_M3D-CON.ifc | 6.4 | 5.5 (5.4–6.5) | 287 (281–299) | 78.9 (60.7–88.2) | 43.3 (40.1–50.9) | 6.0 (5.7–8.0) |
| ISSUE_129_N1540_17_EXE_MOD_448200_02_09_11SMC_IGC_V17.ifc | 12.2 | 16.3 (10.1–19.0) | 474 (441–637) | 147 (145–213) | 58.2 (51.2–113) | 15.7 (11.0–16.2) |
| ifcbridge-model01.ifc | 15.2 | 20.9 (18.2–23.1) | failed | failed | 145 (142–151) | 21.9 (21.2–22.0) |
| Viadotto Acerno.ifc | 33.0 | 22.7 (19.9–22.8) | 977 (928–1,102) | 289 (283–290) | 214 (173–237) | 14.3 (14.0–21.8) |
| ISSUE_068_ARK_NUS_skolebygg.ifc | 57.3 | 53.8 (50.7–54.5) | 2,575 (2,554–2,621) | 848 (841–862) | 430 (420–441) | 63.0 (53.4–68.5) |
| model_1_arc.ifc | 187.0 | 148 (148–149) | 7,912 (7,741–8,083) | 2,869 (2,800–2,939) | 1,236 (1,229–1,244) | 160 (144–176) |
| Sum over the 5 files every column finished | | 247 | 12,226 | 4,233 | 1,982 | 259 |

### products

| Model | MB | base | ifcopenshell-lazy | web-ifc | bench1 |
| --- | ---: | ---: | ---: | ---: | ---: |
| ISSUE_005_haus.ifc | 2.5 | 5.1 (4.8–5.3) | 44.9 (30.3–51.9) | 32.5 (26.8–40.2) | – |
| Office_A_20110811.ifc | 4.1 | 9.7 (9.6–9.9) | 77.7 (75.2–83.7) | 60.0 (53.9–63.0) | – |
| ISSUE_102_M3D-CON.ifc | 6.4 | 6.1 (6.0–7.4) | 93.7 (67.0–108) | 62.7 (46.5–64.3) | 6.2 (5.9–7.4) |
| ISSUE_129_N1540_17_EXE_MOD_448200_02_09_11SMC_IGC_V17.ifc | 12.2 | 20.5 (13.7–24.5) | 205 (162–257) | 91.3 (82.8–108) | 14.8 (14.7–26.1) |
| ifcbridge-model01.ifc | 15.2 | failed | failed | 160 (156–172) | failed |
| Viadotto Acerno.ifc | 33.0 | 54.0 (53.1–55.1) | 393 (375–435) | 344 (292–345) | 57.3 (50.5–97.6) |
| ISSUE_068_ARK_NUS_skolebygg.ifc | 57.3 | 90.5 (67.7–90.8) | 1,176 (1,154–1,188) | 463 (449–476) | 84.5 (73.8–98.9) |
| model_1_arc.ifc | 187.0 | 274 (268–280) | 3,636 (3,619–3,653) | 1,709 (1,446–1,972) | 263 (249–276) |
| Sum over the 5 files every column finished | | 445 | 5,504 | 2,669 | 425 |

### geometry

| Model | MB | base, 1T | base, 8T | ifcopenshell, 1T | ifcopenshell, 8T | web-ifc, 1T | bench1, 1T | bench1, 8T |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| ISSUE_005_haus.ifc | 2.5 | 36.2 (32.9–44.1) | 23.8 (17.7–25.0) | 5,433 (5,129–6,057) | 1,550 (1,425–1,664) | 235 (197–260) | – | – |
| Office_A_20110811.ifc | 4.1 | 76.7 (73.9–85.9) | 44.7 (36.4–49.0) | 4,423 (4,096–4,824) | 1,560 (1,546–1,699) | 261 (242–278) | – | – |
| ISSUE_102_M3D-CON.ifc | 6.4 | 160 (135–172) | 53.9 (51.2–61.3) | over 20 s | 17,033 (16,020–18,047) | 240 (218–282) | 163 (152–177) | 63.6 (53.0–69.8) |
| ISSUE_129_N1540_17_EXE_MOD_448200_02_09_11SMC_IGC_V17.ifc | 12.2 | 236 (219–299) | 84.1 (81.6–114) | over 20 s | 4,190 (4,046–5,372) | 1,580 (1,516–1,989) | 230 (229–321) | 102 (81.3–133) |
| ifcbridge-model01.ifc | 15.2 | failed | failed | failed | failed | 467 (466–500) | failed | failed |
| Viadotto Acerno.ifc | 33.0 | 599 (565–676) | 438 (412–710) | over 20 s | over 20 s | 922 (893–926) | 443 (393–454) | 264 (253–303) |
| ISSUE_068_ARK_NUS_skolebygg.ifc | 57.3 | 818 (781–828) | 391 (346–459) | – | – | 3,200 (3,165–3,261) | 812 (808–849) | 347 (346–356) |
| model_1_arc.ifc | 187.0 | 1,415 (1,159–1,429) | 862 (649–870) | – | – | 5,631 (4,517–5,696) | 1,219 (1,145–1,386) | 813 (635–839) |

### glb

| Model | MB | base, 8T | ifcopenshell, 8T | bench1, 8T |
| --- | ---: | ---: | ---: | ---: |
| ISSUE_005_haus.ifc | 2.5 | 57.4 (45.6–74.5) | 2,218 (1,819–2,440) | – |
| Office_A_20110811.ifc | 4.1 | 82.8 (77.4–97.5) | 2,046 (1,692–2,066) | – |
| ISSUE_102_M3D-CON.ifc | 6.4 | 99.3 (96.0–103) | 17,802 (16,000–19,604) | 73.2 (66.7–86.8) |
| ISSUE_129_N1540_17_EXE_MOD_448200_02_09_11SMC_IGC_V17.ifc | 12.2 | 148 (144–175) | 5,409 (4,708–6,283) | 134 (127–185) |
| ifcbridge-model01.ifc | 15.2 | 223 (210–241) | failed | 220 (195–230) |
| Viadotto Acerno.ifc | 33.0 | 505 (487–621) | over 20 s | 540 (518–694) |
| ISSUE_068_ARK_NUS_skolebygg.ifc | 57.3 | 524 (509–542) | – | 488 (485–528) |
| model_1_arc.ifc | 187.0 | 1,309 (1,222–1,527) | – | 1,187 (1,018–1,275) |
| Sum over the 2 files every column finished | | 248 | 23,212 | 207 |

### Shapes

| Model | Products drawn | Pair | Both draw | Only one | Bounds agree | Bounds and area agree |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| ISSUE_005_haus.ifc | slopifc:base 83, ifcopenshell 83, web-ifc 83 | slopifc:base / ifcopenshell | 83 | 0 | 83 | 83 |
| ISSUE_005_haus.ifc | slopifc:base 83, ifcopenshell 83, web-ifc 83 | slopifc:base / web-ifc | 83 | 0 | 83 | 83 |
| ISSUE_005_haus.ifc | slopifc:base 83, ifcopenshell 83, web-ifc 83 | ifcopenshell / web-ifc | 83 | 0 | 83 | 83 |
| Office_A_20110811.ifc | slopifc:base 803, ifcopenshell 803, web-ifc 803 | slopifc:base / ifcopenshell | 803 | 0 | 803 | 803 |
| Office_A_20110811.ifc | slopifc:base 803, ifcopenshell 803, web-ifc 803 | slopifc:base / web-ifc | 803 | 0 | 803 | 793 |
| Office_A_20110811.ifc | slopifc:base 803, ifcopenshell 803, web-ifc 803 | ifcopenshell / web-ifc | 803 | 0 | 803 | 793 |
| ISSUE_102_M3D-CON.ifc | slopifc:base 138, ifcopenshell 138, web-ifc 138 | slopifc:base / ifcopenshell | 138 | 0 | 138 | 138 |
| ISSUE_102_M3D-CON.ifc | slopifc:base 138, ifcopenshell 138, web-ifc 138 | slopifc:base / web-ifc | 138 | 0 | 138 | 138 |
| ISSUE_102_M3D-CON.ifc | slopifc:base 138, ifcopenshell 138, web-ifc 138 | ifcopenshell / web-ifc | 138 | 0 | 138 | 138 |
| ISSUE_129_N1540_17_EXE_MOD_448200_02_09_11SMC_IGC_V17.ifc | slopifc:base 959, ifcopenshell 959, web-ifc 959 | slopifc:base / ifcopenshell | 959 | 0 | 959 | 955 |
| ISSUE_129_N1540_17_EXE_MOD_448200_02_09_11SMC_IGC_V17.ifc | slopifc:base 959, ifcopenshell 959, web-ifc 959 | slopifc:base / web-ifc | 959 | 0 | 959 | 955 |
| ISSUE_129_N1540_17_EXE_MOD_448200_02_09_11SMC_IGC_V17.ifc | slopifc:base 959, ifcopenshell 959, web-ifc 959 | ifcopenshell / web-ifc | 959 | 0 | 959 | 954 |
| ifcbridge-model01.ifc | slopifc:base failed, ifcopenshell failed, web-ifc 165 | – | – | – | – | – |
| Viadotto Acerno.ifc | slopifc:base 6546, ifcopenshell failed, web-ifc 6546 | slopifc:base / web-ifc | 6546 | 0 | 761 | 761 |
| ISSUE_068_ARK_NUS_skolebygg.ifc | slopifc:base 4459, ifcopenshell 4459, web-ifc 4459 | slopifc:base / ifcopenshell | 4459 | 0 | 4459 | 4459 |
| ISSUE_068_ARK_NUS_skolebygg.ifc | slopifc:base 4459, ifcopenshell 4459, web-ifc 4459 | slopifc:base / web-ifc | 4459 | 0 | 4459 | 4456 |
| ISSUE_068_ARK_NUS_skolebygg.ifc | slopifc:base 4459, ifcopenshell 4459, web-ifc 4459 | ifcopenshell / web-ifc | 4459 | 0 | 4459 | 4456 |
| model_1_arc.ifc | slopifc:base 33931, ifcopenshell failed, web-ifc 33931 | slopifc:base / web-ifc | 33931 | 0 | 33931 | 33877 |

[Per-file comparisons](engines-shapes.jsonl) use a bounds tolerance of 5 mm
or 2% of the product's extent per axis, whichever is larger. Area tolerance
is 3% with a floor of 0.000001 m². These checks cannot detect every error,
including flipped triangles.

- **Coverage.** On every file that two engines could build, they drew the same products.
- **Viadotto Acerno.** slopifc and web-ifc have the same areas but place 5,785 of 6,546
  products differently. The maximum coordinate difference per product had a median
  of 2.6 cm across all products and reached 83 cm. We asked IfcOpenShell for
  [200 products](viadotto-sample.csv) picked from those more than 10 cm apart.
  We sorted the string IDs, shuffled with Python's `random.Random(1)` and took
  the first 200. At 0.1 mm reporting precision, all were within 0.9 mm of
  slopifc and 10.5 to 81.9 cm from web-ifc. This model follows a road alignment
  with clothoids and linear placements.
  IfcOpenShell's own row says failed because the script missed its result line. That is
  fixed in the script. A [repeat with the final build](viadotto-shapes.jsonl)
  reproduced the web-ifc differences. The IfcOpenShell job timed out at 120 s.
- **ifcbridge-model01** declares IFC4X2. IfcOpenShell rejects it. slopifc opens it and its CLI
  writes 165 products to GLB, but its products query and native geometry call reject the schema.
  web-ifc completed all tested jobs for this file.

## base and bench1

`bench1` drew the same products as `base`, with bounds and areas that agree on all 46,919 products
of the seven comparable files, and GLB files of the same size on the three largest. Only Viadotto geometry
changed by more than the noise: 599 to 443 ms with one thread and 438 to 264 ms with eight.
Its GLB export did not get faster (505 and 540 ms, overlapping ranges).

## Final native comparison

We repeated the geometry job with the merged baseline and the final native
changes in `debafb0`. Three fresh processes per build, model and thread
count ran in shuffled order. The two DLLs drew the same 46,919 products on
seven files, with matching triangle counts per file and matching bounds and
area per product within the tolerances above. Both rejected the IFC4X2
bridge. See the [paired samples](native-geometry.jsonl) and
[shape check](native-shapes.jsonl).

| Sum of per-model medians | Baseline | Final | Change |
| --- | ---: | ---: | ---: |
| Geometry, 1 thread | 2,436.51 ms | 2,256.27 ms | −7.4% |
| Geometry, 8 threads | 1,307.26 ms | 1,146.31 ms | −12.3% |

Most of this comes from Viadotto Acerno, where the eight-thread median
fell from 338.20 to 182.91 ms. On the other six together the change was
under 1% with eight threads. The two smallest inputs include slowdowns of
about 1–2 ms. The comparison measures native geometry preparation. See
[the separate CLI runs](FOLLOWUP.md) for end-to-end export times.

## Run it again

[`engines.py`](engines.py) needs Windows and an [ifc-bench](https://github.com/aectooling/ifc-bench)
checkout (`ee7902d`) after `uv sync`, `bun install` in `adapters/node` and `bench fetch`. Set `IB` to
it, `WEB` and `GNI` as in [REAL-MODELS.md](REAL-MODELS.md), and `OLD` and `NEW` to `slopifc_native.dll,slopifc.exe`.

```sh
PY="$IB/.venv/Scripts/python.exe"
set -- --web "$WEB" --gni "$GNI" --bench "$IB"
"$PY" -I engines.py "$@" --build "base=$OLD" --build "new=$NEW" --others web-ifc --repeat 5 --patience 0.3 --out new.jsonl
"$PY" -I engines.py "$@" --build "base=$OLD" --build "new=$NEW" --others "" --check --out new-shapes.jsonl
"$PY" -I engines_table.py new.jsonl new-shapes.jsonl
"$PY" -I engines.py "$@" --build "base=$OLD" --build "new=$NEW" --others "" --jobs geometry --repeat 3 --patience 0 --out native.jsonl
```

Samples start below 25% CPU load or after `--patience` seconds, whichever comes first.
Leave `--others` out to include IfcOpenShell.
