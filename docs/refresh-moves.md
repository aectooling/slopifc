# Placement changes in geometry refresh

The TypeScript model and both local and worker sessions return
`IfcGeometryMoves` when all changes since the displayed revision can be
applied as rigid transforms. The result has `kind: 'moves'`, a publication
token, the scene, owner, revisions, preparation key, counts and two owned
arrays. It has no geometry batch.

| Field | Type | Meaning |
| --- | --- | --- |
| `rows` | `Uint32Array` | Zero-based indices into the displayed `renderData.instances` table |
| `matrices` | `Float32Array` | 16 column-major values per returned row, in the scene's original frame |

## Applying a move

Keep the exact order of the full preparation's instance table. A single
product can have several rows separated by other products. A placement
ancestor with no body can affect many rows without having one itself.

```ts
const { renderData } = await session.prepareSnapshot()
if (!renderData) throw new Error('A render table is required')
await session.enterEditing()
let scene = await session.openGeometryRefreshScene({
  modelOrigin: renderData.modelOrigin,
  sceneProducts: renderData.entities.expressIDs.length,
  cacheState: 'snapshot',
})
try {
  await session.commit(edits)
  const result = await session.refreshGeometry(scene)
  if (result.kind === 'moves') {
    scene = await session.publishGeometryRefresh(scene, result)
    for (const [i, row] of result.rows.entries()) {
      renderData.instances.matrices.set(
        result.matrices.subarray(16 * i, 16 * i + 16), 16 * row,
      )
    }
    // Update renderer buffers, bounds and any spatial index here.
  } else {
    // This example only handles moves. A viewer can stage a geometry patch
    // or request a full redraw here.
    await session.discardGeometryRefresh(result)
  }
} finally {
  await session.closeGeometryRefreshScene(scene)
}
```

Each matrix replaces an instance's complete transform. Do not add the
model origin, multiply by the existing matrix, or assume rows are sorted.
Multiply a returned row by 16 for its offset in the displayed matrix array.
If the host stages a candidate first, keep the old tables visible until
publication succeeds. Discard unwanted results. A stale result cannot
replace a newer published revision. The arrays remain valid after release.

## Registration and limits

Use the full snapshot's render options and `cacheState: 'snapshot'` after
entering editing. A full `prepareEditedGeometry()` can also supply the
displayed table. Register it at the same revision with its render options,
origin and cache state. The SDK keeps product IDs, original instance
matrices and precision summaries across worker transfers. A registered scene indexes those rows
and records their original product placements. It applies each target
placement relative to that basis, preserving local body transforms, mapped
occurrences and the scene's unit conversion. The source matrices are
float32, so results can differ from a fresh preparation by rounding.
Successive edits do not accumulate the rounding of earlier results.

Metadata-only patches preserve the row mapping. Once a product replacement,
removal or full stream publishes, the host chooses how to pack its tables.
Pending moves fail to publish with `stale_revision` even when a full
stream leaves the displayed revision unchanged.
The scene then uses ordinary refresh until a fresh full preparation is
registered. Closing and reopening the scene with the same revision, flags
and origin cannot restore the previous row order. A discarded or refused
publication leaves existing registrations intact.

For a fresh full edited preparation, pass its own `renderData.modelOrigin`
array when registering the table. The SDK uses that array to identify the
preparation if multiple tables can share a revision and frame. A copied
origin or an omitted origin for unrebased geometry then gives ordinary
refresh. Use the stream summary's frame when registering streamed rows.
Selected preparations, mismatched options or origins, and scenes without
a matching full table also use ordinary refresh.

The fast path accepts existing local placements, 2D and 3D axis placements,
Cartesian points and directions. Both revisions' reference graphs must
prove that the changes only move products. Mixed edits, additions and
deletions, shared shape inputs, openings including inherited cuts,
projections, grids, alignments, unsupported or cyclic chains and ambiguous
instances retain ordinary patch or full-refresh routing. Local and
aggregation chains are limited to 64 levels. Both the original and target
placement axes must normalize under the renderer's rules, including the
projection of the reference direction onto the plane normal to the axis.
The full placement chain in each revision must also pass the renderer's
rigidity test. Rotations check the composed mapping origins and extrusion
positions in double precision. Mapping targets with explicit axes, scale
other than one or a type other than `IfcCartesianTransformationOperator3D`
use ordinary refresh for rotations. Translations preserve the linear map.

Curve sampling depends on the linear part of the composed transform.
Translation leaves it unchanged. Even a rigid rotation can round the
stretch differently, change the segment count or push a curve over
`maxSegments`. When the composed placement axes change, moves are limited
to faceted BReps, triangulated and polygonal face sets, and straight
extrusions of rectangles or arbitrary closed profiles made from an
`IfcPolyline`. The check follows every representation and mapped occurrence
up to 16 mapping levels. It requires one registered row per leaf item.
An unrecognized item, an extra representation without matching rows or
a previously omitted item sends the entire update through ordinary refresh.

Before the full table is released, the SDK checks each unique mesh once.
It stores four float32 values per instance (16 bytes) for the local
coordinate magnitudes and a safe displacement radius. The radius accounts
for triangle altitude, separation between distinct vertices and signed
volume. No vertex or index buffers are retained for moves.

On each move, the core bounds float32 rounding using the original and
target matrices, including rotation, mapped scales and the mesh extent.
It also checks the composed placement axes and the distance from the
placement to the mesh. A small axis error can cause a large displacement
at that distance even when the rebased matrix is close to the origin.
If any row could lose support or exceed the render precision budget, the
whole update follows ordinary refresh. This also applies when the summary
is inconclusive, for example on a degenerate mesh or when the bounded
vertex search runs out of comparisons. A product missing from the table
but still in scope with a representation gets a fresh preparation so it
can reappear.

Moves bypass `maxProducts` and `scenePercent`. The reverse index and
`maxVisits` still apply, including placement resolution, the representation
and profile checks for rotations, and instance rows.
`maxRequestBytes` limits the result to 68 bytes per row. The first refresh
may build the index. Use `prepareDeleteIndex()` before interaction to warm
it. The refresh WASM ABI is version 4.
