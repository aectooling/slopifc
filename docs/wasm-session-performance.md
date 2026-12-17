# WASM session performance measurements

Measured on 2026-11-07, Windows, Node 22.22.3, Bun 1.3.3, Zig 0.17.1,
ReleaseFast. Initial baseline is `2e58063`, compared to pre-review PR head
`bf2f054`. Review corrections are rebased onto `origin/main` at `a693c9e`.
Input: `2026_BIMprojects/model_1_arc.ifc`, 178 MiB, 3,060,718 entities.

Run from the repository root after `zig build wasm` and the WASM package build:

```sh
node bench/wasm-session-perf.mjs /path/to/model_1_arc.ifc [package-dist-directory]
```

The script accepts the main checkout's materialized file or an existing LFS
object path directly. It does not materialize or copy dataset files. To compare
revisions, retain each revision's built package directory and pass it as the
second argument. Recorded raw runs: [wasm-session-perf-results.json (raw data in git history, 36f882c)](https://github.com/aectooling/slopifc-public/blob/36f882c9ada0e609ec8309c3a59053c03d65630a/bench/wasm-session-perf-results.json).
Results are JSON lines, including hashes and all seven transfer
samples. Timed operations exclude hashing and payload setup.

## Review corrections and repeat validation

Reran the supplied reviewers' `validate-peak.mjs`, `peaks.mjs`, `guid.mjs` and
`georef.mjs` against the corrected build. Rounded peak WASM MiB on model_1_arc:

| Sequence | First review head | Corrected head |
| --- | ---: | ---: |
| Open, validate | 2,269 | 2,269 |
| Convert IFC, validate | 4,051 | 2,269 |
| Failed OBJ conversion, validate | 3,169 | 2,557 |
| Batch iteration, close iterator, validate | 2,917 | 2,301 |

Lossless IFC/JSON conversion and validation during an active iterator succeed;
tests compare their bytes/results with calls before iteration, retain the cache
unchanged, and continue iteration afterwards. Auditing every production
`IfcFile.init` / `load*FromRecordStore` call in wasm_abi.zig leaves only the cache
constructor, this active-iterator compatibility fallback, and the deliberately
small georeferencing dependency projection.

The reviewer GUID script now measures first early hit **0.25 ms**, first miss
**285 ms**, and first late hit **266 ms**, with identical entity IDs. Its
`warmLateMs` field now measures the second lookup/index construction (**736 ms**),
not an indexed steady-state query. A separate GC measurement shows **0.10 MiB**
heap growth after the first call and **33.97 MiB** after the second. That run
measured 280/659 ms for first-miss/second-call respectively. The updated benchmark
reports secondLookupMs separately: under concurrent builds it measured 1,185 ms,
then 100 indexed hits/misses took 0.49/0.25 ms. Times are noisy; the README and
changelog state the one-time second-call cost and retained heap explicitly.

A dedicated BOM-preserving decoder is used only for GUID keys and queries; the
public value decoder stays unchanged. The reviewer's leading-BOM repro returns
entity 2 on both baseline and corrected builds, before and after sealing. Its
broader differential script produces **26/26 matching results** for BOM content,
duplicates, malformed values, empty queries, isolated surrogates and sealed/open
states. Regression tests additionally cover both source orders, a BOM-prefixed
miss and a first lookup after seal.

Repeat checks on the rebased branch:

- `zig build test native-test wasm --summary all`: 1,176 core tests, 42 native ABI
  tests, 18 CLI tests, root API and CLI process checks pass. Two existing CLI
  fixture-dependent tests skip in this lightweight worktree. The nonfatal LLD
  shared-library warning remains.
- Package build, typecheck and full suite twice: **33 files / 411 tests**, all pass.
- Small LFS fixtures read in place via the same temporary Node readFile resolver.
- The 20-file viewer spot check again matches every baseline output hash, report
  and count: **117,482 instances / 6,713,679 unique triangles**.
- All four georeferencing fixtures match across cold, after-OBJ and after-IFC
  paths. The full/selected render, metadata, OBJ, georeferencing and product
  structure benchmark hashes still match the initial baseline.
- Headline peaks remain 14,557 pages for batches then prepare and 3,614 pages
  for cold georeferencing; the latest times were 88 ms and 43 ms respectively.

Raw repeat benchmark data is appended under reviewRound1 in
[wasm-session-perf-results.json (raw data in git history, 36f882c)](https://github.com/aectooling/slopifc-public/blob/36f882c9ada0e609ec8309c3a59053c03d65630a/bench/wasm-session-perf-results.json).

## Initial results (before review corrections)

Representative final runs on a desktop with concurrent builds. Times are
milliseconds; peaks are actual 64 KiB WASM pages, including the open model.
The snapshot-transfer row uses the median of seven transfers. Other rows are
single phase timings, with additional runs used to check noise and identity.

| Operation | Before ms | After ms | Before peak pages | After peak pages |
| --- | ---: | ---: | ---: | ---: |
| Open + full prepare | 3,908 | 3,597 | 15,516 | 15,516 |
| Open + prepare, 20 selected walls | 1,123 | 1,004 | 14,550 | 14,558 |
| Prepare after completed/closed batches, same 20 walls | 1,035 | 121 | 24,816 | 14,557 |
| Georeferencing, cold model | 848 | 31 | 14,341 | 3,614 |
| byGuid cold early hit (includes index construction after) | 0.8 | 705 | 3,605 | 3,605 |
| byGuid warm hit ×100 | 35.8 | 0.35 | 3,605 | 3,605 |
| byGuid warm miss ×100 | 39,316 | 0.15 | 3,605 | 3,605 |
| Selected OBJ conversion after completed batches | 926 | 32 | 24,623 | 14,357 |
| Snapshot transfer, 34,098 product rows | 29.10 | 0.16 | 14,566 | 14,574 |

The repeated-consumer peak reduction is **10,259 pages (641 MiB)**. The extra
eight pages in selected preparation are immaterial allocator/static-layout
rounding, not another projection.

**Noise:** concurrent compilation materially affects wall time. Quieter runs gave
3.39/3.43 s for full preparation before/after, 883/79 ms for preparation after
batches, 805/26 ms for georeferencing, and 1,017/38 ms for warm OBJ conversion.
Do not infer a single-prepare speedup: its change is within noise. Sub-millisecond
measurements vary with timer resolution/JIT; the large repeated-consumer gains
remain across loaded and quiet runs. GUID index construction ranged 0.69–1.28 s.

**Conversion after prepare:** the existing API rejects conversion on a sealed
model with `IfcInvalidStateError` in both revisions (about 0.3 ms). The table
therefore measures conversion after batching has prepared geometry while keeping
the model open. This PR preserves the state machine and does not enable
allocation after sealing.

**Transfer costs:** the worker adds 4.1 ms to encode the columns (loaded run:
6.2 ms). Receiving/rebinding takes 0.07 ms; constructing the public product array
on first access takes a median 2.2 ms (quieter run: 2.1 ms), then reuses the array.
This moves work off the arrival path without changing the public array shape.
Snapshot WASM pages do not include these JS allocations. This is a Node
structured-clone boundary measurement, not a browser end-to-end latency claim.

## Initial identity and validation

Before/after SHA-256 checks cover the raw typed-array bytes and metadata used by
the benchmark, plus exact converted OBJ bytes and decoded product structure:

| Output | SHA-256 |
| --- | --- |
| Full render + metadata | `d616b098c750adc8bdd5e99b291af13967fccb050430fc4befe6f77bb462b8da` |
| Selected render + metadata, cold and after batches | `1ea31fccb2e6ad7fd916b4fe5a81e7291730798d2429610d4cf516a7cdb6b1c9` |
| Georeferencing | `dc1150580cdb4fb3dcd9baa04aab691d1ef41e573703d8dcb126f1c173af3636` |
| Selected OBJ | `c01a24481f35aacb420f52ffa2b92635e6a5818590a374a3051156455e4d7dae` |
| Product structure before and after transfer | `8d0f1eab0d666882037f9a1cc2c489a7682417d908c06fa581befa2462bbcf73` |

The supplied `viewer-audit/run-all.mjs` passed all 20 selected files in best
effort mode: all 16 project files plus fundamentals models 0–3. A local copy of
the same harness additionally hashed render, metadata, grids, levels, product
structure and diagnostics. **All 20 hashes, reports and counts match baseline**:
117,482 instances and 6,713,679 unique triangles in total. Files were read from
the existing LFS cache via the supplied resolver. No viewer source was changed.

- `zig build test`: 1,176/1,176 core tests passed; CLI/root checks passed.
- `zig build native-test`: passed.
- `zig build wasm`: passed (the existing LLD shared-library warning remains).
- WASM package build and typecheck: passed.
- Full WASM suite twice: 33 files, 406/406 tests each run, including ABI layouts.
- Small LFS test fixtures were read in place through a temporary Node readFile
  resolver; no objects were copied or fetched into this worktree.
- Cached/fresh render and conversion equality tests, native linear-scan versus
  indexed GUID equality, sparse/duplicate IDs and escaped strings, three-way
  georeferencing equality, and local/one-shot/session worker parity all pass.
- WeakRef/GC checks warm both caches before normal close and trap abandonment;
  the retained model does not keep the WASM memory alive. Partial projection
  allocation failure also checks zero live projection allocator bytes.

## Current ownership and limits

There is one projection per immutable model, shared by geometry consumers.
Compact geometry and lossless serialization have different row sets; switching
modes frees the old projection before constructing its replacement. This is
necessary to retain byte-identical exporter headers and lossless output. An
active iterator prevents replacement; lossless conversion and validation use a
call-owned temporary full projection in that case, preserving main's behavior.
Without an active iterator, validation shares/promotes the one cache instead of
building a second full file. Completed batches own their output.
Normal close frees the projection before its borrowed source. Terminal prepare
failure closes the model. The existing trap guard abandons the entire instance
and drops its memory/cache references without entering poisoned WASM again.
All 63 WASM export names and kinds match the baseline.
Live projection allocator bytes are included in `sharedCacheRetainedBytes`.

Georeferencing reuses an existing projection, or parses a temporary transitive
closure rooted at projects, contexts and coordinate operations. Valid models
have a small closure; malicious or malformed reference graphs can make it large.
It never retains a second full projection or changes transformation math.

The lazy GUID hash is host-owned and has at most one entry per distinct
first-attribute string. It preserves first-source-row semantics even for
non-IfcRoot entities, duplicate strings and leading U+FEFF string content. Queries for missing keys add no
entries. It works after sealing without growing WASM memory and is discarded on
close, reopen or trap. The first lookup uses the native scan and allocates no
index. The second lookup builds the host index; subsequent calls use the hash.
The second-call cost and roughly 34 MiB retained heap may not amortize for a few
early hits. JS storage is excluded from WASM memory statistics.

The columnar wire is internal to matching package/worker versions. Public
`productStructure` remains the same array of objects. Lazy decode can allocate
on first access, and `retainedByteLength()` follows the current representation.
Freed WASM pages stay committed until the instance is released. Full preparation
still needs one large eager projection; this PR removes repeated copies rather
than reducing that first projection's footprint. P8 (native product structure
construction) is outside this change.
