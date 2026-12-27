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
matrices and precision summaries across worker transfers. A registered
scene indexes those rows and records their original product placements.
The core reconstructs local frames from the unchanged IFC representation,
including mapped occurrences and extrusion positions. It checks which
frames reproduce each registered matrix after unit conversion, rebasing
and float32 rounding. An unmatched row, or matching frames that disagree
at the target, sends the whole update through ordinary refresh.

For each accepted row the core composes the target placement and local
frame in double precision before rounding the result once. This keeps
the original matrix's rounding out of the new position, even beside a
stationary product or a neighbor moved in an earlier publication. There
is no search over stationary rows. The viewer recomputes the scene bounds
from all displayed matrices and local boxes, accounting for float32
shader evaluation error and rounding the final endpoints outwards.

An automatic origin uses the first uploaded group as its file-space
reference. Moving or removing that group can change float32 rounding
for any row, including a stationary neighbor. Moves can switch to a
fixed origin when they replace every matrix. Otherwise a change of
reference takes the ordinary path.

If there are retained products, ordinary refresh checks that every target
instance has the same owner, geometry index and matrix in both frames.
This check is limited to 512 source slots, 128 instance rows and two
sequential preparations of at most 24 MiB each, within the request cap.
It transfers no geometry. Disagreement or an inconclusive check routes
to a full refresh with reason `frame`. Within the 512-slot bound, a
patch that replaces all products can switch directly. Larger sources
can require a full refresh even when removing the last product.

A capped redraw and every window of a full stream use the displayed
origin when available, just like `prepareEditedGeometry({ modelOrigin })`.
In this frame the file reference is zero and `referenceProduct` is
`0n`. No deleted or moved product determines subsequent rounding.
Register streamed geometry with the original origin array from its
summary or a batch. These arrays and verified scene frames preserve
the actual file reference, including an explicitly supplied nonzero
reference, across worker sessions. They never identify a moves table.
A retained automatic origin identifies its rebase only at the original
model revision, with matching render flags and curve quality. Another
preparation at that revision does not change the reference.

Moves and patches can switch the displayed reference to zero while
leaving the table's original `modelOrigin` array in place. To reopen
after publishing, pass the returned scene's `frame.origin` for ordinary
refresh. The original automatic array from an earlier revision cannot
identify the new reference, even after undo or redo.

A copied or modified array also loses its reference. An arbitrary stream
reference can produce different rounding even when the automatic and
zero references agree. Such a scene reports `frame.unverified` and uses
its origin only for redraw. If any product would be retained, a geometry
change requires a full refresh with reason `frame`. No-op and metadata
publications leave the frame unverified. A completed full redraw or a
bounded patch that replaces all products establishes a known frame.

Metadata-only patches preserve the row mapping. Once a product replacement,
removal or full stream publishes, the host chooses how to pack its tables.
Pending moves, replacements and removals fail to publish with
`stale_revision` even when a full stream leaves the displayed revision
unchanged. A no-op or label edit can still publish at that revision
without changing the new frame.
The scene then uses ordinary refresh until a fresh full preparation is
registered. Closing and reopening the scene with the same revision, flags
and origin cannot restore the previous row order. A discarded or refused
publication leaves existing registrations intact.

Always register the displayed full table with its own
`renderData.modelOrigin` array, even for unrebased geometry and even
after the first preparation. The SDK carries the identity of the full
preparation through an owned snapshot and worker transfer. If memory
growth detaches borrowed views, the SDK checks the sealed descriptor
before carrying the identity over to the new views. A copied,
omitted, older or different session's origin cannot enable moves.
Already registered scenes keep their row mappings.

Iterators, streams, selected preparations and read views can order rows
differently from a one-shot table at the same revision, origin and product
count. Undo, redo and reopening the same file can restore earlier content
while the host still displays the old table. Use the stream summary's
frame when registering streamed rows. Such a registration uses ordinary
refresh until the host displays and registers a new full preparation.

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
positions in double precision. Mapping targets must be default-axis
`IfcCartesianTransformationOperator3D` operators with positive uniform
scale. Rotations also require unit scale.

Every move checks all representations and mapped occurrences up to 16
mapping levels, including pure translations. The check requires one
registered row per leaf item. An unrecognized item, an extra representation
without matching rows or a previously omitted item sends the entire update
through ordinary refresh.

Faceted BReps with simple outer polygon loops, triangulated face sets and
polygonal face sets can move when the product has a single row, the map
is absent or exactly identity, and the registered matrix matches the
product placement. Preparation can move the mesh origin to a source point,
a rounded corner or the midpoint of the master mesh's bounding box. A
small offset can disappear from the registered matrix and become visible
after a move. To rule this out the core checks up to 4,096 point entries,
counting repeated references and charging visits. Coordinates must lie on
a common power-of-two grid in file units with spacing of at least 0.8 mm.
Even the midpoint then lies on a half-grid with spacing of at least 0.4 mm,
large enough to distinguish a nonzero offset within the 0.1 mm budget.
Other faceted products use ordinary refresh.

Moves also support perpendicular extrusions of rectangles or arbitrary
closed profiles made from an `IfcPolyline`. The extrusion direction must
be parallel to the solid's local Z axis in either direction. An oblique sweep can close a
narrow gap between nonadjacent edges after float32 rounding while keeping
every vertex distinct. The renderer checks the placed prism for this
failure. The mesh summary cannot prove that check or the separate source
checks for voided profiles, so both use ordinary refresh.

A rigid mapped extrusion can also be retried about its mesh midpoint.
To exclude that path, the solid must start in the map's local Z = 0 plane
and sweep along that axis. Each candidate mesh must still have a Z bound
at zero. A recentered master would have caps on opposite sides of zero.

Translations can also move perpendicular extrusions of circles and
ellipses because their sampling stays fixed. A rotation can round the
composed stretch differently, change the segment count or push a curve
over `maxSegments`.

Before the full table is released, the SDK checks each unique mesh once.
It stores seven float32 values per instance (28 bytes) for the local
minimum and maximum coordinates and a safe displacement radius. The radius accounts
for triangle altitude, signed volume and clearance between nonincident
features. A narrow slot can close between the ends of two edges even if
all vertices stay distinct. The check treats coincident split normals as
one position and bounds gaps between vertices and faces and between
disjoint edges by projecting their endpoints onto separating axes.

WASM reads a sealed snapshot in place. For owned edited data the SDK
temporarily copies one mesh at a time into WASM. If the model is still
sealed, only meshes that fit in the existing scratch block can be checked.
Prepare the edited table after entering editing to avoid that restriction.
The check accepts up to 4,096 vertices and 6,144 indices per mesh.
It examines at most 200,000 candidate pairs. A larger or inconclusive
mesh gets a zero radius.
No vertex or index buffers are retained or transferred for a move.

Rows of one product can round their translations independently. The core
checks each pair of that product's transformed bounding boxes in both the
original and target positions. It expands each box by the 0.1 mm movement
error budget and a bound on float32 evaluation error. If no world axis
separates a pair, the whole update uses ordinary refresh, even if the
actual solids might be disjoint. The check accepts up to 64 rows per
product and charges one visit per pair within the product.

Products moved together can lose clearance in the same way. When several
products move, the core also sweeps the expanded boxes of all moving rows
twice, once in each position. It sorts the output rows and matrices together
in place, choosing the axis with the widest spread of interval starts.
It keeps at most 128 active intervals. A denser projection or an unresolved
overlap routes the entire update through ordinary refresh. Exact copies of
one placed definition can share an interval when their product types,
placement and shape references, original and target matrices, and mesh
summaries match. The scene retains the product ID for each instance
(8 bytes) to check that identity. Each product lookup costs a visit.

On each move, the core bounds float32 rounding using the original and
target matrices, including rotation, mapped scales and the mesh extent.
It also checks the composed placement axes and the distance from the
placement to the mesh. A small axis error can cause a large displacement
at that distance even when the rebased matrix is close to the origin.
If any row could lose support or exceed the render precision budget, the
whole update follows ordinary refresh. This also applies when the summary
is inconclusive, for example on a degenerate mesh or when the clearance
search runs out of comparisons. A product missing from the table
but still in scope with a representation gets a fresh preparation so it
can reappear.

Moves bypass `maxProducts` and `scenePercent`. The reverse index and
`maxVisits` still apply, including placement resolution, representation,
direction and profile checks, and instance rows. The native core checks
cancellation before returning moves even on short walks.
`maxRequestBytes` limits the result to 68 bytes per row. The first refresh
may build the index. Use `prepareDeleteIndex()` before interaction to warm
it. The refresh WASM ABI is version 6.
