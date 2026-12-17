# Spec: Representation-map mesh cache for OBJ export

Status: implemented (see GitHub issue #38 and its implementation PR)
Date: 2026-07-19
Scope: OBJ export tessellation path (`geom.walkElementGrouped` → `mapBodyItemMesh`)

> **Historical note.** This spec was written while geometry was tessellated by
> OpenCASCADE, and its motivation section measures OCCT-specific costs (the
> `Standard_ErrorHandler` mutex, `BRepMesh` allocation). OpenCASCADE has since
> been removed — tessellation is pure Zig. The cache is implemented, but the
> design and eligibility descriptions below record the original proposal, not
> a current API contract. Consult [mesh_cache.zig](../src/slopifc/geom/mesh_cache.zig)
> and the callers for current behavior; the profiling numbers and named kernel
> internals are historical.

## 1. Motivation

Profiling the OBJ export of `samples/2025_BIMfundamentals/model_188.ifc`
(3.8 MB input, 3.3 s convert, ~3.25 s of it export) showed:

- The write phase is negligible (post-ChunkWriter, commit `d90d209`); all
  export time is in the parallel tessellation phase (`tessShard`).
- ~60% of every busy worker's samples sit in `__psynch_mutexwait` /
  `__psynch_mutexdrop` on **one process-global OCC mutex** — the
  `Standard_ErrorHandler` registry, entered from
  `NCollection_IncAllocator::AllocateOptimal` on *every allocation inside
  `BRepMesh`* (Homebrew OCCT 7.9.3 is built with signal-converted
  exceptions). Thread scaling caps at ~2.3× around 8 threads and goes
  negative beyond (1t: 6.36 s, 8t: 2.77 s, 14t: 3.32 s). A thread-count cap
  is not a general fix: `model_134` is fastest at 14 threads.
- The file has **967 `IFCMAPPEDITEM` instances sharing 32
  `IFCREPRESENTATIONMAP` definitions** (family-heavy model). The walker has
  no cache: `appendBodyItems` (mapping.zig) flattens each `IfcMappedItem`
  into `(leaf item, accumulated transform)` and `mapBodyItemMesh` (geom.zig)
  re-tessellates the identical leaf geometry through OCC per occurrence.

So ~97% of this file's OCC work is redundant, and that redundant work is
what feeds the mutex contention. Caching the tessellation per shared leaf
item attacks both the work volume and the contention at once.

## 2. Current architecture (facts the design relies on)

- `mapping.resolveProductBodyItems` returns `[]BodyItem` where
  `BodyItem = { item: EntityInstance, transform: Mat4 }`. `transform`
  (`accum`) is the composed `MappingTarget × inverse(MappingOrigin)` chain;
  identity for non-mapped items. Recursion into a mapped representation only
  happens through `IFCMAPPEDITEM` (`appendBodyItems`, depth-guarded).
- The **same leaf `EntityInstance` id** appears in many products' BodyItem
  lists when they share a representation map — the leaf item id is a valid
  cache key; no new resolution logic is needed.
- `mapBodyItemMesh(file, alloc, item, accum, host, subtract_voids, placement)`
  bakes `accum` into the geometry *before* tessellation (`transformExtrude`,
  `collectFaceted(…, accum)`, etc.) and returns a product-local-frame mesh.
  The caller (`walkElementGrouped`) then applies the product placement to the
  mesh vertices via `applyPlacement` — which already demonstrates the
  "transform a finished mesh's f32 verts/norms through a f64 Mat4" pattern.
- `occ.Mesh` buffers (`verts`, `norms`, `tris`) are malloc-backed
  (`occ_free` in `deinit`); `tessShard` workers already rely on that to move
  meshes across arena resets.
- Host-void subtraction (`subtract_voids`) only affects the plain-extrude
  branch of `mapBodyItemMesh`, and is host-specific (openings cut in
  product-local frame).
| Precedent for shared lazy caches under the parallel walkers:
  `void_graph.getOrBuildIndex` (mutex-guarded, process-global).

## 3. Design

### 3.1 Core idea

Tessellate each shared leaf item **once, in item-local frame**
(`accum = identity`), keep that master mesh in a cache keyed by the leaf
item's entity id, and satisfy each occurrence by **cloning the master and
transforming the clone's vertices by that occurrence's `accum`** (same math
as `applyPlacement`). Everything downstream (placement application, material
lookup via `bi.item.id`, merge, serialization, `deinit`) is unchanged.

### 3.2 Eligibility (when the cache may be used)

Fall back to the existing direct path unless ALL hold:

1. **Reached via a MappedItem.** Add `via_map: bool` to `BodyItem`, set by
   `appendBodyItems` when `depth > 0` (depth only increments through
   `IFCMAPPEDITEM` unwrapping). This restricts caching to geometry that is
   actually shared; caching every leaf would pin every product's mesh in
   memory for the whole export for zero hit-rate.
2. **`accum` is rigid**: orthonormal rotation columns and `det > 0`, within
   tolerance (~1e-9). Two reasons:
   - *Scale*: tessellation deflection is absolute (`0.1`); tessellating in
     local frame and scaling after would change effective mesh quality.
   - *Mirror* (`det < 0`): flips triangle winding; the direct path lets OCC
     handle orientation, the clone path would emit inside-out faces.
   Add `Mat4.isRigid() bool` (column norms ≈ 1, pairwise dots ≈ 0, det > 0).
   Note `invertOrthonormal` already assumes orthonormality on this chain, so
   in practice almost all mapping transforms qualify.
3. **No host-void interaction**: `!subtract_voids or
   !void_graph.hostHasOpenings(file, host)`. Openings are cut per-host into
   the item's prism, so a voided occurrence must not share a cached mesh.
   (Conservative: bypasses the cache for all items of a host with openings,
   not just extrude items. Mapped family items on voided hosts are rare.)

### 3.3 Cache structure & concurrency

```zig
// geom/mesh_cache.zig (new file)
pub const MapMeshCache = struct {
    const Entry = struct {
        ready: ReadyEvent = .{}, // one-shot pthread condition-variable event
        // null after `ready` is set => tessellation failed; callers fall
        // back to the direct path (failure is NOT retried).
        mesh: ?occ.Mesh = null,
    };
    mutex: pthread mutex,
    entries: std.AutoHashMapUnmanaged(u32, *Entry) = .empty, // leaf item id
    alloc: std.mem.Allocator,               // arena from obj write / c_alloc

    /// Returns a CLONE of the master mesh transformed by `accum`, or null
    /// (miss-and-failed / caller should run the direct path).
    pub fn getOrBuild(self: *…, file, item, accum, buildFn) ?occ.Mesh
    pub fn deinit(self: *…) void            // frees masters via mesh.deinit
};
```

Protocol in `getOrBuild`:

1. Lock, `getOrPut(item.id)`.
   - Hit + entry ready → unlock, clone + transform, return.
   - Hit + pending → unlock, `entry.ready.wait()`, then clone or null.
   - Miss → insert pending entry, unlock, **tessellate outside the lock**
     with `accum = identity`, store result (or null on failure),
     `ready.set()`, then clone for self.
2. Clone the `verts`, `norms`, and `tris` buffers with the preparation
   allocator so each `ItemMesh` owns the buffers released by its `deinit`.
3. Transform clone by `accum` using the existing `applyPlacement` logic
   (hoist it from `geom.zig` private scope or duplicate the 20 lines).

Distinct maps tessellate concurrently (lock is only held for map lookup /
insert); same-map waiters block on the entry's one-shot condition-variable event, which is
exactly the redundant work we're deleting. Expected cardinality is tiny
(32 entries on model_188), so a single map-level mutex is enough.

### 3.4 Wiring

- `obj_serializer.write` creates one `MapMeshCache` before the tessellation
  phase and passes `*MapMeshCache` into `tessShard` → `walkElementGrouped`;
  `deinit` after the serial write phase (masters outlive all clones — clones
  are independent copies, so lifetime ordering is actually free).
- `walkElementGrouped` gains a `cache: ?*MapMeshCache` parameter, forwarded
  to `mapBodyItemMesh`. In `mapBodyItemMesh`, the new first step:

  ```
  if (cache) |c| if (bi.via_map and accum-is-rigid and no-void-interaction)
      if (c.getOrBuild(file, item, accum, buildIdentityMesh)) |m| return m;
  // …existing direct path unchanged (also the fallback)…
  ```

  where `buildIdentityMesh` is the existing body of `mapBodyItemMesh` with
  `accum = identity, host = null, subtract_voids = false` — i.e. a
  recursive call `mapBodyItemMesh(file, alloc, item, Mat4.identity(),
  null, false, Mat4.identity(), null)` (cache=null to avoid re-entry).
  No dispatch logic is duplicated.
  - **Allocator caution**: the master build runs on the *calling worker's*
    arena for transients, but the resulting mesh buffers are already
    C-allocated, so the master survives arena resets. Same guarantee
    `tessShard` relies on today.
- Callers to update: `tessShard` and any other `walkElementGrouped` call
  sites. Pass `null` where caching is not wanted.
- The env knob `SLOPIFC_OBJ_THREADS` (added during profiling) stays as an
  independent tuning escape hatch.

### 3.5 Explicit non-goals

- **Byte-identical output is NOT preserved** (see §5).
- STEP/B-Rep shape path (`walkElementGroupedShapes`): out of scope; shapes
  have different ownership semantics.
- Caching non-mapped repeated geometry (identical profiles across distinct
  entities): different keying problem, separate effort.
- Cross-file/persistent caching; eviction policy (cache is per-export,
  bounded by unique map count).
- Fixing the OCCT `Standard_ErrorHandler` mutex itself (that's an OCCT
  build-flag issue — rebuild without signal conversion; environment work,
  not repo code).

### 3.6 Adaptive bailout (added after issue-38 bench feedback)

Initial bench numbers on `samples/2026_BIMprojects/model_6_arc.ifc`
(535 MB, 649 `IFCMAPPEDITEM` over 615 `IFCREPRESENTATIONMAP`,
~1.05× sharing ratio) showed the cache as **neutral at best, 9%
slower than main at worst** — the per-lookup mutex/event cost is paid
on every mapped item even when reuse never happens.

Fix: `disabled` is an `std.atomic.Value(bool)` read with a
**lock-free relaxed load on the fast path** (and re-checked under
the mutex for correctness). When `misses` reaches
`defaultBailoutAfterMisses` (32) **without any hit** having been
recorded, set `disabled = true`. The value only ever transitions
`false -> true`, so a stale `false` read at worst costs one extra
cache lookup before the next caller observes `true`.

Subsequent `getOrBuild` calls return `null` immediately, letting
callers fall through to the existing direct tessellation path
(already the documented behavior for misses/failures). Existing
in-flight masters still complete; same-key waiters still receive
them via the entry's `ReadyEvent`. This is a **soft shutdown**, not
a teardown — `deinit` at end of export still runs.

**Why an atomic, not a regular bool field**: a regular `bool` read
under the mutex adds a (predicted-false) branch on every cache
lookup. On family-heavy files the cache is the hot path; even a
single branch under a contended mutex measurably slows the export
(~7–10% regression on `model_188` in early iterations). The
relaxed-load fast path is essentially free on modern x86 — a plain
load — and the value only ever moves one way, so the relaxed-order
fast path is safe.

Threshold rationale: `model_188` has 32 unique leaves reused 967
times, so amortization kicks in long before the 32nd miss. Files
with ~1:1 mapped-items-to-repmaps (no sharing) trip the threshold
and shed the per-lookup overhead. Files with light sharing (3–5×)
also trip it; the cost-benefit at that sharing ratio is borderline
on a 4-core box and the user-friendly behavior is "neutral, not
slower."

Counters are exposed in the OBJ header as
`# map cache: hits=N misses=N failures=N disabled=bool` so a single
`grep` confirms whether the cache helped or bailed for any file.

**Bench results** (ReleaseFast, `SLOPIFC_OBJ_THREADS=8`, repeat 3,
warmup, on 10-file BIMfundamentals set + `model_6_arc`):

| binary        | total convert | vs main |
|---------------|--------------:|--------:|
| main          | 40.64 s       | 1.00×   |
| PR41 (orig)   | 19.81 s       | 2.05×   |
| PR41+bail bool| 20.29 s       | 2.00×   |
| PR41+bail atom| 20.13 s       | 2.02×   |

For `model_6_arc` specifically (4 threads, 5 reps):

| binary        | median | min | vs main |
|---------------|-------:|----:|--------:|
| main          | 20.0 s | 18.2 s | 1.00× |
| PR41 (orig)   | 21.9 s | 20.0 s | 0.91× |
| PR41 + bailout| 19.5 s | 19.0 s | **1.03×** |

The bailout reclaims the 9% regression on no-sharing files and is
noise-neutral on family-heavy files.

## 4. Expected impact

model_188: unique tessellations drop from ~1500 to ~560 (32 map sources +
~530 non-mapped items — measure exact split during implementation). Serial
tessellation time was 6.36 s; if mapped occurrences carry most of it, export
should land in the few-hundred-ms range, and with 30× fewer BRepMesh runs
the error-handler mutex pressure collapses, improving parallel efficiency
for the remaining work too. Files with no MappedItems (or 1:1 maps) are
unaffected — one extra bool check per item.

## 5. Output-equivalence caveat (user-visible)

The current path transforms *input geometry* (profile loops) by `accum` and
tessellates the transformed solid. The cached path tessellates the
identity-frame solid and transforms the *output vertices*. For rigid
transforms these are geometrically equivalent but **not bit-equal**:

- float rounding differs (f64 transform of f32 verts vs OCC-internal math);
- OCC meshing decisions (seam placement on curved faces, interior-point
  insertion) can differ between a rotated and an unrotated solid, changing
  triangle counts/order for curved geometry.

Existing serializer/geometry tests assert structure (counts, presence,
materials), not exact coordinates, so they should pass. The
`bench/cli/export.py` + golden-file `cmp` verification used for the write-path
change does **not** apply here; verification is by mesh-equivalence tests
(§6) and visual/statistical checks (vertex/triangle totals per object).

## 6. Test plan

1. **Cache reuse**: fixture with one `IFCREPRESENTATIONMAP` + 3
   `IFCMAPPEDITEM`s at different translations/rotations → 3 objects with
   identical `nv`/`nt`, vertices related by the respective transforms
   (compare against direct-path meshes within epsilon ~1e-4). Expose
   `hits`/`misses` counters on `MapMeshCache` and assert `misses == 1,
   hits == 2`.
2. **Rigidity bypass**: `IFCCARTESIANTRANSFORMATIONOPERATOR3D` with
   `Scale = 2.0` → cache bypassed (miss counter unchanged), output matches
   direct path exactly (it IS the direct path).
3. **Void bypass**: mapped item on a host with an `IfcRelVoidsElement`
   opening → cache bypassed.
4. **Failure memoization**: unmappable leaf behind a map → one build
   attempt, subsequent occurrences fall back without re-tessellating.
5. **Concurrency**: `walkElementGrouped` under `tessShard` with >1 thread on
   a fixture with many mapped occurrences of one map — meshes all valid
   (run with the race-friendly seed; the event protocol is the thing
   under test).
6. **Existing suite** (`zig build test`) passes. The grouped mapped-item
   regression test is the key canary.
7. **Bench**: `(cd bench/cli && bun run export -- --repeat 3 --warmup --limit 3)` before/after;
   report per-file `export_ms` (model_188 and model_134 are the interesting
   rows). Sanity-check output plausibility: per-object `v`/`f` counts equal
   to baseline for box-like (non-curved) geometry.

## 7. Open questions

1. Cache placement: parameter-passing (spec'd above) vs process-global à la
   `void_graph`. Parameter is chosen for testability and per-export
   lifetime; the cost is touching ~4 call sites.
2. Should curved mapped geometry (cylinders/arcs) reuse be gated off if
   triangle-pattern differences vs baseline matter to any consumer? (No
   known consumer cares; OBJ is already viewer-oriented.)
3. Memory cap: masters are bounded by unique-map count; a defensive cap
   (e.g. stop caching past 256 MB of master meshes) is cheap to add but
   likely unnecessary — decide during review.
