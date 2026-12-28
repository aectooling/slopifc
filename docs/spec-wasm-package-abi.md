# `@aectooling/slopifc-wasm` package contract and WASM ABI (version 11)

## Read-view geometry preparation and fixed origin (additive live ABI 3)

`slopifc_wasm_edit_live_prepare_view(handle: u32, view_id: u32, flags: u32, ids: ?[*]const u64, count: u32, options: *const LiveOptionsV1, out_batch: *u32) -> i32`
prepares a selected-product geometry batch directly from a pinned read-view
handle (`view_id`) on an open/editing model, returning an owned live batch
handle through the existing `slopifc_wasm_edit_live_batch_*` exports. Sealed
models return `ERR_INVALID_STATE`; unknown or released `view_id` returns
`ERR_INVALID_HANDLE` (`view: UnknownView`).

Both `slopifc_wasm_edit_live_prepare` and `slopifc_wasm_edit_live_prepare_view`
accept `LiveOptionsV1` (`version = 1`, 16 bytes) or an additive 40-byte
`OriginOptions` (`version = 2`: `LiveOptionsV1` followed by `origin: [3]f64` at
offset 16). Version 2 fixes the render coordinate frame's `modelOrigin` to the
caller-supplied finite `[x, y, z]` and requires `prepare_flag_coordinate_to_origin`
(`0x40`); non-finite coordinates or missing `0x40` return `ERR_INVALID_ARGUMENT`.
TypeScript exposes `session.prepareViewGeometry(view, options)` (locally and in
the parser worker) and optional `modelOrigin` on `IfcEditedGeometryOptions` /
`IfcViewGeometryOptions`.

## Clear history and allocation failures (additive ABI 10)

`slopifc_wasm_edit_clear_history_preflight(handle: u32, out: *ClearHistoryPreflight) -> i32`
accepts open/editing models without a transaction or geometry iterator. It never
allocates or grows memory. The 8-byte-aligned, 40-byte descriptor is four u64s
(`needed_bytes`, `available_bytes`, `live_bytes`, `reclaimable_bytes`), then u32
`fits` (0/1) and a zero reserved u32. Refusal is a successful query with fits=0.
Needed includes page rounding, relocation handles, and replacement arena tables.
Available includes uncommitted address space under the host's declared maximum
and the committed free chunks/metadata slots usable by this exact operation.
When shared free pages are fragmented, preflight follows the allocation order
and counts only contiguous capacity for a request that cannot fit.
Body and metadata budgets remain separate: a free body chunk cannot fund a
metadata allocation. Bytes still owned by undo/redo are excluded, even when the
chunk has no current live body. Whole pages freed by any part of the instance
count; free slots inside pages of the general size classes do not, nor do initial
pages the host added above the module's minimum.

`slopifc_wasm_edit_memory_limit(maximum_pages: u32) -> i32` configures the declared
linear-memory ceiling (1..65536); the package records it at instantiation and
supplies it lazily before the first edit/preflight, preserving immutable export
call sequences. Direct hosts must configure it before editing; the fallback
ceiling is the package default of 65535 pages. WebAssembly cannot introspect the
imported Memory's maximum. The preflight describes address-space fit; an actual
allocation or engine growth can still fail and must be handled atomically.

`slopifc_wasm_edit_clear_history(handle: u32, out_revision: *u64) -> i32` repeats
the preflight before any staging allocation or growth. Insufficient headroom
returns ERR_OUT_OF_MEMORY with `ClearHistoryHeadroom`, needed and available byte
counts, and no growth attempt. All other allocation/growth failures also return
ERR_OUT_OF_MEMORY. Failure preserves current content, dirty state, revision,
history and the latest change summary, including after partial copies. Reusable
unpublished capacity may remain committed after a failed allocation.

Success discards undo, redo and abandoned branches. No-live-body chunks enter a
quarantined free list first; they cannot be overwritten until publication, so a
failed copy can restore their ownership. Live bodies and handles are staged in
fresh/already-free chunks. Once every allocation succeeds, the handles and free
list publish together and logs are freed. Released body pages stay committed and
are reused only for bodies in later edits, never as general metadata storage.

Clear preserves the **content revision**, all model reads and save bytes. Its
latest summary is empty at that same revision, with both change flags false.
There is no content change to invalidate semantic/geometry caches. Borrowed
entity/selection/value-stream readers are separately revoked; the native cursor
generation advances even without memory growth. Reacquire these readers after
clear. Owned snapshots and values remain valid. An unsaved model stays dirty,
and a saved model stays clean. Clear advances the storage generation, which
invalidates unfinished pull saves and buffered acknowledgements with
`StorageChanged` (`stale_revision` in the SDK). Buffered bytes are still owned.
Release the old token and start a fresh save before acknowledging.
This revocation also applies to a fresh open/editing model with no overlay;
clear remains allocation-free in that case and returns revision zero.

TypeScript exposes `model.edit.canClearHistory()` / `clearHistory()` and async
`session.canClearHistory()` / `clearHistory()`. Sessions serialize both with edits
and queries; workers use `clearHistoryPreflight` / `clearHistory` messages. The
query returns `{fits, neededBytes, availableBytes, liveBytes, reclaimableBytes}`;
model clear returns the unchanged bigint revision and session clear returns the
usual `{editing, change}` result. Missing optional exports report an ABI error.
No existing descriptor, status, ABI version or required-export probe changes.

All allocation-failing edit exports report ERR_OUT_OF_MEMORY, including failed
temporary input transfers and memory.grow. Known failed request sizes appear as
`requested bytes: N`; `IfcOutOfMemoryError.requestedBytes` exposes them across
local/worker paths. A staging failure aborts the whole transaction and preserves
published model/history; reserved Express IDs may remain burned. Applications
report the failure and offer explicit clear only after a fresh fits=true query;
neither saving nor OOM automatically trims history. Copy-based clear is unavailable
at M0's measured full-size faceted Brep envelope. See
[M1-8 evidence](plans/ifc-write-edit-m1/clear-history.md).

Edit-input bytes use optional `slopifc_wasm_edit_input_alloc(count: u32,
out: *u32) -> i32`, with the same u64-slot sizing/alignment and paired
`slopifc_wasm_ids_free` lifecycle as ordinary ID transfers. Only an OOM from
this edit-input allocator aborts staging. Ordinary `slopifc_wasm_ids_alloc`
is also used for summary/output copies; its OOM leaves pending edits intact.
Transfers come from the instance's heap; those above half a WASM page start on a
page boundary.
Each edit export resets the request diagnostic at entry. Successful allocations,
resizes and remaps do not set it; a failed allocation/growth records its request.
When the request size is unknown (internally zero), including non-allocation
size/chunk limits and headroom refusal, the diagnostic omits the requested-bytes
suffix and `IfcOutOfMemoryError.requestedBytes` is `undefined`. It never reports
a prior call's request.

The existing memory-statistics `reserved0` word reports saturating retained
history bytes: log capacities plus superseded/redo body payload, excluding
current live bodies and unpublished staging. It is zero after clear. Free body
capacity remains part of the arena's retained allocation and linear commitment.

`slopifc_wasm_source_digest(handle: u32, out: *[32]u8) -> i32` is an additive,
allocation-free SHA-256 query over the retained original input (including a BOM).
It accepts open/sealed models, writes 32 bytes, and leaves borrowed views intact.
`model.getSourceDigest()` returns a hex string; `session.getSourceDigest()` runs
locally or in the owning parser worker. Older modules lacking the export report
an ABI error when the method is called. Hosts can defer and cache this query.

Optional product anchors are additive:
`slopifc_wasm_product_anchor(handle: u32, express_id: u64, out: *[4]f64) -> i32`
accepts readable open/sealed models and writes `[valid, x, y, z]` to an 8-byte
aligned output. It allocates nothing, reuses the prepared compact projection,
and validates the entire local placement chain even for products excluded from
geometry. A missing relative position, unresolved parent, malformed axes or cycle
returns `valid = 0`, including partial chains that rendering tolerates. A bounded
lookup prefers a supplied `IfcBoundingBox` representation centre to the placement
origin. Both are approximate anchors, not a proof of visible geometry location.
Coordinates are Z-up metres in the render-output frame, with `modelOrigin`
removed; apply `worldFromModel` to recover IFC world coordinates. `valid = 0`
when preparation has no retained projection, the product/placement is missing,
or its placement cannot be resolved. Output starts zeroed and no identity
placement is invented for invalid data. Older WASM modules lacking this export
return `undefined` through `model.getProductAnchor(expressID)`; descriptor
layouts and ABI version are unchanged. Lazy `session.getElementData()` includes
optional owned `identity` strings and `renderAnchor`, carried through workers
without retaining entity handles.
`session.getElementIdentity(expressID)` performs just this identity/anchor read
locally or through the parser worker, without traversing properties/materials
or populating their semantic caches. It requires a completed preparation and
returns an owned `IfcElementIdentitySnapshot`, or `undefined` for an absent ID.

Optional georeferencing is additive: `model.getGeoreferencing()` calls
`slopifc_wasm_georeferencing(handle: u32) -> i32` and receives owned JSON through
the existing output bridge. It accepts only open models, checks state before
allocating, and leaves render coordinates unchanged. On a model with committed
entity edits or a header stamp it reads the committed revision through a
call-scoped pin, seeded like the unedited dependency projection over live rows
in saved order, and returns the JSON of a save and reopen. See [georeferencing metadata and composition](georeferencing.md).

Optional validation is additive: `model.validate({ maxDiagnostics, workBudget })`
returns an owned partial report before preparation. See
[validation reports](validation-api.md) for outcomes and limits. The raw export
`slopifc_wasm_validate(handle: u32, max_diagnostics: u32, work_budget: u64,
has_work_budget: u32) -> i32` emits JSON-format-v1 UTF-8 through the existing
`env.slopifc_wasm_emit` callback on stream 0. It accepts only open models;
`has_work_budget` is 0 or 1. Success means a report was emitted, including invalid,
indeterminate, or bind failure outcomes. There is no new descriptor layout.

On an open model whose overlay holds committed entity changes or a committed
header stamp, the same export validates the committed revision's live rows
through a call-scoped revision pin (M4-D). It emits exactly the report that
validating the saved bytes after a reopen emits, including their text
encoding, and builds no projection. Each call copies the overlay metadata into
the pin (`pin.estimateBytes`; about 3.8 MB and 2.2 ms per 100k touched rows on
wasm32). The copy is charged to the edit memory limit: when it exceeds the
bytes left under that limit, the call fails with `out_of_memory` before
allocating. Unedited models, and models whose edits were all undone, keep the
projection path.

This document is the normative contract between the `packages/wasm` TypeScript
package and the browser-facing WASM ABI (`src/slopifc/wasm_abi.zig`). It fixes
the public API surface, integer widths, ownership rules,
preparation defaults, the model state machine, the close/detachment sequence,
and the byte-exact layout of every descriptor the ABI returns.

This file is the contract that other changes must not silently break. Any
change to a descriptor layout, status code, accepted flag set, or state
transition is an ABI break and must raise `SLOPIFC_WASM_ABI_VERSION`.

## 1. Scope

- The package is the only supported browser/Node interface to slopifc.
- Applications never instantiate the module, touch linear memory, free strings,
  or call raw exports.
- The low-level ABI is private to the package and may change whenever the
  package and the Zig side change together.

## 2. Integer widths and identity

| Concept | ABI width | TypeScript type |
| --- | --- | --- |
| Model / instance handle | `u32` | `number` (opaque, internal) |
| Express ID | `u64` | `bigint`, `BigUint64Array` |
| Dense entity index | `u32` | `number`, `Uint32Array` |
| Stored IFC type ID | `u16` (promoted to `u32` at call boundaries) | `number`, `Uint16Array` |
| Byte pointer, offset, length, count | `u32` | `number` |
| Vertex / index offsets and counts | `u32` (elements, never bytes) | `number` |
| Projected integer attribute | `i64` | `bigint`, `BigInt64Array` |
| Projected real attribute | `f64` | `number`, `Float64Array` |
| Vertex, matrix, bounds, colour data | `f32` | `number`, `Float32Array` |
| Model origin, `worldFromModel` | `f64` | `number`, `Float64Array` |
| Status code | `i32` | `number` (internal) |

Rules:

- Express IDs are the public IFC identity. They are sparse and must never be
  used as an array offset.
- `entityIndex` is dense, zero-based and stable for the lifetime of a model. It
  is the join key between render data and metadata.
- Numeric Express-ID arguments are accepted only when they are non-negative
  safe integers. Anything else must throw `IfcIntegerRangeError` rather than
  round.
- The generated schema must assert at build time that the type table fits in
  `u16`.
- `0xffffffff` is the `entityIndex` sentinel for "present but unresolvable".

## 3. Ownership

- Prepared-model render, metadata, and semantic-index typed arrays are **views
  into WASM linear memory** owned by the model. They are read-only by contract;
  JavaScript cannot enforce this, so mutation is undefined behaviour. Owned
  snapshots and copied binary attribute values instead use JavaScript-owned
  buffers and survive parser closure.
- `IfcPreparedModel` owns the prepared views. `dispose()` closes the underlying
  model and invalidates `renderData`, `metadata`, and the semantic relation
  index.
- `IfcRenderData`, `IfcMetadataTable`, and `IfcSemanticRelationIndex` are
  borrowed views with no independent disposal.
- A Three.js scene owns only its Three.js wrappers and GPU resources. It never
  owns WASM memory, so it must be disposed **before** the prepared model.
- `IfcEntity.rawLine()` returns a JavaScript-owned copy, never a view.
- Strings crossing the boundary are borrowed `(pointer, length)` UTF-8 spans.
  The ABI never returns an allocated NUL-terminated string and the package
  never frees one.
- Conversion chunks are copied synchronously into JavaScript-owned storage.
  `IfcConversionResult` contains `Blob`s that remain valid after the temporary
  model or runtime instance closes.

## 4. Preparation defaults

`prepare()` with no argument is equivalent to:

```ts
{
  render: {
    scopes: ['building'],
    subtractOpenings: true,
    coordinateToOrigin: true,
    includeBounds: true,
    includeNormals: true,
    includeSubtypes: true,
  },
  metadata: false,
  semanticIndex: false,
}
```

- `metadata: {}` builds identity columns (`entityIndices`, `expressIDs`,
  `typeIDs`) for all entities and no projected columns.
- `semanticIndex: true` builds the sparse semantic relation index. It is
  disabled by default.
- `semanticIndex: 'tolerant'` also builds the index, but skips relationships
  whose required subject aggregate is `$` and reports the skipped count.
- `render: false` disables render preparation.
- `render.expressIDs` and `render.entityTypes` select products before tessellation.
  Type names are unioned, then intersected with IDs and scopes. Render type filters
  include descendants by default; set `render.includeSubtypes: false` for exact
  types. Omitted filters are unrestricted; explicit empty lists select nothing.
  IDs accept lossless `bigint` values or safe integer numbers. Missing IDs/types
  match nothing; repeated IDs do not duplicate output. Dependencies, metadata
  projection and semantic indexes remain available independently of selection.
  Bounds/rebasing describe selected geometry; output retains batch ordering.
- Disabling render, metadata, and the semantic index together is invalid and
  throws `IfcInvalidArgumentError`. Semantic-only preparation is valid.
- `prepare()` may be called at most once per model. A second call throws
  `IfcInvalidStateError`.
- `metadata.includeSubtypes: true` expands a non-empty metadata `entityTypes` filter. With no
  entity-type filter, all entities are already selected and the option is a
  documented no-op.
- Projection is strict: a present value incompatible with its generated scalar
  kind, or outside the target numeric range, fails the complete preparation.
  Such values are not silently converted to absence. The diagnostic identifies
  the offending Express ID and dense entity index.
- If a requested scalar attribute is valid for the selected schema subtree but
  none of the exact entity types occurring in the file declares it, preparation
  publishes a correctly typed all-absent column. This keeps attributes such as
  `PredefinedType` and `Tag` stable across sparse IFC2X3 and IFC4 exports.
  Unknown, aggregate, and heterogeneous attributes still fail the projection.

## 5. Model state machine

Geometry conversion accepts `geometry.expressIDs`, `entityTypes` and
`includeSubtypes` with the same intersection and dependency rules as render
preparation. The additive `slopifc_wasm_convert_selected` export takes the
existing conversion arguments followed by an aligned u64 ID pointer and u32
count. A zero count explicitly selects none; the original conversion entrypoint
selects all scoped products. IFC/JSON reject selection. Transfer buffers use
`slopifc_wasm_ids_alloc/free`, survive any memory growth during conversion and
are freed on success or failure. Output chunks remain JavaScript-owned, and the
model stays open. Empty STEP/GLB retains the no-geometry error. This changes no
descriptor layout or existing export signature.

On a model with committed entity edits, IFC/JSON conversion and
`slopifc_wasm_query_analytic` read the committed revision through a call-scoped
pin. A lossless projection is parsed from the live header and records in saved
order, so the bytes and JSON equal the same call on a save and reopen. A
committed header stamp alone takes the same path, as validation does: the
saved FILE_NAME, and the encoding JSON reports, can differ from the base. An
empty analytic selection reads nothing and returns
`{"format_version":1,"products":[]}`, where an edited model was refused
before. Geometry formats read only the header's schema, so a header-only stamp
keeps the base projection; with changed records, geometry formats and reported
conversion keep the `invalid_state` overlay refusal until the worker geometry
route lands. A staged transaction keeps the existing refusal for every
format.

Reported conversion uses the optional `slopifc_wasm_convert_reported` export:
the original conversion arguments followed by an aligned u64 ID pointer, u32
count, u32 diagnostic mode (`1` best effort, `2` strict), u32 record capacity,
and an output `Span` for JSON. Null IDs with zero count select all; non-null IDs
with zero count select none. Only geometry formats accept diagnostics.
The report span is initialized to empty and may contain owned bytes even when
conversion fails. The host copies/decodes those bytes, then calls
`slopifc_wasm_report_free(ptr, len)` with the exact returned span exactly once,
including on conversion or host-decoding failure. This returns the allocation
to the reusable heap; the source-only `slopifc_wasm_free` must not be used.
Reports retain no model state. Error counts describe work observed before
failure, potentially only a model prefix, and do not indicate a produced file.
Both optional exports pass through the same trap guard as the existing exports;
a trapped instance is discarded rather than re-entered for cleanup.

```text
open ──prepare()──▶ preparing ──seal──▶ sealed ──close()──▶ closed
  │                     │                  │                   ▲
  └─────────────────────┴──────────────────┴───────close()─────┘
```

| State | Allocation allowed | Views exposed | Legal ABI calls |
| --- | --- | --- | --- |
| `open` | yes | none | metadata queries, `convert`, `prepare`, `close` |
| `preparing` | yes | none | preparation calls only (package-internal) |
| `sealed` | no | yes | read-only descriptor, semantic-index and lazy-value calls, `close` |
| `editing` (`4`) | yes | owned JS semantic columns only | lazy entity reads, editing index rebuild/release, `close` |
| `closed` | no | none (detached) | none |

- No persistent typed-array view is exposed before the model is `sealed`.
- In `sealed` state every exported function is allocation-free and must not
  grow memory. The package records `memory.buffer` identity when it creates
  views and asserts it is unchanged in development builds.
- A failed `prepare()` leaves the model `closed`.
- Any call on a `closed` model throws `IfcClosedModelError`.
- Any call in a state that does not permit it throws `IfcInvalidStateError`.

### Editing a rendered session (additive lifecycle exports)

`session.enterEditing({ anchors: 'owned' })` is an explicit, once-only
`sealed -> editing` transition. The session must have completed its owned
snapshot copy. Preparation and pending identity/property queries finish first;
an active geometry iterator is rejected. Local sessions use a FIFO barrier and
workers use the existing dispatcher queue. Snapshot readiness is independent
of the borrowed prepared wrapper. Sessions that never enter editing retain the
sealed contract above.

The host builds a sorted owned table (u64 product IDs, three f64 coordinates,
u8 presence; 33 bytes/product) before releasing the projection and render
origin. These are anchors of rendered revision zero, including while geometry
is stale. `anchors: 'none'` permits undefined anchors; `retain-projection` keeps
the base projection and its 24-byte origin as a fallback. If that native
accessor becomes blocked by an overlay, the optional anchor is undefined and
identity/property resolution continues.

Before calling `slopifc_wasm_edit_enter(handle, retain_projection: u32)`,
the host copies all four semantic columns. `retain_projection` is 0 or 1.
The host invalidates the prepared wrapper without closing the model and revokes
its memory guard and ranges. The export frees native render/metadata storage,
diagnostics, both semantic-index owners and, unless retained, the projection.
The host then calls `memory.grow(0)` after all borrowers have drained, physically
detaching borrowed arrays even without allocation growth. Guarded methods throw
`IfcClosedModelError`; owned historical snapshots stay readable. Direct indexing
of an owned historical typed array is not a revocable method.

`slopifc_wasm_edit_index(handle, mode: u32)` accepts editing models only:
0 releases all native index owners, 1 rebuilds strict semantics and 2 rebuilds
tolerant semantics. Building dispatches to the immutable record source or the
overlay semantic source. The existing semantic descriptor getter accepts editing
models while the index exists; its borrowed lifetime ends at release/rebuild.
The host copies and validates the four columns with the current slot high-water,
then releases the native index. No WASM views escape into the editing resolver.
These exports change no descriptor layout or existing signature.

Revision refresh is internal to the owning session queue; callers cannot supply
revision IDs or row counts. Native edit summaries are the only revision source,
and live counts/slot high-water are read and validated from the native model.
Native revision tracking is separate from host wrapper/cache generations.
Revision IDs increase monotonically, including undo/redo. Every revision clears
element/definition/quantity/material/unit caches and revokes entity wrappers,
selections, streaming cursors and the old owned semantic wrapper. A semantic
change discards the index immediately and rebuilds it lazily on the next rich
element query; identity-only queries remain ready. Unchanged semantics get a
fresh revocable wrapper. Memory-buffer generation, index-generation token and
model revision are independent; growth is never used as an invalidation proxy.
Close revokes the current owned wrapper too.

Worker requests `enterEdit` and `changeSummary` implement these operations.
`session.commit(edits)` and the `commit` worker message accept one atomic batch
of `{ expressID, attribute, value }` typed attribute updates. The host encodes
the full batch before beginning a native transaction; the owning queue stages
and commits it without exposing a pending transaction across requests. `undo`
and `redo` call the core history API. Each returns `{ editing, change }`, where
the change is the core summary with current live counts/slot high-water; it
invalidates caches and triggers lazy semantics through the internal refresh.
`getChangeSummary()` (a payload-free `changeSummary` request) reads the latest
native publication summary. Touched IDs retain lossless bigint values; revision
IDs must fit the session's safe-integer representation. A successful native
publication followed by a host refresh failure closes the model to prevent
stale reads. Failed staged batches abort without publishing. Create/delete/save
messages and higher-level schema/property helpers remain deferred.
All session responses carry revision IDs;
host cache entries carry their response revision and reject older responses.
Error responses bypass revision filtering: they never populate caches, and a
worker teardown must reach the host even after its revision has been reset.
Empty commits return the same revision with empty touched IDs and false change
flags, rather than repeating the preceding transaction's change payload.
One-shot compatibility messages retain their existing shape.

`geometry_affecting_changed` / `geometryChanged` retains its ABI name and bit and
means anything that can change what the viewer renders: shape, placement,
voids/openings, units/scale and appearance (colour, transparency, styles and
material association). It is conservative: false positives are allowed. The
single subtype-aware dependency set is `edit/render_dependencies.zig`; see
[the complete classification](plans/ifc-write-edit-m1/overlay-core.md#change-summary-classification-review-round-2).
Products compare placement/representation attributes; projects/contexts compare
`UnitsInContext` and `RepresentationContexts`. Textual Name/Tag/GlobalId/
description-only edits and property edits stay false. Grids also compare U/V/W
axis references and storeys compare elevation for viewer grid/level snapshots;
their parent/structure relationships invalidate rendering conservatively.
`IfcSIUnit.Name` is a
physical-unit enum, so its changes stay true. Resource creation/deletion and
undo/redo preserve the same render invalidation flags. The historical owned
snapshot and anchors still describe the rendered revision until the viewer
regenerates them; this flag does not perform a render rebuild itself. ABI stays 10.

## 6. Close and detachment sequence

`close()` is idempotent. It must, in order:

1. call the model's allocation-free ABI close/deinit operation;
2. call `memory.grow(0)` to replace the memory buffer and detach every
   previously exposed view;
3. drop all package references to the instance, the memory and the replacement
   buffer.

After close, every retained consumer view must satisfy `byteLength === 0`.
Without step 2 a consumer-held typed array would keep the model's entire old
linear-memory buffer alive.

Step 3 also covers package objects the caller may keep: a closed model, a
disposed prepared model and a disposed session must not retain the instance,
the `WebAssembly.Memory` or any table built on its views. V8 links even a
detached WASM buffer back to its `WebAssembly.Memory`, so every retained view
keeps the whole memory alive. The views a caller still holds, including
`prepared.renderData`, do the same until the caller drops them.

`IfcPreparedModel.dispose()` and `model.close()` both run this sequence and are
idempotent and mutually safe to call in either order.

## 7. Status codes and error reporting

Package edit failures expose `IfcError.code: IfcEditErrorCode` and owned,
operation-specific entity/attribute/property context. Property-edit failures
identify their zero-based `requestIndex`, requested `propertyId` and
`propertySetId` in the native diagnostic. Entity lookup reports the actual missing
ID. Hosts attach request metadata only by that index; batch-wide failures
without an attributed request never fall back to the first or last request.
`property_not_in_set` distinguishes an existing nonmember from `unknown_entity`. The stable code union and
recovery table are documented in [Editing](../packages/wasm/README.md#edit-errors).
Worker serialization retains these fields, independently of the human message
and minified class name. Attribute write failures carry names and expected/received
kinds from the core; OOM exposes `requestedBytes` (zero if unknown). Entity ID
inputs throughout editing accept positive safe integer numbers or u64 bigints.

Every model operation returns `i32`. Out-values are written through
caller-supplied pointers. The three bootstrap exports
`slopifc_wasm_abi_version()`, `slopifc_wasm_scratch_ptr()` and
`slopifc_wasm_scratch_len()` return `u32` directly because the host needs them
before it has an address for an out-value. The scratch block is instance-local,
8-byte aligned, and is never part of a public persistent view.

| Code | Name | Mapped error |
| --- | --- | --- |
| `0` | `OK` | — |
| `-1` | `ERR_INVALID_HANDLE` | `IfcInvalidStateError` |
| `-2` | `ERR_INVALID_STATE` | `IfcInvalidStateError` |
| `-3` | `ERR_INVALID_ARGUMENT` | `IfcInvalidArgumentError` |
| `-4` | `ERR_OUT_OF_MEMORY` | `IfcOutOfMemoryError` |
| `-5` | `ERR_PARSE` | `IfcParseError` |
| `-6` | `ERR_UNSUPPORTED_PROJECTION` | `IfcUnsupportedProjectionError` |
| `-7` | `ERR_RANGE` | `IfcIntegerRangeError` |
| `-8` | `ERR_ABI_VERSION` | `IfcAbiVersionError` |
| `-9` | `ERR_INTERNAL` | `IfcAbiError` |
| `-10` | `ERR_CONVERSION` | `IfcConversionError` |
| `-11` | `ERR_GEOMETRY` | `IfcGeometryError` |

Render preparation rejects unsupported boolean operators/operands, malformed
boolean input, cycles, and trees of more than 65,536 nodes with `ERR_GEOMETRY`.
The error message identifies the reason. Geometry conversion reports these
reasons through `ERR_CONVERSION`. A boolean difference that removes the whole
solid is a successful empty result; it does not restore the first operand.

On a non-zero status the package reads a borrowed message span through the
error accessor and includes it in the thrown error. The message is valid until
the next ABI call on the same instance. If the accessor itself fails, the
package reports the original status without a message; it never decodes the
scratch block that the accessor did not fill.

Generated schema tables match the `FILE_SCHEMA` values
`IFC2X3`, `IFC2X3TC1`, `IFC4`, `IFC4ADD2`,
`IFC4ADD2TC1`, and `IFC4X3_ADD2`, compared case-insensitively. For other
declarations every type is opaque. Such models support positional reads,
exact type queries and validation, which reports an unsupported schema at
binding. Schema-dependent operations such as preparation and editing fail
with `ERR_PARSE`. A supported schema can also contain opaque extension types.

### 7.1 Memory layout

The artifact is a position-independent wasm32 library, so the host chooses
`__memory_base`, `__stack_pointer` and the initial memory size. The package
uses a stack-first layout:

- `[0, 1 MiB)` is the Zig shadow stack. `__stack_pointer` starts at 1 MiB and
  grows down.
- Static data starts at `__memory_base` = 1 MiB (rounded up to the alignment
  in `dylink.0`). Its size is the `memorysize` from the `dylink.0` mem_info
  subsection. The initial memory is the smallest page count that holds both
  (21 pages for the current build). `initialMemoryPages` below that is
  raised to it; `maximumMemoryPages` below it throws
  `IfcInvalidArgumentError` stating the minimum.
- The Zig allocator grows memory for every other allocation.
- Without `maximumMemoryPages`, the maximum is 65,535 pages, so the top 64 KiB
  of the 4 GiB address space is never mapped.

A stack overflow wraps `__stack_pointer` below 0, just under 2^32, and the next
frame access traps because that page is never mapped. It cannot overwrite
static data. A caller that sets `maximumMemoryPages: 65536` gives that guard up
once memory reaches exactly 4 GiB. The function table is sized from the
`dylink.0` `tablesize`, with at least 64 entries.

### 7.2 Traps

A WebAssembly trap, or an engine stack overflow, unwinds out of an export
without running Zig's cleanup. `__stack_pointer`, allocator state and model
state are then undefined. The package therefore:

- throws `IfcAbiError` naming the export, with the engine error as `cause`;
- closes the model without calling `slopifc_wasm_close` or any other export,
  and detaches its views with `memory.grow(0)`;
- throws `IfcAbiError` for every later call on that model or instance;
- disposes the local or worker session. The worker reports the trap with an
  `instanceFault` flag, so the host restores `IfcAbiError` and disposes too.

`TypeError` from argument conversion is raised before WASM runs and does not
poison the instance.

## 8. Descriptor layout rules

- All descriptors live in WASM linear memory and are read with a `DataView`.
- All scalar fields are **little-endian**.
- All descriptor structs are 4-byte aligned and contain only `u32` fields.
- A column is described by a `Span`:

  ```text
  offset 0: ptr u32   // byte offset into linear memory
  offset 4: len u32   // ELEMENT count, never a byte count
  ```

- `ptr === 0 && len === 0` means the column is absent. `ptr === 0 && len > 0`
  is invalid.
- `ptr` must be a multiple of the element's byte size (1, 2, 4 or 8). The
  decoder validates alignment and that `ptr + len * elementSize` is within the
  memory buffer; otherwise it throws `IfcAbiError`.
- Persistent render and metadata descriptors are owned by the model and valid
  only while it is `sealed`. Bootstrap and conversion descriptors are decoded
  synchronously before the scratch block is reused.

### 8.1 Render descriptor (280 bytes)

| Offset | Field | Kind | Elements |
| --- | --- | --- | --- |
| 0 | `abiVersion` | `u32` | — |
| 4 | `descriptorSize` | `u32` | must equal 280 |
| 8 | `featureFlags` | `u32` | — |
| 12 | `vertexStride` | `u32` | 3 for positions, 6 for interleaved positions and normals |
| 16 | `vertexData` | span `f32` | absent in version 2 |
| 24 | `indices` | span `u32` | absent in version 2 |
| 32 | `geometryCount` | `u32` | — |
| 36 | `instanceCount` | `u32` | — |
| 40 | `batchCount` | `u32` | — |
| 44 | `materialCount` | `u32` | — |
| 48 | `entityCount` | `u32` | — |
| 52 | `reserved0` | `u32` | must be 0 |
| 56 | `geometryVertexOffsets` | span `u32` | `geometryCount` |
| 64 | `geometryVertexCounts` | span `u32` | `geometryCount` |
| 72 | `geometryIndexOffsets` | span `u32` | `geometryCount` |
| 80 | `geometryIndexCounts` | span `u32` | `geometryCount` |
| 88 | `geometryBounds` | span `f32` | `geometryCount * 6`, optional |
| 96 | `geometryRepresentationItemIDs` | span `u64` | `geometryCount` |
| 104 | `instanceGeometryIndices` | span `u32` | `instanceCount` |
| 112 | `instanceMaterialIndices` | span `u32` | `instanceCount` |
| 120 | `instanceEntityIndices` | span `u32` | `instanceCount` |
| 128 | `instanceMatrices` | span `f32` | `instanceCount * 16` |
| 136 | `instanceFlags` | span `u8` | `instanceCount` |
| 144 | `batchGeometryIndices` | span `u32` | `batchCount` |
| 152 | `batchMaterialIndices` | span `u32` | `batchCount` |
| 160 | `batchInstanceOffsets` | span `u32` | `batchCount` |
| 168 | `batchInstanceCounts` | span `u32` | `batchCount` |
| 176 | `batchFlags` | span `u8` | `batchCount` |
| 184 | `materialRgba` | span `f32` | `materialCount * 4` |
| 192 | `materialNameData` | span `u8` | UTF-8 pool bytes |
| 200 | `materialNameOffsets` | span `u32` | `materialCount + 1` |
| 208 | `entityExpressIDs` | span `u64` | `entityCount` |
| 216 | `entityTypeIDs` | span `u16` | `entityCount` |
| 224 | `modelOrigin` | span `f64` | 3 |
| 232 | `worldFromModel` | span `f64` | 16 |
| 240 | `modelBounds` | span `f32` | 6 |
| 248 | `vertexChunks` | span `Span` | vertex chunk count |
| 256 | `indexChunks` | span `Span` | index chunk count |
| 264 | `geometryVertexChunkIndices` | span `u32` | `geometryCount` |
| 272 | `geometryIndexChunkIndices` | span `u32` | `geometryCount` |

The decoder validates every element count against the counts above and throws
`IfcAbiError` on a mismatch.

Semantics:

- Each `vertexChunks` entry contains `px, py, pz` when `vertexStride` is 3,
  or interleaved `px, py, pz, nx, ny, nz` when it is 6.
- Geometry offsets and counts are chunk-local vertices and indices, never bytes.
- `geometryVertexChunkIndices` and `geometryIndexChunkIndices` select the
  corresponding chunk. Indices are rebased to that chunk's vertex pool.
- Bounds are `minX, minY, minZ, maxX, maxY, maxZ`.
- Matrices are 4x4 **column-major**, 16 floats per instance, directly usable as
  an `InstancedBufferAttribute`.
- `worldFromModel` is 16 column-major `f64` values; `modelOrigin` is the
  `f64` rebasing origin in the model's own CRS.
- Coordinates are IFC Z-up in model units (metres after unit normalisation).
  Y-up conversion belongs to the Three.js adapter's root transform.
- Material name offsets have `materialCount + 1` entries.

Instance and batch flag bits:

| Bit | Name | Meaning |
| --- | --- | --- |
| `0x01` | `MIRRORED` | placement determinant is negative |
| `0x02` | `TRANSPARENT` | material requires a transparent pass |
| `0x04` | `NO_INSTANCING` | must be drawn as an ordinary `Mesh` |
| `0x08` | `HIDDEN` | not renderable by default |
| `0x10` | `FACE_CONTINUATION` | another colour partition of the preceding geometry, with the same ordered entity IDs and placement matrices |

Batch flags are the flags shared by every instance in the batch.
Keep colour partitions adjacent when copying render tables. Clash detection
joins each continuation to its preceding partition to test the entire shell.

### 8.2 Metadata descriptor (48 bytes)

| Offset | Field | Kind | Elements |
| --- | --- | --- | --- |
| 0 | `abiVersion` | `u32` | — |
| 4 | `descriptorSize` | `u32` | must equal 48 |
| 8 | `rowCount` | `u32` | — |
| 12 | `columnCount` | `u32` | — |
| 16 | `entityIndices` | span `u32` | `rowCount` |
| 24 | `expressIDs` | span `u64` | `rowCount` |
| 32 | `typeIDs` | span `u16` | `rowCount` |
| 40 | `columns` | `u32` | byte offset of a `columnCount`-long array of column descriptors |
| 44 | `reserved0` | `u32` | must be 0 |

`columns` must be 4-byte aligned. It is `0` only when `columnCount === 0`.

### 8.3 Column descriptor (56 bytes)

| Offset | Field | Kind |
| --- | --- | --- |
| 0 | `kind` | `u32` |
| 4 | `flags` | `u32`, must be 0 in version 1 |
| 8 | `name` | span `u8` (UTF-8, not NUL-terminated) |
| 16 | `present` | span `u8`, `rowCount` entries, 0 or 1 |
| 24 | `values` | span, see below |
| 32 | `aux0` | span, see below |
| 40 | `aux1` | span, reserved, must be absent |
| 48 | `reserved0` | `u32`, must be 0 |
| 52 | `reserved1` | `u32`, must be 0 |

| `kind` | Name | `values` | `aux0` |
| --- | --- | --- | --- |
| 1 | `number` | `f64`, `rowCount` | absent |
| 2 | `integer` | `i64`, `rowCount` | absent |
| 3 | `ref` | `u64` Express IDs, `rowCount` | `u32` entity indices, `rowCount` |
| 4 | `utf8` | `u8` byte pool | `u32` offsets, `rowCount + 1` |

- Enums are `utf8` columns.
- Values whose `present` byte is 0 are unspecified and must not be read.
- Offsets are non-decreasing and the last one equals the pool length.
- Unknown attributes, aggregates, compound typed values and heterogeneous
  scalar kinds are rejected during preparation with
  `ERR_UNSUPPORTED_PROJECTION`; they are never stringified or silently dropped.

### 8.4 Model info descriptor (32 bytes)

| Offset | Field | Kind |
| --- | --- | --- |
| 0 | `abiVersion` | `u32` |
| 4 | `descriptorSize` | `u32`, must equal 32 |
| 8 | `state` | `u32`, the section 5 state discriminant |
| 12 | `entityCount` | `u32`, live entities |
| 16 | `sourceByteLength` | `u32` |
| 20 | `schema` | span `u8`, borrowed UTF-8 |
| 28 | `slotHighWater` | `u32`, exclusive stable row bound; may exceed live count |

State discriminants are `0=open`, `1=preparing`, `2=sealed`, `3=closed`.

### 8.5 Lazy value descriptor (56 bytes)

| Offset | Field | Kind |
| --- | --- | --- |
| 0 | `kind` | `u32` |
| 4 | `childCount` | `u32`, lists and typed wrappers only |
| 8 | `integer` | `i64` |
| 16 | `real` | `f64` |
| 24 | `text` | span `u8` |
| 32 | `expressID` | `u64` |
| 40 | `entityIndex` | `u32` |
| 44 | `flags` | `u32`; bit 0 marks a validated small flat aggregate, other bits must be 0 |
| 48 | `bitLength` | `u64`, binary values only |

Kinds are `0=omitted`, `1=derived`, `2=integer`, `3=real`, `4=string`,
`5=enum`, `6=ref`, `7=list`, `8=typed`, `9=binary`. Only the fields belonging
to the selected kind are meaningful. Reference values use the unresolved
`entityIndex` sentinel from section 2. Lists and typed wrappers are traversed
with an allocation-free path of `u32` child indices; the package materializes
only the one JavaScript `IfcValue` the caller requested.

String and enum text may point directly into the owned source. STEP strings
that require unescaping use one instance-local decode buffer and are valid
until the next ABI call, so the package decodes them to a JavaScript string
immediately. Typed-wrapper names and source-line spans remain borrowed from the
model source.

For binary values, `text` is a borrowed byte span rather than UTF-8 text and
`bitLength` records the number of significant bits. The package copies it into
a `Uint8Array` before the next ABI call.

### 8.6 Conversion info descriptor (48 bytes)

| Offset | Field | Kind |
| --- | --- | --- |
| 0 | `abiVersion` | `u32` |
| 4 | `descriptorSize` | `u32`, must equal 48 |
| 8 | `format` | `u32` |
| 12 | `stepMode` | `u32`, 0=none, 1=faceted B-Rep, 2=tessellated |
| 16 | `mainBytesLow` | low `u32` of output byte length |
| 20 | `mainBytesHigh` | high `u32` of output byte length |
| 24 | `sidecarBytesLow` | low `u32` of OBJ MTL byte length |
| 28 | `sidecarBytesHigh` | high `u32` of OBJ MTL byte length |
| 32 | `attempted` | `u32` geometry product count |
| 36 | `exported` | `u32` geometry product count |
| 40 | `skipped` | `u32` geometry product count |
| 44 | `reserved0` | `u32`, must be 0 |

Formats are `1=ifc`, `2=json`, `3=obj`, `4=step`, `5=dxf`, and `6=glb`. IFC is the
lossless STEP re-emission path; STEP is the geometry export path. OBJ emits its
main file on stream 0 and MTL sidecar on stream 1. Other formats emit only
stream 0.

Conversion is legal only while the model is open. The conversion flag word
uses `0x01=building`, `0x02=analytical`, `0x04=void`, and `0x08=subtract
openings`. Geometry formats require at least one scope. IFC and JSON reject all
geometry flags.

The module imports `env.slopifc_wasm_emit(stream, ptr, len) -> i32`. The package
copies the referenced bytes before returning zero. A non-zero callback result
causes normal Zig error unwinding and `ERR_CONVERSION`; JavaScript exceptions
are retained by the package and never thrown through the WASM import.

### 8.7 Semantic relation index descriptor (56 bytes)

| Offset | Field | Kind | Elements |
| --- | --- | --- | --- |
| 0 | `abiVersion` | `u32` | — |
| 4 | `descriptorSize` | `u32` | must equal 56 |
| 8 | `featureFlags` | `u32` | known mask `0x1f` |
| 12 | `subjectCount` | `u32` | — |
| 16 | `edgeCount` | `u32` | — |
| 20 | `skippedOmittedSubjectCount` | `u32` | relationships skipped by tolerant mode |
| 24 | `subjectEntityIndices` | span `u32` | `subjectCount` |
| 32 | `edgeOffsets` | span `u32` | `subjectCount + 1` |
| 40 | `targetEntityIndices` | span `u32` | `edgeCount` |
| 48 | `edgeKinds` | span `u8` | `edgeCount` |

The feature bits are `0x01=property and quantity definitions`,
`0x02=material assignments`, `0x04=type assignments`, `0x08=spatial
containment`, and `0x10=aggregation`. The current ABI builds all families and sets
the full `0x1f` mask. Readers reject unknown feature bits and edges belonging
to a family absent from the mask.

Edge-kind wire values are `0=property definition`, `1=quantity definition`,
`2=material assignment`, `3=type assignment`, `4=spatial container`, and
`5=aggregate parent`. Subjects are strictly increasing dense entity indices.
Each subject owns a non-empty edge range sorted and deduplicated by kind and
target. Offsets start at zero, are strictly increasing, and end at
`edgeCount`; every subject and target must be within the model entity count.

A built empty index has empty subject, target, and kind spans and one `u32`
edge-offset entry containing zero. This distinguishes it from an index that
preparation did not request. The descriptor and every column borrow sealed
model memory and detach when the prepared model is disposed.

### 8.8 Memory statistics descriptor (76 bytes)

| Offset | Field | Kind |
| --- | --- | --- |
| 0 | `abiVersion` | `u32` |
| 4 | `descriptorSize` | `u32`, must equal 76 |
| 8 | `wasmPagesCurrent` | `u32` |
| 12 | `wasmPagesHighWater` | `u32` |
| 16 | `sourceBytes` | `u32` |
| 20 | `ownedSourceBytes` | `u32` |
| 24 | `recordIndexBytes` | `u32` |
| 28 | `expressIdWidth` | `u32` |
| 32 | `entityCount` | `u32` |
| 36 | `prepareScratchHighWaterBytes` | `u32` |
| 40 | `sharedCacheRetainedBytes` | `u32` |
| 44 | `sharedCacheHits` | `u32` |
| 48 | `sharedCacheMisses` | `u32` |
| 52 | `sharedCacheEvictions` | `u32` |
| 56 | `renderDataBytes` | `u32` |
| 60 | `renderCapacityBytes` | `u32` |
| 64 | `semanticIndexRetainedBytes` | `u32` |
| 68 | `semanticEdgeCount` | `u32` |
| 72 | `historyBytes` (Zig `reserved0`) | `u32`, saturating retained edit history bytes |

`semanticIndexRetainedBytes` counts the retained semantic CSR columns, not
temporary builder allocations. Both semantic fields are zero when the index
was not requested. A built empty index has zero edges but retains its required
one-entry offset column.

### 8.9 Runtime exports

The version-10 runtime surface is rooted at `slopifc_wasm_*`:

- bootstrap ABI version and scratch-block discovery;
- source allocation/free and ownership-transferring open;
- model info, prepare, render/metadata/semantic descriptors and idempotent
  close;
- chunked IFC/JSON/OBJ/STEP/DXF/GLB conversion while open;
- memory stats for WASM pages, source/index bytes, preparation scratch, shared
  cache behavior, and render payload/capacity bytes;
- dense-index, Express-ID, GUID, generated type, exact-type and subtype-aware
  selection lookups;
- pending metadata-projection type/attribute configuration;
- raw source-line, attribute-count/name and lazy typed-value access;
- borrowed last-error span access.

An instance accepts one successful open. Source ownership transfers to the ABI
on every open attempt. Known type IDs are stable indices into the selected generated
IFC2X3, IFC4, or IFC4X3 ADD2 entity table, including abstract types with no
exact instance in the file. `type_count` includes the generated table
(653 for IFC2X3, 776 for IFC4, 876 for IFC4X3 ADD2, zero for unbound models)
and one additional ID per distinct opaque type present in the file.
Projection configuration copies its inputs while the model is open; `prepare`
materialises the requested rows and scalar columns before sealing. An
`ERR_UNSUPPORTED_PROJECTION` denotes an unsupported/heterogeneous scalar shape;
`ERR_RANGE` denotes a value outside the ABI numeric representation. Either
failure is terminal and the package closes the model.

The additive `slopifc_wasm_prepare_selected(handle, flags, ids, count)` entrypoint
borrows an aligned u64 ID buffer for the call and filters render products only.
It requires the render flag; a zero count selects nothing. The original prepare
entrypoint remains unfiltered. `slopifc_wasm_type_selection_ids` fills a caller
buffer in source order, sized by `slopifc_wasm_type_selection_count`; a short
buffer returns `ERR_RANGE` without partial output. Temporary ID transfers use
`slopifc_wasm_ids_alloc(count, out_ptr)` / `slopifc_wasm_ids_free(ptr, count)`
and the instance's heap. Release each buffer with its original count. The
package frees these buffers before publishing sealed views.
ID allocation requires an open or editing model; freeing a transfer after sealing cannot
grow memory or detach borrowed views. ID transfers use the current module ABI
(version 10); their transfer wire layouts do not change.

The additive, allocation-free `slopifc_wasm_base_rows(handle, out)` borrows the
unedited base model's row columns for host-built indices. It is legal while
open, sealed or editing and writes a 20-byte, 4-byte-aligned descriptor:

| Offset | Field | Type |
|---|---|---|
| 0 | `available` | `u32`: 1 for the base model, 0 while an edit overlay exists |
| 4 | `typeIds` | `Span` of `u16`, one generated type ID per entity row |
| 12 | `expressIds` | `Span` of `u32`, one Express ID per row; absent when the file needs u64 IDs |

Both spans are absent when `available` is 0. The views are invalidated by any
memory growth and by close; hosts copy what they keep before the next call that
may allocate. Modules without the export keep the per-row selection exports.
The package's `IfcEntitySelection.expressIDs()` returns the same type on either
path: a `Uint32Array` whenever every selected ID fits in `u32` (empty
selections, edited models and u64-ID files included), and a `BigUint64Array`
only when one exceeds `0xffffffff`.

The additive, allocation-free `slopifc_wasm_entity_string(handle, entityIndex,
attributeIndex, out)` is `slopifc_wasm_entity_value` with a one-element path,
reduced to a 12-byte, 4-byte-aligned descriptor: `kind` (`u32`, the lazy value
kind) at 0 and `text` (`Span`) at 4. `text` holds the decoded UTF-8 of a string
or enum, borrowed until the next ABI call, and is absent for other kinds. It is
legal in the same states and fails with the same statuses. Hosts without the
export decode the full value instead.

The `prepare` flag word uses `0x01=render`, `0x02=metadata`,
`0x04=includeSubtypes`, `0x08=building scope`, `0x10=analytical scope`,
`0x20=subtract openings`, `0x40=coordinate to origin`, and
`0x80=include geometry bounds`, `0x100=include vertex normals`, and
`0x200=semantic relation index`, `0x400=void scope`, and `0x800=tolerant
semantic relationships`. The void scope emits `IfcOpeningElement` and other
`IfcFeatureElementSubtraction` geometry. The tolerant bit is invalid without
the semantic-index bit. Render option bits are invalid without the
render bit, render preparation requires at least one scope bit, and at least
one of render, metadata, or semantic-index preparation must be selected.

## 9. Version negotiation

The ABI exports its version as a constant. The package checks it against
`SLOPIFC_WASM_ABI_VERSION` before decoding anything and throws
`IfcAbiVersionError` on a mismatch. Feature flags in the render descriptor
advertise optional columns; version 1 defines bit `0x01`
(`RENDER_FEATURE_BOUNDS`, geometry bounds present).

## 10. Build and artifact flow

```text
Zig source ─▶ zig build wasm ─▶ zig-out/wasm/slopifc.wasm ─▶ package build ─▶ packages/wasm/dist/slopifc.wasm
```

`zig build wasm` stays Zig-only and never writes into `packages/wasm/dist`. The
package build copies the artifact, emits JS and declarations, and verifies the
packed tarball contains JS, declarations and the WASM binary.

### Forward lazy value stream

ABI 11 moves the schema tables into the module: editing needs
`slopifc_wasm_edit_schema`, which earlier binaries do not export. Compare's
`StatsV1` is 80 bytes.

ABI 10 exposes raw editing through the private raw adapter and explicit session
editing transitions with typed attribute commit batches and undo/redo. An
unchanged sealed model retains its allocation-free read contract and refuses
mutation until it explicitly enters editing. See the
[raw edit ABI](plans/ifc-write-edit-m1/wasm-edit-abi.md) for signatures, save
ownership and failure behavior. The native Python C ABI (6), public .NET native
ABI (1) and geometry ABI (1) are independent and unchanged by this WASM bump.

ABI 9 adds `slopifc_wasm_value_cursor(handle, entity_index, attribute_index, out)`
and `slopifc_wasm_value_next(handle, cursor, out)`. The first initializes an
24-byte, 8-byte-aligned cursor: u32 `offset` at 0, `end` at 4,
`region` at 8, u32 `generation` at 12, and u64 `revision` at 16.
Region 0 addresses the immutable source; region n+1 addresses overlay arena
chunk n. Offsets are relative to that region. This is the ABI 10 layout.
The second advances that cursor and writes the existing 56-byte value descriptor.
It validates the handle, readable state, output alignment and source bounds.
Both calls allocate nothing and remain valid after sealing. Cursors are
host-owned and may be interleaved; they expire on commit, undo, redo or close.
The generation is 0 for the first successful open in an instance and increments
on each subsequent successful open; it is never reset by close. Exhaustion
refuses another open rather than reusing a generation. A mismatched generation
returns -2 with `value cursor is stale`, including after close/reopen at the same
revision. Unchanged empty commits and aborted transactions do not change the revision.

Scalar descriptors retain their existing meanings. List and typed descriptors
open an aggregate and have zero `child_count`; stream consumers append members
until kind 10 closes that aggregate. Kind 11 is a comma and kind 12 ends the
stream. Consumers validate separators and balanced aggregates. Text and binary
payloads remain borrowed until the next ABI call and must be copied before
advancing. The path-based value export remains available for individual lookups.
The package keeps scalar reads on the existing single-call path. ABI 9 uses
bit 0 of the value descriptor's flags word at byte offset 44, previously
reserved, to identify validated flat list/typed values with at most 16 scalar
children and 512 trimmed source bytes. Other bits are reserved. Only the
path-based export sets this flag; stream descriptors leave flags zero. Flagged
values use the original n+1 path calls, avoiding punctuation calls for common
coordinate tuples. Values containing a comment opener stay on the cursor path
to avoid legacy backwards comment trimming in path-based child lookup. The
native check validates the entire flat value, including
separators, and never flags nested containers. All other aggregates use the
forward stream and explicit JavaScript stack after one root classification,
without recursively rescanning nested subtrees or imposing a path limit.

Both lazy token paths accept all ASCII whitespace, including form-feed and
vertical tab, consistently with legacy lazy scalar reads. This is an opt-in
tokenizer mode and does not change the eager parser's whitespace contract.
# Additive geometry coverage reports

`slopifc_wasm_geometry_diagnostics(handle, mode, capacity)` configures reporting
while open: mode 0=off, 1=best effort, 2=strict; capacity is a u32 detail-record
limit (0=counters only). Off requires zero capacity. Enabled reporting requires
render preparation and cannot be configured twice. Existing prepare/selected
entrypoints and flags are unchanged. Strict rejection returns ERR_GEOMETRY.

`slopifc_wasm_geometry_report(handle, outSpan)` returns borrowed UTF-8 JSON after
preparation, including failed preparation, or an empty span when disabled.
The output is the existing aligned u32 `(offset,length)` Span. Bytes are owned
until close. Serialization happens before sealing; this getter never allocates
or grows memory. Before preparation it returns ERR_INVALID_STATE; if serialization
failed it returns ERR_OUT_OF_MEMORY without attempting allocation. See
[owned report adapters](geometry-report-bindings.md) for JSON semantics.

# Additive curve sampling options

`slopifc_wasm_curve_quality(handle, chordErrorMetres: f64, maxAngleRadians: f64,
maxSegments: u32)` configures the next render preparation while the model is
open. It validates finite positive error/angle, angle at most pi and a cap of at
least three before changing state. It allocates nothing and can be configured
only once. Calling it after configuration or sealing returns ERR_INVALID_STATE;
invalid values return ERR_INVALID_ARGUMENT. It requires the render prepare flag.
Existing entrypoints and descriptor layouts remain unchanged.

`slopifc_wasm_edit_live_curve_quality(handle, mode: u32, chordErrorMetres: f64,
maxAngleRadians: f64, maxSegments: u32)` is an additive export that configures
curve sampling for subsequent live-geometry and refresh calls (`live_prepare`,
`live_prepare_view`, `live_begin_batches`, `live_begin_stream`,
`refresh_scene_open`) while the model is open, sealed or editing without
mutating `slopifc_wasm_curve_quality` state. `mode` is 0 (legacy fixed-angle
sampling), 1 (adaptive sampling with validated error/angle/cap), or 2 (inherit
the model's `prepare()` curve quality). `slopifc_wasm_edit_enter` preserves any
configured `prepare()` curve quality.

JavaScript exposes `render.curveQuality: { chordErrorMetres, maxAngleRadians?,
maxSegments? }`, defaulting the optional angle/cap to 0.1/4096. Omission preserves
existing sampling. A segment-cap failure excludes its product with a
`resource_limit` record when diagnostics are off or best effort, and is
ERR_RANGE with strict diagnostics. Unit or unsupported-geometry losses follow the existing diagnostic policy.
The option applies to render preparation, snapshots and sessions; it does not
configure `convert()`. See [sampling limits](native-geometry.md#optional-curve-sampling-in-the-zig-core)
for the physical-unit contract and downstream cleanup/float32 limitations.

Batch handle slice (additive, ABI version 10 retained): optional exports
`slopifc_wasm_begin_batches(model, flags, ids, count, target_bytes)`,
`slopifc_wasm_next_batch(model, out_handle)`,
`slopifc_wasm_close_batch_iterator(model)`, and `slopifc_wasm_close_batch(batch)`.
Null IDs with zero count selects all; nonnull IDs with zero count selects none.
Next writes zero on exhaustion or error; its status distinguishes those cases.
Batch IDs are never reused. Close is idempotent, as for model close.
Returned batches own their storage independently of the model.

`slopifc_wasm_batch_descriptor_version()` returns the WASM ABI version (10),
and `slopifc_wasm_batch_descriptor_size()` returns 280. The allocation-free
`slopifc_wasm_batch_descriptor(batch, out)` writes the RenderDescriptor layout
above, including its WASM version and size. Its `vertex_data` and `indices`
spans are empty. The `vertex_chunks` and `index_chunks` spans have **zero pointers
and lengths equal to the chunk counts**; they are counts, not readable tables.
`feature_flags & 0x02` marks this count-only representation (bit `0x01`
continues to indicate bounds). This is an explicit exception to the ordinary
Span contract. Sealed-descriptor table decoders must not read these as tables.
Use `slopifc_wasm_batch_chunk(batch, kind, index, outSpan)` for each chunk:
kind 0 returns float32 vertex values and kind 1 returns u32 indices. Other
descriptor spans refer to the batch's owned tables. No native pointer/u64 span
layout is exposed. All output descriptors require natural alignment.

`slopifc_wasm_begin_batches_v1(model, flags, ids, count, options)` accepts a
4-byte-aligned, 28-byte input containing seven little-endian u32 fields:
`version` (1), `target_bytes`, `output_limit_bytes`, `scratch_limit_bytes`,
`context_limit_bytes`, `cache_limit_bytes`, and `mode` (0 best effort, 1 strict).
Flags and limits are validated before allocating the retained eager file projection.
Limits use the core producer contract; target must be positive and no larger
than the output limit, scratch/context limits must be positive, and cache must
not exceed context. The legacy begin entrypoint uses default limits and mode.
The eager parser projection and borrowed source are outside these limits; the
projection remains retained until model close, including after iterator close.

`slopifc_wasm_batch_memory_v1(model, out)` copies nine u32 counters, in order:
output peak, scratch current, scratch peak, context current, context peak,
cache current, consumer-pinned current, consumer-pinned peak, and control bytes.
The output requires 4-byte alignment; conversion overflow returns ERR_RANGE.
The iterator must still be open. Consumer-pinned storage includes all retained
batches, which can exceed the producer limits.

`slopifc_wasm_cancel_batches(model)` requests cooperative cancellation. A
single-threaded host can cancel between pulls, not interrupt a synchronous
`next_batch` call. Cancellation and producer-limit failures return ERR_GEOMETRY;
the report's failure field distinguishes them. Native terminal failures remain
terminal until the iterator is closed. Creating a new iterator resets cancellation.

`slopifc_wasm_batch_report_copy(model, outHandle)` allocates and serializes an
independent snapshot of the current counters, including after terminal errors.
It requires an open or editing model with an active iterator; after iterator close it returns
ERR_INVALID_STATE. Copy the report before closing the iterator.
`slopifc_wasm_batch_report_json(reportHandle, outSpan)` reads that snapshot without
allocation, and `slopifc_wasm_close_batch_report(reportHandle)` releases it
idempotently. Report and batch handles share a monotonic ID sequence; stale IDs
are never reused. Reports survive iterator and model close. Reports contain
aggregate counters only, with no detail records; observed/truncation fields
retain the core meaning for a zero-capacity detail buffer.

Begin, next, and report-copy operations require an open model and may grow
memory. Rejecting a sealed model happens before allocation. Full preparation
and curve-quality changes are rejected while an iterator is active. Descriptor,
chunk, report getters and owned-handle closes remain legal after model close.
Hosts must reacquire JS views after any allocation or copy data into JS-owned
buffers before advancing; owning a batch does not prevent WASM memory growth.

Consumers must probe these optional exports separately; existing required-export
probes remain unchanged. A batch adapter must require the complete lifecycle,
descriptor, options, counters, cancellation and report surface before enabling
support. Public TypeScript and worker adapters remain a following stage.


The WASM package includes the one retained parsed model projection in
`sharedCacheRetainedBytes` (live requested allocator bytes plus its file object).
The projection borrows the model source and is freed before it on close. It is
shared by geometry batches, render preparation, conversion and validation, and replaced
without overlap when switching geometry/lossless projection modes. Temporary
georeferencing dependency projections are not retained. The package's lazy JS
GUID index is host memory and is not included in this descriptor. Neither the
memory descriptor layout nor the ABI version changes.

Full-file operations during an active geometry iterator use a temporary full
projection so the borrowed compact projection remains valid; that temporary is
released before the operation returns. Without an active iterator, validation
reuses/promotes the model cache instead of retaining two full projections.

## Raw delete refusal (additive ABI 10)

Stage one or more Express IDs with `slopifc_wasm_edit_delete(handle: u32,
express_id: u64)` in an open transaction. If `slopifc_wasm_edit_commit` finds
a reference to a target in a surviving row, it aborts the transaction and returns
`invalid_argument` with last-error reason `EntityReferenced`.

Before staging a delete, or calling a property value or membership helper
(`slopifc_wasm_edit_properties` operations 1, 2 and 3), check that
`slopifc_wasm_edit_guarded_delete_version()` exists and returns at least 1.
Earlier ABI 10 binaries expose these functions but commit deletes without the
referrer guard.

Read the owned transaction diagnostic with
`slopifc_wasm_edit_delete_referrer(handle: u32, index: u32, out: *DeleteReferrer)`.
The zero-based index selects a row from the retained entries, in model slot order.
The first matching token supplies the target and its attribute position.
For a complex entity the type is the first component name and the attribute
position is unavailable.

| Byte offset | Field | Type |
| ---: | --- | --- |
| 0 | Referrer Express ID | u64 |
| 8 | Delete target Express ID | u64 |
| 16 | Zero-based attribute index, or `0xffffffff` when unavailable | u32 |
| 20 | Number of retained entries, at most 64 | u32 |
| 24 | Total number of live referrer rows | u32 |
| 28 | Reserved, zero | u32 |
| 32 | Borrowed UTF-8 entity type | Span |

Each 40-byte descriptor and the borrowed text can be copied immediately after
the refusal. The report is available until the next successful begin or model
close. The accessor returns `invalid_state` without a report and `range` for an
index past the retained entries.

### Delete index (additive ABI 10)

The delete check picks candidate rows from one of four routes and re-reads
every candidate, so each route reports the same referrers, totals and
attribute positions as a full scan:

1. The delete index, when ready.
2. The session reference index, when it covers every target.
3. The overlay alone, when every target is above the greatest base definition
   or reference ID. IDs reserved in the session always are, so deleting created
   entities never scans the base.
4. A full scan of every live row. Only this route increments `fallback_scans`.

Constructed bulk rows are kept out of both indexes because they refer only to
their own batch. A target inside a live batch adds that batch's rows to the
candidates.

`slopifc_wasm_edit_delete_index_v1(handle: u32, command: u32, rows: u32,
retained: u64, peak: u64, committed: u64, out: *DeleteIndexInfo) -> i32`
accepts open and editing models. Commands:

| Command | Effect |
| ---: | --- |
| 0 | Inspect. |
| 1 | Explicit step. Process at most `rows` base rows with the given budgets. |
| 2 | Cancel a build in progress. A ready index is kept. |
| 3 | Automatic step. Starts only when due; never steps an explicit build. |
| 4 | Release the index, its delta and any build. Automatic steps stay off until command 1. |

Steps (1 and 3) require `rows > 0` and return `invalid_state` while a geometry
batch iterator is open, without changing the build. Before the first
transaction the cache is held by the model and moves into the overlay on the
first begin. No command changes content, history, summary or revision.

The build stores one u32 offset per base row plus one u32 holder row per
resolved reference token. Every ID resolves through the model's own lookup.
It counts and then fills in two passes. When the byte-derived edge bound does
not fit the budget, an allocation-free measuring pass runs first. The index
pages come from the module's heap and return to it on release, cancel,
or model close, where body writes and saves can reuse them.
`retained` caps the final array bytes, `peak` the peak requested array bytes
and `committed` the page-rounded storage; `0xffffffffffffffff` is unlimited.
An explicit step that does not fit returns `out_of_memory` and leaves the
phase idle. A change in an explicit budget restarts the build. An explicit
step with unlimited budgets continues an automatic build in place.

An automatic build is due after eight full scans (six in native builds). Its
committed storage may use at most half of the remaining headroom, measured when
it starts. A refused automatic build reports `deferred` until another eight
full scans, doubling after each further refusal. When a build completes, its
delta is seeded from the then-current committed overlay. Commit, undo and redo
then stage the delta before publication. A change that adds no references
allocates nothing. If staging cannot allocate, the index is dropped and the
edit proceeds; automatic preparation is deferred as above.

`DeleteIndexInfo` is 64 bytes, 8-byte aligned:

| Byte offset | Field | Type |
| ---: | --- | --- |
| 0 | Phase: 0 idle, 1 measure, 2 count, 3 fill, 4 ready, 5 deferred, 6 released | u32 |
| 4 | Rows processed in the current pass | u32 |
| 8 | Total base rows | u32 |
| 12 | Automatic step due (0/1) | u32 |
| 16 | Build in progress, or ready index, started automatically (0/1) | u32 |
| 20 | Reserved, zero | u32 |
| 24 | Full-scan fallbacks | u64 |
| 32 | Retained array bytes | u64 |
| 40 | Peak requested array bytes | u64 |
| 48 | Committed page bytes | u64 |
| 56 | Delta bytes | u64 |

## Property helpers (additive ABI 10)

The optional exports below retain ABI 10 and use only the `slopifc_wasm_edit_*`
namespace. A missing export is reported when the method is called. Existing
Python C ABI 6 and .NET native ABI 1 loaders are unchanged.

`slopifc_wasm_edit_global_id(random: *const u8, length: u32, out: *[22]u8) -> i32`
requires exactly 16 input bytes. They are a big-endian 128-bit integer encoded
with alphabet `0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$`,
left-padded to 22 characters. The first character is `0` through `3`. No UUID
version/variant bits are overwritten and WASM supplies no entropy.

In TypeScript, `runtime.generateGlobalId(randomBytes?: Uint8Array): string`
works synchronously before opening a model and after closing it. It uses the
same encoding as `model.edit.generateGlobalId` without loading the model engine
or allocating model memory. This lets an exporter assign IDs before writing
cross-references between files.

```ts
const runtime = await createSlopIfc()
const id = runtime.generateGlobalId() // uses crypto.getRandomValues
const seed = new Uint8Array(16).fill(7)
runtime.generateGlobalId(seed) // "071mS71mS71mS71mS71mS7"
```

Both methods require exactly 16 bytes when supplied. Short inputs report
`insufficient_entropy`, and longer inputs or other input types report
`invalid_argument`. If host randomness is unavailable, omitting the input
reports `missing_entropy`. Both entropy errors include `requiredRandomBytes: 16`.

## Authoring helpers (additive ABI 10)

`slopifc_wasm_edit_create_model(schema: u32, timestamp: *const u8,
timestamp_length: u32, out_handle: *u32) -> i32` opens an empty Part 21
envelope through the usual model lifecycle. Schema IDs are 0 for IFC4, 1 for
IFC2X3 and 2 for IFC4X3_ADD2. The host supplies an extended ISO 8601 calendar
date and time with seconds and an optional time zone as UTF-8 bytes.

The other authoring calls take `(handle: u32, version: u32, input: *const u8,
length: u32)` and use a single compact v1 Value. Brackets denote Value lists.

| Export | Input Value | Additional output argument |
| --- | --- | --- |
| `slopifc_wasm_edit_bootstrap` | `[projectName, lengthPrefix?, [site, building, storey]?, [person, organization, application, applicationIdentifier, applicationVersion, timestamp]?, [timestamp, [authors...], originatingSystem]?, entropy, stableIds?, unitMask?]` | Pointer to nine aligned u64 Express IDs in order project, units, model context, Body context, Axis context, site, building, storey, OwnerHistory. Absent optional IDs are zero. |
| `slopifc_wasm_edit_storeys` | `[buildingRef, ownerHistoryRef?, [[name, elevationReal64]...], entropy]` | Pointer to aligned u64 Express IDs and a u32 output count equal to the number of input storeys. |
| `slopifc_wasm_edit_stamp_header` | `[timestamp, [authors...], originatingSystem]` | |
| `slopifc_wasm_edit_ensure_owner_history` | An OwnerHistory reference or `[userRef, applicationRef, timestamp]` | Pointer to an aligned u64 Express ID. |

Optional values use the omitted tag. OwnerHistory timestamps are integers in
Unix seconds. Header timestamps use the same format as create-model. Header
strings are limited to 256 characters each. Bootstrap consumes 16 binary bytes
for the project or 112 with spatial entities. Each call publishes through the
shared transaction path. To append a unit mask, supply the stable-ID boolean
first (false for random entropy). The integer mask uses bits 0 through 9
for kg, s, W, kPa, degrees Celsius, kN, kg/m3, m/s, W/m2K and m3/h in
that order. Other bits are invalid. Omitting the mask preserves the original
four project units.

Storey authoring consumes 16 entropy bytes per storey and 16 for the batch's
aggregate relationship. In the products builder, kind 8 denotes `IfcSpace`.
Space rows take an `IfcBuildingStorey` as the container and use
`IfcRelAggregates`. Product entropy includes one relationship block per
distinct (container, relationship kind) pair, in first appearance order.

`slopifc_wasm_edit_require_base(handle: u32) -> i32` preflights an open model
for immutable entity projections before setting preparation options. It
refuses active transactions, changed entity records, and a header stamp that
differs from the last acknowledged save; `slopifc_wasm_prepare` and
`slopifc_wasm_prepare_selected` apply the same header check, so preparation
can never seal an unsaved stamp. Other projection reads accept header-only
edits. IFC and JSON conversion include the committed header stamp.

`slopifc_wasm_edit_schema(handle: u32, out: *Span) -> i32` returns the model's
schema as JSON: `entities` (`NAME: [SUPERTYPE, {attribute: [index, category,
type]}]`, own attributes only), `wrappers` (category of each defined type that a
SELECT admits) and `enums` (literals). The span is empty for an unknown schema and
is otherwise released with `slopifc_wasm_report_free`.

`slopifc_wasm_edit_diff(handle: u32, baseline: u32, out: *Span) -> i32` returns
the v1 wire for entity-only differences. A changed `FILE_NAME` uses v2, which
adds a little-endian `u32` header-change flag after the baseline revision and
before the records. The flag is 1 when the header differs from the baseline.

## Triangle mesh authoring (additive ABI 10)

`slopifc_wasm_edit_triangle_meshes(handle, request, out) -> i32` borrows the
input columns for the duration of the call. It requires an open or editing model
without an active transaction. On success the entire batch is one committed
revision. On invalid input or allocation failure the live overlay and history
retain their previous revision.

`slopifc_wasm_edit_mesh_input_alloc(handle, count, outOffsetU32)` checks the
model and transaction state before allocating `count` aligned u64 transfer
slots. `slopifc_wasm_edit_mesh_input_free(ptr, count)` releases the exact span
returned by that allocator. Both return i32 status. The transfer pool is also
available to mesh edit storage and streamed saves. Hosts may supply their own
aligned spans directly to the mesh export.

The request is 48 bytes, aligned to 4 bytes. All fields are little-endian u32.
The first two fields are request version `1` and position element width `4` or
`8`, with bit 31 of the width optionally set to collect timings. Five
`(ptr, elementCount)` pairs follow for positions, u32 indices, u32
offsets, u8 closed flags and writable u64 mesh IDs. Spans must be in memory and
aligned to the element type. The mesh ID span contains one slot per mesh and
must be disjoint from the inputs and the result. Each input mesh has one
offset pair measured in vertices and triangles, and one closed flag.

The 112-byte result is aligned to 8 bytes. It starts with u64 first reserved
ID, u64 revision, u32 record count and a reserved u32 zero. It then contains
five u64 metrics in this order: STEP byte upper bound including separators,
actual body bytes, memory grow count, committed linear bytes and unused
shared-pool bytes. Six f64 durations follow in milliseconds in this
order: memory growth, checks, real formatting, record assembly, bookkeeping
and commit. Growth time is included in the bookkeeping and commit timings.
Input copying and output copying are host measurements.

When timing is requested, the export may call the existing
`env.slopifc_wasm_emit` import with stream `0xffffffff` and length 8. A host can
write its monotonic clock in milliseconds as a little-endian f64 at `ptr` and
return zero. A host that declines this request should return nonzero. Geometry
creation succeeds with timing fields zero if the host declines the clock or
the request leaves bit 31 clear.

`slopifc_wasm_edit_summary` sets flag bit 2 for a compact contiguous range,
with `touched_count` zero. Call
`slopifc_wasm_edit_summary_range(handle, outFirstU64, outCountU32)` to read
the range. This flag and range describe the same records on undo and redo.

## Builder authoring (additive ABI 10)

`slopifc_wasm_edit_swept_solids`, `slopifc_wasm_edit_products` and
`slopifc_wasm_edit_mapped_items`, each `(handle, request, out) -> i32`, follow
the mesh export's contract. They borrow the request's columns for the call and
require an open or editing model without an active transaction or geometry
iterator. A successful call commits one batch as one revision; any refusal
leaves the overlay, revision and history unchanged. Hosts may stage columns in
spans from `slopifc_wasm_edit_mesh_input_alloc`.

Each request starts with u32 version `1` and u32 flags, where bit 0 requests
timings and other bits must be zero. `(ptr, count)` u32 pairs follow, counted
in elements of the column type: `u8` for kinds and flags, f64 for scalars, u64
for IDs and offsets, `[3]f64` for vectors and `[4]f64` for profile
parameters. A frame is three such pairs: positions, axes and reference
directions. An empty optional column is `(0, 0)`. Spans must lie in memory,
be aligned to their element type, and the writable u64 ID span, one slot per
row, must not overlap any input or the result. Input spans are checked before
the ID span, so a bad input span is reported against its own column.

| Export | Bytes, alignment | Fields after version and flags |
| --- | --- | --- |
| `swept_solids` | 112, 4 | profile kinds (`0` rectangle, `1` circle, `2` I-shape, `3` polyline), profile parameters, placement frame, sweep kinds (`0` extrusion, `1` revolution), directions, axis origins, depths or angles, IDs, then the polyline ring columns: `[2]f64` ring points, u64 ring offsets (rings + 1) and u64 per-row ring offsets (rows + 1). All three may be `(0, 0)` when no row is a polyline |
| `products` | 120, 8 | u64 body context, u64 owner history (0 for none), kinds (`0`–`7`: wall, beam, column, slab, building element proxy, furniture, door, window), placement frame, u64 containers, u64 items, u64 item offsets (rows + 1), UTF-8 name bytes, u64 name offsets (rows + 1, or empty), u8 name presence (or empty), entropy bytes, IDs |
| `mapped_items` | 72, 8 | u64 body context, u64 source items, transform frame, f64 scales, u8 mirrored flags, IDs |

The 128-byte result is aligned to 8. It holds u64 first ID, u64 revision, u32
record count, a reserved u32 zero and u64 representation map ID (mapped items
only, else zero). Five u64 metrics follow as in the mesh result, then seven f64
durations in milliseconds: memory growth, checks, interning, real formatting,
record assembly, bookkeeping and commit.

Refusals use the status of their reason and the message
`edit: <Reason>; builder <name>[; request_index <row>][; column <column>][; ring <index>][; entity #<id>][; need at least <n> random bytes]`.
Column names match the TypeScript SDK, such as `placements.axes`. Malformed
requests, aliased spans and out-of-range kind or flag bytes report
`InvalidColumns`. Ring offsets must start at 0, never decrease and end at
their column's length; they are checked before any row reads a ring, and
otherwise report `InvalidProfileRingColumns` naming `ringOffsets` or
`profileRingOffsets`, as does a polyline row without rings or a parametric
row with them. Ring topology refusals (`DegenerateProfileRing`,
`SelfIntersectingProfileRing`, `ProfileVoidIntersectsOuter`,
`ProfileVoidOutsideOuter`, `ProfileVoidsIntersect`,
`ProfileCoordinateOutOfRange`, `NonFiniteReal`) name column `ringPoints` and
the batch ring index into the ring offsets; a refusal between two rings names
the later one. `ProfileTooComplex` names no ring, and
`RevolvedProfileVoidsUnsupported` names the row's first void.

## Property set and membership exports

`slopifc_wasm_edit_properties(handle: u32, operation: u32, version: u32,
input: *const u8, length: u32, out_set_or_relationship: *u64) -> i32` requires
version 1 and an open or explicitly transitioned editing model without an active
transaction/geometry iterator.
The u64 output requires natural alignment. Input is exactly one compact v1
Value from [value encoding](plans/ifc-write-edit-m1/value-encoding.md). In the
following layouts brackets mean Value lists, IDs mean Value references,
names mean Value strings, scope is integer 0 (named products) or 1 (shared
definition), and entropy is a Value binary with a multiple of 128 significant
bits, consumed in independent 16-byte units for newly rooted entities.

| Operation | Input Value |
| --- | --- |
| 0: add set | `[entropy, [products...], name, [[propertyName, typedValue]...], ownerHistory]` |
| 1: edit values | `[entropy, [[[products...], setID, propertyID-or-newPropertyName, typedValue, scope, ownerHistory?, valueType?]...]]` |
| 3: edit values + routes | Same input as operation 1; caller-owned output described below. |
| 2: update memberships | `[entropy, [[relationshipID, [addProducts...], [removeProducts...]]...]]` |

Operation 3 returns authoritative core-produced routes without a post-commit
lookup. Before calling, `out_set_or_relationship` points to a caller-owned buffer:
u64 route capacity, u64 reserved, followed by capacity × 24 bytes. Capacity must
match the input product count; products must be unique across requests. On success
the header contains the legacy last-set ID and actual revision. Each following
row contains u64 product ID, set ID and property ID in request/product order.
The native transaction stages and validates every row before commit, including
shared-definition redirects. Output storage must be disjoint from the input;
all size/cardinality errors fail before publication. Legacy operations 0–2 retain
their single-u64 output contract.

OwnerHistory is omitted, an existing IfcOwnerHistory reference, or
`[personAndOrganizationID, applicationID, creationTimestampInteger]`. The last
form reuses a live history with matching user/application, or creates one with
ChangeAction ADDED, CreationDate and LastModifiedDate both equal to the supplied
nonnegative timestamp (including zero), satisfying IFC4 CorrectChangeAction. IFC2X3
requires an owner; later schemas permit omission. Reusing a history preserves
its original timestamp. Typed property values are one typed scalar or omitted.
All escaping, numeric formatting, schema checks and reference checks use the
core encoder. The optional sixth edit field uses the same OwnerHistory format
and is a fallback when a split source has none; IFC2X3 requires a non-omitted
fallback in that case. Legacy five/six-field edits remain supported. A seventh
field is an omitted marker (default) or explicit IFC wrapper name. Changing an
existing property's wrapper requires this name, matching the new typed value;
otherwise `property_type_change` refuses atomically. Helpers also check the
wrapper's scalar payload kind against its schema SELECT member. New GlobalIds are checked against live/staged roots; duplicate
entropy or an insufficient explicit pool fails the entire transaction. The
InsufficientEntropy error includes the next required minimum byte count.

The additive string form of the third edit field creates a missing single-value
property inside the existing set. A reference retains the original edit behavior.
Creation uses the same occurrence/type isolation, deferred membership rewrites,
transaction rollback and undo entry as existing values. It refuses duplicate names
and publishes no unused prototype records. The SDK requires `create: true` and
explicit `valueType` for this form; a missing set is still a distinct refusal.

Package edit errors use the stable `IfcEditErrorCode` union documented in the
package README. Every `edit/checks.zig` `Reason` and every known helper/ABI error
has a non-generic mapping, enforced by a cross-language package test. In
particular, helper type checks precede set membership: `NotPropertySet`,
`NotSingleValue` and `NotProduct` map to `wrong_entity_type`, carrying the actual
`entityType` and required `expectedType`. `ProductDoesNotOwnSet` maps to
`product_not_owner` with the product's entity ID. OwnerHistory, duplicate-property,
ambiguous-set and complex-entity failures have their own documented codes.

Structured fields describe the actual failing entity; property attributes are
never attached to a failing product or set. A required padding gap carries its
own `attributeIndex`/`attributeName`, plus the caller's
`requestedAttributeIndex`/`requestedAttributeName`. Absent optional slots set to
`omitted` do not pad, change revision or create history. Schema metadata retains
the alias-resolved EXPRESS REAL flag independently of NUMBER. Typed attribute
writes and creates use it recursively for plain REAL attributes, aggregate
elements and typed/select wrappers (including REAL-based measure aliases).
Integer payloads are emitted as lexical STEP REALs without conversion through
floating point; INTEGER-based types remain integers and NUMBER preserves the
supplied kind. The schema-neutral value codec does not guess a declared type.
Human package messages omit the native wire diagnostic. A JS number supplied to
`kind: 'integer'` throws `invalid_value`: integer values must be bigint.

Attribute batches attach zero-based `requestIndex` on individual encode/set
failures. Deferred checks identify the final staged writer of the native failing
entity/attribute pair; batch-wide failures remain unattributed. Property batches
continue to obtain their request index directly from the native helper.
TypeScript defaults replenish and retry host-generated entropy after atomic
rollback; explicit caller pools never replenish. Thus multiple multi-definition
relationship owners cannot exhaust the public default pool. Aborted reservations
may leave Express ID gaps, as for other aborted transactions.

Each call publishes one transaction. Failure aborts all staged work; existing
published values/history remain unchanged. Calling during a raw transaction
refuses without aborting that transaction. Membership additions/removals of the
same relationship coalesce and serialize once; an empty relationship is deleted.
Operation 0 returns the created set. Operation 1 returns the last resulting set
(each homogeneous product group shares one set). Operation 2 returns the last
relationship ID, even when it was deleted. Undo/redo and save use the existing
edit ABI. Caller-owned inputs can be freed after return; no output borrows input.

TypeScript exposes `model.edit.addPropertySet`, `setPropertyValue`,
`setPropertyValues`, `updateRelationshipMembers`, `generateGlobalId`, `undo`,
`redo`, `getRevision` and buffered `save`. Values and IDs are typed; Express IDs
remain bigint. Entropy defaults to host `crypto.getRandomValues`; tests can pass
fixed byte pools (16-byte multiples, consumed only as needed). An explicit
`scope: 'shared-definition'` edits all owners of the specified definition while
isolating property records referenced by any other live holder, including
non-set holders. A product with its own same-named occurrence override continues
to read that override after a shared-definition edit; the specified definition
changes even when that particular product does not inherit its effective value. The default edits
only named products. Reacquire entities/selections after mutation. Open and explicitly transitioned editing models
are supported. Helpers use the M1-6 native publication summary to refresh host
revision/row counts and semantic index ownership. Sealed-to-editing transitions
remain explicit.

Both element-data readers (`extractElementDataSnapshots` and
`createElementDataResolver`) now omit a type property shadowed by an occurrence
property with the same set name and property name. Other inherited properties
remain visible. Precedence uses original top-level property names before display
formatting: an omitted occurrence value still hides the inherited property, and
an occurrence scalar P hides a same-named inherited complex P in its entirety.
Missing set names match nothing. Unnamed occurrence sets remain editable by ID.
Per-product edits inherited from an unnamed type set refuse with
UnnamedInheritedPropertySet (ERR_INVALID_ARGUMENT), since an unnamed occurrence
set cannot shadow that definition by name; shared-definition scope stays allowed.
The refusal also applies after an earlier same-batch shared-definition property
clone and rolls back the entire helper batch. Returned and cached definition snapshots are
not mutated. Both readers traverse IfcPropertySetDefinitionSet SELECTs.

Add-set and membership additions refuse introducing a different same-named
occurrence property set with DuplicateOccurrenceSetName. Repeated relationships
to the same set are permitted. Helper errors use the raw-edit status categories:
UnknownEntity/InactiveEntity are ERR_RANGE, invalid graph/request/name/owner
arguments are ERR_INVALID_ARGUMENT, state violations ERR_INVALID_STATE, and
allocation failures ERR_OUT_OF_MEMORY.

Property helpers other than add-set attempt to build a session reference index lazily; add-set scans live relationships and roots directly without preparing it. When built, the index records
all numeric references from every holder type into base `IfcRoot`, property,
quantity and unknown-type targets, using one edit-only scanner. Its immutable
CSR base segment is suppressed by effective base/arena state; a dirty-row delta
covers every live overlay body. Undo, redo and abort mark rows without allocation
or parsing. Uncovered targets (including base geometry rewritten into properties)
use an exact live scan. Strings, binaries, comments and definition IDs do not
count; leading-zero references (#020/#0020) resolve to 20 and #200 does not.
Extra holders force cloning as before. Shared-definition scope redirects known
owners to a clone when extra unrecognized set holders exist. All per-call helper
scratch is released at completion/error; the session index remains reusable.

A fixed monotonic GlobalId filter covers base and synced overlay roots, with
escaped strings decoded. Filter misses avoid the base flush pass. A small map of
live overlay root GlobalIds also detects raw writes staged after minting. Only
filter hits schedule the exact live-root pass. Intermediate deleted roots do not
claim IDs; a collision still aborts the entire helper before publication.

### Session reference index (additive ABI 10)

`slopifc_wasm_edit_prepare(handle: u32, cap_bytes: u64) -> i32` optionally builds
the index before a helper. It accepts open/editing models without a geometry
iterator. Preparation before the first transaction creates no model overlay and
changes no content, history, summary or revision. `cap_bytes=0` means no host cap;
a nonzero cap bounds retained base segment plus filter pages, not future delta
storage. Preparing an existing index is a no-op. The ordinary build counts and
fills in two scans, computing reference high-water during count. If a cap or
address-space headroom cannot accommodate the byte-derived worst-case bound,
an allocation-free sizing scan precedes acquiring pages. The exact count/fill
preflight includes reusable runs, edit metadata classes and edit headroom.
A refused sizing/preflight performs no memory growth; allocation/engine failures
can leave reusable unpublished capacity, as with other edits.

`slopifc_wasm_edit_index_info(handle: u32, out: *EditIndexInfo) -> i32` copies an
8-byte-aligned, 80-byte descriptor. Nine u64 fields at offsets 0..64 are
`segment_bytes`, `delta_bytes`, `filter_bytes`, `covered_targets`, `edges`,
`build_peak`, `fallback_scans`, `scanned_bodies`, `link_operations`; u32 `present`
(0/1) and u32 `flags` follow at offsets 72 and 76. The former reserved word
now reports scan mode in bit 0, lazy-build OOM deferral in bit 1, and a saturating
30-bit lifetime lazy-build fallback count in bits 2..31. The TypeScript descriptor
exposes `scanMode`, `lazyBuildDeferred` and `lazyBuildFallbacks`. Segment/filter are retained
exact page-run bytes (disjoint); delta includes its maps/pool and dirty-row set.
Build peak includes segment/filter and schema scratch. Counters reset on rebuild;
scanned bodies includes count/fill and sync/fallback work. Ordinary shared arena
bookkeeping and transient query/helper scratch are separate from these fields.

`slopifc_wasm_edit_index_release(handle: u32) -> i32` releases all feature metadata
and returns its index page runs and any untouched pre-funded edit-memory pages
back to the shared WASM page heap so body writes, schema queries, clear-history
copies, and later re-prepares can all reuse those pages without memory growth.
Helpers then use exact scans with zero live index storage until explicitly
prepared again. It is valid before any transaction, while staging, and after
clear-history. It does not change content/revision/history or create a model
overlay. Clear-history leaves an active index intact and excludes it from
reclaimable history bytes unless headroom pressure requires reclaiming optional
index storage; failed eager `slopifc_wasm_edit_prepare` also returns any
partial unpublished index runs and untouched pre-funded pages to the shared page
heap. When a WASM allocation (transfer buffer, typed/raw edit, bulk builder,
composed transaction, `slopifc_wasm_edit_bim_exec`, schema read, or clear-history)
runs out of memory while optional index storage is resident, the shared WASM page
heap evicts unborrowed index runs and untouched pre-funded pages back to its free
list in place (and operations whose reference lookup hits OOM while borrowed
unpin, evict, restore any staged ID cursor on rollback, and retry once on the
scan path) without clearing an explicit `scanMode` preference. Model disposal
releases the owner. Like body pages, committed WASM pages remain in the instance.

If a lazy build runs out of memory, the helper releases any partial index,
reports the fallback through `index_info`, and continues in exact-scan mode.
It does not keep retrying the speculative allocation on subsequent calls.
A successful clear-history re-arms lazy preparation after an OOM deferral;
explicit prepare can build immediately and clears the deferral on success.
Explicit release remains sticky across clear-history. Explicit prepare still
reports OOM to its caller rather than silently falling back. Other helper or
index-sync allocation failures retain their atomic error behavior.

Raw statements may retain leading whitespace and comments. Reference scanning
starts at byte zero and drops the first structural `#digits` definition only;
quotes, semicolons and `#ids` inside leading comments cannot hide later body
references. Reservation high-water uses this same scanner. Raw body bytes remain
verbatim for minimal-diff serialization.

The TypeScript property editor exposes `prepareReferenceIndex(capBytes?: bigint)`,
`releaseReferenceIndex()` and `getReferenceIndexInfo()`; descriptor counts/bytes
are safe JS numbers. Preparation stays opt-in; sessions incur no index work on
unedited reads or merely entering editing.

getEntityCount() is the live count. getEntitySlotCount() exposes ABI-10
model_info.slotHighWater as the row iteration bound. Iterate [0,slotCount) and
skip undefined entities.at(slot) results; undo/deletion can leave stable gaps.
Type selections and Express ID lookup already skip inactive slots.

## Read views over revision pins (additive ABI 10, M6 A1a)

`src/slopifc/wasm/view_exports.zig` lends M4-A internal revision pins to the
worker as u32 view handles. The worker thread is the owner lock: each export
runs to completion, so a pin snapshots the committed state between queued
requests, and a staged transaction stays invisible. A view keeps its exact
revision through later commits, undo, redo and clear-history. Handles are
never reused within an instance; a model holds at most 64 live handles and
8 distinct snapshots (shared heads count once). Closing the model releases
every handle before the overlay is freed.

| Export | Contract |
| --- | --- |
| `slopifc_wasm_edit_view_acquire(handle, flags, owner: u64, revision: u64, storage: u64, nonce: u64, out_view: *u32)` | Pin the committed state. With `flags` bit 0 the stamp must be current, else `invalid_state` `view: EndpointExpired` (or `view: WrongOwner`). `flags` bit 1 (M6 A1b) pins the opened revision instead: the base as opened, stamp (owner, 0, 0); not with bit 0. `nonce` is nonzero host entropy (zero is `invalid_argument` `view: MissingEntropy`); the model's first acquisition mixes it into the owner identity. Capacity refusals are `out_of_memory` `view: PinCapacity`/`view: ResourceLimit` before any allocation. Open/editing models only. |
| `slopifc_wasm_edit_view_retain(handle, view, out_view: *u32)` | A new handle on the same snapshot. |
| `slopifc_wasm_edit_view_acquire_point(handle, flags, owner: u64, revision: u64, storage: u64, nonce: u64, name: ?*u8, len, out_view: *u32)` | Select saved (bit 2), revision (bit 3) or named (bit 4). Bit 0 supplies a stamp and is required for revision. Only named takes a UTF-8 name. |
| `slopifc_wasm_edit_point_retain(handle, nonce: u64, name: ?*u8, len, check_revision, revision: u64, out_stamp: *[3]u64)` | Retain the current revision and copy its owner, revision and storage. A null name and zero length retain an anonymous revision. `check_revision = 1` requires the supplied revision to be current. |
| `slopifc_wasm_edit_point_release(handle, nonce: u64, name: ?*u8, len, owner: u64, revision: u64, storage: u64)` | Drop a named point by name or, with a null name and zero length, an anonymous point by stamp. Existing view handles retain their snapshots. |
| `slopifc_wasm_edit_point_list(handle, nonce: u64, out: *Span)` | Borrow the point-list JSON until the next point list or model close. The native and WASM transports share the JSON format. |
| `slopifc_wasm_edit_view_release(handle, view)` | Drop one handle. An unknown handle is `invalid_handle` `view: UnknownView`. Accepted while prepared/sealed. |
| `slopifc_wasm_edit_view_info(handle, view, out: *Info)` | Copies the 104-byte `read_view.Info`: stamp (owner, revision, storage), live count, slot bound, base rows, header bytes, BOM flag and schema name. |
| `slopifc_wasm_edit_view_read(handle, view, request: *Request, cursor: ?*Cursor, out: *Span)` | One page of at most `request.page_bytes` (264..1,048,576). The request's `descriptor_size` must be exactly 56. The page is borrowed until the next read or close, and its buffer is charged to edit memory. A null cursor starts the sequence; every page carries the next cursor at offset 40. |
| `slopifc_wasm_edit_view_stats(handle, out: *Stats)` | 64 bytes: live views, live snapshots, snapshot cap, charged metadata, built/shared/refusal counters and body bytes only pins keep out of reuse. |

Until the first save acknowledgement, `saved` resolves to the original revision.
A successful buffered acknowledgement or final pull acceptance advances the
save generation. The SDK's synchronous `save()` acknowledges its buffered
save immediately and keeps a snapshot for the `saved` selector. If the
saved snapshot exceeds the edit memory budget, `saved`
expires and the save still succeeds. Clear history removes anonymous revision
points. Named points, saved and any acquired views keep their snapshots.

The request (56 bytes), cursor (128 bytes), page header (168 bytes) and
entries are defined in `src/slopifc/edit/read_view.zig`, which is the single
encoder for this ABI and for the native `SlopIfcEditView` C ABI (edit feature
bit 21). Page kinds are `rows` (saved DATA order statements through their
semicolon; a row larger than an empty page is split into fragments that fill
whole pages), `incoming` (live holders of a target with attribute and member,
in saved order; `mode` auto uses the M2-B reference index only when it can
answer for exactly the pinned stamp and otherwise scans; `index` refuses with
`view: IndexUnavailable`), `outgoing` (edges of one row, resumable in O(1)
inside wide rows) and `header`. `scan_budget` bounds the work of one call
(slots visited by a scan, holder rows entered from the index; additions
saturate, so `UINT64_MAX` is simply unbounded) and sets the page's budget
flag on a lossless stop. Scans and indexed pages poll close every 4,096
slots, holder IDs or edges.

Owner identity. Every WASM instance numbers its models alike, so the host
supplies the entropy that keeps owner identities of different instances
apart: the TypeScript adapter passes 64 random bits from
`crypto.getRandomValues` on each acquisition, and a model adopts the first.
A host must not reuse a nonce across instances: the nonce is mixed with an
instance-local counter, so a fixed nonce still keeps the models of one
instance apart, but the first models of two instances would get the same
identity and accept each other's cursors and stamps. Native owners draw
their 64-bit generation from the OS CSPRNG. The identity is a uniqueness
tag, not a secret, and it differs between sessions by design: page bytes
56–63 (the `next` cursor's owner field) hold it, so page-byte parity across
sessions or transports compares pages with those 8 bytes excluded (zeroed).

Cursor contract (both transports):

| Case | Result |
| --- | --- |
| Continuation | Any view at the same stamp (owner, revision, storage) continues the cursor; it is not bound to a handle. `page_bytes`, `max_items`, `scan_budget` and the `incoming` mode may change between pages: every mode saves the same saved-order position, so each holder is still returned exactly once. |
| Replay | Reading the same cursor again returns the same items in the same order. Page boundaries and budget stops may differ when the `incoming` route changes between the reads (index ↔ scan, e.g. an `auto` page served by the index is replayed after a commit, so it scans); the continuation from every returned cursor stays exact. With an unchanged route the page is byte-identical. |
| Different owner | `view: WrongOwner` (native `WRONG_OWNER`). |
| Different revision of the same owner | `view: InvalidCursor` (native `INVALID_CURSOR`, with the cursor's and the view's revisions in the error). The view itself has not expired. |
| Different kind, filters or target | `view: InvalidCursor`. |
| A position the pinned revision cannot produce | `view: InvalidCursor`, checked before any slot is visited. |
| Released handle | WASM: `invalid_handle` `view: UnknownView` (handles are never reused); TypeScript: `IfcReadViewError` `unknown_view`; native: the handle must not be used. The cursor itself still continues on any other view at the same stamp. |
| Finished cursor | Every later read returns an empty page with the done flag. |

The TypeScript adapter (`src/core/read-view.ts`) maps `view: <Name>` failures
to `IfcReadViewError` with a `reason`. Sessions expose
`acquireReadView({ expected })` and `getReadViewStats()` in-process and through
the parser worker's `readView` message, which transfers each page.

## Live validation and preflight (additive ABI 10, M6 A1b)

`src/slopifc/wasm/validate_exports.zig` validates pinned revisions through the
model's view registry, so a validation shares the head snapshot with the
model's views. View id 0 pins for the call: the current committed revision
for a candidate, the opened revision for a baseline. A staged transaction
stays invisible. `slopifc_wasm_validate` is unchanged.

| Export | Contract |
| --- | --- |
| `slopifc_wasm_edit_view_validate(handle, view, request: *Request, nonce: u64, out: *Span)` | The JSON report of `view` (0: current). EXPECTED_STAMP is refused as `view: EndpointExpired` unless current, and is invalid with a nonzero view. Format 1 for budget version 1, format 2 for version 2. |
| `slopifc_wasm_edit_view_preflight(handle, baseline, candidate, request: *Request, nonce: u64, out: *Span, out_flags: *u32)` | `{"format_version":1,"report":<format 2>,"delta":<delta format 1>}` for `candidate` (0: current) against `baseline` (0: opened). `out_flags` bit 0: the cached baseline served. |

The output is borrowed until the next validation call or close. Working
memory, the output and the single-slot baseline cache come from the edit
memory allocator. The cache serves only a complete baseline with the same
stamp, schema, profile, budget version, key limit, work budget and memory
limit (`Aggregate.reusable`), so a served answer equals an uncached one byte
for byte, and is freed on close. View ids are per model: the SDK checks that a
view belongs to the calling session (its owner identity) before it passes the
id, and refuses another session's view with `view: WrongOwner`. Errors use the view reasons (`view: UnknownView`,
`view: MissingEntropy`, `view: EndpointExpired`, `view: OutOfMemory`).

The request is `validation_preflight.WireRequest`, 72 bytes, shared with the
native `SlopIfcEditValidateRequest`; `descriptor_size` must be exactly 72:

| Offset | Field | Meaning |
| --- | --- | --- |
| 0 | `abi_version: u32` | 1 |
| 4 | `descriptor_size: u32` | 72 |
| 8 | `profile: u32` | 1 (`ifc-instance-v1`) |
| 12 | `budget_version: u32` | 1 or 2 |
| 16 | `flags: u32` | bit 0 `work_budget`, bit 1 `memory_limit`, bit 2 expected stamp |
| 20 | `key_limit: u32` | preflight keys per side; 0 is 262,144 |
| 24 | `max_diagnostics: u64` | copied diagnostics, and preview rows per delta list |
| 32 | `work_budget: u64` | units of `budget_version` |
| 40 | `memory_limit: u64` | working-memory bytes; reaching it stops the run (`memory_limit_exceeded`) |
| 48 | `owner, revision, storage: u64` | the expected current stamp |

Report format 2, the delta format and the accounting rules are described in
[validation reports](validation-api.md#live-validation-budget-version-2-and-preflight-m6-a1b).
Sessions expose `validate(options)` and `validatePreflight(options)`
(`src/core/validation.ts`) in-process and through the parser worker's
`validate` message. `acquireReadView({ at: 'original' })` pins the original
revision. A WASM run cannot be interrupted once it starts: `signal` refuses a
call aborted before it runs, including while queued, and rejects a result
completed after an abort. `workBudget` bounds a run.
### Extract and strip transport

The optional `slopifc_wasm_edit_transform_plan` and
`slopifc_wasm_edit_transform_control` exports are available together. Plan
takes a model handle, an optional retained view handle (zero selects Current),
a nonzero pin nonce, the request bytes, their length, and an output descriptor.
The version-1 request contains six little-endian u32 fields (version, operation,
strip flags, product count, spatial-branch count, expected-stamp flag) followed
by the three u64 stamp words (owner, revision, storage) and the requested u64
IDs in product-then-branch order. Operations are extract (1) and strip (2).
Strip bits 0 and 1 select geometry and properties. Flag 0 leaves the Current
stamp unconstrained at planning time.

The response descriptor is a regular span followed by a u32 transform handle.
The plan response is JSON with the pinned stamp, counts, planned byte length,
scratch high water, the first 64 product expansions, and the first graph conflict.
Stamps and Express IDs outside JavaScript's safe integer range use decimal
strings. A successful plan returns a nonzero handle that supports expansion
paging. Copy its response span before the next transform call for that plan.
A conflicted plan returns handle 0. Its preview is the only available expansion
page, and the report sets `expansions_truncated` if additional expansions were
omitted. Copy that response before the next plan call for the same model or
before closing the model.

Control takes the model, transform handle, operation, two u32 operation
arguments, and response descriptor. Its operations are start (1), next (2),
accept (3), finish (4), cancel (5), release (6), and expansions (7). Start reacquires the exact planned
stamp and takes an output chunk bound of 1 to 1,048,576 bytes. Pass the retained
view and chunk bound if the plan used a retained view, or zero and the chunk
bound for Current. Expansions takes a zero-based offset and a page limit of
1 to 256 and returns a JSON array. Next lends one chunk, and an empty span means
delivery is complete. Accept each chunk after consumption. Finish returns
the BLAKE2s-256 digest and byte count and releases the emission pin. Using
BLAKE2s-256 for incremental receipts keeps the WASM build's SHA-256 source
digest within the read-guard fuel allowance. Cancel
discards the active stream. Release disposes the plan and any active stream.
The model owns the plan handle, and closing it revokes all transform handles.


## Compare (additive ABI 10, M7 C1b)

`src/slopifc/wasm/compare_exports.zig` runs the C1a engine
([Compare v1](plans/ifc-write-edit-m7/compare-v1.md)) over two endpoints in
one instance. The Compare code is linked as a **separate object**
(`src/slopifc/compare_wasm_root.zig`, `build.zig`): it imports no file that
declares exports, keeps its own error buffer and registries, allocates from the
instance's one heap (`src/slopifc/wasm/page_heap.zig`) through hidden symbols,
and reaches the model only through exported functions: `slopifc_wasm_edit_view_retain`/`_release`,
`slopifc_wasm_source_digest`, `slopifc_wasm_edit_compare_bridge_view`
(`src/slopifc/wasm/compare_bridge.zig`, the pinned snapshot behind a view
handle) and `slopifc_wasm_edit_compare_layout` (the main module's layout
fingerprint of the structs the object reads through snapshots,
`src/slopifc/edit/compare/layout.zig`; the object refuses its first view
bind with `compare: LayoutMismatch` when its own differs). The read path's
code is unchanged instruction for instruction.

An endpoint (`EndpointV1`, 16 bytes) is `kind` 1, a view handle of the
instance's model (A1a), or `kind` 2, a compare store: a second IFC file
streamed into exact linear-memory pages and opened read-only at revision
zero, with its own owner identity. A released store region returns to the heap,
where any later allocation can use it; linear memory never shrinks.

| Export | Contract |
| --- | --- |
| `slopifc_wasm_edit_compare_abi_version() u32` | 1 |
| `slopifc_wasm_edit_compare_last_error(out: *Span)` | Message of the Compare object's last failing call (`compare: <Name>`). |
| `slopifc_wasm_edit_compare_source_alloc(len, out_ptr: *u32)` | Reserve `len` source bytes. The host writes the file, at most 8 MiB per slice in the SDK, then opens or frees it. |
| `slopifc_wasm_edit_compare_source_free(ptr, len)` | Return an unopened reservation. |
| `slopifc_wasm_edit_compare_store_open(ptr, len, nonce: u64, limit_bytes: u64, out: *StoreInfoV1)` | Adopt the reservation (released again on failure), index it and pin revision zero. `limit_bytes` caps the index the open requests (0: none); over it, `out_of_memory` `compare: OutOfMemory`. |
| `slopifc_wasm_edit_compare_store_info(id, out)` / `_store_close(id)` | Close refuses later reads of jobs that hold the store; its memory returns when the last such job is released. |
| `slopifc_wasm_edit_compare_run(handle, request: *RequestV1, out_job: *u32)` | Run one comparison to completion. The job retains a view handle per model endpoint (released with the model's views on close) and a reference per store. |
| `slopifc_wasm_edit_compare_job_info(job, out: *JobInfoV1)` | Status, counts, requested peak and retained bytes, run and digest time, linear memory before and after. |
| `slopifc_wasm_edit_compare_summary(job, content_only, out: *Span)` | `Result.writeSummary`. |
| `slopifc_wasm_edit_compare_page(job, request: *PageRequestV1, cursor_ptr, cursor_len, out: *Span)` | `Result.page`; the cursor is the previous page's `next` (128 hex digits). |
| `slopifc_wasm_edit_compare_value(job, side, id: u64, attribute, offset: u64, len, out: *Span)` | At most 64 KiB of one attribute's raw STEP from the leased endpoint. |
| `slopifc_wasm_edit_compare_release(job)` / `_reset()` / `_stats(out: *StatsV1)` | Release one job, everything, or read counters. |

Pages, summaries and value chunks are borrowed until the next call on the
same job. Once either endpoint closes, later reads return `invalid_state`
`compare: ClosedModel`. Errors are `compare: CapacityExceeded` (the
`scratch_limit_bytes` cap or `limits.roots`), `Cancelled`, `ClosedModel`,
`InvalidCursor`, `UnsupportedVersion`, `UnknownView`/`UnknownStore`/`UnknownJob`
and the engine's request errors.

`RequestV1` (144 bytes): `version` 1, `size` 144, `mode` (0 semantic, 1
guid_only), `categories` (bit i is the v1 category i; all ones the mode
default), `flags` (bit 0 tolerance override, bit 1 fast path off, bit 2 host
cancellation poll), `tolerance_metres: f64` at 24, then u64 `work`,
`tolerance_visits`, `tolerance_payload_bytes`, `roots`, `walk_rows`,
`cancel_at_work`, `scratch_limit_bytes` (32–87), u32 `memo_entries`, `issues`,
`depth`, `page_rows`, `preview_bytes`, `walk_passes` (88–111) and the `from`
and `to` endpoints at 112 and 128. A zero limit selects the C1a default;
`work`, `roots` and `scratch_limit_bytes` zero are unbounded.

`PageRequestV1` (56 bytes): `kind` (1 entries, 2 products), `rows` (0: the
result's page size), then i32 filters (−1 none) `section`, `entry_kind`,
i64 `product` at 24, `side`, `status`, `category`, and `id: u64` at 48.
`StoreInfoV1` (120 bytes), `JobInfoV1` (72) and `StatsV1` (88) are decoded by
`packages/wasm/src/core/compare.ts`.

Cancellation. Flag bit 2 makes the engine poll the host through
`env.slopifc_wasm_emit` stream `maxInt(u32) − 1` (the builders' poll). The
engine asks at every check of its control (every charge, every 256 rows
yielded, every 64 KiB scanned; a filtered scan batches skipped slots, so
consecutive skipped slots between checks can number more than 256). The Compare object crosses into the host on the first
check of a run and every 1,024th after it, and once more after the engine
returns, before the run reports a job. A short run therefore still polls. The
SDK answers the poll from shared flags, an abort's and the session's dispose
flag, so a running worker job stops only when the page is cross-origin
isolated; otherwise the run completes and its result is released unread.

Dispose. A worker session that can share memory raises its dispose flag
synchronously in `dispose()`, before it posts the `dispose` message. The
worker checks the flag right before each progress operation (a slice write,
the store open, the engine call, a reply), and a running job stops at its
next poll. A worker thread cannot make a check and the operation after it
atomic against a flag raised on another thread, so the contract is:

- Once the worker observes the flag, it makes no Compare progress: no new
  engine call, slice write or store open, and no success reply.
- Cleanup still runs and is expected: reading the error, releasing views,
  returning a store's region, and closing a store or releasing a job that
  finished. It is invisible to the caller, whose request has already been
  rejected.
- An operation that passed its check before the flag was raised may finish.
  The SDK discards its reply.

Without shared memory the worker learns of the dispose only when the message
arrives. Work already in flight may finish until then, and the SDK discards
its replies. Once the message has arrived, the same contract holds.

Function table. The SDK places the module's functions at `__table_base` = 1.
With a base of 0 the first table entry has address 0, which Zig reads as null
in an optional function pointer; C1b met this when the Compare object's clock
landed in slot 0.
### BIM authoring v1

`slopifc_wasm_edit_bim_query` and `slopifc_wasm_edit_bim_command` take
`(handle, version, inputPtr, inputLen, outputPtr, capacity, neededPtr)`.
Version 1 uses the edit Value codec in both directions. The caller owns both
buffers and the aligned u32 needed length. On success with length above
capacity, retry with the reported length. A command publishes only when the
output fits. Command and query results are variable-length, including lists of created Express IDs. A query
reads the live committed revision. The SDK checks expectedRevision synchronously
in the owning model's queue. Native callers use the matching two functions,
feature bit 34, separate request pointer and byte length, and edit options.
A native query returns an owned BUFFER (kind 6) with the revision in its state
and the tuple in its bytes span. Commands return a mutation result.

The request is a two-element list containing an integer opcode and its payload.
IDs use ref, dimensions use real64, names use string, and optional fields use
omitted. Points and colours are lists. Entropy uses byte-aligned binary blocks.

| Query | Payload | Result tuple |
| --- | --- | --- |
| 1 context | container ID | container, project, Model, Body, Axis?, placement?, world, metres per unit, owner? |
| 2 wall | wall ID | length, thickness, height, start XY, end XY, base Z, container, local origin, X direction, opening IDs, shared representation, shared placement |
| 3 window | window ID | window, opening, wall, offset, sill, width, height, shared representation, shared placement |

World is `[[X,Y,Z], origin]` with each axis and the origin an XYZ triple.
For hosted doors and windows, `offsetAlongWall` measures from the **current start
of the wall axis** along the centerline to the near jamb. Linear inputs and
returned placement origins use project units. If `joinWalls` advances the start
by 150 mm, a jamb at 2,000 mm stays in place and its offset becomes 1,850 mm.
Before updating, read the current offset with `recognizeHostedDoor` or
`recognizeHostedWindow`, or omit the offset to keep it unchanged.

| Command | Payload fields, in wire order |
| --- | --- |
| 1 create wall | storey, start XY, end XY, base Z, thickness, height, justification enum?, name, body RGBA?, owner?, entropy (32 bytes), body style name? |
| 2 place window | wall, offset, sill, width, height, frame width, frame depth, name, frame RGBA?, glass RGBA?, entropy (80 bytes) |
| 3 update wall | wall, start XY?, end XY?, base Z?, thickness?, height? |
| 4 update window | window, offset?, sill?, width?, height? |

Commands return `[wall, opening?, window?]`. RGB and opacity are in [0,1].
A trailing body style name may be omitted entirely. When set, it requires body RGBA. Matching names and RGBA values reuse a surface style during the editing session.
Justification accepts `center`, `left`, or `right` relative to start→end.
The SDK adds the publication revision to each result.

### Building shell tuples (BIM ABI v1)

Tag 2 carries a checked unsigned 32-bit count in a little-endian signed 64-bit integer. Tag 7 carries a UTF-8 string prefixed by its little-endian 32-bit byte length. Tag 0 encodes an absent optional value. Rings and axis lists use nested tag 12 lists. Each grid axis input is `(tag, start, end)`. An update prefixes that tuple with an optional axis ID.

| Command | Operation | Input fields in wire order | Result fields |
|---:|---|---|---|
| 5 | createStorey | buildingId, name, elevation, ownerHistory?, randomBytes | id |
| 6 | updateStorey | storeyId, elevation?, name? | id |
| 7 | createGrid | containerId, name, elevation?, uAxes, vAxes, ownerHistory?, randomBytes | gridId, uAxisIds, vAxisIds |
| 8 | updateGrid | gridId, name?, elevation?, uAxes?, vAxes? | gridId, uAxisIds, vAxisIds |
| 9 | createSlab | storeyId, outline, voids?, baseZ, thickness, predefinedType?, name, bodyRgba?, ownerHistory?, randomBytes, bodyStyleName? | id |
| 10 | updateSlab | slabId, outline?, voids?, baseZ?, thickness?, name? | id |
| 11 | addSlabVoid | slabId, voidRing | id |
| 12 | placeHostedDoor | wallId, offsetAlongWall, sillHeight?, width, height, frameWidth, frameDepth, name, frameRgba?, panelRgba?, randomBytes | wallId, openingId, doorId |
| 13 | updateHostedDoor | doorId, offsetAlongWall?, sillHeight?, width?, height? | wallId, openingId, doorId |
| 14 | createSpace | storeyId, outline, baseZ?, height, name, longName?, bodyRgba?, ownerHistory?, randomBytes, bodyStyleName? | id |
| 15 | updateSpace | spaceId, outline?, baseZ?, height?, name?, longName? | id |
| 16 | createRoof | storeyId, outline, eaveZ, thickness, pitchRadians?, slopeDirection?, name, bodyRgba?, ownerHistory?, randomBytes, bodyStyleName? | id |
| 17 | updateRoof | roofId, outline?, eaveZ?, thickness?, pitchRadians?, slopeDirection?, name? | id |
| 18 | createCurtainWall | storeyId, start, end, baseZ, height, columns, rows, mullionWidth, mullionDepth, transomHeight, panelThickness, name, frameRgba?, glassRgba?, ownerHistory?, randomBytes | curtainWallId, memberIds, plateIds |
| 19 | updateCurtainWall | curtainWallId, start?, end?, baseZ?, height?, columns?, rows?, mullionWidth?, mullionDepth?, transomHeight?, panelThickness?, name?, randomBytes? | curtainWallId, memberIds, plateIds |
| 20 | joinWalls | wallAId, wallBId, mode?, maxExtension?, minAngleRadians?, ownerHistory?, randomBytes | wallAId, wallBId, connectionId |
| 21 | unjoinWall | wallId (scalar ref) | id |
| 22 | createGableRoof | storeyId, ridgeStart, ridgeEnd, span, eaveZ, thickness, pitchRadians, name, bodyRgba?, ownerHistory?, randomBytes, bodyStyleName? | roofId, slab1Id, slab2Id |
| 23 | updateGableRoof | roofId, ridgeStart?, ridgeEnd?, span?, eaveZ?, thickness?, pitchRadians?, name? | roofId, slab1Id, slab2Id |
| 24 | clipWallToRoof | wallId, roofId | id |
| 25 | unclipWall | wallId (scalar ref) | id |

Creation commands require a binary entropy pool. The SDK supplies it when omitted. Curtain wall growth consumes 16 bytes per added child. Short pools report the exact required byte count.

Queries 1 through 12 take one Express ID. Grid query axes contain `(axisId, tag, start, end)`. Query 10 accepts the parent or a child.

`readSceneStructure()` returns rooms and follows aggregate ancestors to find a product's containing storey. For the same storey assignments in an immutable snapshot, pass `includeProductStructure: 'inherited'` to `prepareSnapshot()`. The existing boolean option preserves the compact snapshot format. `getElementIdentity()` includes `LongName` for room labels.

| Query | Operation | Result fields in wire order |
|---:|---|---|
| 4 | recognizeStorey | storeyId, buildingId, name, elevation, sharedPlacement |
| 5 | recognizeGrid | gridId, containerId, name, elevation, uAxes, vAxes, sharedPlacement |
| 6 | recognizeSlab | slabId, storeyId, baseZ, thickness, outline, voids, sharedRepresentation, sharedPlacement |
| 7 | recognizeHostedDoor | doorId, openingId, wallId, offsetAlongWall, sillHeight, width, height, sharedRepresentation, sharedPlacement |
| 8 | recognizeSpace | spaceId, storeyId, name, longName, baseZ, height, outline, sharedRepresentation, sharedPlacement |
| 9 | recognizeRoof | roofId, storeyId, eaveZ, thickness, pitchRadians, slopeDirection, outline, sharedRepresentation, sharedPlacement |
| 10 | recognizeCurtainWall | curtainWallId, storeyId, startLocal, endLocal, baseZ, length, height, columns, rows, mullionWidth, mullionDepth, transomHeight, panelThickness, memberIds, plateIds, sharedPlacement |
| 11 | recognizeWallDetails | wallId, startSkew, endSkew, safeStartX, safeEndX, clipCount, connectedWallIds |
| 12 | recognizeGableRoof | roofId, storeyId, ridgeStart, ridgeEnd, span, eaveZ, thickness, pitchRadians, slabIds, sharedPlacement |
| 13 | detectRoomBoundary | storeyId, outline, area, wallIds, recommendedHeight |

Query 13 takes the tuple (storeyId, point, snapTolerance?, includeCurtainWalls?, extraLines?). Coordinates and lengths use storey-local project units. Area uses squared project units. The CCW outline can be passed directly to createSpace. The default snap distance is 5 mm. Queries 11 and 12 take scalar refs. Query 12 and command 24 accept either gable slope as the roof reference.

Command 20 (`joinWalls`) uses one GUID (16 bytes) for a new connection. Its mode enumeration accepts `auto`, `l_miter`, `l_butt`, or `t_butt`. In explicit T mode the first wall is the through wall.

A join can move the start of either wall axis while keeping hosted doors and
windows in place. Call `recognizeHostedDoor` or `recognizeHostedWindow` before
updating `offsetAlongWall`. For a wall running along +X whose start moves from
x = 0 to x = 0.15 m, a jamb at x = 2 m now has offset 1.85 m. Reusing the old
2 m offset moves the jamb to x = 2.15 m.

Command 22 consumes 80 bytes for five GUIDs. Gable updates preserve the parent and both child product IDs and require zero entropy.

The default maximum join extension is twice the larger wall thickness, and the default minimum corner angle is 15 degrees. Query 11 reports signed cap offsets on the left side of the centerline. Safe opening offsets run from `abs(startSkew)` through `length - abs(endSkew)`, including the full opening width. Clipping uses the underside of the selected roof and supports walls and roofs on different storeys.

M2b reports named refusals through the existing edit error channel.

| Operation | Refusals |
|---|---|
| Wall join | `SameWallJoin`, `CrossStoreyJoin`, `DisjointWallElevation`, `ParallelOrCollinearWalls`, `AcuteWallJoin`, `WallsDoNotMeet`, `AmbiguousWallJunction`, `InvalidJoinGeometry`, `JoinClipsOpening`, `JoinCollapsesWall` |
| Roof and hosted openings | `NotAGableRoof`, `WallOutsideRoofFootprint`, `WallBelowRoof`, `ClipErasesWall`, `OpeningIntersectsRoofClip` |
| Room detection | `PointInsideWall`, `OpenRoomBoundary`, `DegenerateRoomBoundary`, `RoomBoundaryTooComplex` |

### Clash coordination ABI v2

The optional `slopifc_wasm_edit_clash_` exports live in the Compare object.
All offsets below are little-endian wasm32 byte offsets. A span is a pair of
u32 values containing a pointer and element count. Success returns zero.
Read a refusal with `last_error(out_span)` before making another call.

| Call (common prefix omitted) | Result and ownership |
| --- | --- |
| `abi_version()` | Returns 2. Version 2 replaced the per-model membership masks with the set member list, and the run request version became 2. |
| `scene_create(limit_bytes: u64, out_id)` | Creates a scene. Zero selects 128 MiB. |
| `scene_add_sealed(scene, model, ingest)` | Borrows prepared render and semantic descriptors. The model must have both. Ingest contains u32 version, size (16), model ID and reserved zero. Closing the model invalidates the scene. |
| `scene_alloc(scene, len, out_ptr)` / `scene_free(scene, ptr)` | Allocates or frees an eight-byte-aligned staging block. |
| `scene_add_buffers(scene, descriptor, view)` | Adopts the staging block on success. All column and text spans must lie within that block. A nonzero view retains model semantics at the supplied revision. |
| `run(scene, request, out_job)` | Runs the engine synchronously. Each scene supports one active job. |
| `job_info(job, out)` | Writes the 56-byte job information record. |
| `summary(job, out_span)` / `page(job, request, out_span)` | Returns borrowed UTF-8 JSON until the next page, summary, release or close. |
| `job_release(job)` / `scene_close(scene)` / `reset()` | Releases the result, the entire scene, or all clash scenes in this instance. |

The 48-byte buffer model contains u32 version, size, model ID, reserved zero,
render descriptor pointer and owner block pointer at offsets 0 through 20.
Spans at 24, 32 and 40 hold metadata, exclusion edges and the model digest.
The render descriptor uses the 280-byte ABI-10 layout. Metadata entries are
56 bytes with GUID, class, name, storey name and storey GUID spans at offsets
0 through 32. A u32 physical flag and elevation-present flag at 40 and 44
precede the f64 storey elevation in engineering metres at 48. Exclusion edges are 24 bytes (two u64 Express IDs, u32 rule
mask, reserved u32). Model IDs must be distinct in a scene.

| Run request offset | Field |
| --- | --- |
| 0, 4 | u32 version (2), size (96) |
| 8, 12 | u32 operation flags, exclusion flags |
| 16, 20 | Set member span: u32 pointer and member count |
| 24, 32 | f64 hard tolerance and clearance threshold in metres |
| 40, 48, 56 | u64 work budget, job memory limit and cancellation test threshold |
| 64, 68 | u32 maximum findings and triangle leaf size (4) |
| 72 | Six reserved u32 words |

Operation bits from low to high enable hard clashes, clearance, cross-set
filtering, host cancellation polling, strict completeness and containment.

Cross-set filtering (bit 2, value 4) reads the member span at offset 16. Each
16-byte member holds a u64 Express ID at 0 (zero selects the whole model), a
u32 model ID at 8 and u32 set bits at 12 (1 Set A, 2 Set B, 3 both). Members
for the same product combine their bits. A product with no bits takes no part,
and an ID absent from the scene matches nothing. A pair is tested once when one
product is in Set A and the other in Set B, so a product in both sets pairs with
every product in either set. Exclusions and the nonphysical filter still apply.
The span must be eight-byte aligned and within linear memory; callers usually
place it in a `scene_alloc` block. Without bit 2 the span must be zero. A bad
span or set bits outside 1 to 3 refuse the run. Row `a`/`b` order stays
canonical (model ID, then Express ID) whatever the sets.
Exclusion bits 0, 1, 2 and 4 govern hosted openings, path connections,
aggregate families and nonphysical products. Equal model/Express IDs always
exclude the pair. A full findings table returns a partial report, or a refusal
under strict completeness. A budget or cancellation refusal publishes no job.

Job information contains four u32 words (version, size, finding count, partial
status) followed by u64 work, peak bytes, retained bytes, ingest nanoseconds
and detection nanoseconds. The JSON summary includes both timings and
model IDs with source digests, ordered by model ID. An empty digest indicates
that the buffer model supplied no source digest. Timing uses the host clock when available.
The 48-byte page request contains u32 offset, count (up to 500), kind
(0 all, 1 hard, 2 clearance), model ID, a u64 element ID (zero disables the
element filter), and UTF-8 spans for storey name and the two disciplines.
Offset counts matching rows. Coordinates and witnesses in returned findings
are in absolute engineering Z-up metres.

Clash report JSON encodes an Express ID above 9,007,199,254,740,991 as a decimal string so JavaScript clients retain every bit of its unsigned 64-bit value.
