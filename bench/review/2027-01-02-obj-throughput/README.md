# OBJ export throughput

The [previous export comparison](../2027-01-02-export-throughput) found a 3.5% OBJ slowdown across ten real IFC files relative to #452. [Six fresh runs before editing](before.jsonl) showed a smaller 1.5% gap. IFCBridge Model01 and HouseZ were consistently slower. Viadotto Acerno, the largest output, varied from one run to the next.

## Changes

- A product can contain many separate faceted solids. The text geometry walk now recycles temporary storage immediately after each solid is built. The mesh and its cached master keep their own allocations. At most 512 KiB of scratch is retained for the next solid in that product. Larger solids can temporarily require more.
- OBJ uses temporary stack storage for native placements up to 1,024 vertices. The formatter copies numeric data into owned jobs before the scratch can be reused. Large placements still use the heap. Normal indices stay in source order.
- Batch submission handles contiguous vertex runs. Filling the header buffer starts another batch. A single oversized header still flushes before a direct write. The worker estimate accounts for a heavy last window after a sparse prefix. Native OBJ uses at most six formatting workers, separate from geometry preparation. A single-threaded build keeps the serial path.
- Best-effort OBJ and DXF scale preparation by one worker per 40 products, with the automatic target clamped to four through eight workers and limited by the available CPUs and products. Full preflight still uses one per 64. Explicit thread settings still take precedence.
- For staged OBJ files, the CLI splits its existing 512 KiB buffer in half. It can write one block while producing the next and waits for completion before publishing. Output failures propagate through flush. Direct streams and explicitly serial exports retain the synchronous writer.
- Windows now uses the same 4 MiB geometry worker stack as prepared geometry. The Zig default commits 16 MiB per worker on Windows. Other platforms keep their existing stack size.

## Method

Windows x64, AMD Ryzen AI Max+ 395, 32 logical CPUs, Zig 0.17.1 fast mode. Each trial launches a fresh CLI process, parses the input, converts it, writes OBJ, MTL and the geometry report, and exits. SHA-256 verification runs outside the timer. The [raw results](results.jsonl) list #452, #454 and this change in that order. The #452 binary predates three test additions. The #454 binary has the same production source as main at `356f540`. Worker counts are automatic.

Each input runs in all six orders twice, for 12 samples per build. Each format total sums the per-file medians. MB means 1,000,000 bytes. Peaks are whole-process working sets. The grid is synthetic and excluded from the real-file totals. The harness also runs DXF on the grid. The PC was shared, so small differences can be noise and wall time on other systems may differ.

## Results

The ten real models took 1,204.0 ms on #452, 1,220.4 ms on #454 and 1,113.6 ms on the proposed build. That is 7.5% less elapsed time than #452 and 8.8% less than #454. All ten medians improved over #454. GNI 115 and Office A still took 0.7 and 0.4 ms longer than #452. Excluding Viadotto Acerno, the total still fell by 6.3% against #452 and 8.6% against #454.

This trades some CPU time for shorter waits. The sum of median process CPU times was 4,218.8, 3,671.9 and 3,750.0 ms, respectively. That is 2.1% more than #454 and 11.1% less than #452. The grid took 22.7% less elapsed time for OBJ than #454. Grid DXF took 161.4 ms versus 162.0 ms on #454.

The table pairs elapsed time with median peak working set. IFCBridge used 52.9% less resident memory than #454. Five smaller working sets grew by up to 1.1 MB. The comparisons use unrounded measurements.

| OBJ | #452 ms | #454 ms | Proposed ms | #452 MB | #454 MB | Proposed MB |
|---|---:|---:|---:|---:|---:|---:|
| GNI 115 | 29.8 | 32.0 | 30.5 | 32.8 | 30.0 | 30.3 |
| GNI 18 | 23.9 | 23.4 | 22.1 | 25.3 | 21.6 | 21.8 |
| GNI 5 | 104.9 | 104.2 | 100.2 | 119.0 | 109.4 | 109.7 |
| IFCBridge | 96.4 | 109.0 | 80.3 | 243.3 | 170.8 | 80.4 |
| HouseZ | 61.3 | 72.9 | 58.8 | 88.7 | 61.9 | 56.3 |
| Issue 126 | 35.6 | 35.7 | 33.8 | 41.3 | 31.5 | 32.6 |
| Office A | 32.5 | 34.0 | 32.9 | 40.6 | 34.9 | 35.1 |
| Office Integrated Design | 217.3 | 211.9 | 197.8 | 206.5 | 173.9 | 164.1 |
| Schependomlaan | 184.4 | 183.3 | 180.6 | 249.1 | 237.2 | 234.7 |
| Viadotto Acerno | 417.9 | 414.0 | 376.7 | 331.2 | 237.6 | 235.4 |
| Grid | 173.7 | 147.8 | 114.2 | 140.0 | 39.8 | 38.8 |

### Committed memory on Windows

The [first twelve-run comparison](default-stacks.jsonl) showed that adding workers increased peak commit on some inputs despite similar working sets. For Issue 126 the median reached 190.6 MB. We then changed only the Windows geometry worker stack size and repeated the comparison. The final peak commit was below #454 on all ten models. The middle column comes from the earlier run, so use it to assess the stack budget separately from the timing comparison.

| Peak commit (MB) | #454 | Before stack change | Proposed |
|---|---:|---:|---:|
| IFCBridge | 274.8 | 168.7 | 123.1 |
| HouseZ | 139.7 | 163.2 | 88.0 |
| Issue 126 | 122.5 | 190.6 | 89.9 |
| Schependomlaan | 485.9 | 493.7 | 393.1 |
| Viadotto Acerno | 462.1 | 474.3 | 372.8 |

### File writes

Before changing Windows worker stack sizes, we compared the new writer with a build that kept the synchronous CLI writer from #454. Both builds used the same serializer and geometry changes. The [eight alternating runs](file-writes.jsonl) list synchronous first and overlapped second. The sum of ten medians fell from 1,229.0 to 1,169.4 ms (4.85%). Viadotto Acerno accounted for 33.7 ms of the 59.5 ms saved. The corresponding CPU totals were 3,812.5 and 3,765.6 ms. These are separate runs and should only be compared within this experiment.

### Linux

For a second check, both x86_64-linux-musl CLIs used `-Doptimize=small` under Ubuntu on WSL. The [six alternating runs](linux.jsonl) list #454 and this change. Binaries and each input were copied into a Linux temporary directory before calling the same comparison function with `model.ifc` as the input. The ten medians totaled 2,957.3 and 2,832.1 ms (4.2% lower). IFCBridge fell from 304.0 to 230.4 ms and HouseZ from 170.0 to 141.5 ms. Schependomlaan was within 0.1 ms and Viadotto Acerno rose from 925.7 to 933.7 ms. All artifacts matched within each pair.

The host was also building and testing during the Linux check. Treat these as a separate portability check. The build mode, filesystem and host load differ from the Windows run. Small Linux peak RSS readings include the launching process's high-water mark at fork.

## Verification

On Windows the final build passed 1,458 tests including CLI and native ABI tests. Across 55 files and six formats, all 329 successful conversions had byte-identical artifacts, including sidecars and requested geometry reports, compared with #454. The KIT Simple Road IFC4X3_RC2 GLB export returned the same unsupported error. All 21 mode checks agreed at one and eight workers, including nine expected refusals that preserved the existing output.

WASI passed 851 tests with 15 skipped. The WebAssembly package passed 426 tests with four skipped. WebAssembly ran before the last native-only changes to worker counts and Windows stack size.

[The deep geometry check](deep.py) compares a serial #454 reference against eight workers on the candidate. It places eight products, each based on 200 nested Boolean differences. Both default and strict OBJ, DXF and STEP must match the reference byte for byte with all eight products complete.

The test suite exercises bulk vertex copies across several buffers, a long header that does not fit the current batch, a dense last product after a sparse prefix, and two faceted solids of different heights exported both directly and through a shared representation. The file writer tests cover split writes, repeated flushes, failure on a pending block, rebase with a preserved tail, and shutdown before flushing.

The nine fixture artifacts matched on Windows x64, Linux x64 musl under WSL and WebAssembly under Node. For IFCBridge, HouseZ, Office A and Schependomlaan, Linux OBJ, MTL and diagnostic report hashes matched the Windows #454 reference when both CLIs used the same input name. OBJ embeds the source path. macOS arm64 was cross-compiled only.

### WebAssembly

The [Node peak samples](node-peaks.json) use the same JavaScript package with the #454 and proposed WebAssembly binaries, respectively, both stripped of DWARF using the package build script. Six fresh Node processes per model and build in alternating order measured max RSS after export, before hashing. This includes the runtime, model and output blobs. All OBJ and MTL hashes matched.

| Median peak MiB | #454 | Proposed |
|---|---:|---:|
| IFCBridge Model01 | 267.8 | 182.2 |
| HouseZ | 135.7 | 131.9 |

Both WebAssembly versions reject IFCBridge's IFC4X2 schema for DXF and STEP. OBJ succeeds. HouseZ's best-effort conversion still reports six products with missing body geometry.

## Reproduce

Build each CLI with `zig build -Doptimize=fast` in its own checkout. Use `before`, `main` and `candidate` for the paths to #452 (`f0ae1e1`), #454 (`356f540`) and this build. Set `IFC_CORPORA` and `IFC_GNI` as in [the corpus harness](../../corpus). Leave `SLOPIFC_OBJ_THREADS` unset for the comparisons.

```sh
a=bench/review/2027-01-02-exports
r=bench/review/2027-01-02-export-throughput
python "$r/compare.py" "$before" "$main" "$candidate" --formats obj --runs 12 > results.jsonl
python bench/review/2027-01-02-obj-throughput/deep.py "$main" "$candidate"
python "$r/modes.py" "$main" "$candidate"
python "$a/audit.py" "$main" --skip-grid --only '^(web-|scene-)' > reference.jsonl
python "$a/audit.py" "$candidate" --skip-grid --only '^(web-|scene-)' --compare reference.jsonl
python "$a/cross_platform.py" "$candidate" > native.json
# After building packages/wasm
node "$a/cross_platform.mjs" native.json
python "$a/node_export.py" "$candidate"
node "$a/node_export.mjs" "$model" obj
```
