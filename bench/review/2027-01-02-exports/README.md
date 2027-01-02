# Export memory and compatibility audit

The reference is main at `f0ae1e1` (#452). Windows measurements use Zig 0.17.1 in fast mode on a Ryzen AI Max+ 395 with 32 logical CPUs. MB denotes 1,000,000 bytes. Process peaks include the parser, file indexes, geometry, writers and runtime. Binding allocation probes have different scopes and should be compared only within each row.

## Which path to use

| Caller | When the output may be large | What remains in memory |
|---|---|---|
| CLI | Use `convert -o` with a regular file. For smaller DXFs prefer polyfaces. | Source, indexes, format-specific state and temporary geometry |
| Native C | Prefer file delivery or the `slopifc_native_edit_save_begin`, `slopifc_native_edit_save_next` and `slopifc_native_edit_save_accept` calls. Release each result before pulling another. | The revision and outstanding owned chunks. Buffered saves retain the whole payload. |
| Python | Use `save(path)` or `write_to(stream)` for IFC. | One Python chunk during delivery plus native state and anything held by the sink |
| .NET | Use `Save`, `WriteTo` or `WriteToAsync` for IFC. | Reusable pooled buffer, native state and sink storage |
| WebAssembly | Use the session pull save for IFC. For conversions consume the returned Blob directly. | Pull saves pin the revision. Conversions retain the finished Blob, any sidecar and the model. Calling `arrayBuffer()` requests a contiguous copy. |

DXF and STEP options are available in the CLI and WebAssembly conversion API. The Python and .NET changes cover IFC saves. Preserve the final acknowledgement until the sink has flushed successfully. A stream may already contain a prefix after a failed write. A CLI model and its separate diagnostic report are published independently.

## Coverage

The corpus contains 58 distinct IFC inputs. We checked IFC, JSON, GLB, OBJ with its MTL, DXF and STEP. The 55 public files in `wide.jsonl` include 30 scene files and 25 web files. The smaller repeated set adds three GNI models. The CLI produced **347 successful conversions out of 348** on both versions. All successful output files, material files and requested geometry reports matched by SHA-256. The GLB writer rejects the KIT road file's IFC4X3_RC2 schema with exit 5 on both versions. A successful best-effort conversion can still report skipped products.

The peak working set across the 55-file sweep fell from 376 to 301 MB for OBJ and from 377 to 286 MB for DXF. On Viadotto Acerno the peaks fell from 319 to 233 MB and 299 to 202 MB respectively. These are single samples. Peak memory declined on 29/55 OBJ and 35/55 DXF runs. On the other formats the largest process peaks were within 3 MB of the reference. There was substantial variation within individual files.

## Repeated measurements

The paired harness alternates the order of the two binaries, launches a fresh process per conversion and checks each result. Each value is the median of five runs. The generated grid has 512 products with 8,192 triangles each. Its 4,194,304 triangles produce a 232 MB OBJ and a 452 MB DXF. Its high repetition stresses retention of expanded copies. It is not representative of all IFC files.

| Grid | Peak MB, main | Peak MB, candidate | Median ms, main | Median ms, candidate |
|---|---:|---:|---:|---:|
| OBJ | 134.6 | 37.2 | 317.93 | 345.35 |
| DXF | 131.4 | 31.8 | 537.03 | 581.27 |

The five real files in `paired.jsonl` also showed lower median peaks for all three text geometry formats. Summed wall-time medians across them rose by 13% for OBJ, 4% for DXF and 16% for STEP. IFC, JSON and GLB were within 3%. The host was shared with other tests, so timings are indicative. An earlier pass on the same grid gave 140.6 to 37.3 MB for OBJ and 139.0 to 31.9 MB for DXF.

We repeated four files with peak increases above 5 MB in the initial sweep. At default settings IFCBridge Model01 rose from 235 to 254 MB for OBJ, 245 to 260 MB for DXF and 239 to 274 MB for STEP. HouseZ rose by 6–7 MB in those formats. In a separate paired run using `SLOPIFC_OBJ_THREADS=4` for the candidate, all 12 text geometry peaks fell against the reference defaults. IFCBridge used 173, 173 and 171 MB. This setting can cost time. For example, Office Integrated Design Archi DXF went from 420 to 545 ms with peaks of 204 and 144 MB. See `recheck.jsonl` and `four.jsonl`.

On the five real files, single-layer DXF with colours disabled was 11–16% smaller than the default. Product-layer 3DFACE output in millimetres was 2.16–2.53 times as large. All DXF modes and tessellated STEP retained the exported product counts. Forced B-Rep failed on all five and left existing destinations intact. In `modes.jsonl` sizes follow the order in `modes.py`. A null size records a refused conversion.

The batch budget is a soft limit on completed mesh arrays. A single complex product, concurrent scratch memory, indexes, caches and the input file can still dominate. Strict OBJ and DXF preflight all selected products and STEP retains its geometry for representation checks. GLB still retains render data. IFC and JSON write incrementally. See [CLI export controls](../../../docs/cli.md#export-memory-and-delivery).

## Host bindings

| Probe | Reference | Candidate | What was measured |
|---|---:|---:|---|
| WASM host, 128 MiB payload | 309.3 MB | 176.3 MB | Median Node v22.22.3 process peak over three runs per mode |
| Python, 64 KiB chunks | 132,734 B | 67,365 B | Peak Python allocation during a streamed save |
| Python, 1 MiB chunks | 2,098,658 B | 1,050,249 B | Same save with a higher ceiling |
| .NET, 1 MiB ceiling | 1,048,576 B | 1,024 B | Largest pool rental while writing a 1,014-byte IFC to a null stream |

The Node test reuses a 64 KiB WebAssembly memory page 2,048 times. It compares the byte-array and immutable Blob callbacks without parsing a model, then checks several slices after page reuse. The final download still occupies memory. Browser engines can implement Blob storage differently. Python's `tracemalloc` excludes native allocations. We ran both Python wrappers against the same optimized library with a hashing sink on Schependomlaan. All four 49,286,967-byte saves had the same digest. The .NET probe listens for pool rentals during one save per fresh process, excluding startup. It uses the same native library for both wrappers.

The separate `node-export.jsonl` run used a fresh Node process for each format on Office A and Schependomlaan. The high-water marks in KiB were taken after opening and again after exporting, before hashing the Blob. These are process peaks, so subtracting the two numbers does not measure the live size of the output. All twelve exports and both material files matched the CLI. On Schependomlaan the peak was about 183 MB after opening and ranged from 227 MB for DXF to 334 MB for JSON after export.

## Interoperability

The two-column fixture exercises placement, millimetres, a mapped body, colour and a product ID above 32 bits. Windows x64, Linux x64 musl under WSL and WebAssembly under Node matched on nine artifacts including MTL, a product-layer 3DFACE DXF in metres and forced tessellated STEP. The comparison caught a misleading OBJ comment in the compact geometry projection. It now reports all 28 source records, including the three omitted from the in-memory view. A separate live-export test checks that edits including insertions and deletions count the current revision, matching save and reopen. The Windows performance runs predate that comment fix. The CLI already used all 28 records.

An independent reader (ezdxf 1.4.5) checked all 54 combinations of geometry, layer, colour and unit settings for repairs, layer names, colours, winding, bounds and 24 identical triangles after unit normalization. We cross-compiled for macOS arm64 without running on Apple hardware. Linux used the optimized small build because the Zig debug cross-build failed on `sha256msg1`. Only Windows process peaks were measured.

## Reproduction

Build the two CLIs with `zig build -Doptimize=fast` in their respective source trees. Set `IFC_GNI` and `IFC_CORPORA` as in [the corpus harness](../../corpus). The paired JSONL files store metrics in reference, candidate order in bytes and milliseconds. `wide.jsonl` keeps only peak values and equality results. The two Python probe rows for the reference precede the two candidate rows.

```sh
r=bench/review/2027-01-02-exports
python "$r/audit.py" "$base" --skip-grid --only '^(web-|scene-)' > base-wide.jsonl
python "$r/audit.py" "$new" --skip-grid --only '^(web-|scene-)' --compare base-wide.jsonl > release-wide.jsonl
python "$r/paired.py" "$base" "$new" --runs 5 > paired.jsonl
outliers='^(web-ifcbridge-model01|web-issue-034-housez|web-issue-126-model|web-s-office-integrated-design-archi)$'
python "$r/paired.py" "$base" "$new" --only "$outliers" > recheck.jsonl
python "$r/paired.py" "$base" "$new" --only "$outliers" --candidate-threads 4 > four.jsonl

# Requires ezdxf and NumPy
python "$r/cad.py" "$new"
python "$r/modes.py" "$new" > modes.jsonl
python "$r/cross_platform.py" "$new" > native.json
# With packages/wasm built
node "$r/cross_platform.mjs" native.json
python "$r/node_export.py" "$new" > node-export.jsonl
node "$r/bridge.mjs" arrays
node "$r/bridge.mjs" parts
# Run against each package version with its native library available
python "$r/python_save.py" packages/python/src "$schependomlaan"
# .NET 10 SDK file-based app, referencing the local binding
dotnet run --file "$r/pool.cs" --configuration Release -- testdata/wall_with_opening.ifc
```
