# Owned geometry batches

The opt-in Zig `slopifc.geometry_batches.Iterator` prepares geometry on demand.
Create it with an open `IfcFile`, existing preparation flags, optional product
IDs, byte limits, cancellation token and optional bounded diagnostic storage.
Call `next()` until it returns null and destroy each returned `Batch` when done.
Destroy the iterator on exhaustion, error or early exit.

The iterator borrows the file and cancellation/detail storage. Keep them alive
until iterator destruction and serialize access to the iterator, its batches
and the file. A completed batch owns all geometry, entity, material and transform
arrays. It remains valid after advancing or destroying the iterator and after
closing the file. The backing allocator must outlive the iterator and every
retained batch. Destroy each handle exactly once. Native and Python adapters are
described below; the [.NET adapter](../packages/dotnet/README.md#geometry-batches)
also returns owned copies. WASM `model.iterGeometry()` returns JavaScript-owned
copies, as does async `session.iterGeometry()` for local and worker sessions.
Both APIs and their close/cancellation behavior are documented in the
[WASM package README](../packages/wasm/README.md#owned-geometry-batches).
Worker batch transport remains separate. Existing full
snapshots retain their copying and ownership behavior.

With one worker there is no background work: calling `next()` provides
backpressure. With more, threads walk a bounded distance ahead, also between
calls to `next()`, and then wait. `next()` assembles their products in file
order, so batches do not depend on the number of workers. Zero workers is
[automatic](native-geometry.md#workers).

Product selection intersects the requested scopes; omitted IDs select all, while
an empty list selects none. Full-model dependencies remain available. The opening/color indexes and mapped-mesh cache are reused across
batches, but mesh, instance, material and entity indices are local to each batch.
Coordinates use the existing metre-based render contract; each batch has its own
origin and bounds. Restore that origin to compare/federate batches. No final
whole-model bounds are promised before traversal finishes.

On native builds with thread support, ordinary rebased iterators in best effort
or diagnostics-off mode also start a new batch when adding a product would make
the combined bounding box span more than 8 km diagonally. This applies even
with one worker. The box covers the transformed meshes in metres, including
offsets inside solids and maps. Products stay in file order, so a file that
alternates between distant sites can yield many small batches. Apply each
batch's `world_from_model` in double precision to bring them together.

The target keeps the ends of a long route closer to each batch's origin.
A single wider product stays whole and can still fail the usual
[render precision checks](geometry-diagnostics.md). The 1 mm limit is unchanged.
Strict mode, explicit world coordinates, live projections and WebAssembly
keep their byte-only boundaries. A full snapshot still uses one frame.

`target_bytes` is a preferred stopping point checked between whole products.
`output_limit_bytes` is a hard cap on simultaneously allocated batch buffers,
packing tables and source/destination overlap. The temporary meshes of a product
are not part of it. The cap
charges requested allocation capacity, including unused chunk space, before
allocation. Only bytes that reach the batch count towards the target, so a
mesh from the cache and one built again cut batches at the same product. A
product may exceed the preferred target only while the hard cap
still permits it. A product or packing operation that cannot fit fails explicitly
with `GeometryTooLarge`; no unbounded retry or partial successful batch is returned.
This can require increasing the hard limit even if a product would fit alone.

`scratch_limit_bytes` is what the work on one product may use, on whichever
thread. What other threads do therefore never excludes a product. A mapped mesh
is built apart from the product that uses it, with the same limit again, because
the cache may or may not have it already. The meshes of a product have a fixed
limit of 128 MiB, and the mapped meshes it uses one of 512 MiB. A mapped mesh
that a product repeats counts once, unless its transform has to be baked in.

So scratch is not a cap on the total. In the worst case every worker uses twice
the limit, plus up to 5 MiB that it keeps between products. Finished products
that wait for `next()` come on top: threads start no new ones while the waiting
meshes are larger than the scratch limit, except in the run of eight products
that `next()` needs. In practice few products need much,
and eight workers take little more than one. Set `workers` to 1 or lower the
limit where the total must stay small. On Windows, a product that needs more
than 4 MiB reserves the whole limit while it is worked on, but only uses the
part it needs.

At a spatial boundary the iterator keeps one walked product for the next
pull, including its meshes and any borrowed masters. It occupies an existing
worker slot or, with one worker, stays in scratch while the previous batch is
finalized. Its report and product counts become visible when it is consumed.
Closing the iterator releases pending work.

The context limit is a hard cap for the iterator: selection membership and
opening/color indexes. The mesh cache has its own limit, and its tables and
meshes count as scratch. WebAssembly has no threads. There the scratch limit
caps all scratch, and the cache is part of the context. Input file storage and
its lazy materialization belong to the caller and are outside producer limits.
Underlying allocator bookkeeping is not included. Fixed iterator/ledger/batch
handles add their `@sizeOf` values to the configured bounds.

`memory()` reports output/scratch/context high-water capacities, current cache
payload, fixed iterator controls and consumer-pinned batch capacities. Its
scratch is the total of all workers, finished products and the mesh cache, so it
can be larger than the scratch limit. Completed batches are no longer producer
working memory. Deliberately keeping every batch increases the separately
reported consumer-pinned amount; destroying a batch releases it. There is no
unreported output queue or borrowed cache lifetime.

Each batch counts the [products](native-geometry.md#product-counts) since the
batch before it, and the iterator the products so far. Only the iterator's
counts include products left out after the last batch.

The iterator retains an aggregate diagnostic report for attempted work. It uses
best-effort mode by default; strict mode rejects incomplete geometry. Optional
detail records use caller-provided bounded storage. In best-effort mode a
product's own work, scratch or representability limit excludes that product, as
in full preparation. `next()` skips a batch whose products were all excluded,
so null still means exhaustion. Allocation failure, the output and context caps, and
cancellation are fatal in both modes and make subsequent `next()` calls fail
with `IteratorFailed`. Earlier batches remain valid. Cancellation is cooperative:
it is checked before each product and allocation-bearing work, rather than
preempting an arbitrary CPU-only geometry operation.

The [paired controls](../bench/review/2026-10-05/owned-batches/README.md) record
default-path parity, first-batch latency, throughput and released/retained memory.

## Keeping a whole route in Python

Use `prepare_geometry_frames()` to collect the iterator in one call. It accepts
the same options, filters, `batches`, `copy` and `workers` as `iter_geometry()`.
The result owns a tuple of snapshots in pull order. Its `products` and
`report` include the final pull, even when no frame was returned.

```python
with slopifc.open("route.ifc") as model:
    route = model.prepare_geometry_frames(
        slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=64))

if route.instance_count:
    i = route.instance_count - 1
    frame_index, local = route.locate_instance(i)
    frame = route.frames[frame_index]
    product = frame.entities.express_ids[frame.instances.entity_indices[local]]
    mesh = route.instance_mesh(i)  # world coordinates in float64 metres
```

Global instance indices start at zero and follow frame order. Each frame
keeps its own entity, mesh and material indices. Pass `world_coordinates=False`
for coordinates relative to that frame. For camera-relative rendering, keep
the camera position in float64 world metres. For each frame compute
`(frame.model_origin - camera_world).astype("float32")` and add this offset
once to the positions produced by its local instance matrices before applying
the view rotation. Converting the world positions to float32 first loses precision.

All frames stay in memory, including meshes repeated across frames.
`copy=False` pins native buffers instead of copying them. Iterator budgets
do not cap the retained total. Stream with `iter_geometry()` to release
frames as you go. The spatial splitting limits above still apply, including
byte-only boundaries in strict mode and the unchanged 1 mm check for a single
wide product. `prepare_geometry()` continues to use one origin and can leave
out distant parts. Check `products.left_out` for either API.

## Native and Python adapters

The `slopifc_native_geometry_iterator_*` entrypoints in
[`slopifc_geometry.h`](../include/slopifc_geometry.h) are exported by both native
libraries. They use `SlopIfcStatus`, including cancellation `7`, geometry/resource
failure `8`, and strict incomplete geometry `9`. `create` takes the same
`SlopIfcGeometryOptions` as full preparation; mode 0 means best effort, and
instancing is rejected. A null limits pointer selects the core defaults; explicit
`SlopIfcGeometryBatchLimits` require version 2 and size 48. Zero budgets are not
default aliases.

`create` borrows the file until `iterator_close` and copies the options. Reading
the file while threads work ahead is safe. `next`
returns an owned batch, or success with a null output at exhaustion. Read arrays
through `batch_descriptor` and destroy with `batch_close`, never the full-snapshot
`geometry_close`. Serialize all calls and batch destruction for a given iterator,
even after exhaustion. `iterator_cancel` may run concurrently with preparation,
but its handle must stay alive: cancel must not race with close. No external
cancellation-token lifetime is required.

`iterator_report` returns an immutable owned snapshot covering work so far.
Existing report JSON/getter/close functions apply; advancing or closing the
iterator cannot change that snapshot. This optional copy and JSON serialization
are outside producer caps, as are retained input file storage and allocator
bookkeeping. `control_bytes` includes the native adapter and its bounded detail
array. `consumer_pinned_bytes` counts owned native batch storage, including
capacity, until each batch is closed.

```python
import slopifc

with slopifc.open("model.ifc") as model:
    limits = slopifc.GeometryBatchOptions(target_bytes=1024 * 1024)
    with model.iter_geometry(batches=limits) as batches:
        for geometry in batches:
            consume(geometry)  # owned, read-only NumPy arrays
        report = batches.report
        products = batches.products  # with_body, emitted, left_out
        memory = batches.memory
```

By default Python copies each batch into the existing `Geometry` representation, then
immediately releases the native batch. NumPy arrays, report dictionaries and
their memory are owned by the caller and are outside native memory counters.
Pass `copy=False` to `model.iter_geometry(...)` (or
`model.prepare_geometry(...)` for a full snapshot) to retain native read-only
numeric buffers. NumPy base objects retain ownership through `np.asarray`,
slices, reshapes and memoryviews. Use `array.copy()` for writable arrays.
Retained batches remain in `consumer_pinned_bytes` until their final view is
released; retaining many batches can exceed the iterator working budgets.
Material names and reports still copy into Python objects; `mesh()` rebases
triangle indices with a copy and `instance_mesh()` materializes transformed data.
Empty spans use empty NumPy allocations.
Releasing the last native view takes the model lock. If another thread owns it,
finalization defers cleanup as described below.

Arrays survive file and iterator closure. Each array set retains its own origin
and local table indices; do not concatenate indices without remapping. Python
moves each batch to its origin by default, so apply that batch's
`world_from_model` before combining raw instance matrices.

The iterator pins native file storage, so an active iterator can finish after
`File.close()`. That file is logically closed to new preparation, and its parser
storage is released after the final iterator closes. Use a context manager or
explicit `close()` on exhaustion, errors or early exit to release caches. Report
and memory properties require an open iterator; returned dictionaries survive
closure. `cancel()` can be called from another thread. Native failures are
terminal; a failed Python copy closes the iterator to prevent skipping a product
on retry. Previously returned arrays remain valid.

`GeometryOptions` supplies selection, flags and diagnostic capacity. Batches
always collect counters in best-effort mode unless `diagnostics="strict"` is
specified. Report details are requested with `diagnostics="best_effort"` (or
strict) and `diagnostic_capacity`; reports are copied only when requested.

Finalizer cleanup uses a nonblocking attempt to acquire the model lock. If
another thread owns it, the model lock queues cleanup and retains the native
owner (and iterator model lease) until release completes. Unlocking drains
queued cleanup; the finalizer also retries after enqueueing to cover an unlock
that happened concurrently. No cleanup thread is created.
This prevents cyclic GC at a cancellation call boundary from waiting for the
model lock while close waits for cancellation. Cancellation retains its existing
independent lock and can still interrupt a long native next call. Explicit close
remains synchronous; iterator destruction still holds both lifetime locks.
Queued cleanup drains without requiring another API call once outstanding
operations release their locks. A cleanup callback that repeatedly raises stays
queued for a later lock release; asynchronous exceptions can also interrupt
draining. Use context managers or explicit close for deterministic shutdown.
A permanently blocked native operation can delay cleanup, as it delays explicit
close. Forked children can create fresh models; forking active native calls or
using inherited models whose locks were held by another thread is unsupported.
