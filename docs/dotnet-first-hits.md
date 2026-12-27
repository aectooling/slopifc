# First ray hits in .NET

Use `FirstHits` to ask which drawn surface a ray reaches first. A surface can
be open, such as a surveyed pavement. For a one-off query on any `IIfcReader`,
including a committed edit model, import `SlopIfc` and call the extension method.

```csharp
using SlopIfc;

using var model = IfcModel.Open("museum.ifc");
ulong[] dome = [120, 135]; // Express IDs of the products with bodies
double[] origins = [2, 3, 1.6,  4, 5, 1.6];
double[] directions = [1, 0, 2,  0, 1, 1];
IfcRayHits hits = model.FirstHits(origins, directions, new() { Products = dome });
for (int i = 0; i < hits.Count; i++)
{
    if (hits.Products[i] == 0) continue;
    Console.WriteLine($"#{hits.Products[i]} at {hits.Distances[i]} m, Z = {hits.Points[3*i+2]} m");
}
```

Inputs are flat XYZ triples of doubles. Pass one direction for all origins or
one per origin. Direction length does not affect the reported distance. Incomplete triples,
mismatched counts, nonfinite components and zero directions throw
`ArgumentException`. Empty origins and directions yield no results.

* Coordinates and distances use **world metres**, even for millimetre files.
  The index applies the instance matrix and each batch's `WorldFromModel`
  once. Leave `ModelOrigin` alone. No geographic projection is applied.
* Results follow input order. A miss has product **0**, distance
  **positive infinity** and three **NaN** coordinates. Results own their arrays.
* Both triangle faces count. The nearest forward intersection wins, including
  distance zero. Exact ties choose the smaller Express ID. A ray in a
  triangle's plane gives no crossing of that triangle. For a ray starting on
  a surface, offset its origin if the surface should be excluded.
* `Products = null` includes all drawn products. An empty collection includes
  none. Duplicate IDs have no effect. Use actual body owners, such as the
  individual slabs of a gable. Selecting a parent does not expand its parts.

## Roof heights and repeated queries

The reader shortcut prepares the selected bodies with default opening cuts,
without normals or optional bounds, then disposes that preparation. For
multiple casts, keep one preparation and change the query filter as needed.

```csharp
using var drawn = model.PrepareGeometry(new() { IncludeNormals = false });
var slopes = new IfcRayOptions { Products = [slab1Id, slab2Id] };

// At each XY start above and below the entire roof, in world metres.
var top = drawn.FirstHits([5.95, 2.65, 30,  5.30, 2.65, 30], [0, 0, -1], slopes);
var underside = drawn.FirstHits([5.95, 2.65, 0,  5.30, 2.65, 0], [0, 0, 1], slopes);
for (int i = 0; i < top.Count; i++)
{
    double height = top.Points[3*i+2]; // NaN outside or over a through-hole
    double lowest = underside.Points[3*i+2];
    Console.WriteLine($"{height} / {lowest} m");
}
```

These are the highest and lowest crossings among the selected products. If
slabs overlap they may belong to different products. A 220 mm skin at 40°
has a vertical separation of about 0.287 m. At a through-hole both rays miss
unless another selected surface lies along the ray.

Queries see exactly the tessellated preparation, including its selection,
sampling and opening settings. Keep opening elements out of the filter if
`Voids` was enabled. Check `drawn.Products.LeftOut` and
`drawn.Products.OpeningFallbacks` for missing bodies and failed cuts. The
index cannot recover absent triangles or infer an uncut roof plane.

## Ownership and memory

`IfcPreparedGeometry.FirstHits` builds an index on its first call. It reads
the native chunks in place and holds a handle lease for each query. A
preparation survives model disposal and stays at its rendered revision after
edits. Prepare again to see edits. Dispose the preparation when done. New
queries then throw `ObjectDisposedException`, and active queries can finish.
Concurrent queries share the read-only index.

For existing managed arrays use `var index = snapshot.CreateRayIndex();`.
To combine batches, consume them once and retain the index.

```csharp
IfcRayIndex index;
using (var batches = model.PrepareGeometryBatches())
    index = IfcRayIndex.Create(batches);
var sky = index.FirstHits([2, 3, 1.6,  4, 5, 1.6], [0, 0, 1]);
```

The managed index keeps references to vertex and index chunks. Do not
modify those arrays while using it. It needs no disposal. Batches must
agree on owner generation and rendered revision. For hand-built snapshots
without provenance the caller must ensure a common source and world frame.
Each snapshot has its own mesh table, so a mesh repeated in different
batches is indexed once per batch. The combined index retains the used
chunks from all batches outside the iterator's native memory budget.

A bounding volume hierarchy covers instances in world space. Each referenced
mesh has one local triangle hierarchy. Inverse placements transform rays
for traversal. The index stores three padding values per instance to
account for inverse roundoff when testing mesh bounds. The index
keeps the forward transform too (nine extra doubles per instance) to test
candidate triangles directly in world space. Directions are scaled by a
power of two and the winning ray parameter is converted to metres.
If scaling underflows a component, triangle tests use the original direction.
When floating-point error bounds leave a crossing or its order uncertain,
the query uses integer determinants of the binary coordinates and compares
the ray parameters before rounding. Even two distances that round to the
same double can have a definite order. A grazing ray can have a clear
winner but a poorly determined distance. The query refines that final
distance from the integer determinants if the error interval spans more
than 2⁻³⁶ of the estimate. This protects the triangle tests
on the transformed vertices. It cannot restore features already lost to
mesh or world-coordinate precision.

Placements must be finite, affine and invertible. Repeated instances add placement and tree data without
duplicating triangles. Index storage grows with the number of instances
plus triangles in shared meshes. Construction also uses temporary bounds
and tree buffers. Managed allocations are outside `GetMemoryStats()`.

Each query allocates 40 bytes per ray for output payload (one `ulong`, four
`double` values), plus array headers, the result object and an optional
product set. Ambiguous intersections can allocate temporary `BigInteger`
storage, especially on shared edges, grazing rays and coincident surfaces.
For large inputs, send smaller batches to the same preparation
or index.

## Reproduce the microbenchmark

After staging the [native runtime](../packages/dotnet/README.md), run

```sh
dotnet run --project packages/dotnet/Tests -c Release -- --bench-rays
```

The benchmark places one 512-triangle open mesh 10,000 times, builds the
managed index, warms it up and casts 168,000 parallel rays on one thread.
It reports elapsed time and managed bytes allocated on the calling thread
for construction and the warm cast separately. Those counts exclude input
creation and measure cumulative allocation. Peak and retained memory will differ.
