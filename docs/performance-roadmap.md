Performance roadmap, originally reviewed against `dd39a80a` on 2026-09-05.
Implementation status reviewed on 2026-10-04 (source baseline `89900fc2`).

## Current status (reviewed 2026-11-05, baseline `8de43eb`)

Python has both full owned snapshots and pull-based owned batches. Product ID
and type selection, bounded native producer storage, cache limits, and optional
best-effort or strict geometry reports are implemented. See
[Python geometry](python.md#geometry), [batch limits](geometry-batches.md),
and [geometry diagnostics](geometry-diagnostics.md). Python defaults to copied
NumPy arrays; `copy=False` retains read-only native
arrays through their buffer owners, including derived views. Native transforms,
rebasing and material-name decoding still copy; this is not an end-to-end
no-copy geometry pipeline. Cancellation/finalizer deadlocks have been fixed.
The iterator has one producer and no background queue. Its limits do not include
input storage, consumer-retained arrays, report snapshots, or allocator overhead.
These native limits are not process-wide memory bounds.

WASM has raw owned batches, synchronous `model.iterGeometry()` and async
`session.iterGeometry()` for local and worker execution. Batches use copied
JavaScript-owned arrays and counters-only reports; workers transfer the owned
arrays to the caller. These APIs do not expose retained WASM-memory views.
The eager parser projection remains retained until model close. Optional worker
input transfer is implemented; it avoids the worker transport clone for eligible
buffers, not the subsequent WASM input copy.

The remaining candidates below require fresh profiling and source review. In
particular, exporter-wide working-memory bounds and a parallel batch scheduler
are not established by the single-producer iterator. Reports identify product
and leaf outcomes with bounded detail, but do not provide per-face or per-vertex
diagnostics. Their coverage and cost are documented separately.

## Historical roadmap and design

The roadmap below preserves the original performance candidates, measurements,
and proposed stronger geometry contract. The evidence column describes the
September 5 review unless it links to a later control. The current status
above supersedes the older status. These are not fresh measurements of the
current tree. Revalidate each candidate before implementation; do not read the old timings as current
performance or projected gains.

The table updates G1, G4, G5, G8, W3 and M1-M3; the other statuses are from the
October 4 review. Revalidate those rows before treating them as open tasks. See the
[September 26 audit resolutions](audits/2026-09-26.md#resolution-status).

Priorities describe implementation order, not promised speedups. P1 covers
remaining geometry contracts and measured repeated work. P2 covers strong
candidates that need representative profiling. P3 covers workload-specific experiments.

| ID | Status / priority | Work item | Approach and expected benefit | Evidence |
|---|---|---|---|---|
| G1 | Implemented with limits | Extend Python geometry | Selection and pull-based batches are implemented; retained native arrays with `copy=False` are implemented. | [Python geometry](python.md#geometry), [batch limits](geometry-batches.md). |
| G8 | Implemented with limits | Preserve core geometry diagnostics | Reports expose unsupported, fallback and partial outcomes with bounded detail. | [Geometry diagnostics](geometry-diagnostics.md) documents coverage, limits and costs. |
| W1 | Complete | Linear-time WASM aggregate decoding | Forward token streams handle large/nested aggregates; bounded flat aggregates keep the small-value path. | Original 1k/8k reference timings were 20.5/1,259.0 ms. [Follow-up controls](../bench/review/2026-09-05/aggregate-review-fixes/README.md) document the implementation and tradeoffs. |
| P1 | Complete | Hash native type interning | Case-insensitive hashing above the tiny-table threshold; canonical first spellings and stable u16 IDs are preserved. | Original 100k-record timings: 5.9 ms with 1 type, 81.7 ms with 256. [Current interner](../src/slopifc/parser/type_interner.zig). |
| B1 | Complete | Use indexes for Python type queries | Exact queries use indexed rows; inheritance resolves once per type. Multi-type output uses one membership scan to preserve source order. | Original parent/exact query timings: 19.6/2.3 ms. [Current C ABI](../src/slopifc/c_abi.zig). |
| W2 | Complete | Efficient WASM selection indexing | Selected row indices fill lazily and are reused by subsequent indexed access. | Original 8k-row traversal: indexed 1,140.4 ms, iterator 0.71 ms. [Current selections](../packages/wasm/src/core/entities.ts). |
| B2 | Complete | Share Python attribute-name maps | File-scoped immutable name maps key by type and row arity; each entity caches its type. | Original fresh/cached-map comparison: 92.9/12.2 ms. [Current binding](../packages/python/src/slopifc/__init__.py). |
| G2 | P1 dependency for efficient G1; also benefits WASM | Reuse mesh buffers before cloning | Return immutable cached geometry plus transforms. Deduplicate before cloning vertices, indices, normals, and scanning instance bounds. | Existing sharing happens after this work. [Mesh cache](../src/slopifc/geom/mesh_cache.zig), [render builder](../src/slopifc/geom/prepared_geometry.zig). |
| B3 | P2 | Bulk Python entity and value access | Batch descriptors/columns and numeric aggregate buffers. Fill NumPy-owned type-query output directly. | Current recursive decoding crosses ctypes per value; type-query output takes an extra NumPy copy. [Binding](../packages/python/src/slopifc/__init__.py). |
| G3 | Complete | Faster convex profile triangulation | Verified simple convex rings use a linear fan; other rings retain ear clipping. | [Follow-up controls](../bench/review/2026-09-05-convex-profile/README.md) record fixture parity and small/concave cases. |
| G4 | Partly complete | Bound export/geometry working memory | The pull-based iterator budgets output, scratch and context; whole products that exceed the output cap fail. Export-wide limits remain a separate candidate. | [Batch limits](geometry-batches.md), [export preparation](../src/slopifc/serializers/tess.zig). |
| G5 | P2 investigation | Profile export tessellation scheduling | Compare current scheduling with small dynamic chunks, a serial threshold and explicit thread budget; preserve result ordering. | Fresh representative evidence is required; historical dynamic scheduling experiments do not establish a current benefit. [Scheduler](../src/slopifc/serializers/tess.zig). |
| G6 | P2 | Cache resolved placement chains | Resolve parent transforms once per preparation context; retain cycle checks and native concurrency safety. | Every product currently traverses parents for cycle checking and composition. [Placement](../src/slopifc/geom/mapping.zig). |
| W3 | P2 | Compile metadata projection plans | Per-type attribute-position caching is implemented. Profile scanning selected attributes together and avoiding redundant string decoding. | UTF-8 sizing/filling still repeats decoding and source traversal. [Metadata builder](../src/slopifc/wasm_abi.zig). |
| M1 | Implemented with fallback | Native Python path opening | Nonempty regular files read directly into adopted native storage; size changes and other streams use the bytes fallback. `open_bytes` copies caller input. | Source allocation, `readinto` and ownership adoption are implemented in the [binding](../packages/python/src/slopifc/__init__.py). |
| M2 | Complete | Build compact IDs directly | Build u32 IDs directly and widen only when an input ID requires u64. | `IdBuilder` avoids a temporary full u64 column for ordinary IDs. [Record store](../src/slopifc/parser/record_store.zig). |
| M3 | Complete | Optional worker input transfer | Callers can opt into transfer of eligible ArrayBuffer input; ordinary input retains default clone semantics. | Transfer removes the transport clone; the WASM copy remains. [Sessions](../packages/wasm/src/snapshot/session.ts), [snapshots](../packages/wasm/src/snapshot/snapshot.ts). |
| W4 | P3 | Optional WASM GUID index | Index GUID-bearing rows or cache lookups without violating sealed-memory rules. | Every GUID lookup currently scans entity attributes. [WASM ABI](../src/slopifc/wasm_abi.zig). |
| G7 | P3 | Hash large material palettes | Keep cheap linear lookup for tiny palettes; switch above a measured threshold. Preserve insertion order and float equality semantics. | Material interning scans all preceding entries. [Material table](../src/slopifc/materials/material_table.zig). |
| X1 | P3 | SIMD-enabled WASM build | Compare an explicit SIMD target/scanner against baseline across browsers and representative files. | Experiment only; no speedup measured. [Build](../build.zig), [record scanner](../src/slopifc/parser/record_store.zig). |
| T1 | Required with implementation | Expand performance coverage | Preserve reproducible baselines; add geometry, array access, native packing/copy bytes, first-batch latency, throughput, and memory benchmarks. | [Review probes and baseline outputs](../bench/review/2026-09-05/README.md) are preserved. The regular [Python benchmark](../bench/python/README.md) measures opening only. |

**Historical Python geometry design and performance targets**

The following design records the original target. Selection, bounded pull-based
batches, and bounded diagnostic reports now exist as described above; their
actual APIs and limits supersede the proposed names and contracts below.
Retained-native NumPy views are now implemented via `copy=False`; the broader
performance targets below still require measurement.

The performance target is to approach the same Zig geometry workload's native
execution time, with Python overhead tied to batches and array views rather
than vertices, triangles, or individual attributes. Benchmark the actual
boundary cost before setting a percentage target.

1. Reuse the open file and shared Zig geometry engine. Do selection, placement,
   opening subtraction, tessellation, caching, and material resolution in
   native code. Avoid reparsing the source for every geometry request. Keep
   using the shared `geom/prepared_geometry.zig` builder; native pointers and
   WASM offsets belong in their separate ABI adapters.
   The engine's existing geometry support and fallback limits still apply.

2. Expose a retained geometry result and a bounded batch iterator. Illustrative
   method names are `file.prepare_geometry(...)` (implemented today for an
   owned snapshot) and `file.iter_geometry_batches(...)` (proposed).
   Extend preparation and the proposed iterator to accept selected Express IDs
   or type filters before tessellation and a native worker budget, alongside
   the existing scope and opening-subtraction options. A single-product
   convenience call should use the same preparation path. Repeated calls may
   reuse a context keyed by all geometry-affecting options, with an explicit
   cache budget.

3. Keep unique geometry separate from instances by default. Geometry tables
   identify contiguous position/index buffers using offsets and counts.
   Instance tables carry geometry indices, product and representation-item
   IDs, transforms, and material indices. Repeated mapped products should share
   the immutable master before per-instance copies occur. Preserve exclusions
   for differing openings or other geometry-affecting state. Offer expanded
   world-space meshes explicitly for consumers that need them.

4. Return numeric buffers with documented shapes, dtypes, strides, alignment,
   coordinate frames, units, winding, and matrix convention. The current mesh
   backend stores positions/normals as f32 and triangle indices as u32. Expose
   those directly where possible, retain transforms/origin in f64 and Express
   IDs in u64, and use checked lengths/offsets for large buffers. Separate
   position, normal, and index arrays suit the current native layout and NumPy
   consumers. Avoid an extra interleaving/deinterleaving pass for Python.
   Higher-precision output requires preserving precision upstream; casting
   existing f32 vertices to f64 does not restore lost geometry precision.

5. Make NumPy arrays read-only views over native result buffers by default.
   Each array, derived slice, and exposed memoryview must retain a real owner
   for the underlying allocation. Result close releases its own references;
   it must not free buffers still exported to arrays. Do not rely only on an
   ndarray subclass attribute that conversions might drop. Validate the whole
   base/buffer ownership chain. Provide an explicit copy path for writable or
   independently owned arrays. Keep the existing optional NumPy dependency;
   a buffer-view alternative can support consumers without NumPy.

6. Complete batches must own or retain their buffers. Advancing the iterator
   cannot reuse memory still visible through an older batch's arrays. Define
   a batch byte target separately from a hard aggregate budget for in-flight
   mesh output, queued batches, and reorder buffers across all workers. Charge
   actual allocation capacity, including temporary source/destination overlap
   during packing. Reserve bytes before allocations and apply backpressure
   before starting more products. An active product whose allocation cannot
   fit must return a resource-limit failure, rather than wait indefinitely
   while workers all retain partial meshes. Bound scratch and shared cache
   separately. Product counts alone are not a memory bound.

   The initial bounded mode should reject a product that cannot fit the hard
   product/output limit, return a resource-limit diagnostic, and release its
   partial allocations. A product may exceed the preferred batch target and
   occupy its own batch only if it still fits the hard limits. The current
   engine builds complete products, so sub-product splitting needs a separate
   engine change. Any later oversized-product override must be explicit and
   must not claim the same hard memory bound. Reuse the existing WASM limited
   allocator/scratch-budget approach where applicable, while preserving the now-observable allocation failures. Complete G8's
   per-item status contract for unsupported and fallback geometry.

   Retaining every batch deliberately increases memory; streaming bounds
   producer working memory only when the consumer releases batches. Report
   consumer-pinned buffers and input-file storage separately from that bound.
   For shared geometry across batches, use documented stable geometry handles
   or batch-local references with retained owners. Cache eviction must never
   invalidate exported buffers or hide pinned bytes from memory accounting.

7. Run geometry jobs in native workers with the GIL released. Cross the ABI
   once per preparation/batch and fetch descriptors in bulk. Avoid per-product
   Python callbacks in worker loops. Expose cancellation/progress through
   coarse polling if needed. Pin the input file while work is in flight and
   serialize conflicting close operations. Audit existing lazy materialization
   and shared caches before permitting concurrent jobs on the same File.
   Support a shared worker budget to avoid oversubscription across models.

8. Make optional output computation optional in the engine. If normals,
   materials, or bounds are disabled, bypass the work where geometry algorithms
   permit it; omitting the final Python array alone does not save tessellation
   cost. The current `Mesh` requires normals, so a normals-free path needs a
   deliberate internal contract change. Preserve exact bounds where required;
   transforming a local box gives conservative bounds for rotated meshes.

9. The original proposal was to complete G8 before exposing detailed geometry
   statuses through Python. Geometry reports now expose product and item outcomes;
   see the current diagnostics documentation. At the original review, `?Mesh`
   and `?[]ItemMesh` results collapsed
   missing, unsupported, and failed geometry into null. Boolean operations
   could return an unclipped first operand after failure, and a product could
   retain successful parts while dropping failed parts. The binding cannot
   reconstruct reasons that the core does not preserve.
   Replace or supplement optional results with structured per-item outcomes
   and propagate them through mapping, tessellation, cache entries, and product
   assembly. A cache hit must retain the original outcome/diagnostics too.

   Distinguish complete success, partial output, empty, unsupported, and failed
   products. Record fallback separately so it can accompany partial or otherwise
   complete output. Attach product and representation-item IDs and distinguish
   out-of-memory, configured resource limits, invalid input, and unsupported
   geometry. Preserve emitted fallback geometry only with its reason attached.
   Report attempted/exported/skipped products plus attempted/emitted/failed/
   unsupported items and fallback counts. Product-level counts alone cannot
   detect a dropped body item. Test a successful and failed item in one product,
   failed boolean/opening operations, allocation failures, and cached failures.

10. Extend the existing native ABI, Python wrapper, wheel packaging,
    documentation, examples, and ABI-symbol checks together. Review whether
    ctypes plus a correctly retained buffer owner is sufficient. Use a small native buffer exporter if
    needed for reliable ownership; rewriting the entire binding is not a
    prerequisite for a bulk geometry API. Update the ABI version if its
    compatibility contract changes. Keep parser-only open lazy with respect
    to geometry caches and allocations.

**Geometry acceptance criteria need correctness and measured overhead.**

| Check | Required evidence |
|---|---|
| Output parity | Match core geometry for supported IFC2X3/IFC4/IFC4X3 fixtures: product coverage, mesh counts, topology, transforms, materials, units, openings, and tolerances. |
| Diagnostic fidelity | Test partial products, unsupported items, boolean/opening fallback, allocator failures, configured budget exhaustion, and cached outcomes. Reconcile item coverage with product status and emitted geometry; partial output must never be labeled complete success. |
| Buffer ownership | Arrays and derived views remain valid after batch advancement, iterator/result disposal, and file closure following completed preparation. Verify release after the last view disappears, including error/cancellation paths. |
| Copy accounting | Assert buffer-address sharing and dtype/stride correctness. Measure native-to-native clone/packing bytes separately from native-to-Python copies, including peak overlap while old and new buffers coexist. Prefer adopting mesh allocations through bulk descriptors; a NumPy view over a newly packed slab does not establish an end-to-end no-copy path. Metadata wrappers may allocate. |
| Instancing | A repeated-mesh fixture builds/retains unique geometry once within the configured cache policy. Report master count, instance count, cache hits, and bytes cloned. |
| Concurrency | Another Python thread can progress during native tessellation. Test active-job file closure, same-file access policy, deterministic output, and bounded total worker count. |
| Streaming | Report time to first batch, steady throughput, peak RSS, reserved/allocated output capacity across workers, queued/reorder bytes, scratch, cache, and consumer-pinned buffers. Test one product larger than the hard limit, several workers nearing it together, and a product above the batch target but below the limit. Verify explicit resource-limit outcomes and cleanup; compare promptly released and intentionally retained batches. |
| Boundary overhead | Compare identical geometry/options/worker counts through direct Zig and Python calls. Separate parsing, preparation, packing, descriptor wrapping, array access, and explicit copy time. |
| Workload range | Small models, dense faceted meshes, repeated mapped objects, sparse 64-bit IDs, mixed CSG costs, long convex/concave profiles, and large coordinates. Include cold and repeated requests. |
| Packaging | Build/import/ABI checks on supported Linux, macOS, and Windows wheels; verify NumPy and non-NumPy paths. |

For follow-up work, use the current contracts linked above and profile candidates
against preserved baselines. The single-producer batch iterator already rejects
oversized products under its configured limits; multi-worker reservations and
exporter memory architecture need separate designs and measurements.

The timings above came from synthetic fixtures on an Apple M4 Max, Zig 0.16.0
ReleaseFast, Bun 1.3.14, Python 3.13.12, and NumPy 2.5.1. Python timings are
medians of seven repetitions; open timings include close. WASM reads use five
repetitions, except selection indexing uses three. Geometry timings measure
preparation only. Each case has a warmup. The type-diversity fixture uses
schema-neutral custom types with empty argument lists. These measurements
compare existing workloads and behaviors, not implemented optimization gains
or projected Python geometry performance.

The [archived diagnostic probes](../bench/review/2026-09-05/README.md) include
fixture generators, commands, timing boundaries, the attribute-cache comparison,
and the original emitted baseline summaries for these numbers. Their paths are
portable across checkouts. Individual repetition samples were not captured in
the original review, so the preserved outputs are summaries, not raw timing
distributions. Keep those historical files unchanged and save new runs
separately. Integrate future regression cases with the normal benchmark schema,
including individual samples and artifact/source provenance.
