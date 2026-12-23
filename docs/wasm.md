# WebAssembly (browser)

> The supported browser/Node interface is the `@aectooling/slopifc-wasm` package in
> [`packages/wasm/`](../packages/wasm/). Its contract and the browser ABI's
> descriptor layouts are specified in
> [`spec-wasm-package-abi.md`](spec-wasm-package-abi.md). The standalone
> example uses only that public package.

`src/slopifc/wasm_abi.zig` is the dedicated browser ABI. It compiles to
`wasm32-freestanding`; each opened package model gets an independent module
instance and memory. One heap (`src/slopifc/wasm/page_heap.zig`) serves the
whole instance.

## Memory and errors

Each instance places a 1 MiB Zig stack below its static data, so a stack
overflow traps instead of corrupting memory. The runtime reads the static-data
size from the module's `dylink.0` section. Memory must hold the stack plus
static data: currently 21 pages (64 KiB each). The floor depends on the build
and may rise.

- `initialMemoryPages` below the floor is raised to it.
- `maximumMemoryPages` below the floor makes `createSlopIfc()` throw
  `IfcInvalidArgumentError` naming the required minimum.
- Memory grows in steps of 1/16 of its current size (1 to 64 MiB), or by the
  exact need when a step does not fit under the maximum. Freed pages are reused
  for any later size, but an instance never returns memory to the host.
- Without `maximumMemoryPages`, memory is capped at 65,535 pages, one page short
  of 4 GiB, so an overflow always traps.

A WASM trap throws `IfcAbiError`, with the engine error as `cause`. It closes
the model; local and worker sessions are disposed and later calls throw
`IfcAbiError`. A failed `slopifc.wasm` fetch, a worker that fails to start or
crashes, and an undeserializable worker message throw `IfcEnvironmentError`
(previously `IfcParseError`). Worker session state errors are
`IfcInvalidStateError` (previously `Error`), and malformed aggregate tokens in
lazy values are `IfcParseError` (previously `IfcAbiError`). See
[`spec-wasm-package-abi.md`](spec-wasm-package-abi.md) sections 7.1 and 7.2.

## Build and run

```bash
./examples/wasm/run.sh
# open http://localhost:8080/examples/wasm/
```

A plain `zig build wasm` uses `fast` for maximum parser throughput.
Use `zig build wasm -Dwasm-optimize=small` when minimizing the download
is more important.

The browser example at [`examples/wasm/`](../examples/wasm/) opens an uploaded
file with `createSlopIfc()`, prepares zero-copy identity metadata, and scans
attributes from source spans only when selected.

See [`examples/wasm/README.md`](../examples/wasm/README.md) for how the page
works and notes on memory / ABI.

## File converter example

`runtime.convert()` and `model.convert()` accept opt-in geometry diagnostics:

```ts
const result = await runtime.convert(file, {
  format: 'obj',
  geometry: { diagnostics: 'best_effort', diagnosticCapacity: 100 },
})
console.log(result.report?.counts)
```

`diagnostics` defaults to `'off'`, preserving existing conversion behavior.
`'best_effort'` permits incomplete output and reports coverage; `'strict'`
rejects incomplete geometry and fallbacks. Fatal errors remain errors in either
mode. The owned `report` is also attached to conversion errors when available.
Error reports describe work observed before the failure, potentially only a
prefix of the model. Their counters do not mean an output file was produced.
`diagnosticCapacity` defaults to zero (counters only); bounded detail records use
decimal strings for IFC IDs. `truncated` describes missing detail records, not
missing counters. A file with a damaged value, such as `nan`, converts only with
`'best_effort'`, without the products that
[need it](geometry-diagnostics.md#damaged-values). Reports survive model closure and each conversion starts fresh.
Geometry options are invalid for IFC/JSON output. These opt-in calls require a
WASM build with the additive reported-conversion and report-release exports; older artifacts produce
a missing-export error rather than silently ignoring diagnostics.

See the [`ifc-converter` README](../examples/ifc-converter/README.md) for a
minimal file picker → worker `runtime.convert()` → blob download cookbook.

## 3D viewer example

For an interactive 3D viewer, see the React + React Three Fiber + Vite example:

```bash
./examples/ifc-viewer/run.sh
```

[`examples/ifc-viewer/`](../examples/ifc-viewer/) uses `@aectooling/slopifc-wasm`
`openSession()` and `prepareSnapshot()` for parse, tessellation, owned render
buffers, and projected product metadata. The parser session remains open for
on-demand element queries until the model is disposed; the SPA uses bounded
`BatchedMesh` groups for low-reuse geometry,
`InstancedMesh` for repeated geometry, and caches section geometry once in a
worker. See [`examples/ifc-viewer/README.md`](../examples/ifc-viewer/README.md)
for architecture, local/sample loading, navigation, picking, visibility,
clipping, statistics, and the structural performance gate.

## IFC engine comparison demo

For an interactive comparison of `@aectooling/slopifc-wasm` against `@ifc-lite/parser` and
`web-ifc` on a file you choose:

```bash
./examples/ifc-bench/run.sh
```

[`examples/ifc-bench/`](../examples/ifc-bench/) runs one identical workload —
open the file, enumerate every `IfcProduct` subtype, read `GlobalId` and `Name`,
then execute duration-calibrated Express-ID lookups and exact-type filters — in
a dedicated worker per engine. It cross-checks both product and query-result
digests before final comparisons: startup requires matching product records,
while query-rate comparisons additionally require matching query results. There
is no 3D, so the comparison does not measure tessellation. See
[`examples/ifc-bench/README.md`](../examples/ifc-bench/README.md) for the
workload definition and fairness rules.

### Raw geometry batch extensions

`slopifc_wasm_begin_batches_v1(model, flags, ids, count, options)` is additive;
the original begin export retains its defaults. Options are 28 bytes: seven
little-endian u32 fields in order: version (1), target bytes, output limit,
scratch limit, context limit, cache limit, mode (0 best effort, 1 strict).
Core validation applies. Null IDs mean all products; nonnull IDs with zero count
mean an empty selection.

`slopifc_wasm_batch_memory_v1(model, out)` copies nine checked u32 counters
(36 bytes), in order: output peak, scratch current, scratch peak, context current,
context peak, cache current, consumer pinned current, consumer pinned peak,
control bytes. No native usize layout or borrowed counter views are exposed.

`slopifc_wasm_cancel_batches(model)` sets a model-owned token whose address
remains stable for the iterator lifetime. In single-thread WASM cancellation is
cooperative between calls; it cannot interrupt a synchronous next call.

`slopifc_wasm_batch_report_copy(model, out_handle)` creates an independent owned
JSON snapshot of the current aggregate report, including after terminal failure.
Reports are counters-only: detail records are not collected.
`slopifc_wasm_batch_report_json(snapshot, out_span)` returns its bytes;
`slopifc_wasm_close_batch_report(snapshot)` releases them (idempotently).
Snapshots survive model and iterator closure. Snapshot IDs share the monotonic
owned-batch ID sequence and are never reused. Copy snapshots before closing the iterator;
sealed models reject allocation before allocating. Batch descriptor/chunk reads
and batch closure remain legal after model closure. As with other WASM spans,
recreate JavaScript views after memory growth; snapshot bytes live until explicit
snapshot closure.
