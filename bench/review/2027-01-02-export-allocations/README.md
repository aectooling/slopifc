# Text export allocation audit

Compared with `538ff1c` on the same branch. The [preceding OBJ measurements](../2027-01-02-obj-throughput) compare that commit with #454. Percentages from the two experiments have different baselines.

## What gets reused

- Each geometry worker keeps one temporary arena across batches and resets it after each product, retaining up to 1 MiB. The serial path does the same. An oversized product can use more while it is running.
- Local placements can borrow a validated mesh from the conversion's mapped geometry cache. Workers only read shared buffers. Triangle repair builds replacements before transferring ownership and copies only the surviving indices and face references. A cache with no remaining borrowers is released before formatting the last batch.
- Placement and validation workspaces hold up to 1,024 vertices in 24 KiB. Native workers use stack storage. Single-threaded WebAssembly allocates the workspace on demand. Large placements use separate temporary storage.
- STEP writes tessellated positions directly in vertex order after validation. Faceted STEP reuses temporary edge and loop storage within each solid, packs accepted faces, holes and points into three arrays, and frees each solid's boundaries once written. It retains up to 512 KiB of scratch between solids.
- Strict OBJ and DXF still validate the full selection before writing. STEP keeps enough information to retry the entire export in the tessellated representation. Worker scratch and cached meshes belong to one conversion. No file contents are cached across conversions.

## Allocation counts

[Before](before.jsonl) and [after](after.jsonl) are separate Windows x64 debug builds with Zig 0.17.1. Each conversion runs in a fresh CLI process with one worker. A [temporary allocator wrapper](allocation_probe.zig) counts successful raw allocations and frees through the geometry target allocator. It records successful growth separately. Requested bytes include positive resize and remap increments. Peak live bytes measure simultaneous requests through that allocator. This excludes allocator overhead, stacks and allocations via other paths, including the parser. The timing builds omit the probe.

| Format, ten IFC models each | Calls before | Calls after | Reduction | Requested MB before | Requested MB after |
|---|---:|---:|---:|---:|---:|
| OBJ | 305,279 | 230,714 | 24.4% | 1,185.1 | 963.1 |
| DXF | 343,551 | 229,918 | 33.1% | 1,132.3 | 839.5 |
| STEP | 660,010 | 238,530 | 63.9% | 1,388.3 | 944.5 |
| Total | 1,308,840 | 699,162 | 46.6% | 3,705.7 | 2,747.1 |

Allocation counts fell on 29 of the 30 exports and were unchanged for IFCBridge OBJ. Growth operations fell from 192,152 to 173,502. All 60 processes balanced allocations and frees with zero live bytes at the final probe. Output, MTL and diagnostic digests matched for each pair.

Peak live geometry bytes fell on 20 of the 30 exports. Viadotto Acerno STEP fell from 121.01 to 41.07 MB and IFCBridge STEP from 20.91 to 14.42 MB. The largest increase was issue 126 OBJ, from 4.50 to 5.55 MB. HouseZ STEP made 14,969 allocation calls instead of 230,097 while its peak rose from 13.12 to 13.29 MB. Retaining workspace can make a small job use more memory. MB here and below means 1,000,000 bytes.

## Windows process measurements

[Eight runs per build and export](windows.jsonl), Windows x64, Zig 0.17.1 fast mode, automatic workers. The two entries in each measurement are the prior and current build in that order. The harness alternated launch order and used a new process each time. Elapsed time includes startup, parsing, conversion and file writes. Hashing was outside the timer. Each total sums the ten per-model medians. Small differences on a shared machine can be noise.

| Format | Before ms | After ms | Elapsed change | CPU change | Lower peak working set |
|---|---:|---:|---:|---:|---:|
| OBJ | 1,123.94 | 1,095.58 | −2.5% | −3.3% | 6 of 10 |
| DXF | 1,131.70 | 1,092.94 | −3.4% | −9.9% | 6 of 10 |
| STEP | 1,320.98 | 1,222.53 | −7.5% | −4.7% | 9 of 10 |
| Total | 3,576.63 | 3,411.05 | −4.6% | −5.9% | 21 of 30 |

- 26 of 30 conversions were faster. IFCBridge OBJ and DXF took 2.52 and 0.88 ms longer. HouseZ OBJ and issue 126 OBJ took 0.64 and 0.08 ms longer. Excluding Viadotto Acerno, elapsed time still fell 4.2% overall.
- Viadotto Acerno STEP's median peak working set fell from 296.9 to 235.4 MB. Office Integrated STEP fell from 187.0 to 162.9 MB. The largest increase was Viadotto Acerno DXF, from 214.4 to 217.8 MB.
- Peak commit is a separate Windows measurement. It fell for 19 of 30 exports. It increased for Viadotto Acerno by 18.4 MB for OBJ, 19.8 MB for DXF and 4.0 MB for STEP. Lower serial geometry usage does not guarantee lower process peaks under parallel load.

## Other targets and repeated exports

- The [Linux comparison](linux.jsonl) ran x86_64 musl size-optimized binaries under WSL with two alternating rounds. All 30 pairs matched. Other builds and tests were active, so use these runs for compatibility checks. A second Windows pass using the same input name (`model.ifc`) matched all 30 Linux results and all ten Node exports, including OBJ sidecars. The input name appears in OBJ comments.
- The [Node measurements](node.jsonl) record four peak RSS readings per WebAssembly version, in KiB, from separate processes. Each pair alternated which version ran first. The same JavaScript package loaded either binary using [node_export.mjs](../2027-01-02-exports/node_export.mjs) with the path to the corresponding WebAssembly file. The process peak includes the Node runtime and the model and stops before hashing the output. Median Office Integrated STEP fell from 236.1 to 204.1 MiB. HouseZ OBJ rose from 141.7 to 145.4 MiB and DXF from 142.6 to 146.8 MiB. All ten pairs matched. IFCBridge used OBJ only because WebAssembly DXF and STEP reject its IFC4X2 schema in both versions.
- The [repeated export test](repeat.jsonl) kept one model open for five rounds of OBJ, DXF and STEP in sequence. The outputs matched across rounds and builds. Both builds reached stable WebAssembly linear memory by the second round on all three models. At 64 KiB per page, HouseZ went from 762 to 754 pages, Office Integrated from 2,143 to 1,594 pages and Schependomlaan from 1,872 to 1,774 pages. These readings exclude JavaScript-owned blobs and other host memory.
- The Windows six-format sweep on 55 inputs matched the previous build on all 329 successful conversions including sidecars and reports. The KIT road example still returns exit 5 for GLB. Matching output preserves existing best-effort omissions, including six HouseZ products with missing body geometry.
- All 21 mode and worker checks matched. The 200-level Boolean fixture retained all eight products in strict and default modes for all three formats. Windows, Linux and Node matched on nine fixture artifacts. Office A and Schependomlaan matched between Node and Windows across all six formats. macOS arm64 was cross-compiled only.

## Reproduce

Use separate checkouts at `538ff1c` and the candidate. Set `IFC_CORPORA` and `IFC_GNI` per the [corpus harness](../../corpus). Use Zig 0.17.1 on Windows x64. Build optimized binaries in each checkout using `zig build -Doptimize=fast`. Set `old` and `new` to those checkout roots. Leave `SLOPIFC_OBJ_THREADS` unset. The allocation script copies source to a temporary directory, instruments and builds it, then sets one worker for its own child processes.

```sh
r=bench/review/2027-01-02-export-allocations
a=bench/review/2027-01-02-exports
t=bench/review/2027-01-02-export-throughput
python "$r/allocations.py" --checkout "$old" > before.jsonl
python "$r/allocations.py" --checkout "$new" > after.jsonl
before="$old/zig-out/bin/slopifc.exe"
after="$new/zig-out/bin/slopifc.exe"
python "$t/compare.py" "$before" "$after" --skip-grid --runs 8 > windows.jsonl
python "$a/audit.py" "$before" --skip-grid --only '^(web-|scene-)' > reference.jsonl
python "$a/audit.py" "$after" --skip-grid --only '^(web-|scene-)' --compare reference.jsonl
python "$t/modes.py" "$before" "$after"
python bench/review/2027-01-02-obj-throughput/deep.py "$before" "$after"
# After building packages/wasm in both trees, set model to the input IFC.
python "$a/node_export.py" "$after"
node "$r/repeat.mjs" "$model" "$old/packages/wasm/dist/slopifc.wasm"
node "$r/repeat.mjs" "$model" "$new/packages/wasm/dist/slopifc.wasm"
```
