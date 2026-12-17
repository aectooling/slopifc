# M1 viewer editing: profiling and accepted performance gap

Owner decision: land local fixes 1–5 in PR #350. Retain the small reference high-water skip with differential regression coverage. Accept approximately **1.5 seconds** for the first single-element edit on model_1 in M1. The original **1.0 second** objective remains a known gap; retained core discovery will be designed and implemented in a separate core PR.

## Actual interaction latency

The old PR timings included Playwright actionability waits before input dispatch, typing, and scope selection. They are not a valid click-to-settled baseline. The corrected probe timestamps the real DOM click and observes the settled revision, field and dialog state. No forced clicks, synthetic store mutation, or hidden model is used. All operations use the real dedicated worker and visible 187,042,121-byte model_1 scene in Chrome 157 at 1440×900, SwiftShader, development React. Native timings vary with machine activity and CPU sampling; these are local samples, not calibrated distributions.

| Operation | Observed | Target | Result |
|---|---:|---:|---|
| Enter editing | 431.2 ms | 1500 ms | PASS |
| Single-element edit | 1379.7 ms | 1500 ms (accepted M1) | PASS; original 1000 ms objective remains open |
| Shared-definition edit | 948.0 ms | 1500 ms | PASS |
| Undo scalar clone | 123.6 ms | 500 ms | PASS |
| Undo shared edit | 131.8 ms | 500 ms | PASS |
| Redo | 59.8 ms | 500 ms | PASS |
| Download | 99.2 ms | 3000 ms | PASS |

Latest rebuilt candidate: `e2be6b5234fca08c9b9ccef99764ccdc2d870b47`. First inspection/index build: 181.4/177.9 ms; warm inspections: 0.4–1.2 ms. Selected-element inspection: 79.8 ms; external select-to-values check: 167.2 ms (includes automation and is not a DOM-click latency).

Most-shared set: Other #29010; 17,747 live users; selected product #28554; Family Name. The single-element test uses the same property, defaults to Only this element, and creates a private scalar on the existing occurrence set.

Download split: native buffered save 26.1 ms; native save plus owned byte copy 45.6 ms (19.5 ms owned copy); Blob construction 32.7 ms; anchor trigger 0.4 ms; complete click-to-acknowledged-save 99.2 ms. This excludes OS completion of writing the downloaded file.

## What dominated

- Entry: 34,268 anchor reads plus an owned 33-byte/product table; around 0.33–0.56 s in profiled runs. Native edit-enter itself was about 0.2 ms. No enter operation runs on subsequent edits.
- Before the TS fixes, a scalar clone unnecessarily rebuilt native semantics (about 0.28–0.42 s) and rebuilt JS ownership (about 0.11–0.19 s). The four-column copy itself was only about 2–8 ms; it was not the major cost.
- Core property helpers rebuild call-scoped ownership discovery, sort its edge arrays, search raw holders for isolation, and on first ID allocation scan the base reference high-water. Worker CDP sampling shows StructuralScanner, Edges.sort, rawHolders, highestReference and mem.eqlBytes. The latest optimized helper remains 1.30 s for the first private scalar edit and about 0.84 s for shared-definition.
- Generic model-info and change-summary ABI calls are sub-millisecond totals. The property helper includes its commit; there is no separate edit_commit export call for this transaction. Undo/redo native calls are effectively sub-millisecond; their previous latency was rebuilding and UI/renderer work.
- Main React render work was tens of milliseconds, not several seconds. Initial/metadata-triggered WebGL program diagnostics could synchronously stall for seconds, and the original benchmark counted pre-click waits (often ~3 s per click). CDP main CPU profiles show getShaderInfoLog/getProgramInfoLog stalls in earlier runs.
- Metadata edit requests/replies are small: roughly 100–150 bytes for editing/mutation scalars and ~5.7 KB for the selected inspection (estimated scalar/string payload; not exact structured-clone encoding). postMessage itself measured under ~0.2 ms. No semantic columns are transferred to the main thread during edits. The download alone transfers ~187 MB once, using an owned transferable buffer.
- No rich element-data fanout occurs for the metadata edit. The old identity refresh queried touched property/set records unnecessarily; the local patch skips that and avoids a render-workspace broadcast for scalar edits while metadata panels subscribe to revision directly.

## Implemented fixes

1. A conservative helper-only proof retains semantics for scalar clones/HasProperties rewrites that affect no semantic edge; the same proven entry can be undone/redone without a scan. Generic commits, external revisions and forced rebuilds discard the proof. Relationship/type-object changes keep the native fallback, and public core change flags are unchanged. Owned wrapper lifetimes are still revoked at revision boundaries.
2. Inspection ownership counts use topology generation, not every value revision.
3. Equivalent material-color notifications no longer dirty every WebGL program. Neutral instance/batch colors exist from the first frame to avoid a new shader variant at first selection. Geometry buffers remain zero-copy.
4. Scalar edits avoid render-workspace notifications and unnecessary product identity queries. The model panel and open geometry notices observe metadata revision independently; identity edits retain the normal live-label refresh.
5. Download avoids a redundant full-size host byte copy before Blob construction.
6. Small core optimization: highestBaseReference skips full lexical scanning when an indexed record contains no hash after its definition marker. Every possible reference still uses the original scanner, with a differential full-scanner oracle across IFC2X3, IFC4 and IFC4X3_ADD2. Coverage includes empty input, reference-free records, wide definition IDs, dangling/zero-padded u64 references, literal hashes, escaped quotes/Unicode, binary values, comments, accepted trailing stray bytes, cached reservations and aborted reservations. It preserves the original allocation high-water and does not claim to close the 1.0-second goal.

## Proposed core follow-up

Prepare immutable base ownership/holder discovery and the reference high-water once for editing; retain the schema holder masks and sorted owner arrays. Apply transaction deltas on commit, undo, redo and divergent history instead of rebuilding the discovery on every helper call. Preserve the raw-holder isolation proof for arbitrary/unknown-schema references. Define memory accounting, headroom/OOM preflight, cache release and rollback ownership before implementing it. This changes the current intentionally call-scoped helper lifetime and needs dedicated core memory/fault/undo coverage; it is larger than the small viewer-PR core optimization allowed by the owner.

A smaller preparatory-only high-water cache could move ~0.36 s into entry, but the latest measured single edit minus that scan still exceeds 1.0 s. It is not sufficient evidence that the target can be met reliably without the broader discovery work.

## Detailed latest profile

Explicit main/worker timing marks plus Chrome main and worker CPU sampling (1 ms). The global profiling switch is opt-in; production read exports retain their fixed-arity wrappers without the sampling wrapper. Raw CPU profiles remain in `.build/m1-edit-*-cpu-*.json`; the compact JSON retains top sampled frames and all span counts/bytes. CPU sampling adds overhead. The no-CPU-sampling latency result above is separate.

### enter

| Worker span/export | Calls | Total ms |
|---|---:|---:|
| model.enter | 1 | 555.700 |
| anchors.own | 1 | 544.100 |
| semantic.copyValidate | 1 | 10.200 |

React render total: 17.00 ms. Main CDP script/task metrics: `{"ScriptDuration": 87.54699999999998, "TaskDuration": 248.47400000000007, "LayoutDuration": 8.465, "RecalcStyleDuration": 3.5239999999999996}`. Spans nest; do not sum inclusive spans.

### onlyThis

| Worker span/export | Calls | Total ms |
|---|---:|---:|
| wasm.slopifc_wasm_edit_properties | 1 | 1298.600 |
| model.summary | 4 | 1.200 |
| model.index | 1 | 0.000 |
| semantic.copyValidate | 1 | 9.400 |
| inspection.total | 1 | 1.900 |

React render total: 85.40 ms. Main CDP script/task metrics: `{"ScriptDuration": 5021.055, "TaskDuration": 5154.699999999999, "LayoutDuration": 11.729, "RecalcStyleDuration": 27.680000000000003}`. Spans nest; do not sum inclusive spans.

### undoOnly

| Worker span/export | Calls | Total ms |
|---|---:|---:|
| wasm.slopifc_wasm_edit_undo | 1 | 0.100 |
| model.summary | 2 | 0.300 |
| model.index | 1 | 0.000 |
| semantic.copyValidate | 1 | 3.700 |
| inspection.total | 1 | 0.700 |

React render total: 58.40 ms. Main CDP script/task metrics: `{"ScriptDuration": 96.15200000000002, "TaskDuration": 171.50400000000053, "LayoutDuration": 3.1350000000000025, "RecalcStyleDuration": 3.5400000000000014}`. Spans nest; do not sum inclusive spans.

### sharedDefinition

| Worker span/export | Calls | Total ms |
|---|---:|---:|
| wasm.slopifc_wasm_edit_properties | 1 | 837.900 |
| model.summary | 4 | 0.100 |
| model.index | 1 | 0.000 |
| semantic.copyValidate | 1 | 7.600 |
| inspection.total | 1 | 1.300 |

React render total: 103.70 ms. Main CDP script/task metrics: `{"ScriptDuration": 174.67899999999935, "TaskDuration": 403.6460000000002, "LayoutDuration": 5.0049999999999955, "RecalcStyleDuration": 24.13}`. Spans nest; do not sum inclusive spans.

### undoShared

| Worker span/export | Calls | Total ms |
|---|---:|---:|
| wasm.slopifc_wasm_edit_undo | 1 | 0.000 |
| model.summary | 2 | 0.200 |
| model.index | 1 | 0.000 |
| semantic.copyValidate | 1 | 4.300 |
| inspection.total | 1 | 0.800 |

React render total: 65.90 ms. Main CDP script/task metrics: `{"ScriptDuration": 83.97100000000002, "TaskDuration": 183.47499999999962, "LayoutDuration": 3.022000000000004, "RecalcStyleDuration": 3.4339999999999997}`. Spans nest; do not sum inclusive spans.

### redo

| Worker span/export | Calls | Total ms |
|---|---:|---:|
| wasm.slopifc_wasm_edit_redo | 1 | 0.100 |
| model.summary | 2 | 0.100 |
| model.index | 1 | 0.000 |
| semantic.copyValidate | 1 | 2.200 |
| inspection.total | 1 | 0.900 |

React render total: 58.20 ms. Main CDP script/task metrics: `{"ScriptDuration": 75.31299999999952, "TaskDuration": 148.61999999999932, "LayoutDuration": 2.8839999999999977, "RecalcStyleDuration": 2.9659999999999966}`. Spans nest; do not sum inclusive spans.

### download

| Worker span/export | Calls | Total ms |
|---|---:|---:|
| save.native | 1 | 39.100 |
| save.buffered-and-copy | 1 | 65.200 |

React render total: 15.80 ms. Main CDP script/task metrics: `{"ScriptDuration": 31.421000000001698, "TaskDuration": 146.9970000000007, "LayoutDuration": 0.9680000000000035, "RecalcStyleDuration": 3.4060000000000064}`. Spans nest; do not sum inclusive spans.


## Profiling switch and reproduction

Profiling is opt-in through `globalThis.__editProfile = { stats: {}, events: [] }` in the relevant main/worker context. Enable it before worker WASM/model creation to wrap exports/control calls. With the switch absent, normal fixed-arity WASM read wrappers are retained; no sampling wrapper or performance entries are installed for those exports. React timing is development-only. No user flow enables the switch.

Raw interaction measurements: [m1-edit-interactive-timings.json](m1-edit-interactive-timings.json).
Compact profiler spans and CPU-frame summaries: [m1-edit-performance-profile.json](m1-edit-performance-profile.json).
Original CPU traces remain under `.build/m1-edit-*-cpu-*.json`.

## Validation and guard

Viewer lint/build/structural gate and 285 unit tests passed (one opt-in skip). Full Playwright: 29 passed / six opt-in skips; the explicit model_1 accepted-budget probe also passed. WASM: 652 tests, typecheck/build, 257-entry pack and packed consumer checks passed (31/3/1 resolutions), with SLOPIFC_LFS_OBJECTS set. Native: 1,420 passed. Existing optional Three peer declaration coverage remains partial.

Fresh full read guard and required summary both exited 0: **PER-PR: PASS / M1-EXIT: PASS**, zero overrides, 784.601 s total. Guarded candidate `e2be6b5234fca08c9b9ccef99764ccdc2d870b47`; merged base `fe5935c9ec03fc391e6b01f44fa125a37dca0335`. Final evidence/doc changes retain identical `packages/wasm` and `src` inputs. All shared-code coverage warnings and advisory timing flags are disclosed in [the new summary](m1-edit-performance-read-guard.txt) and PR description; [compact evidence](m1-edit-performance-read-guard.json) retains paired samples, controls and provenance.

No CI, workflow edits, deployment, merge, main-plan edits or guard-tooling changes are part of this update. Approved screenshots are retained because the controls and layout are unchanged.
