# Real IFC model comparison

This follow-up compares the earlier PR at `68146a6` with `2b5958e`. Both binaries
were built in fast mode with Zig 0.17.1 on Windows x64 and ran on the same
AMD Ryzen AI Max+ 395 (16 cores, 32 logical CPUs). The CLI from main at
`7a79b54` was an additional untimed reference for output parity.

## End-to-end results

The corpus contains 23 files totaling 705.9 MB. Each time below is the sum of
the per-file medians for successful operations. Lower is better. A failed GLB
export on `ifcbridge-model01.ifc` is excluded from timing.

| Operation | Files | Before (ms) | After (ms) | Time saved |
| --- | ---: | ---: | ---: | ---: |
| Parse | 23 | 2,983.90 | 2,294.55 | 23.1% |
| JSON | 23 | 5,156.01 | 3,180.47 | 38.3% |
| OBJ | 23 | 8,089.73 | 5,597.63 | 30.8% |
| GLB | 22 | 6,934.91 | 5,567.35 | 19.7% |

The largest input was `model_1_arc.ifc` at 187.0 MB.

| Operation | Before (ms) | After (ms) | Time saved |
| --- | ---: | ---: | ---: |
| Parse | 664.99 | 476.31 | 28.4% |
| JSON | 1,140.20 | 677.35 | 40.6% |
| OBJ | 1,921.32 | 1,242.18 | 35.3% |
| GLB | 1,233.53 | 967.43 | 21.6% |

All 91 successful cases had lower medians in this run. This is a single-machine result.

[Raw measurements](real-models.jsonl) include six samples per timed executable
on successful cases, input SHA-256, output and console hashes, product counts, diagnostic counts
and exit codes. The timings include process startup, file I/O, parsing,
tessellation where needed, formatting and writing. File copies, checksums
and comparisons are outside the timer. Each executable gets a warm-up
before the six measured pairs, with first position alternating. The files
were on a local, warm filesystem. Other tests ran during part of the sweep.
Small differences on individual files can reflect startup or scheduling noise.

## Correctness

All 92 model and operation pairs matched the earlier PR and main on return
code, stdout, stderr and every output file, including material sidecars.
The timed geometry exports requested up to 100,000 records and rejected
truncated reports. All 9,972 OBJ and 5,641 GLB records were included in the
byte comparisons. On each file the updated JSON and OBJ outputs also matched
with a single worker.

The harness reran geometry exports without a report to check default CLI
behavior. 15 OBJ and 14 GLB operations returned status 3 for incomplete geometry.
All three executables also returned status 5 for GLB on the same bridge schema.
An exit code of zero with explicit best-effort reporting can include partial
products. Output parity does not establish that all geometry was supported.

The public WebAssembly binding was checked separately in Bun 1.3.3 against
the two WASM builds. All 21 exports matched on the seven models listed in
the reproduction command, including the largest input. The comparison
covers the output and sidecar names, sizes, SHA-256 hashes, conversion stats
and complete diagnostic objects. WASM uses a single thread. The packaged
module grew from 9,369,099 to 9,389,553 bytes.

## What changed

* Compact STEP tokens can be consumed and decoded in a single pass. Unusual
  forms still go through the general tokenizer. The record prescan estimates
  GlobalId capacity and skips references that do not start a record.
* JSON streams face and loop references from their original columns. Large
  fully parsed native files can format blocks of 2,048 rows in parallel.
  Live projections and unindexed material lookups remain serial.
* OBJ assigns vertices, normal indices and materials in the original order.
  Workers receive copies of numeric values and names, including data from
  temporary meshes. JSON and OBJ each have at most eight formatting workers.
  A worker gets one 512 KiB output buffer and a 2 MiB stack. OBJ also stores
  up to 8,192 lines and 16 KiB of names per worker. Oversized batches are
  replayed directly into the destination before any later batch is written.
* GLB crease shading reuses the parent array before joining faces. Grouping
  by the lower endpoint leaves smaller groups to sort. Sparse meshes and
  meshes below 24 corners still use a full sort. No additional shading
  scratch space is needed.

## Peak working set

A separate Windows run measured the largest input with psutil 7.2.2. Each
value is the median of three process peaks in MiB, sampled from the OS
high-water mark every 5 ms while the process was running. The final interval
can be missed. These are whole-process figures, including mapped files.
[Raw memory samples](working-set.jsonl) are in bytes.

| Operation | Before (MiB) | After (MiB) |
| --- | ---: | ---: |
| Parse | 645.7 | 645.8 |
| JSON | 653.4 | 657.4 |
| OBJ | 951.1 | 956.6 |
| GLB | 730.6 | 733.2 |

A smaller point-ID hash table was tested on faceted meshes and discarded.
Replaying the real point references was slower than the existing paged table
on all five inputs.

## Reproducing

Use the top-level IFC files over 1,000,000 bytes in
[web-ifc's public tests](https://github.com/ThatOpen/engine_web-ifc/tree/0512aca622faa8762675ba330f723c7c6221abea/tests/ifcfiles/public)
and the two architecture files `model_1_arc.ifc` and `model_2_arc.ifc` in
`2026_BIMprojects` from the [GNI BIM Dataset](https://doi.org/10.5281/zenodo.19722012)
([CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)). Download the full
files when the checkout contains only Git LFS pointers. The measurements
contain no model payloads.

Build each checkout with `zig build -Doptimize=fast`. Set `WEB` and `GNI` to
the two input directories. Run these commands from the updated checkout
with Python 3.11 or newer. The optional memory probe uses psutil on Windows.

```sh
B=bench/review/2027-01-01
OLD=../previous/zig-out/bin/slopifc.exe
NEW=zig-out/bin/slopifc.exe
python -I "$B/real_models.py" "$OLD" "$NEW" --web "$WEB" --gni "$GNI" \
  --main ../main/zig-out/bin/slopifc.exe --repeat 6 > results.jsonl
python "$B/working_set.py" "$OLD" "$NEW" "$GNI/model_1_arc.ifc"
```

`SLOPIFC_OBJ_THREADS=8` limits native OBJ preparation and OBJ/JSON formatting.
GLB independently selects up to eight geometry workers. Parsing is serial.
Use `--models` and `--formats` to repeat a subset. The scripts abort on
differences. Compare the recorded input hashes before comparing timings.

Build the previous WASM module with `zig build wasm`. In the updated checkout,
build the binding and run the WASM parity check.

```sh
(cd packages/wasm && bun install --frozen-lockfile && bun run build)
bun "$B/wasm_real.mjs" ../previous/zig-out/wasm/slopifc.wasm zig-out/wasm/slopifc.wasm \
  "$WEB/duplex.ifc" "$WEB/dental_clinic.ifc" "$WEB/schependomlaan.ifc" \
  "$WEB/Viadotto Acerno.ifc" "$WEB/ISSUE_098_R8_F1_MAB_AR_M3_XX_XXX_MO_7000.ifc" \
  "$GNI/model_2_arc.ifc" "$GNI/model_1_arc.ifc"
```

The SHA-256 values below identify this run's Windows executables. They can
change with build paths and toolchain configuration.

| Revision | Binary SHA-256 |
| --- | --- |
| Main `7a79b54` | `fabe499cdb16550c917123ddff1cbfd02153c0b5b0435708981680d1863a7af2` |
| Previous PR `68146a6` | `c62c42b712f667b0f3c4ebda5cbd8e2a683ba3e1499cbc3c703fd1f9e1f90aaa` |
| Updated PR `2b5958e` | `4388a0efad0439aa68b16163f5b4d685ddd2ecc96d0e6ac08da879e7b3d80bd4` |
