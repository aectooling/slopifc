# IFC engine performance review

The [geometry and performance follow-up](FOLLOWUP.md) compares the merged
changes in `1a9de55` with the next round of repairs and native export work.
The [expanded corpus](../../corpus/README.md) has 279 pinned files.

The [real-model follow-up](REAL-MODELS.md) compares the next round of parser,
JSON, OBJ and GLB changes on 23 IFC files. The generated controls below
describe the earlier pass.

These measurements compare main at `7a79b54` with `92f7dd0`. Both used Zig
0.17.1 in fast mode on the same Windows x64 Ryzen AI Max+ 395 machine with
32 logical CPUs. The generated inputs isolate specific costs. Background
builds and tests shared the machine, so small differences are inconclusive.
The results do not predict throughput for an arbitrary building.

[Measurements](measurements.json) include raw samples for the CLI and Python,
plus clash medians and output hashes. In the tables, smaller values are better.
The CLI and Python figures are medians of nine measured calls per version.

## CLI

[compare.py](compare.py) launches both executables on identical inputs with
`SLOPIFC_OBJ_THREADS=4`. It alternates the order after one warm-up per binary.
The timer includes process startup, loading, conversion and writing. SHA-256
checks run outside the timer on every output, including OBJ material sidecars
and parse stdout. The probe checks the palette size and normal count.

| Input | Main (ms) | Candidate (ms) |
| --- | ---: | ---: |
| OBJ with colliding names | 393.018 | 44.578 |
| GLB with colliding names | 75.030 | 52.935 |
| OBJ with distinct names | 64.254 | 44.959 |
| GLB with distinct names | 73.419 | 52.749 |
| OBJ with two products | 15.546 | 12.119 |
| OBJ with 4,096 normals | 23.557 | 21.047 |
| Parse 200,000 points | 53.987 | 54.740 |
| JSON with 200,000 points | 109.198 | 109.462 |

Each palette uses 4,000 colors applied to mapped columns. The collision
case gives all styles the same label. The exporter now remembers the next
suffix to try and indexes larger palettes by name and RGBA. It retains source
order and removes discarded slots on rollback. Small palettes still use a
linear scan. The normal cache starts at 128 slots and grows to its old
524,288-slot ceiling. The last resize can briefly retain both buffers.

The point fixture exercises row parsing and JSON output. A two-product file
and 4,096 distinct facet normals provide controls for startup and cache growth.

On three additional local IFC files, the largest change in median OBJ time
was under 2%. The large name-collision speedup is specific to that workload.
In a separate parity check, 60 local inputs went through parse, JSON, OBJ
and GLB with one, four and eight export workers. All 720 comparisons matched
the four-worker baseline for return codes, stderr, parse stdout and generated
file hashes. Each pass reproduced the same six nonzero baseline exits. The
external files are outside this checkout.

### Worker counts

A separate sweep uses distinct OBJ material names. All counts produced the
same bytes. The numbers below are median milliseconds including startup.

| Workers | 40 products, main | 40 products, candidate | 4,000 products, main | 4,000 products, candidate |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 12.179 | 9.187 | 74.131 | 54.491 |
| 2 | 13.978 | 10.629 | 56.167 | 41.512 |
| 4 | 13.961 | 11.192 | 56.705 | 39.384 |
| 8 | 14.919 | 11.745 | 56.401 | 35.292 |
| 16 | 15.250 | 11.824 | 54.283 | 34.994 |
| 32 | 16.484 | 12.473 | 53.317 | 34.696 |

One worker was fastest for 40 inexpensive products. On 4,000 products
the candidate gained little beyond eight workers on this host. The engine
keeps the existing worker override and stops launching more helpers once
the queue is empty. Deep geometry walks keep their dedicated worker stacks.

## Clash detection

[clash.zig](clash.zig) times only `clash.run` with a fresh result arena. Each
case has one warm-up and seven timed calls. The probe rejects partial results
or unexpected counts and prints a digest of the full serialized findings.
The two versions produced matching digests, including the selected witnesses.

| Input | Main (ms) | Candidate (ms) |
| --- | ---: | ---: |
| 2,000 touching cubes | 100.092 | 2.531 |
| Same grid with 10 overlaps | 121.104 | 24.995 |
| 1,000 rotated walls with 5 overlaps | 597.487 | 14.101 |
| 1,000 rotated walls with 980 clearance hits | 1481.334 | 530.527 |
| 2,000 disjoint cubes | 0.971 | 0.930 |
| Two oblique braces with a flush face | 0.204 | 0.184 |

The grid and wall cases give each product a distinct geometry ID with 108
triangles. The walls are rotated by about 37 degrees. A 100 mm clearance
threshold excludes the 300 mm gaps but includes the 50 mm gaps. The witness
control uses two touching oblique braces with rotation baked into the mesh.
It catches changes to which point wins when several are equally close.

The filter uses world and local bounding slabs to rule out impossible pairs
before building triangle indexes. Open sheets inside solids still need depth
checks. Uncertain projections fall through. For every surviving pair the
existing narrow phase still chooses witnesses. The work counter can decrease,
so bounded runs may complete more of the search.

## Python tables and edits

[tables.py](tables.py) opens each model before timing and checks the values
after each call. Table rows include the creation of the Python lists that
the caller receives. A separate call measures peak Python allocations with
`tracemalloc`. The peak excludes the native allocator, model and initial ID
selection. The edit case measures 20 name changes interleaved with lookups
of another wall in a 10,000-wall model after warming the GlobalId index.

| Input | Main (ms) | Candidate (ms) | Main peak (MB) | Candidate peak (MB) |
| --- | ---: | ---: | ---: | ---: |
| 20 edits and lookups | 27.575 | 0.874 | — | — |
| 100,000 names | 58.496 | 60.956 | 12.013 | 6.005 |
| 100,000 heights | 46.661 | 43.947 | 15.614 | 8.406 |
| 100,000 names, heights and widths | 132.846 | 111.924 | 41.613 | 14.005 |
| Reference × 1 | 0.996 | 0.693 | 0.073 | 0.041 |
| Reference × 2 | 2.129 | 1.208 | 0.131 | 0.061 |
| Reference × 4 | 3.800 | 1.241 | 0.246 | 0.093 |
| Reference × 8 | 6.579 | 1.890 | 0.478 | 0.158 |

The reference control requests the same last column repeatedly after a list
of 5,001 references in each of 400 rows. This intentionally stresses repeated
prefix scans. Single-column queries keep their original native lookup. Edited
rows and attributes beyond the first 32 keep using individual reads. Native
value buffers remain borrowed only during decoding. The returned Python
objects survive closing the model.

Uncapped edit sessions can retain a populated GlobalId index. Ambiguous
winners, capacity pressure and undo or redo fall back to rebuilding it.
Capped sessions keep their previous memory policy.

## Reproducing

Use two clean source trees, a Python 3.11 or later environment with the
binding dependencies, and Zig 0.17.1. These commands assume the candidate
is the current directory and the main checkout is at `../baseline`. In both
trees build the CLI and Python library with the same options. The target
below is the Windows x64 Python package target.

```sh
zig build -Doptimize=fast
zig build python -Doptimize=fast -Dtarget=x86_64-windows-gnu
```

Run the scripts from the candidate. The CLI accepts additional IFC paths
through repeated `--extra` arguments. Each table run uses a separate process
so it loads the corresponding native library.

```sh
python -I bench/review/2027-01-01/compare.py ../baseline/zig-out/bin/slopifc.exe zig-out/bin/slopifc.exe --repeat 9
python -I bench/review/2027-01-01/compare.py ../baseline/zig-out/bin/slopifc.exe zig-out/bin/slopifc.exe --worker-sweep
python -I bench/review/2027-01-01/tables.py ../baseline
python -I bench/review/2027-01-01/tables.py .
zig build-exe -Ofast -lc --dep slopifc '-Mroot=bench/review/2027-01-01/clash.zig' -Ofast '-Mslopifc=../baseline/src/slopifc/root.zig' '-femit-bin=zig-out/bin/clash-before.exe'
zig build-exe -Ofast -lc --dep slopifc '-Mroot=bench/review/2027-01-01/clash.zig' -Ofast '-Mslopifc=src/slopifc/root.zig' '-femit-bin=zig-out/bin/clash-after.exe'
./zig-out/bin/clash-before.exe
./zig-out/bin/clash-after.exe
```
