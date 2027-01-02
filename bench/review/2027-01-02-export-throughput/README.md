# Text export throughput

This comparison covers the native text exporters. It follows the [export memory audit](../2027-01-02-exports). The reference builds are #452 (`f0ae1e1`) and #453 (`6f562ad`). The #452 build predates three test additions. The Windows CLI used for #453 predates its final change to the OBJ record count in compact projections. The native CLI loads full records. All three builds produced the same bytes on the measured workloads.

## What changed

- OBJ and DXF can write a batch while another is being prepared. Native workers keep the same live revision and mapped mesh cache across batches. Once the final batch completes, the exporter frees the shared mesh caches before formatting the remaining output.
- Automatic geometry worker counts scale with the size of the selection. A small selection of very expensive products can still benefit from explicitly choosing the worker count. `SLOPIFC_OBJ_THREADS=1` disables concurrent geometry preparation and text formatting.
- OBJ checks for enough work to start formatting workers after each batch. Polyface DXF and tessellated STEP can format groups into fixed buffers. The calling thread assigns STEP IDs, drains buffers in source order and writes oversized groups directly. On error the exporter stops issuing new geometry work and joins the workers before releasing borrowed data.
- Native best-effort OBJ and DXF target two batches of 256 products or 6 MiB of completed mesh arrays each. WebAssembly retains its serial 16-product, 2 MiB policy. These are soft targets. Already claimed products, temporary memory, file indexes, caches, formatter buffers and large individual products can push peaks higher. Strict OBJ/DXF and STEP still retain the complete preflight geometry.

## Measurements

Windows x64, Ryzen AI Max+ 395, Zig 0.17.1, fast mode, default thread settings. Each cell uses the median of six fresh processes per model, format and build. The three builds run in all six orders for each input. Wall time includes startup, parse, conversion, writing the requested files and process exit. Output verification runs outside the timer. Peak working set includes the whole process. MB denotes 1,000,000 bytes.

The five inputs from the earlier audit are GNI 115, 18 and 5, Office A and Schependomlaan. The expanded set adds IFCBridge Model01, HouseZ, Issue 126, Office Integrated Design Archi and Viadotto Acerno. Times below sum the individual model medians. The generated 512-product grid is separate and has 4,194,304 triangles.

| Wall time (ms) | #452 | #453 | Proposed | vs #453 |
|---|---:|---:|---:|---:|
| Original five · OBJ | 446.8 | 496.6 | 439.2 | -11.6% |
| Original five · DXF | 482.2 | 563.2 | 447.1 | -20.6% |
| Original five · STEP | 488.6 | 513.0 | 451.8 | -11.9% |
| All ten · OBJ | 1621.7 | 1954.2 | 1678.9 | -14.1% |
| All ten · DXF | 1924.7 | 2465.7 | 1548.8 | -37.2% |
| All ten · STEP | 2406.8 | 2908.3 | 1975.0 | -32.1% |
| Grid · OBJ | 232.7 | 267.3 | 201.2 | -24.7% |
| Grid · DXF | 419.9 | 480.7 | 257.3 | -46.5% |

| Peak working set (MB) | #452 | #453 | Proposed | vs #453 |
|---|---:|---:|---:|---:|
| Grid · OBJ | 136.5 | 37.3 | 39.5 | +5.9% |
| Grid · DXF | 138.8 | 32.0 | 40.4 | +26.3% |
| IFCBridge · OBJ | 243.2 | 252.5 | 171.8 | -32.0% |
| IFCBridge · DXF | 253.3 | 255.8 | 171.5 | -32.9% |
| IFCBridge · STEP | 239.8 | 244.8 | 171.4 | -30.0% |
| HouseZ · OBJ | 89.1 | 89.1 | 61.5 | -30.9% |
| HouseZ · DXF | 89.8 | 91.8 | 60.4 | -34.2% |
| HouseZ · STEP | 86.9 | 88.3 | 62.5 | -29.2% |

| CPU time (ms) | #452 | #453 | Proposed | vs #453 |
|---|---:|---:|---:|---:|
| All ten · OBJ | 4914.1 | 4687.5 | 4492.2 | -4.2% |
| All ten · DXF | 4554.7 | 4687.5 | 4125.0 | -12.0% |
| All ten · STEP | 5046.9 | 5929.7 | 5296.9 | -10.7% |

## Where the time went

Across the ten files and three formats, the sum fell from 7.33 s in #453 to 5.20 s, 29% lower. Total CPU time fell 9%. The earlier #452 sum was 5.95 s. The proposed build beat #453 on 20 of the 30 model and format pairs. On the original five files all three format totals were also below #452.

Viadotto Acerno accounts for much of the aggregate improvement. Excluding it, the sum fell from 3.46 s to 3.02 s against #453. On the ten-file set OBJ remains 3.5% slower than #452. The largest OBJ differences against #452 include Viadotto (+37 ms), HouseZ (+20 ms) and IFCBridge (+15 ms). The host was shared. For example, the proposed Viadotto DXF times ranged from 500 to 1,108 ms. Small differences are inconclusive.

Parallel formatting and overlapping batches trade some of the #453 memory savings for time. The grid used an extra 2.2 MB for OBJ and 8.4 MB for DXF, remaining below 41 MB in both cases. Viadotto rose from 227 to 234 MB for OBJ and from 203 to 216 MB for DXF. Peak working sets for the two files that regressed most in the previous audit, IFCBridge and HouseZ, fell by 29–34% against #453.

On IFCBridge the smaller worker count cost about 13–17 ms per format against #453. A [separate six-round comparison](workers.jsonl) on the proposed build tested four, six and eight workers. The host was busier during this comparison. Compare within the same run. IFCBridge OBJ used 172, 197 and 249 MB respectively, and HouseZ OBJ used 56, 76 and 86 MB. Higher counts gave mixed wall-time results, so the default favours lower peaks on small selections. For speed-sensitive cases, test the worker override with the actual model.

## Correctness and coverage

- Across 55 public models and six formats, all 329 successful conversions matched #453 by SHA-256, including OBJ material files and requested geometry reports. Both versions reject GLB for the KIT IFC4X3_RC2 road model with exit 5. A matching best-effort export can include skipped products. The performance run additionally checks the three GNI models in all three text geometry formats.
- On Office A, Schependomlaan and GNI 5, a one-worker #453 export matched both one and eight workers on the candidate in 21 model and option combinations. These include 12 successes and nine expected refusals. Strict OBJ and DXF returned exit 3 and forced B-Rep returned exit 4, preserving the output destination. The other cases exercised material sidecars, product layers, millimetre scaling, 3DFACE and forced tessellation.
- Windows x64, Linux x64 musl under WSL and WebAssembly under Node produced identical hashes for nine fixture artifacts. Two real models matched between the Windows CLI and Node on all six formats. An independent ezdxf 1.4.5 reader checked all 54 DXF option combinations. The macOS arm64 build was cross-compiled only. The Windows timings do not predict performance on those targets.
- The native tests cover ordered worker spill, destination failure, early shutdown, unpublished geometry and diagnostic counts. A separate live revision test checks 257 added mapped columns after an edit to shared geometry against a saved and reopened copy.

## Reproduce

Build each revision with `zig build -Doptimize=fast`. Configure `IFC_GNI` and `IFC_CORPORA` as in [the corpus harness](../../corpus). Pass the three CLI paths in chronological order. [The raw data](results.jsonl) keeps the metrics in that order, including each wall-time sample. The separate worker comparison stores the same metrics in four, six, eight worker order. Memory values are in bytes and times in milliseconds.

```sh
r=bench/review/2027-01-02-export-throughput
a=bench/review/2027-01-02-exports
python "$r/compare.py" "$before" "$main" "$candidate" --runs 6 > results.jsonl
python "$r/compare.py" "$candidate" "$candidate" "$candidate" --runs 6 --threads 4 6 8 --skip-grid --only '^(web-ifcbridge-model01|web-issue-034-housez) "$main" "$candidate"
python "$a/audit.py" "$main" --skip-grid --only '^(web-|scene-)' > reference.jsonl
python "$a/audit.py" "$candidate" --skip-grid --only '^(web-|scene-)' --compare reference.jsonl
python "$a/cad.py" "$candidate"
python "$a/cross_platform.py" "$candidate" > windows.json
# After building packages/wasm
node "$a/cross_platform.mjs" windows.json
python "$a/node_export.py" "$candidate"
```
 > workers.jsonl
python "$r/modes.py" "$main" "$candidate"
python "$a/audit.py" "$main" --skip-grid --only '^(web-|scene-)' > reference.jsonl
python "$a/audit.py" "$candidate" --skip-grid --only '^(web-|scene-)' --compare reference.jsonl
python "$a/cad.py" "$candidate"
python "$a/cross_platform.py" "$candidate" > windows.json
# After building packages/wasm
node "$a/cross_platform.mjs" windows.json
python "$a/node_export.py" "$candidate"
```
