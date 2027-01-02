# `@aectooling/slopifc-wasm`

WebAssembly bindings for [slopifc](../../README.md): IFC parsing, typed
metadata and Three.js-shaped render data, for browsers and Node.

The package is the only supported browser-facing interface to slopifc.
Applications never instantiate the module, manage linear memory, free strings
or call raw exports.

> **Status: runtime, conversion, metadata, semantic indexes, render data and Three.js adapter.**
> `createSlopIfc()`, isolated model instances, typed lazy entities, projected
> metadata, file conversion, retained zero-copy semantic and render tables,
> Three.js wrappers and deterministic disposal are included in the package.

Generated schema support covers IFC2X3 (`IFC2X3`, `IFC2X3TC1`), IFC4
(`IFC4`, `IFC4ADD2`, `IFC4ADD2TC1`), and IFC 4.3 ADD2 (`IFC4X3_ADD2`). Other
schema releases open for reading by Express ID, exact type and positional
attribute index. `byType(name, { includeSubtypes: true })` throws
`IfcUnsupportedSchemaError` when the file's schema is unknown (query exact
types without `includeSubtypes` instead). `getOpenDiagnostics()` reports all
their records as opaque. GlobalId lookups return `undefined` because opaque
types have no known `GlobalId` attribute.
Named attributes, editing and geometry preparation require a supported schema.
For IFC4X2 only, `model.convert` can still write OBJ and GLB meshes. These
two operations parse the original argument lists for the duration of the call.
They leave records opaque for other operations and do not enable `prepare()`.
A malformed record that fails this full parse stops conversion even in
best-effort mode.

## Editing

Open a model and edit immediately; no geometry preparation is required. Run the
following TypeScript with Bun in a project with this package installed (supply
your own IFC path and GlobalId). In this checkout, save the script under
`packages/wasm` and run it from the repository root so the corpus path resolves. Shared setup for the snippets on this page:

```ts
import { readFileSync, writeFileSync } from 'node:fs'
import { createSlopIfc } from '@aectooling/slopifc-wasm'
const file = readFileSync('samples/2026_BIMprojects/model_0_arc.ifc')
```

<!-- by-name-acceptance -->
```ts
const runtime = await createSlopIfc()
const model = await runtime.open(file)
try {
  const id = model.getEntities().byGuid('3E2xScTk1EqAv7l34hnUgP')?.getExpressID()
  if (id === undefined) throw new Error('Choose a GlobalId present in this file')
  model.edit.setAttribute(id, 'Name', 'Renamed wall')
  model.edit.setProperty(id, 'Pset_WallCommon', 'FireRating', '90 min', { create: true, valueType: 'IFCLABEL' })
  const saved = model.edit.saveBuffered()
  try { writeFileSync('edited.ifc', saved.bytes); model.edit.markSaved(saved.token) }
  finally { model.edit.releaseSave(saved.token) }
} finally { model.close() }
```
<!-- /by-name-acceptance -->

The GUID in this snippet, for the real IFC2X3 corpus file above, identifies a wall whose WallCommon set exists but has no FireRating. `create: true`
adds just that property, with an explicit wrapper. The set must already exist;
use `addPropertySet` to create a whole set. IFC2X3 additions and isolation require
OwnerHistory: reuse the source product/set's history or supply `ownerHistory`.
See also the [disposal-safe example](examples/by-name.ts).

### Create an entity by type

On a synchronous model, `createTyped` takes attributes in the active schema's
STEP order. For example, IFC4 defines Name, Description and Category for a
material. Each call publishes one undoable revision and returns a bigint ID.

```ts
const material = model.edit.createTyped('IfcMaterial', [
  { kind: 'string', value: 'Oak' },
  { kind: 'omitted' },
  { kind: 'omitted' },
])
```

Use `{ kind: 'ref', expressID: material }` in a subsequent tuple. To combine
related changes in one undo step, use a synchronous transaction. Named input
uses the active schema's exact attribute names, including inherited attributes.
Named input fills schema-derived slots with `*` and other missing attributes
with `$`. For example, `IfcSIUnit` derives its inherited `Dimensions` attribute.
Positional arrays still require an explicit `{ kind: 'derived' }` in that slot.

```ts
const metre = model.edit.createTyped('IfcSIUnit', {
  UnitType: { kind: 'enumeration', value: 'LENGTHUNIT' },
  Name: { kind: 'enumeration', value: 'METRE' },
})
```

```ts
const axis = model.edit.transaction(tx => {
  const point = tx.reserveIds(1)
  const placement = tx.createTyped('IfcAxis2Placement3D', {
    Location: { kind: 'ref', expressID: point },
  })
  tx.createTypedAt(point, 'IfcCartesianPoint', {
    Coordinates: { kind: 'list', values: [0, 0, 0].map(value => ({ kind: 'real64', value })) },
  })
  tx.stageAttributes([{ expressID: material, attribute: 0, value: { kind: 'string', value: 'Ash' } }])
  return placement
})
```

The same callback can call `tx.addStoreys`, `tx.addStoreysWithPlacements`,
`tx.addSweptSolids`, `tx.addProducts`,
`tx.addMappedItems`, `tx.addAnalyticBreps` and `tx.addTriangleMeshes`.
Use returned IDs in later calls in that transaction. Builder results carry the
base revision because publication occurs once, when the callback returns.
Standalone builders retain compact batch storage. Inside a transaction, the
editor indexes each new record so later calls can read or modify it before
commit. Use separate calls for large imports when you don't need atomic
rollback across builders. In a local Windows/Bun benchmark with 40,000
extrusions and 40,000 products (280,025 entities), separate calls took
112 ms and peaked at 450 MiB of process memory. One transaction took
882 ms and peaked at 820 MiB. These are medians of three fresh processes
per case, including the runtime in peak memory.

For stable product and storey IDs, pass one compressed IFC GlobalId per row
in `addProducts` columns or the `addStoreys` options as `globalIds`.
`bootstrap` accepts `globalIds` in project, site, building, storey order.
Supply only the project ID when omitting the spatial tree. Omit
`randomBytes` when using this option. The core derives relationship IDs
deterministically. `addProducts` returns parallel `productIDs` and `placementIDs`
arrays. Use `addStoreysWithPlacements` for `storeyIDs` and `placementIDs`,
or keep using `addStoreys` for just the storey IDs.

The transaction returns the callback's result after committing. Use the
transaction handle only inside its callback. A thrown exception, a rejected
staging call or a callback returning a promise aborts all staged changes.

### Named body styles

When creating a wall, slab, space, roof or gable roof, pass
`bodyStyleName: 'Brick red'` alongside `bodyRgba: [0.63, 0.29, 0.21, 1]`.
Matching case-sensitive names and colours share a surface style in the
editing session. Omit the name to share an unnamed style by colour.

### Update a joined wall

```ts
const { changed, leftBehind, partedFrom } = model.edit.updateWall({
  wallId: corridor, start: [0, 525], end: [9000, 525], joints: 'keep',
})
```

`'keep'` extends or trims directly joined walls along their axes where possible.
Their openings stay in place. A neighbour that cannot follow, for example
because a door would no longer fit, keeps its shape and loses the join.
`'part'` disconnects all direct joins. Omit `joints` to retain the existing
distance limit and propagation rules for rejoining.

Each update is one undoable revision and returns three sorted arrays of wall IDs (`bigint[]`).

- `changed` lists other walls whose geometry changed.
- `leftBehind` lists neighbours that could not follow a `'keep'` request.
- `partedFrom` lists all disconnected neighbours, including those in `leftBehind`.

Local and worker sessions use `await session.updateWall(...)`.

To [move a group together](docs/move-elements.md), use
`model.edit.moveElements({ ids: walls, by: [1000, 0, 0] })`. Internal joints
survive. The result lists removed boundary joints in `parted`.

### Compare revisions in a session

Use `session.compare({ from: 'saved', to: 'current' })` to compare the last
acknowledged save with the current revision. `'original'` selects the model as
opened. Release the comparison report when you finish reading its pages.

`session.retainPoint({ name: 'before-review' })` keeps a revision by name.
Use `{ point: 'before-review' }` as a compare endpoint or as the `at` option
to `acquireReadView`. An unnamed point is selected with `{ revision: stamp }`,
using the stamp returned by `retainPoint()`. Clear history drops unnamed
points. Use `getPoints()` to list points and `releasePoint(nameOrStamp)` to
drop one. `retainPoint({ expectedRevision })` throws `stale_revision` if
the current revision has moved.

### Author a new project

Use `runtime.createModel()` to start with an empty IFC4 model. Pass
`{ schema: 'IFC2X3' }` or `{ schema: 'IFC4X3_ADD2' }` to select a different
schema. Bootstrap creates the project, SI units and the Model context with
Body and Axis subcontexts. Pass `spatial` to add and link a site, building
and storey. The optional `lengthPrefix` applies to the metre length unit.
The Model context precision is equivalent to `1e-5` metres (`0.01` with `milli`).
Unsupported authoring schemas throw `IfcUnsupportedSchemaError`.

```ts
const model = await runtime.createModel({ timestamp: new Date().toISOString() })
try {
  const { project, bodyContext, spatial } = model.edit.bootstrap({
    projectName: 'Campus',
    lengthPrefix: 'milli',
    spatial: { site: 'Campus', building: 'Library', storey: 'Ground floor' },
  })
  writeFileSync('campus.ifc', model.edit.save())
} finally {
  model.close()
}
```

To add project units alongside length, area, volume and plane angle, pass
any subset of these case-sensitive choices on an empty model.

```ts
model.edit.bootstrap({
  projectName: 'Plant', lengthPrefix: 'MILLI',
  units: { mass: 'kg', force: 'kN', pressure: 'kPa', temperature: 'C', flow: 'm3/h' },
})
```

The other choices are `time: 's'`, `power: 'W'`, `massDensity: 'kg/m3'`,
`speed: 'm/s'` and `thermalTransmittance: 'W/m2K'`. Derived units use
metres independently of the length prefix. Auxiliary factors such as the
hour in cubic metres per hour stay outside the project assignment.

Bootstrap is one undo step. IFC2X3 requires an `owner` descriptor to create
the OwnerHistory shared by every rooted entity. `owner.person` becomes
`IfcPerson.FamilyName`. On an open model,
`edit.ensureOwnerHistory({ user, application, timestamp })` reuses the history
for the given Express IDs or creates one with the supplied Unix timestamp.
`createModel()` writes the host's current UTC time to the new `FILE_NAME` by
default. Pass a fixed `timestamp` for reproducible output. Pass `headerStamp`
during bootstrap or call `edit.stampHeader()` to set the timestamp, authors and
originating system. Optional `description` and `organizations` accept nonempty
arrays of strings. Use `description: ['ViewDefinition [ReferenceView_V1.2]']`
to declare a model view and `preprocessorVersion` for the authoring tool
version. Omitted fields retain their values. Timestamps use extended ISO 8601 with seconds and an
optional time zone. STEP limits each author and the originating system to 256
characters. IFC4 and IFC4X3 ADD2 limit bootstrap names and owner labels and
identifiers to 255 characters. A plain save preserves the current header.
`edit.diff()` sets `headerChanged` when the header differs from the baseline.

The host supplies randomness through `crypto.getRandomValues`. Supply your
own `randomBytes` for reproducible output or when host crypto is unavailable.
Bootstrap uses 16 bytes for the
project alone and 112 with a spatial tree. Each consecutive 16-byte block
encodes one GlobalId, starting with the project. Use `edit.generateGlobalId()`
to generate an ID independently.

Reopen the saved bytes in a second model to validate the entities. See the
[runnable Node example](../../examples/wasm/author-from-scratch.mjs).

### Add indexed triangle meshes

Call `model.edit.addTriangleMeshes(columns, { expectedRevision })` on an open or
editable model. Each successful call publishes one undoable batch and returns
`meshIDs` in input order, the contiguous `firstID` and `recordCount`, the
transaction `revision`, and write metrics.

```ts
const { meshIDs } = model.edit.addTriangleMeshes({
  positions: Float32Array.of(0, 0, 0, 1, 0, 0, 0, 1, 0),
  indices: Uint32Array.of(0, 1, 2),
  offsets: Uint32Array.of(0, 0),
  closed: Uint8Array.of(0),
})
```

Pack XYZ positions consecutively in a `Float32Array` or `Float64Array`. Pack
triangles as triples of zero-based indices local to their mesh. Supply one
`(firstVertex, firstTriangle)` offset pair per mesh, starting with `(0, 0)`.
The next pair or column length supplies the end of each mesh. Each closed
flag is `0` or `1`. Coordinates must be finite, and each triangle must index
three distinct vertices. The caller supplies topology and winding and is
responsible for closed shells being connected, consistently oriented and manifold.

IFC4 and IFC4X3 ADD2 use a point list and a triangulated face set. IFC2X3
uses points, loops, bounds and faces. A closed mesh becomes a faceted Brep.
An open mesh becomes a face-based surface model with one connected face set
per component of faces connected by mesh-local vertex indices. Faces within
each component keep their input order. Each
mesh's points have distinct records in IFC2X3, including unused vertices.
Mesh IDs identify representation items to be used as geometry.

Positions are saved as STEP reals at their source precision. The two known
binary32 midpoint values use a spelling that also round-trips through binary64
before narrowing. A batch that exceeds available WASM memory fails atomically.
Size metrics report body bytes and reusable shared pages. Pass
`{ measureTimings: true }` to collect host and WASM wall-clock timings.
Reverse-reference queries targeting mesh records currently scan live records,
including mesh bodies, even when the sparse reference index is present.
See the [runnable Node example](../../examples/wasm/author-triangle-meshes.mjs)
for bootstrap, save and acknowledgement.

### Add storeys, swept solids, products and mapped items

`edit.addStoreys(buildingID, [{ name: 'Upper', elevation: 3.5 }])` returns the
new storey IDs in input order. Elevations are building-local Z offsets in
project units. The builder sets the local placement and `Elevation` and
aggregates the batch under the building. IFC2X3 requires `ownerHistory` in
the options. Use `await session.addStoreys(...)` from a session.
The building needs an `IfcLocalPlacement` with an `IfcAxis2Placement3D`.

Three columnar builders complete a model from geometry to placed elements.
Each call reads its columns once, publishes one undoable batch and returns the
created IDs in row order with the contiguous `firstID` and `recordCount`, the
`revision` and write metrics. Each accepts `{ expectedRevision, measureTimings }`.
Sessions expose the same three methods; they copy the columns when called.

- `edit.addSweptSolids(columns)` returns `solidIDs`: one extruded or revolved
  profile per row. Rectangles, circles, their hollow variants and I-shapes
  are centered on the solid's placement. Polyline profiles take an outline
  in the placement's XY plane and, for extrusions only, optional voids.
  Use `IfcProfileKind` and `IfcSweepKind` for the kind columns.
- `edit.addMappedItems(columns)` returns `representationMap` and
  `mappedItemIDs`: one representation map of the source `items` with an
  identity origin, and one mapped item per `transforms` row. To reuse a map,
  supply its `representationMap` ID in place of `items`.
- `edit.addProducts(columns)` returns `productIDs`, one placed occurrence per
  row with a Body representation of its `items`. Use `IfcProductKind.space`
  with a storey ID and a polyline extrusion to create a room. The builder
  aggregates spaces under their storey and contains ordinary products with
  `IfcRelContainedInSpatialStructure`. An element in `containers` aggregates its
  parts. Each opening has its own `IfcRelVoidsElement` linking it to the host
  element in `containers`. Use `typeNames` to select a schema class by name, for example
  `typeNames: ['IfcDoor']`. Optional row columns include `names`, `tags`,
  `objectTypes`, `predefinedTypes`, `longNames`, `overallHeights` and
  `overallWidths`. Pass `null` for an omitted row value. Use
  `extraRepresentations` to attach additional shape representation IDs
  per product, such as the Axis representation of a wall.

```ts
const { bodyContext, spatial } = model.edit.bootstrap({ projectName: 'Studio', spatial: { site: 'Site', building: 'Studio', storey: 'Ground' } })
const { solidIDs } = model.edit.addSweptSolids({
  profileKinds: Uint8Array.of(IfcProfileKind.rectangle, IfcProfileKind.rectangle),
  profileParameters: Float64Array.of(6, 0.2, 0, 0, 0.6, 0.6, 0, 0), // wall footprint, chair seat
  placements: { positions: Float64Array.of(3, 0.1, 0, 0.3, 0.3, 0) },
  kinds: Uint8Array.of(IfcSweepKind.extrusion, IfcSweepKind.extrusion),
  directions: Float64Array.of(0, 0, 1, 0, 0, 1),
  depthsOrAngles: Float64Array.of(3, 0.45),
})
const { mappedItemIDs } = model.edit.addMappedItems({
  bodyContext,
  items: solidIDs.subarray(1, 2),
  transforms: { positions: Float64Array.of(1, 1, 0, 2, 1, 0) },
})
const { productIDs } = model.edit.addProducts({
  kinds: Uint8Array.of(IfcProductKind.wall, IfcProductKind.furniture, IfcProductKind.furniture),
  placements: { positions: new Float64Array(9) },
  containers: BigUint64Array.of(spatial!.storey, spatial!.storey, spatial!.storey),
  bodyContext,
  items: BigUint64Array.of(solidIDs[0]!, ...mappedItemIDs),
  itemOffsets: BigUint64Array.of(0n, 1n, 2n, 3n),
  names: ['North wall', 'Chair', 'Chair'],
})
```

Columns are typed arrays: kinds and flags are `Uint8Array`, IDs and offsets
`BigUint64Array`, and numbers `Float64Array`. Vectors pack three numbers per
row and profile parameters four. A frame column group has `positions` and
optional `axes` (local Z) and `refDirections`, supplied together. The builders
project each reference direction onto the plane perpendicular to Z to define
local X. Zero and nearly parallel directions are rejected. Typed arrays from other realms and
subclasses are read through their internal slots.

- **Profiles.** A rectangle takes width and height, a circle takes radius,
  and an I-shape takes width, depth, web thickness and flange thickness.
  For `rectangleHollow`, give outer width, outer height and wall thickness.
  For `circleHollow`, give outer radius and wall thickness. The wall must
  leave a positive opening.
  Both hollow profiles support extrusion and revolution. Zero unused lanes.
- **Polyline profiles** have zero parameters and take their rings from three
  columns: `ringPoints` (X, Y pairs), `ringOffsets` (rings + 1 vertex offsets)
  and `profileRingOffsets` (rows + 1 ring offsets). A polyline row's first ring
  is its outline and later rings are voids; other rows take an empty range.
  Omit all three when no row is a polyline. Rings list distinct vertices in
  either winding and from any start; a final vertex equal to the first is
  ignored. The builder writes the outline counter-clockwise and voids
  clockwise, each from its least vertex, so equivalent rings intern to one
  profile. Rings must be simple, with at least three vertices and nonzero
  area; consecutive vertices are at least `floor` apart, and nonadjacent
  edges, voids, and the outline are separated by strictly greater than
  `floor`, where `floor = max(0.01 mm, 2e-5 * extent, 16 * eps_f64 * maxAbs)`
  (with `0.01 mm` converted to project length units and bounded below by
  `1e-10`), evaluated in the profile's locally rebased frame. Large offsets
  baked directly into polyline coordinates (rather than placed via
  `IfcLocalPlacement`) remain subject to binary32 coordinate precision
  against `IfcGeometricRepresentationContext.Precision` under strict
  geometry preparation, the same as `createTyped`. A
  profile has at most 100,000 corners (points), or 16,384 with voids/holes
  (bounded by 4,000,000 edge comparisons and 16,000,000 sweep steps),
  and coordinates within the binary32 range. Only polyline extrusions
  accept additional rings. This example makes a slab with an opening.

  ```ts
  const { solidIDs: [slab] } = model.edit.addSweptSolids({
    profileKinds: Uint8Array.of(IfcProfileKind.polyline),
    profileParameters: new Float64Array(4),
    placements: { positions: new Float64Array(3) },
    kinds: Uint8Array.of(IfcSweepKind.extrusion),
    directions: Float64Array.of(0, 0, 1),
    depthsOrAngles: Float64Array.of(0.2),
    ringPoints: Float64Array.of(0, 0, 6, 0, 6, 3, 3, 3, 3, 6, 0, 6, 1, 1, 2, 1, 2, 2, 1, 2),
    ringOffsets: BigUint64Array.of(0n, 6n, 10n), // an L-shaped outline, then a square opening
    profileRingOffsets: BigUint64Array.of(0n, 2n),
  })
  ```
- **Extrusions** need a direction with nonzero Z and a positive depth in
  project length units.
- **Revolutions** take an axis direction with zero Z and an `axisOrigins` row
  in the profile plane. The angle, in project plane-angle units, must lie
  between 0.001 rad and one full turn after unit conversion. Keep the entire
  profile on one side of the axis. An edge or a point may touch it, and
  there is no minimum gap. For an oblique axis, choose a point on the line
  near the profile to reduce rounding error. Very small features can still
  lose precision in float32 meshes.

  In metres and radians, this batch makes a disc of radius and height
  20 mm and a 90° DN40 elbow with a 48.3 mm outside diameter, a 2 mm
  wall and a bend radius of 1.5 times the outside diameter.

  ```ts
  const { solidIDs: [disc, elbow] } = model.edit.addSweptSolids({
    profileKinds: Uint8Array.of(IfcProfileKind.polyline, IfcProfileKind.circleHollow),
    profileParameters: Float64Array.of(0, 0, 0, 0, 0.02415, 0.002, 0, 0),
    placements: { positions: new Float64Array(6) },
    kinds: Uint8Array.of(IfcSweepKind.revolution, IfcSweepKind.revolution),
    directions: Float64Array.of(0, 1, 0, 0, 1, 0),
    axisOrigins: Float64Array.of(0, 0, 0, -0.07245, 0, 0),
    depthsOrAngles: Float64Array.of(2 * Math.PI, Math.PI / 2),
    ringPoints: Float64Array.of(0, 0, 0.02, 0, 0.02, 0.02, 0, 0.02),
    ringOffsets: BigUint64Array.of(0n, 4n),
    profileRingOffsets: BigUint64Array.of(0n, 1n, 1n),
  })
  ```
- **Mapped items** take source items of one representation type, optional
  positive uniform `scales` and optional `mirrored` flags (which reverse the
  frame's Y axis and require explicit axes).
- **Products** are placed relative to their container's local placement. Give
  `itemOffsets` one more entry than there are products, starting at 0. All
  items of one product share a representation type: swept solids, mapped
  items, or meshes from `addTriangleMeshes`. Rows sharing a container and
  relationship kind share one relationship. IFC2X3 writes furniture as
  `IfcFurnishingElement`, maps `predefinedTypes` to `OperationType` on
  classes such as `IfcTransportElement`, writes spaces with
  `InteriorOrExteriorSpace` set to `INTERNAL`, and requires `ownerHistory`. `names` must be an
  array with one entry per product; a null or undefined name writes `$`, and
  any other non-string is refused. Products use 16 bytes of `randomBytes` per product, then 16 per
  distinct (container, relationship kind) pair in first appearance order. The default comes from
  `crypto.getRandomValues`.

Refusals leave the model, revision and history unchanged. Column shape
refusals (row counts, offsets including the ring offsets, polyline rows
without rings, out-of-range kind and flag bytes, entropy length, unreadable
or detached typed arrays) happen before the columns are copied into WASM
memory, so they also leave `memoryGeneration` unchanged. Two groups happen
after the upload: checks on individual values (non-finite numbers, bad
directions, profile parameters, depths, angles, scales and names) and checks
that need the model or the ring geometry (containers, units, body context,
GlobalId collisions, a self-intersecting ring). A batch that does not fit the
shared input pages can then grow WASM memory. The growth is sized by the
batch: its upload buffer (columns, padding and output IDs) and the core's
validation scratch, such as the ring edge list. Their
codes are listed under [Edit errors](#edit-errors). Each carries `column` (the
input column, such as `placements.axes`), `requestIndex` (the row) and
`entityId` (the referenced body context, container, owner history or item)
where they apply. Ring refusals also carry `ringIndex`, the ring's index into
`ringOffsets` across the batch. See the [runnable building example](../../examples/wasm/author-building.mjs),
which saves and validates its output.

### Task recipes

Each recipe below runs after the shared setup above, against a fresh copy of
`model_0_arc.ifc`. These exact code blocks are executable doc tests. Use your own
GUIDs and property names for other files. Every mutation call is one atomic
transaction and one undo step. Failures publish nothing. In a session,
use `setAttributes` or `setPropertyValues` to batch different values,
or `setProperty({ products }, ...)` for one named value on many products.

#### Look up by GUID in a session

`runtime.openSession(file, options)` is the public session entry point.
Node/Bun default to local
execution when Worker is unavailable; browsers default to a dedicated worker.
Use `worker: false` for deterministic headless execution. No preparation is needed
for named queries/mutations, revision reads or scope previews. `getElementIdentity`
and `getElementData` need `prepareSnapshot()`; after preparation mutations need
`enterEditing()`. `findElementByGuid` returns an owned bigint ID, or undefined.

<!-- recipe:guid -->
```ts
const runtime = await createSlopIfc()
const session = await runtime.openSession(file, { worker: false })
try {
  const id = await session.findElementByGuid('3E2xScTk1EqAv7l34hnUgP')
  if (id === undefined) throw new Error('GlobalId not found')
  await session.setAttribute(id, 'Name', 'South wall A')
  const revision = await session.getRevision() // bigint, like model.edit.getRevision()
  console.log(id, revision)
} finally { session.dispose() }
```

#### Preview scope before choosing shared or isolated

`getPropertyScope(set, property, offset = 0, includeIds = false)` returns the
core-visible users, class counts, total, and at most 20 names per page. It does
not edit the model. Pass `true` only when you need every ID. `productIds` and
each `elements[].id` are bigint. Deprecated `ids` and `elements[].expressID` are
safe-number presentation aliases retained for existing viewers. Compare the
bigint `contentRevision` with `getRevision()` before applying a preview decision.

<!-- recipe:scope -->
```ts
const runtime = await createSlopIfc()
const session = await runtime.openSession(file, { worker: false })
try {
  const id = await session.findElementByGuid('3E2xScTk1EqAv7l34hnUgP')
  if (id === undefined) throw new Error('GlobalId not found')
  const route = await session.findPropertyByName(id, 'Pset_WallCommon', 'LoadBearing')
  if (!route) throw new Error('Property not found')
  const scope = await session.getPropertyScope(route.propertySet, route.property, 0, true)
  console.log(scope.total, scope.groups, scope.elements, scope.productIds)
  if (scope.contentRevision !== await session.getRevision()) throw new Error('Preview changed; refresh')
} finally { session.dispose() }
```

#### Make a shared edit safely

On model_0_arc, the type-inherited ThermalTransmittance route has **246 users**.
Review their IDs/classes in the preview before applying; shared scope changes all
246 occurrences, and one undo restores the whole cohort. `shared` edits every currently visible definition user;
`only-this` (default) isolates selected occurrences, including type overrides.
`expectedRevision` refuses a stale decision atomically. On `stale_revision`,
refresh the preview and ask the user to choose again; do not blindly retry shared
scope. Property splits invalidate old routes: reacquire property/set IDs afterward.

<!-- recipe:shared -->
```ts
const runtime = await createSlopIfc()
const session = await runtime.openSession(file, { worker: false })
try {
  const id = await session.findElementByGuid('3E2xScTk1EqAv7l34hnUgP')
  if (id === undefined) throw new Error('GlobalId not found')
  const route = await session.findPropertyByName(id, 'Pset_WallCommon', 'ThermalTransmittance')
  if (!route) throw new Error('Property not found')
  const preview = await session.getPropertyScope(route.propertySet, route.property, 0, true)
  if (preview.total < 2) throw new Error('Choose a genuinely shared property')
  console.log('Review these affected elements:', preview.productIds)
  // In a UI, wait for explicit shared-scope approval here.
  await session.setProperty(id, 'Pset_WallCommon', 'ThermalTransmittance', 1.25, {
    scope: 'shared', expectedRevision: preview.contentRevision,
  })
  const pending = await session.saveBuffered()
  try {
    const check = await runtime.open(pending.bytes)
    try {
      const routes = check.findPropertiesByName(preview.productIds, 'Pset_WallCommon', 'ThermalTransmittance')
      const reached = routes.filter(route => {
        const value = route && check.getEntities().get(route.property)?.get('NominalValue')
        return value?.kind === 'typed' && value.values[0]?.kind === 'real' && value.values[0].value === 1.25
      }).length
      console.log('Updated', reached, 'of', preview.total, 'users')
      if (reached !== preview.total) throw new Error('Shared spread verification failed')
    } finally { check.close() }
  } finally { await session.releaseSave(pending.token) }
  await session.undo() // One undo restores the entire shared change.
} finally { session.dispose() }
```

#### Add a property set

Properties need typed `EditValue` wrappers, not read-shape `IfcValue` objects.
Session `addPropertySet` preserves its established `IfcMutationResult` return:
it does not return a set ID. Find the route afterward. Synchronous
`model.edit.addPropertySet` returns the bigint set ID. Duplicate names are refused.

<!-- recipe:add-set -->
```ts
const runtime = await createSlopIfc()
const session = await runtime.openSession(file, { worker: false })
try {
  const id = await session.findElementByGuid('3E2xScTk1EqAv7l34hnUgP')
  if (id === undefined) throw new Error('GlobalId not found')
  const ownerHistory = await session.getOwnerHistory(id)
  if (ownerHistory === undefined) throw new Error('IFC2X3 needs an existing OwnerHistory or an explicit author descriptor')
  const added = await session.addPropertySet({ products: [id], ownerHistory, name: 'Pset_Review', properties: [
    { name: 'Status', value: { kind: 'typed', name: 'IFCLABEL', value: { kind: 'string', value: 'Reviewed' } } },
    { name: 'Count', value: { kind: 'typed', name: 'IFCINTEGER', value: { kind: 'integer', value: 2n } } },
    { name: 'Approved', value: { kind: 'typed', name: 'IFCBOOLEAN', value: { kind: 'boolean', value: true } } },
    { name: 'Length', value: { kind: 'typed', name: 'IFCLENGTHMEASURE', value: { kind: 'real64', value: 1.5 } } },
  ] })
  if (added.contentRevision !== await session.getRevision()) throw new Error('Unexpected revision')
  const route = await session.findPropertyByName(id, 'Pset_Review', 'Status')
  console.log(route?.propertySet) // bigint; added.contentRevision is also bigint.
} finally { session.dispose() }
```

`session.getOwnerHistory(id)` is a read-only, headless lookup of that product's
existing OwnerHistory ID (bigint or undefined), available locally and in workers.
Pass it explicitly to session additions; the SDK does not invent authorship.
For a file without usable history, supply an explicit `{ user, application,
timestamp }` descriptor referring to existing author/application entities. IFC4
can omit OwnerHistory; IFC2X3 cannot. The recipe runs on the real IFC2X3 corpus.

The synchronous model exposes the same product-specific ownership lookup:

<!-- recipe:model-add-set -->
```ts
const runtime = await createSlopIfc()
const model = await runtime.open(file)
try {
  const id = model.getEntities().byGuid('3E2xScTk1EqAv7l34hnUgP')?.getExpressID()
  if (id === undefined) throw new Error('GlobalId not found')
  const ownerHistory = model.getOwnerHistory(id)
  if (ownerHistory === undefined) throw new Error('Supply an explicit IFC2X3 author descriptor')
  const set = model.edit.addPropertySet({ products: [id], ownerHistory, name: 'Pset_Review', properties: [
    { name: 'Status', value: { kind: 'typed', name: 'IFCLABEL', value: { kind: 'string', value: 'Reviewed' } } },
  ] })
  const reopened = await runtime.open(model.edit.save())
  try {
    if (reopened.findPropertyByName(id, 'Pset_Review', 'Status')?.propertySet !== set) throw new Error('Set was not persisted')
    console.log(set) // bigint; the IFC2X3 set uses this product's existing history.
  } finally { reopened.close() }
} finally { model.close() }
```

#### Bulk edit, with one undo step

Select IDs explicitly. The example uses two wall IDs discovered from the real
file. `setProperty` accepts numbers or bigints in `products`; returned IDs are
bigint. A missing set/property on any selected product refuses the entire batch.

<!-- recipe:bulk -->
```ts
const runtime = await createSlopIfc()
const reader = await runtime.open(file)
const products = [...reader.getEntities().byType('IfcWall', { includeSubtypes: true })]
  .filter(wall => reader.findPropertyByName(wall.getExpressID(), 'Pset_WallCommon', 'LoadBearing'))
  .slice(0, 2).map(wall => wall.getExpressID())
reader.close()
if (products.length < 2) throw new Error('Choose two walls with LoadBearing')
const session = await runtime.openSession(file, { worker: false })
try {
  const result = await session.setProperty({ products }, 'Pset_WallCommon', 'LoadBearing', false,
    { expectedRevision: await session.getRevision() })
  console.log(result.revision, result.products)
  await session.undo()
  await session.redo()
} finally { session.dispose() }
```

### Reading entities and properties

`byType` returns an iterable `IfcEntitySelection`, not an array. Use `getCount()`,
`at(index)`, or iterate it. `expressIDs()` returns every match's Express ID in
row order as a fresh `Uint32Array`, or a `BigUint64Array` only when an ID exceeds
`0xffffffff`. `get(id)` accepts an Express ID. `getRef` returns an
entity wrapper, so call `getExpressID()` when an ID is needed:

```ts
for (const wall of model.getEntities().byType('IfcWall', { includeSubtypes: true })) {
  const id = wall.getExpressID() // bigint
  const name = wall.getString('Name') // string | undefined
  const owner = wall.getRef('OwnerHistory') // IfcEntity | undefined
  console.log(id, name, owner?.getExpressID(), wall.get('Description'))
}
const wall = model.getEntities().get(103)
const found = model.findPropertyByName(103, 'Pset_WallCommon', 'LoadBearing')
const value = found && model.getEntities().get(found.property)?.get('NominalValue')
```

`get(nameOrIndex)` returns `IfcValue`. A string is `{ kind: 'string', value }`;
integers are bigint and reals are numbers. Read wrappers have
`{ kind: 'typed', typeName, values: [...] }`. IFC booleans/logicals read as enum
children (`{ kind: 'enum', value: 'T' | 'F' | 'U' }`). References have `expressID`;
lists have `values`. `EditValue` write APIs also accept these read shapes
directly, and `toEditValue(value)` converts any `IfcValue` into canonical
`EditValue` form.

Files from legacy exporters sometimes contain raw non-UTF-8 bytes (such as
Windows-1252 `0xFC` for `ü`) inside STEP strings. `entity.get()` decodes those
bytes lossily with `U+FFFD` (`\uFFFD`) in `value`, sets `invalidUtf8: true`, and
attaches a caller-owned copy of the decoded STEP payload bytes in `rawBytes`.
Because STEP Unicode escapes (such as `\X2\00F6\X0\`) are already expanded to
UTF-8 in `rawBytes` alongside any raw legacy bytes, decode `rawBytes` with the
file's legacy encoding (for example
`new TextDecoder('windows-1252').decode(v.rawBytes)`) only for strings whose
non-ASCII bytes are purely legacy-encoded; if a string mixes STEP Unicode
escapes with raw legacy bytes, inspect `rawBytes` or `entity.rawLine()` instead
of decoding the whole buffer blindly as Windows-1252. Valid UTF-8 strings —
including intentional `U+FFFD` (`\X2\FFFD\X0\`) — leave `invalidUtf8` and
`rawBytes` undefined. Passing a string `IfcValue` with `invalidUtf8: true`
directly back to an edit API is refused instead of silently writing
`\X2\FFFD\X0\`; decode `rawBytes` first and write the resulting string. Records
that are not edited keep their original bytes unchanged on save.
Entity wrappers are revision-bound: retain IDs and reacquire wrappers after edits.
Stale entities and selections throw `IfcStaleRevisionError` with `stale_revision`
and a re-read hint; a closed model still throws `IfcClosedModelError`.

`findPropertyByName` returns owned property/set IDs and `inherited`, or undefined.
Occurrence properties take precedence over inherited properties of the same name.
`findPropertiesByName(ids, setName, propName)` returns results in input order using
one relationship pass and cached definition decoding. The named bulk mutation uses
that same batch strategy and returns the exact native set/property routes. Output
storage and route validation are prepared before commit; there is no name lookup
after successful publication.

### Named mutations, targets, types and scope

- `setAttribute(target, name, value, options?)` sets one scalar attribute on one or
  several products. `target` is an ID or `{ products: [...] }`. Attributes have no
  scope option: only the explicit targets are changed.
- `setAttributes<T, Release>([{ expressID, name, value, products? }], options?)`
  stages multiple values atomically. Batch-level products are refused with more
  than one edit. Duplicate `(target, attribute)` pairs throw `duplicate_attribute`.
- `setProperty(target, psetName, propName, value, options?)` edits a named scalar,
  or creates it with `{ create: true, valueType }` inside an existing set.
  One target object handles bulk products in one transaction and undo step.

Legacy `options.products` remains accepted only when the positional ID equals its
first product. Prefer the target object; a mismatch throws `ambiguous_selection`.
Per-request products in `setAttributes` obey the same first-ID rule. An error reports
the caller's `requestIndex`, `productIndex` within that request, and target entity ID.

Strings are shorthand only for string attributes. Other attribute values use
`EditValue`. Generated `IfcAttributeName<'IfcWall'>` contains **editable scalar names
only**, including scalar SELECT alternatives and excluding GlobalId, OwnerHistory, references and aggregates.
Use `setAttribute<'IfcWall', 'IFC2X3'>(...)` or
`setAttributes<'IfcWall', 'IFC2X3'>(...)` to exclude IFC4-only names such as wall
PredefinedType. Numeric IDs carry no compile-time entity/schema information, so
unparameterized calls use the editable-name union; runtime resolution always uses
the opened schema. `attribute_not_found` lists its valid editable names.
Identity and structural refusals have distinct codes and owned target context.

Property shorthand preserves the existing IFC wrapper:

| Input | Existing wrapper category | Example |
| --- | --- | --- |
| string | STRING-based | IfcLabel, IfcText, IfcIdentifier |
| boolean | BOOLEAN / LOGICAL | IfcBoolean, IfcLogical |
| number | REAL-based | IfcReal, IfcLengthMeasure |
| bigint | INTEGER or numeric | IfcInteger; integer payloads for REALs are canonicalized |

A number into IfcInteger suggests bigint syntax such as `2n`. A mismatch throws
`property_type_change`, naming the expected wrapper and the scalar to pass.
With `create: true`, `valueType` is only a creation hint: an existing wrapper is
preserved, and a mismatching hint is refused. Retyping a named property requires
the separate explicit opt-in `{ convert: true, valueType }`, with a matching new
scalar or typed wrapper. Creation does not imply conversion.
A missing property reports the existing set ID/name and recommends `create: true`;
a missing set reports that the set is absent. `create` without `valueType` raises
`invalid_argument` when a new property is needed. Existing values still follow the wrapper guard.

Use one scope vocabulary across the property surface: `only-this` (the safe default,
matching the viewer) or `shared` (all definition users). `only-this` isolates selected
occurrences, splitting shared sets and creating overrides for type-inherited sets.
Existing occurrence overrides keep their sibling properties. Indexed helper scope
spellings `products` and `shared-definition` remain deprecated compatibility aliases.

`setProperty` resolves names and accepts scalar shorthand. `setPropertyValue` is the
lower-level ID-based helper taking `{ products, propertySet, property, value }` with
an explicit `EditValue`; `setPropertyValues` batches those ID-based requests. There
is no separate `setProperties` alias: use `setProperty({ products }, ...)` for the
same named value on many products, or `setPropertyValues` for different properties.

Named methods consistently return `{ revision: bigint, products: [...] }` on the
model and awaited session. Each result names the resulting property/set IDs after
isolation. Legacy indexed property helpers return a bigint set ID; existing viewer
mutations/history return `IfcMutationResult` with safe-number revision snapshots.
Those established return shapes remain for compatibility. All `IfcMutationResult`
objects now also have a root `contentRevision: bigint`, including session commit,
undo, redo, addPropertySet, setPropertyValues and clearHistory. The nested
`editing.revision` and `change.revision` numbers remain legacy presentation fields. Use bigint IDs from
entities, named routes/results, and scope `productIds` / `elements[].id` for SDK
work. Legacy viewer snapshots, inspection and ledger presentation fields retain
safe-number IDs; convert only at the rendering boundary. Snapshot APIs require IDs
to fit the safe-number range and refuse unsafe inputs rather than rounding them.
All entity-ID inputs accept `number | bigint`; row indices, attribute indices,
save tokens, offsets and counts remain numbers.

The canonical revision type is **bigint**, from `model.edit.getRevision()` or
`await session.getRevision()`. Named results use it directly. Scope previews and
session buffered saves expose `contentRevision: bigint`; their numeric `revision`
fields are deprecated presentation aliases retained for existing consumers.
Other legacy viewer state/change/inspection revisions remain numeric snapshots;
use `BigInt(snapshot.revision)` when comparing them with a canonical revision.
All mutation options accept `expectedRevision` (number or bigint). A mismatch keeps
both expected/current numbers and says to re-read and retry the mutation. Save-token
failures have separate save-again advice.

The same named methods, `findPropertyByName`, `findPropertiesByName`,
`setPropertyValue` and `save` are
available directly on `IfcModelSession`. Headless sessions support undo, redo,
history preflight/clear, buffered save and acknowledgement immediately after
`openSession`. Local and worker calls share serialized execution. A prepared viewer
session still requires `enterEditing()` first. Queued options are copied at call time.

See the [generated edit API reference](docs/edit-api.md). Generate it locally with
`bun run docs:edit`; generate editable schema types with
`python scripts/generate-edit-schema.py`. No CI job is added.

### EditValue kinds

Edit values describe STEP values, rather than JavaScript primitives. Canonical
write shapes are listed below; editing APIs also accept `IfcValue` objects
returned by `entity.get()` (`real`, `enum`, `binary` with `value`/`bitLength: number`,
and single-child `typed` with `typeName`/`values`), and `toEditValue()` converts
them into canonical form:

| Kind | Fields / example | STEP meaning |
| --- | --- | --- |
| `omitted` | `{ kind: 'omitted' }` | `$`; clear an optional value. An already-absent optional slot is a no-op. |
| `derived` | `{ kind: 'derived' }` | `*`; only where the schema permits it. |
| `integer` | `value: 4n` (**bigint**, signed 64-bit) | Exact integer; a JS number is refused. |
| `real32` | `value: 1.25` (finite number) | REAL rounded to IEEE float32. |
| `real64` | `value: 1.25` (finite number) | REAL at float64 precision; use this for ordinary numeric measurements. |
| `boolean` | `value: true` or `false` | `.T.` / `.F.` |
| `logical` | `value: true`, `false`, or `'unknown'` | `.T.` / `.F.` / `.U.` |
| `string` | `value: '90 min'` | Escaped STEP string. |
| `enumeration` | `value: 'SOLIDWALL'` | `.SOLIDWALL.`; no surrounding dots in the input. |
| `binary` | `bytes: new Uint8Array([0xa0]), bitLength: 4n` | Binary bits; unused trailing bits must be zero. |
| `ref` | `expressID: 67n` (or safe number) | Reference to an existing entity. |
| `typed` | `name: 'IFCLABEL', value: { kind: 'string', value: '90 min' }` | Typed/select wrapper `IFCLABEL('90 min')`; one child value. |
| `list` | `values: [{ kind: 'ref', expressID: 67 }]` | Aggregate `(…)`, including nested lists where permitted. |

Use a typed wrapper for an IFC select/scalar property, for example
`{ kind: 'typed', name: 'IFCREAL', value: { kind: 'real64', value: 1 } }`.
Integer payloads for schema-defined REAL attributes and REAL-based wrappers
(such as `IFCLENGTHMEASURE`) are emitted as lexical REALs (`1.`), without losing
integer precision. INTEGER-based types remain integers, and NUMBER preserves
the supplied numeric kind. Named wrapper changes require `convert: true` and `valueType`; the lower-level ID helper retains its explicit `valueType` conversion option.

For a viewer, use the async session API, locally (`worker: false`) or in a worker
(`worker: true`, the browser default). It serializes edits, queries and saves:

```ts
const session = await runtime.openSession(file, { worker: true })
const snapshot = await session.prepareSnapshot() // Own the render snapshot first.
await session.enterEditing()
await session.commit([{ expressID: 67n, attribute: 2, value: { kind: 'string', value: 'South wall' } }])
// setPropertyValues, addPropertySet, undo and redo return revision-tagged changes.
// Always dispose both owners when the viewer closes.
session.dispose()
snapshot.dispose()
```

`await session.prepareEditReferences()` warms the reference index after entering editing.
The method is available on local and worker sessions; calling it is optional because
property mutations build the index lazily. Schedule it after selection inspection,
with a bounded idle timeout, or on property-field focus. It does not change revision.

### Save, download and history

Prefer `saveBuffered()` → persist bytes → `markSaved(token)` → `releaseSave(token)`.
The synchronous return type is `{ bytes: Uint8Array; token: number }` (owned
bytes, opaque native save token). The awaited session return is
`{ bytes: Uint8Array; token: number; contentRevision: bigint; revision: number }`;
`revision` is the deprecated numeric compatibility field. This is a synchronous
object for model calls, a Promise for session calls. No file is written by either.
Keep only one buffered save outstanding per model/session: each `saveBuffered()`
replaces the previous token, even when content has not changed. Serialize the entire
save → persist → mark → release sequence; release its token in `finally` before
starting another save. Marking a superseded or released token throws `IfcInvalidStateError` (`invalid_state`);
`releaseSave(token)` is idempotent: it returns `true` when storage was freed, or `false`
for an inactive (superseded, released or unknown) token, leaving the current save untouched.
Keep the model/session open through cleanup; `finally { releaseSave(token) }` (awaited
on sessions) cannot mask a save error merely because its token was superseded.
Discard an inactive token and start a new serialized save,
rather than retrying that token. Storage failures leave the model dirty. A token
from an older revision throws `stale_revision` and cannot mark newer edits saved.
`markSaved` does not clear undo history; `undo` and `redo` publish new revisions.

For bounded delivery to a stream or file, use the M5 pull save instead. It
pins the current revision and never copies the whole file:

```ts
const pull = await session.beginSave({ chunkSize: 1 << 20, expectedRevision })
try {
  let written = 0
  for (;;) {
    const chunk = await session.nextSaveChunk(pull.token)
    if (!chunk) break
    await writable.write(chunk) // backpressure: wait for the sink
    written += chunk.byteLength
    if (written === pull.byteLength) break // hold the final acceptance
    await session.acceptSaveChunk(pull.token)
  }
  await writable.close()
  await session.acceptSaveChunk(pull.token) // true: the revision is now saved
} catch (error) {
  await session.cancelSave(pull.token)
  throw error
} finally {
  await session.releaseSave(pull.token)
}
```

Accepting the final chunk acknowledges the save, exactly as `markSaved` does,
so hold it until the destination has closed. A later edit makes the next
chunk or acceptance throw `stale_revision`, and the newer revision stays
unsaved. `cancelSave` abandons delivery without acknowledging. One pull is
active per session; a new `beginSave` supersedes the earlier token.
If the reply to the final acceptance is lost, ask `saveState(pull.token)`
rather than reading another chunk: `complete` means the acceptance landed,
`pending` that it did not (accept again), `failed` that a newer revision
refused the pull for good, and `released` that the token is gone. It never
changes the pull. The SDK maps a released or superseded token to
`'released'`; the raw ABI returns `invalid_argument` for it.

**Owner rules.** Every save token the SDK returns, from `saveBuffered()` and
`beginSave()`, is `owner * 2^32 + id`: the native `id` is counted per WASM
instance, so two sessions can both issue id 1, and the `owner` tells them apart.
The SDK draws the owner for every save, unique per JavaScript realm; callers
cannot choose it. The counter is shared by every copy of the SDK loaded in the
realm (it lives on `globalThis` under `Symbol.for('slopifc.saveOwner.v1')`), so
two installed versions or two bundles that both use this shared counter never
issue the same token. A copy built before the shared counter keeps its own
count and can collide with it. Pass tokens
back unchanged:
- A token whose owner this session did not issue reads as `'foreign'` from
  `saveState`, whatever its native id. `markSaved`, `nextSaveChunk`,
  `acceptSaveChunk` and `cancelSave` refuse it (`IfcInvalidStateError`), and
  `releaseSave` returns `false` and releases nothing.
- A bare native id is refused by every save call (`IfcInvalidArgumentError`).
- The core checks the owner as well: the raw `_owned` exports take it, and
  the unowned raw exports act only on unowned saves (owner 0). See
  `docs/plans/ifc-write-edit-m1/wasm-edit-abi.md`.
- Worker sessions draw the owner on the calling side, in the page's realm, and
  send it with each `beginSave` and `saveBuffered`; the worker refuses a request
  without one. The worker applies it through an SDK-internal entry point; no
  public option accepts an owner.
- The legacy synchronous `save()` uses an unowned (owner 0) buffered save
  internally, acknowledged and released within the same call.
- The raw parser-worker protocol (`@aectooling/slopifc-wasm/parser.worker`) is
  a low-level transport, like the raw WASM ABI. A caller that drives it
  directly supplies the `owner` of each `beginSave` and `saveBuffered` request
  itself and is responsible for keeping owners unique; SDK sessions always draw
  them. Each worker runs its own WASM instance, so a token from one worker
  cannot act on another worker's saves.
The legacy synchronous `save()` returns owned bytes and immediately marks them
saved; use the token API when acknowledgement must follow successful storage.

In a browser, deliver `saved.bytes` to your file writer or download handler before
acknowledging the save. For a download link, construct a Blob with MIME type
`application/x-step`, create an object URL, click an `<a download="edited.ifc">`,
then release the URL when the download handoff finishes. `markSaved` acknowledges
your application's handoff. It cannot observe the browser's final disk write.
An edit or history clear after `saveBuffered()` makes its acknowledgement
stale. Save again and use the new token.

After `IfcOutOfMemoryError` (`code: 'out_of_memory'`), retain the draft and inspect
`requestedBytes` (zero means the allocator could not report a size). Call
`canClearHistory()` and only offer `clearHistory()` when `fits` is true. Clearing
history preserves current content, revision and dirty state, but removes undo/redo
entries. Retry the same edit after clearing; failures remain atomic. Model calls
are synchronous, and session equivalents are awaited.

### Extract, strip and merge IFC files

`planTransform` accepts `{ kind: 'extract', products, spatialBranches }`
or `{ kind: 'strip', profiles }`. Strip profiles are `geometry` and
`properties`. To merge, open a second model or session for the donor.

```ts
const plan = await target.planTransform({ kind: 'merge', donor })
try {
  if (plan.conflict) throw new Error(plan.conflict.kind)
  const receipt = await target.writeTransform(plan, chunk => output.write(chunk))
  console.log(receipt.emittedBytes, receipt.digest) // BLAKE2s-256
} finally {
  await plan.release()
}
```

The plan reports projected rows and bytes before delivery. Use
`readMappings` and `readGuidChanges` to page through donor ID and GlobalId
changes. Merge reports reused application or property enumeration rows as
`unique`, matched subcontexts as `subcontext`, and removed donor dependencies
as `pruned` with a target ID of `0n`. A UNIQUE conflict reports the input side
of `entity` in `side` and the input side of `holder` in `holderSide`.
When a reuse mapping retains differing target metadata, `metadataFields`
names the fields involved, including nested paths. `metadataFieldsTruncated`
marks a report that reached its traversal or field limit.
Set `regenerateDonorConflicts` and pass 16 bytes of caller entropy
to regenerate colliding donor GlobalIds.

For discipline files that share rooms, pass
`{ kind: 'merge', donor, joinSpacesAndZones: true }` or use
`slopifc merge target.ifc donor.ifc --join-spaces-and-zones --output merged.ifc`.
This joins `IfcSpace` (IFC2X3, IFC4 and IFC4X3) and `IfcSpatialZone` (IFC4 and
IFC4X3) before GlobalId regeneration. The class, GlobalId and corresponding
`IfcRelAggregates` parent must match. Both placements must be omitted or
resolve to equivalent local transforms. A donor can omit its shape or supply
the same shape. A different donor shape, conflicting placement or ambiguous
parent refuses the merge even with regeneration enabled.

The target keeps its attributes and both sets of contents. Look for
`spatial` mappings and `metadataFields` in `readMappings()` (or `metadata_fields`
in CLI `--dry-run` output). With the option off, matching room and zone IDs
still cause a conflict or get regenerated like other donor objects.

Pass `view` and `donorView` to use retained revisions. A Current plan expires
if an input changes before writing. After acquisition the write keeps both
revisions pinned while the sink acknowledges chunks. Chunks are owned by the
caller. Use transactional storage when a failed sink must discard its prefix.

### Edit errors

Named attribute edits accept any entity in the opened schema, including task times,
materials, quantities and relationships. For a scalar SELECT such as
`IfcPropertySingleValue.NominalValue`, supply an explicit typed scalar.
Use `model.edit.referrers(id)` for all current direct holder IDs, including
references in nested lists and wrappers. Results are unique and sorted by ID.

`updateRelationshipMembers` resolves the aggregate from the relationship and
member types. It removes matching IDs before appending additions. SET and
UNIQUE aggregates keep one copy. Ordinary LISTs preserve order and repetitions.
Moving the final member deletes the empty relationship in the same undo step.
See [relationship editing](../../docs/general-edits.md) for examples.

Property edit and add-set `products` lists require `IfcProduct` occurrences; these
helpers do not target types or contexts directly. Edit a type-owned property through
an occurrence with explicit `shared` scope; adding sets directly to types is not
supported by these helpers. Indexed `commit()` is the explicit
generic record editor and continues to validate each entity's schema slots.

Every package edit error extends `IfcError` and has a stable `IfcEditErrorCode`.
Read `code`, not message substrings. Applicable fields include `entityId` (bigint),
`entityType` (actual entity type), `expectedType` (required entity type, or the scalar
wrapper for an encoding refusal), `requestIndex` (zero-based failing edit request), `attributeName`, `attributeIndex`, `expectedKind`, `receivedKind`,
`referencedId`, `recordArity`, `schemaArity`, `propertyId`, `propertySetId`,
`propertyName`, `setName` and, for builder refusals, `column`. Required padding gaps also carry `requestedAttributeName`
and `requestedAttributeIndex`, separately from the failing gap attribute. Fields
that do not apply are undefined; a failing product/set has no invented property
attribute. Worker errors
preserve these fields and the error class. `stale_revision` always uses
`IfcStaleRevisionError` (retained wrappers, expectedRevision and save tokens).
`out_of_memory` uses `IfcOutOfMemoryError`; `closed_model` uses
`IfcClosedModelError`. Stale recovery names the owning surface: model wrappers use
model.getEntities(), while sessions use session.getRevision()/findElementByGuid()/
findPropertyByName(); stale session save tokens direct callers to saveBuffered() again. Buffered-save token state failures use `IfcInvalidStateError`. Other native state failures may use
`IfcInvalidArgumentError` with `code: invalid_state`; branch on the code. Host
argument failures use `IfcInvalidArgumentError`, including an option key the call does not know, and ABI integrity failures use
`IfcAbiError`. For all other codes, branch on `code` because host/core validation
may report different classes with the same meaning. Indexed attributes are
**zero-based**, including `commit`'s `attribute` and error request/attribute indices. Human messages describe the failure and recovery. Use the structured target fields
(`entityId`, `entityType`, `propertyName`, `setName`) for complete target context,
including `property_type_change` errors. `IfcOutOfMemoryError` also exposes `requestedBytes`.

| Code | Meaning / recovery |
| --- | --- |
| `attribute_not_found` | Choose a name from the error’s opened-schema editable list. |
| `identity_attribute` | GlobalId/OwnerHistory require deliberate indexed edits. |
| `structural_attribute` | References, non-scalar SELECTs and aggregates require deliberate indexed edits. |
| `duplicate_attribute` | Supply one value per target/attribute. |
| `ambiguous_selection` | Use one products target; avoid conflicting or batch-wide selections on multiple edits. |
| `unknown_entity` | ID is absent or deleted; refresh target selection. |
| `wrong_value_kind` | Attribute/property expects another kind or a typed scalar. |
| `required_attribute` | Cannot omit a required value or invent a required padding gap. |
| `derived_attribute` | Schema requires or forbids a derived `*` placeholder. |
| `arity` | Existing mismatched record has an implausible target slot; explicitly repair its layout. |
| `attribute_index` | Index is outside the schema; extensions cannot be typed-edited. |
| `missing_reference` | New reference target does not exist. |
| `entity_referenced` | A surviving entity references a delete target. See `referrers` and `referrerCount`. |
| `property_not_in_set` | Property exists but is outside the specified set; refresh the set/property selection. |
| `product_not_owner` | `entityId` is the product without the direct attachment required by the operation. |
| `inherited_property_set` | `entityId` is the product and `referencedId` is the type that supplies the inherited set. Type scope removes the attachment from that type and affects its occurrences. |
| `type_not_owner` | `entityId` is the type that lacks the requested direct attachment. |
| `required_inverse` | `entityId` is the dependent record. `attributeName` names its required inverse and `referencedId` identifies the record that satisfied it. |
| `wrong_entity_type` | `expectedType` is required; `entityType` is the actual IFC type. |
| `owner_history_required` | Supply OwnerHistory for IFC2X3 additions/splits. |
| `duplicate_property` | Property names in a set request must be unique. |
| `ambiguous_occurrence_set` | Resolve multiple occurrence sets matching an inherited set name. |
| `entity_not_editable` | Complex/abstract entity has no supported simple editable representation. |
| `invalid_value` | Value/STEP encoding is invalid; integer values must be bigint, never JS numbers. |
| `string_too_long` | Shorten the string to the IFC or STEP field's character limit. |
| `invalid_property_request` | Helper request shape is invalid. |
| `invalid_property_graph` | Source property relationship/aggregate is malformed. |
| `invalid_owner_history` | OwnerHistory descriptor/reference has the wrong form. |
| `empty_products` | Select at least one product. |
| `duplicate_product` | Remove repeated product IDs. |
| `empty_types` | Select at least one type object. |
| `duplicate_type` | Remove repeated type object IDs. |
| `empty_properties` | Add at least one property. |
| `duplicate_global_id` | Regenerate colliding GlobalIds/entropy. |
| `insufficient_entropy` | Supply `requiredRandomBytes` when providing your own entropy. |
| `missing_entropy` | Supply `randomBytes` explicitly or run in a host with `crypto.getRandomValues`. |
| `resource_limit` | Value nesting, output size, IDs or revisions exhausted a supported limit. |
| `duplicate_set_name` | Selected occurrence already owns that set name. |
| `unnamed_inherited_set` | Product isolation cannot identify an unnamed inherited set; name it or choose shared scope. |
| `property_not_found` | Missing set: add a set. Existing set with missing property: use create: true and valueType. |
| `property_type_change` | Pass the scalar required by the existing wrapper. Creation hints never authorize conversion; deliberate named conversions require convert: true and valueType. |
| `out_of_memory` | Keep the draft; preflight history reclamation before retrying. |
| `invalid_state` | Finish the active transaction/iterator, or prepare and enter session editing first. |
| `closed_model` | Open a new model/session. |
| `stale_revision` | Re-read the entity/revision and retry a mutation. For stale save tokens, save again. |
| `invalid_entity_id` | Use a positive safe integer or a u64 bigint. |
| `invalid_columns` | Builder column type, length, alignment or enum value does not fit the batch; see `column` and `requestIndex`. |
| `invalid_direction` | Builder direction or axis vector is zero. |
| `invalid_placement` | Builder frame axes are parallel or nearly parallel. |
| `invalid_profile` | Required dimensions are non-positive, unused lanes are nonzero, a hollow wall leaves no opening, or the I-shape web or flanges do not fit. Polyline errors include degenerate or self-intersecting rings, invalid voids, coordinates outside the binary32 range and excessive point counts. See `ringIndex`. |
| `invalid_sweep` | Extrusion direction lies in the profile plane or depth is not positive. The revolution axis leaves the plane, the angle is outside 0.001 rad to one full turn, or a revolved polyline has extra rings. |
| `revolution_axis_clearance` | The axis crosses the profile interior or rounding prevents the builder from determining which side the profile lies on. Boundary contact is allowed. |
| `invalid_units` | The project length or plane-angle unit cannot be resolved for a revolution, or the length unit for a polyline profile. |
| `invalid_body_context` | `entityId` is not a 3D Body subcontext. |
| `invalid_representation` | Builder items are empty, repeated, unsupported geometry, or mix representation types. |
| `invalid_container` | `entityId` is not a spatial structure element with a 3D local placement. |
| `invalid_mapping_scale` | Mapped item scale is not positive. |
| `invalid_topology` | An analytic Brep has an invalid item-local reference, loop or shell. |
| `invalid_brep_geometry` | An analytic Brep has invalid radii, spline degrees, knots, multiplicities or weights. |
| `brep_encoding_unavailable` | The requested Brep encoding cannot represent the item on this schema. |
| `invalid_argument` | Malformed host input; known core reasons have specific codes above. |
| `internal_error` | ABI/worker integrity failure; discard the failed instance. |

### Fidelity and state limits

| Operation / limit | Behavior while an overlay exists / supported limit |
| --- | --- |
| IFC/JSON `convert()`, `queryAnalytic()`, `getGeoreferencing()` | Read the committed revision in place, including header stamps, deletes and appended records. A header-only stamp also takes this path, so JSON reports the saved file's encoding. Each result equals the same call on a save and reopen. `queryAnalytic([])` reads nothing and returns `{ format_version: 1, products: [] }`; before live outputs it was refused on an edited model. A staged transaction is refused. |
| Geometry `convert()` (GLB, OBJ, DXF, STEP) | Refuse changed entity records: save IFC and reopen a fresh model. Geometry export of an edited model waits on the worker geometry route. A header-only stamp is allowed: geometry reads only the header's schema, which a stamp cannot change. |
| `validate()` | Reads the committed revision's live rows without saving or reopening. The report equals validating the saved IFC after a reopen: verdict, diagnostics, observed and stored counts, work-budget and cap stops, and coverage. Call it before `prepare()`. |
| `prepare()`, `iterGeometry()` | Refuse changed entity records; prepare before editing for viewer use, or reopen saved IFC to regenerate geometry. `iterGeometry()` allows a header-only stamp. `prepare()` also refuses an unsaved header stamp, because sealing would make it unsaveable: acknowledge the save (`saveBuffered` + `markSaved`) or undo the stamp, and the same open model can prepare. |
| Entities, names, property helpers, semantic queries, edit diff, IFC save | Read the live overlay; headless editing needs no geometry. |
| Prepared/sealed model | Mutation requires the explicit `enterEditing()` transition. |
| Safe by-name attributes | Refuse identity, references, non-scalar SELECTs and aggregates; use deliberate indexed commits if needed. |
| Create / existing record arity | Creates require exact schema arity. Existing present slots preserve extension arguments; missing slots require satisfiable optional/derived gaps. |
| Record size | Record lengths use u32 and available WASM memory. Editing a long record rewrites the statement and retains prior bodies in history. |
| Input / output offsets | wasm32/u32 offsets; output must remain reopenable within that range. |
| Value nesting / integers | At most 64 nested values; signed 64-bit integer payloads and positive u64 entity IDs. |
| WASM memory / history | At most 65,535 pages by default; allocation failure rolls back atomically. History is in memory until explicit clear or close. |
| Named-property lookup | Bulk calls scan relationships once, decode matching definitions once, and return the exact set/property routes staged by the native transaction. Individual findPropertyByName calls each build their own lookup. |
| Missing property creation | create: true requires valueType and an existing named set. It adds one scalar with selected-product isolation; it does not create a missing set. |
| Schema-release names | Default names union supported releases. Supply an entity/release type parameter for static narrowing; runtime always enforces the opened schema. |


Existing short records are edited in place when the target slot is present;
existing trailing extension arguments are never truncated. When a requested slot
is absent, the core completes the schema tuple with `$` for optional gaps and `*`
for derived gaps, refusing any required gap. Full padding on arity change avoids
introducing a new argument-count defect. Creates still require exact arity. An
in-place edit preserves inherited arity defects, so validation is no worse than
the input; open and save never implicitly normalize records.

Sealed models require the explicit editing transition before mutation. Entity
wrappers belong to their read revision: reacquire them after an edit/undo/redo.
Existing prepared render arrays remain at `renderedRevision` until rebuilt; inspect
the mutation's `geometryChanged` flag. Preparation and geometry export refuse
changed entity records; save IFC through the edit writer.

## Contract

### Owned geometry batches

Use a synchronous pull iterator when geometry should be consumed incrementally:

```ts
using model = await runtime.open(file)
using stream = model.iterGeometry({
  targetBytes: 8 * 1024 * 1024,
  diagnostics: 'best_effort',
  // expressIDs: [] selects none; omit it to select all products in the scopes.
})
for (const renderData of stream) {
  consume(renderData) // Each result owns its JS arrays, including material names.
}
console.log(stream.getReport(), stream.getMemoryStats())
```

Returned data remains valid after advancing, closing the iterator, or closing the
model. Numeric buffers are copied from WASM; retaining results consumes additional
JavaScript memory. Table indices, chunk indices and coordinate origins are local
to each result. Do not concatenate table indices without remapping.

Only one iterator may be active per model. Close it before `prepare()`; rejecting
preparation leaves the iterator usable. Exhaustion, errors, `for...of` early exit,
`return()`, `close()`, `[Symbol.dispose]()` and model closure release the iterator.
Subsequent `next()` calls return done, and `cancel()` becomes a no-op. Report and
memory getters return their final copied snapshot after close (or `undefined` if
snapshot acquisition failed). Geometry errors carry the report when available.

Selection, scope, opening subtraction, normals, bounds and curve quality follow
the render options. Curve quality defaults to adaptive sampling (`0.5 mm` chord
error, `0.35 rad`, `4096` segments); pass `curveQuality: null` for legacy
fixed-angle sampling. The first choice is fixed for the model's
lifetime: later iterators and `prepare()` may repeat the same resolved settings
or omit them to retain that quality. Different settings are rejected before
changing model state; open another model to change them. Reports always collect counters; `diagnostics` accepts
`best_effort` (default) or `strict`. Detail records are unavailable. `cancel()` is
observed between synchronous pulls and cannot interrupt an executing pull.

Defaults are 8 MiB target output, 64 MiB output limit, 96 MiB scratch, 160 MiB
context and 64 MiB cache. Override with `targetBytes`, `outputLimitBytes`,
`scratchLimitBytes`, `contextLimitBytes` and `cacheLimitBytes`. Native counters
exclude returned JS copies and the eager parser projection retained until model
close, so these limits do not bound total process memory. Closing a stream retains
that projection for reuse. The API requires the optional batch WASM exports;
older modules remain usable for existing model methods.

Sessions provide the same geometry options through an async iterator, locally or
in a worker:

```ts
using session = await runtime.openSession(file, { worker: true })
await using stream = await session.iterGeometry({ targetBytes: 8 * 1024 * 1024 })
for await (const renderData of stream) {
  consume(renderData)
}
console.log(stream.getReport(), stream.getMemoryStats())
```

Only one stream may be active, and it must close before `prepareSnapshot()`.
After preparation the session cannot start another stream. Pulls and cancellation
requests run in call order; `await stream.cancel()` requests cancellation, and the
next pull reports it. Cancellation cannot interrupt an executing native pull.
`close()` skips queued pulls that have not started (they resolve done), stops new
pulls, waits for an in-flight pull, and releases the producer.
Early `for await` exit, exhaustion, terminal errors and async disposal also close
the stream. Once closed, subsequent pulls return done. Session disposal or a
worker crash rejects pending pulls and invalidates its active stream; later pulls
on that invalidated stream keep rejecting with the disposal or crash error.

Results own their arrays and names; workers transfer those JS-owned buffers to
the caller. Results survive stream and session disposal. Report and memory getters
return copies of the latest observed snapshots, including after disposal; they
cannot request a final native snapshot after the worker has been terminated.

### Product refresh after edits

Edited geometry needs live geometry ABI 3 (`slopifc_wasm_edit_live_version`).
Refresh also needs refresh ABI 6 (`slopifc_wasm_edit_refresh_version`).
Every pin, scene and patch call carries its owner identity. The package refuses a module
with another live ABI version on its first live use (`IfcAbiVersionError`,
from `prepareEditedGeometry`, refresh or any raw live call), before any of
those exports runs; read-only use of such a module is unaffected.

`openGeometryRefreshScene` registers the full scene a host displays at the
current revision. Pass the scene's render options, its `modelOrigin` (when
`coordinateToOrigin` is set, the default), how many products it renders,
the revision it shows, and how its mapped-mesh cache ran. The scene holds
that revision until a patch is published or the scene closes.

```ts
let scene = await session.openGeometryRefreshScene({
  modelOrigin: snapshot.renderData.modelOrigin, sceneProducts, expectedRevision: shownRevision,
  cacheState: 'snapshot', // the cache run the snapshot's preparation recorded
})
await session.commit(edits)
const refresh = await session.refreshGeometry(scene)
if (refresh.kind === 'moves') {
  scene = await session.publishGeometryRefresh(scene, refresh)
  const matrices = snapshot.renderData.instances.matrices
  for (const [i, row] of refresh.rows.entries()) {
    matrices.set(refresh.matrices.subarray(16 * i, 16 * i + 16), 16 * row)
  }
} else if (refresh.kind === 'patch') {
  scene = await session.publishGeometryRefresh(scene, refresh) // first: it can refuse
  applyToScene(refresh) // replace refresh.products, drop refresh.removed, relabel refresh.relabeled
} else await session.discardGeometryRefresh(refresh) // refresh.reason says why
```

`IfcGeometryMoves` carries absolute column-major transforms for the displayed
instance rows. It transfers 68 bytes per row and no triangle data. Register
the unmodified instance order from a full snapshot after `enterEditing()`
or from the latest full `prepareEditedGeometry()`. Keep that order across
move publications and update any derived bounds, pick indices and GPU
buffers. Geometry replacements can reorder the table, so publication of a
replacement patch or full stream disables moves for that scene. To enable
them again, open a new scene from a fresh full preparation and pass its
original `renderData.modelOrigin` array. This identifies the table when
several row orders share the same revision and frame. See
[placement refresh](../../docs/refresh-moves.md) for eligibility and limits.

A `patch` is owned geometry in the scene's own frame (its `modelOrigin` and
bounds reference). It covers the products whose geometry changed since the
scene's revision, across any number of commits, undos and redos. Each patch
also includes the first occurrence of every mapped representation those
products use (`companions`), and of every map those companions use in
turn, so each mapped mesh is built where the full preparation builds it.
Companions are in `products`; their new geometry equals what the scene
shows. `removed` lists products that have no geometry in the target, and
`relabeled` lists products whose own attributes changed outside geometry. A
Name-only edit returns a patch with `metadataOnly`, a `relabeled` list and
no render data.

Publish a patch before applying it. `publishGeometryRefresh` refuses with
`invalid_state` a patch another scene refreshed (`patch.scene`) or another
model refreshed (`patch.owner`: scene and patch IDs count from 1 in every
model, so refresh, publish, discard and close all check the owner), and with
`stale_revision` when another patch has moved the scene since this refresh
started; the scene is then unchanged, so leave the displayed geometry as it
is.

`full_refresh_required` names a `reason`:

- `scene_wide`: units, contexts, project or coordinate operations changed.
- `product_ceiling`: more than min(256, 5% of the scene's products) need
  geometry preparation. A proven move bypasses both product limits.
- `routing_budget`: the walk exceeded 65,536 rows.
- `admission`: the mapped-mesh cache admission flipped, the displayed
  preparation's cache bailed out, or its cache run is unknown for mapped
  products. The bailout is a hit-rate decision taken while the scene
  prepares, so the preflight cannot rule it out: register
  `cacheState: 'snapshot'` for the immutable snapshot (WASM reads the run
  its preparation recorded), or `cacheState` and `cacheBailedOut` from a
  full edited preparation's `stats.cacheEnabled` and
  `stats.cacheBailedOut`. Without them, mapped changes route `admission`,
  `cacheState: 'disabled'` without `cacheBailedOut` included. A snapshot
  registered after live geometry began before it prepared reports an
  unknown run.
- `frame`: no product the scene's scope renders fixed a frame at
  registration (the first 64 tried); the scene opens and every refresh
  routes `frame`.
- `index_unavailable` or `unsupported`.

The automatic full refresh is off by default. With `fullRefresh: 'capped'`,
a routed refresh tries a full edited preparation under
`fullMaxRequestBytes` (default 128 MiB). It returns `full` with a new scene
to register, or `stale` with reason `capacity`, and the displayed scene
stays as it is. The first refresh builds the owner's reverse reference
index; on large models this takes seconds and tens of MiB, which
`counts.indexBuilt` and `counts.indexBytes` report.

### Streamed full geometry of an edited model

A full scene of an edited revision can be large to prepare in one call. On
model_1, `prepareEditedGeometry()` requests 585 MiB.
`streamEditedGeometry()` streams it as product windows instead. Each window
projects only the rows its products' render closure needs. Every byte the
stream holds stays under `maxRequestBytes`, and the design gate is 128 MiB.
The cap is per stream: a scene-less stream and each full patch's stream
each have their own, and their sum is the host's to bound.

```ts
const stream = await session.streamEditedGeometry({ frame: scene.frame })
for (;;) {
  const step = await stream.pull() // at most one window per request
  if (step.kind === 'done') break
  if (step.kind === 'batch') accumulate(step.renderData) // owned, transferred arrays
}
stream.getSummary() // mode, windows, renderedProducts, resourceExclusions, cache run, peakBytes
```

- **Frames.** Every batch renders in one frame. Pass the displayed scene's
  `frame`, or omit it: the first batch captures one, and `getFrame()`
  reports it.
- **Windows.** A window is cut when its closure's records exceed
  `windowBytes` (default 2 MiB). A product is never split across batches.
- **Iteration.** `for await` also works; it skips windows without
  instances.
- **One stream at a time.** There is one stream per session. It holds its
  revision until it ends, is closed, or is cancelled.
- **Cancel and dispose.** `cancel()` is sent at once. The worker sees it
  when the window in flight ends, releases that window's batch, and the
  pull reports the end. Disposing the session stops a stream the same way,
  and the worker posts nothing more for it.

`refreshGeometry(scene, { fullRefresh: 'stream' })` routes a full refresh
to a full patch: `{ kind: 'full_stream', token, stream, reason }`. It
streams the target scene in the scene's frame, under `fullMaxRequestBytes`
(default 128 MiB). Pull `stream` to its end, then
`publishGeometryRefresh(scene, refresh)` to swap the scene to the target in
one step.

- **Before the end.** Publication waits until the stream has returned
  `done`, so every batch reached the host. An undrained stream is refused.
- **Over the cap.** A stream that needs more than `fullMaxRequestBytes`
  fails its pull with `resource_limit`, and publishing it is then refused
  as undrained. Discard it and keep the old scene, which stays readable and
  stale.
- **Capacity exclusions.** A best-effort stream can also drain while having
  excluded a product for a per-product limit (`summary.resourceExclusions`).
  Its publication is refused with `resource_limit`; keep the old scene the
  same way.
- **Cancelling and discarding.** `stream.cancel()` or
  `discardGeometryRefresh(refresh)` ends a full patch at any point and
  discards it for good: a cancelled refresh never publishes. That holds
  after the stream returned `done` too, and a cancel wins over a publish
  already sent. Once a refresh is published or discarded, its stream
  reports the end and a cancel changes nothing.
- **Ownership.** A full refresh belongs to the session that made it.
  Another session's publish or discard of it is refused with
  `invalid_state`, and the owner's stream and patch are untouched.
- **Refusals that keep the patch.** A publish refused before native
  publication reaches the patch keeps the refresh. That covers another
  scene, an undrained stream, and a scene that was closed (native refuses
  the unknown scene). Publish it on its own open scene, or discard it. A
  refusal after native reached the patch releases it, as a publication does.

### Memory layout and traps

Each model gets its own instance with a 1 MiB Zig stack placed below static
data. The runtime reads the static-data size from the module's `dylink.0`
section. Memory must hold the stack plus static data, currently 21 pages.
`initialMemoryPages` below that is raised to it, and a `maximumMemoryPages`
below it throws `IfcInvalidArgumentError` naming the minimum. Without
`maximumMemoryPages`, memory is capped at 65,535 pages. A stack overflow
therefore traps instead of overwriting static data.

A WebAssembly trap is reported as `IfcAbiError`, with the engine error as
`cause`. The model is then closed without re-entering WASM, its views detach,
and every later call on it throws `IfcAbiError`. Local and worker sessions are
disposed, and the worker drops its instance. A failed `slopifc.wasm` fetch,
a worker that fails to start or crashes, and a worker message that cannot be
deserialized reject with `IfcEnvironmentError`.

`IfcEnvironmentError` names the file's URL and the cause: the server's status,
an HTML fallback page, a missing import, a crash, or a worker that has not
reported within 60 seconds. A worker from another package version is refused.

The normative contract — integer widths, ownership, `prepare()` defaults, the
model state machine, the close/detachment sequence, status codes and every
byte-exact descriptor layout — is
[`docs/spec-wasm-package-abi.md`](../../docs/spec-wasm-package-abi.md).

## Bundlers and CDNs

The package loads two files at run time: the parser worker and `slopifc.wasm`.
Vite, webpack 5 and Next.js (webpack and Turbopack) find and emit both without
configuration when the page and its scripts share an origin. If the scripts are
served from another one (Next.js `assetPrefix`, Vite `base`), browsers refuse the
emitted worker: host the package's `dist` folder and pass `workerUrl`, as for a CDN.

The engine is a separate chunk that loads the first time it runs on the page's
own thread (`runtime.open`, `convert`, `worker: false`). A page whose sessions
and snapshots run in the worker never downloads it.

**esbuild** emits neither. Bundle the worker as a second entry point, copy the
WASM file, and pass both URLs:

```sh
esbuild app.js worker=node_modules/@aectooling/slopifc-wasm/dist/parser.worker.js \
  --bundle --splitting --format=esm --outdir=public
cp node_modules/@aectooling/slopifc-wasm/dist/slopifc.wasm public/
```

```js
const runtime = await createSlopIfc({ wasmUrl: new URL('/slopifc.wasm', location.href) })
const session = await runtime.openSession(file, { workerUrl: new URL('/worker.js', location.href) })
```

`prepareSnapshot` takes `workerUrl` too. Rebuild the worker when you update the
package. Copying `parser.worker.js` alone is not enough: it imports its siblings.

**CDN.** The whole package can be imported from another origin, or `workerUrl`
and `wasmUrl` can point there. Browsers refuse a cross-origin worker script, so
the package starts a small same-origin `blob:` module that imports it. The CDN
must send CORS headers:

```js
import { createSlopIfc } from 'https://cdn.example/slopifc-wasm/dist/index.js'
```

A content security policy then needs all of these. The worker inherits the
page's policy, and its imports are checked against `worker-src`:

```
script-src 'self' 'wasm-unsafe-eval' https://cdn.example;
worker-src blob: https://cdn.example;
connect-src 'self' https://cdn.example
```

## Current usage

Convert an IFC source into JavaScript-owned Blobs suitable for download. OBJ
returns its referenced MTL file explicitly as `sidecar`.
`format: 'glb'` produces a single `model/gltf-binary` Blob with metre coordinates,
+Y up, shared meshes, RGBA materials and IFC identity extras; see the
[GLB contract](../../docs/cli.md#glb-export).

```ts
const converted = await runtime.convert(file, {
  format: 'obj',
  geometry: { scopes: ['building'], subtractOpenings: true },
})

function save(output: { name: string; blob: Blob }) {
  const url = URL.createObjectURL(output.blob)
  const link = document.createElement('a')
  link.href = url
  link.download = output.name
  link.click()
  setTimeout(() => URL.revokeObjectURL(url), 0)
}

save(converted.output)
if (converted.sidecar) save(converted.sidecar)
```

Each conversion snapshots the callback's output into immutable Blob parts.
The complete result still occupies storage in the host. To download a large
file, use its Blob directly. Calling `arrayBuffer()` or `text()` materializes
another copy. Release object URLs when the download no longer needs them.

For DXF, control drawing layers, colour overrides, units and entity type.
For STEP, choose a representation when the receiving application requires one.

```ts
const cad = await model.convert({
  format: 'dxf',
  dxf: { layers: 'product', colors: 'layer', units: 'mm', geometry: 'faces' },
  geometry: { expressIDs: [100n], diagnostics: 'best_effort' },
})
const surfaces = await model.convert({ format: 'step', stepMode: 'tessellated' })
```

DXF defaults to `class` layers, `item` colours, `model` units and `polyface`
meshes. Other values are `single` or `product` for layers, `layer` or `none`
for colours, `m` or `mm` for units and `faces` for individual triangles.
DXF R12 omits unit metadata. Match the import units to the selected scale.
STEP defaults to `auto`, with `brep` and `tessellated` available to force
one representation. See [export memory and format controls](../../docs/cli.md#export-memory-and-delivery).

An open model can be converted repeatedly before preparation:

```ts
import { createSlopIfc } from '@aectooling/slopifc-wasm'
const runtime = await createSlopIfc()
const model = await runtime.open(file)

const json = await model.convert({ format: 'json' })

// Selection affects emitted geometry; dependencies remain available.
const selected = await model.convert({
  format: 'glb',
  geometry: { expressIDs: [100n, 4294967396n], entityTypes: ['IfcElement'] },
})

const prepared = await model.prepare({
  render: {
    coordinateToOrigin: true,
    subtractOpenings: true,
    // Use false only when the renderer derives flat face normals.
    includeNormals: true,
  },
  metadata: {
    entityTypes: ['IFCPRODUCT'],
    includeSubtypes: true,
    attributes: ['GlobalId', 'Name', 'OwnerHistory'],
  },
  semanticIndex: true,
})

const names = prepared.getMetadata()?.column('Name')
const render = prepared.renderData
const relations = prepared.getSemanticIndex()
const wall = model.getEntities().byGuid('2Ab$4Ad$L9QuMOSyGoOAgE')
console.log(names?.kind === 'utf8' ? names.get(0) : undefined)
console.log(render?.geometries.count, render?.instances.count)
console.log(relations?.edgesForEntityIndex(wall?.getEntityIndex() ?? -1))
console.log(wall?.getExpressID(), wall?.getTypeName())

prepared.dispose()
```

The semantic relation index is disabled by default. When requested, its sparse
columns and edge ranges borrow sealed WASM memory just like render and metadata
tables. They detach when the prepared model is disposed.

Geometry conversion uses the same ID/type/scope intersection as preparation.
Type names form a union and include subtypes by default; set `includeSubtypes:
false` for exact types. Omitted filters select all scoped products; explicit
empty filters select none and never trigger standalone-solid fallback. STEP/GLB
report the existing no-geometry error when selection emits nothing. Selection
adds no lookup table when omitted. Selected results retain complete-file opening,
material and placement dependencies, and conversion leaves the model open.

Lazy binary attributes are returned as
`{ kind: 'binary', value: Uint8Array, bitLength: number }`. The package copies
the bytes out of the transient WASM decode buffer, so the value remains owned
by JavaScript.

Viewer-style loads can return JavaScript-owned buffers from a parser worker and
report real phase boundaries along the way:

```ts
const snapshot = await runtime.prepareSnapshot(file, {
  render: { includeNormals: false },
  includeProductStructure: true,
  includeElementData: true,
  metadata: {
    entityTypes: ['IFCPRODUCT'],
    includeSubtypes: true,
    attributes: ['GlobalId', 'Name'],
  },
  onProgress({ phase, elapsedMs, entityCount }) {
    console.log(phase, elapsedMs, entityCount)
  },
})
```

For an interactive viewer, keep a parser session alive and leave element data
out of the initial snapshot. `getElementData()` decodes only the selected
element, follows its assigned type, and caches the completed result plus shared
property definitions and materials:

Plain `getElementData(id)` preserves the pre-M1 snapshot fields and cold read
schedule on unedited models. For a visible properties panel, explicitly use
`getElementData(id, { includeContext: true })` to include numeric precision,
full-precision scalar labels, inferred property units, extended unit symbols
and occurrence/type precedence. Explicit property and enumeration units take
priority over project units. Lists infer a unit only for a common measure.
Table values show different column units in the same order as the values
(`mm → °C`), with `—` for a missing unit. `getEditContext(id)` supplies the richer BIM
context during editing. Enrichment is lazy, has separate definition/material
caches and cannot populate or alter a plain result. `clearCache()`, revision
changes and disposal invalidate both variants. The optional cache limit applies
to each variant's definition/material caches; the element cache shares its limit
across both variants. Edited plain reads retain property-helper precedence so
cleared inherited values remain cleared.

Opening, reading, geometry and validation calls refuse an option key they do not
know. Editing calls refuse only a misspelt `expectedRevision`. Values are not
checked. Untyped JavaScript
calls to `session.getElementData` enable context only when `includeContext` is
the boolean `true`; other values behave like omission. The standalone resolver's
`resolve` options use truthiness instead, so callers should follow the declared
boolean type. No typed options error is promised.

```ts
const session = await runtime.openSession(file)
const snapshot = await session.prepareSnapshot({
  render: { includeNormals: false },
  includeProductStructure: true,
  includeElementData: false,
  metadata: {
    entityTypes: ['IFCPRODUCT'],
    includeSubtypes: true,
    attributes: ['GlobalId', 'Name'],
  },
})

showModel(snapshot.renderData)

onElementSelected(async (expressID) => {
  const element = await session.getElementData(expressID, { includeContext: true })
  showProperties(element)
})

onModelClosed(() => {
  snapshot.dispose()
  session.dispose()
})
```

`await session.getMemoryStats()` reports source ownership, record indexes,
semantic-index bytes, render allocations, shared native caches, and WASM page
capacity from the model's owning thread. It works before or after preparation
and rejects after disposal. WASM pages include native allocations and allocator
slack; do not add the individual allocation counters to the page total.
The returned `IfcModelSessionMemoryStats` does not include JavaScript objects,
the caller's source buffer, an owned snapshot, or worker isolate overhead.
`session.getCacheMetrics()` separately reports element, definition, and material
cache entries and hits. By default these caches grow with selections until disposal.
Use `await session.clearCache()` after preparation to release them while keeping
the session open. Earlier queries finish before clearing; later queries use fresh
caches, and already returned snapshots remain valid. Hit/miss counters remain
cumulative.

`runtime.openSession(source, { maxCacheEntries: 256 })` optionally caps the shared
element cache and each variant's definition/material caches separately, evicting
the oldest inserted entry within each cache. Zero disables those entry caches;
project units remain cached per variant until
clearing/disposal. These are entry limits, not byte limits, and exclude in-flight
requests and caller-owned snapshots. Low caps may increase repeated decoding.

The session performs no property prefetch. Concurrent and repeated requests for
the same Express ID and context option share the same promise and result object
while cached. Plain and context variants have separate entries. Failed requests leave
the cache so the caller can retry. `getCacheMetrics()` reports element,
definition, and material hits for development checks and benchmarks.

`includeProductStructure` owns product-to-storey and related-type assignments.
`includeElementData` owns occurrence and type property sets, authored quantities,
and semantic material assignments. Both are plain worker-safe records that remain
available after the parser closes.

The phases cover worker initialization, record indexing, model structure,
geometry preparation, buffer copying, and transfer. They are honest phase
boundaries, not estimated per-entity completion percentages.

Compile-checked usage examples live in [`examples/`](examples/).

## Choosing product representations

Use `representation`, `contextId` and `targetScale` together or separately in
`render` for preparation and snapshots. Pass them directly to `iterGeometry`,
`prepareEditedGeometry`, `iterEditedGeometry` and `prepareViewGeometry`.
The identifier matches a whole root name with ASCII case ignored. Context
IDs match the direct context, and scale matches its exact positive subcontext
TargetScale. All supplied fields must match the same root. Products without a
match are skipped. Omitting selectors keeps the usual geometry policy.

```ts
const stage = await session.prepareSnapshot({ render: { representation: 'Stage 14' } })
const report = await session.detectClashes({
  representationA: 'Clearance',
  setA: [{ expressIDs: [18] }],
  representationB: 'Body',
})
```

On a source session, the `A` and `B` suffixes select each side independently
(e.g. `contextIdA` and `targetScaleB`). When a selector is given, the session
prepares both sides from the same committed revision, even after a snapshot.
An unspecified side uses the default policy. Equal selections share one
preparation. Distinct selections can retain two sets of geometry. The memory
limit applies to each live preparation and to the clash scene separately.
`clearanceM` still controls gap detection in metres. Calls to
`runtime.detectClashes` with only render arrays cannot select other roots.

## Clash detection

Pass sessions in model ID order (starting at zero) to check files together.
The runtime reads each file's metadata and exclusions. It uses local coordinates
when no file has a map operation and otherwise requires compatible map operations
in every file. Use `alignment: 'local'` to ignore map operations when the files
already share engineering coordinates.

```ts
const report = await runtime.detectClashes([architecture, services], {
  betweenModelsOnly: true,
  hardToleranceM: 0.001,
})
```

By default the engine also tests pairs within each file. With
`betweenModelsOnly`, it skips those pairs before detailed tests and finding
limits. See [clash detection across sessions](docs/clash-federation.md) for
coordinate rules and examples using `setA` and `setB`.

Source sessions keep instance translations in double precision for clash checks,
including edited models and separately selected representations. This costs
24 bytes per instance in clash preparation and in sealed renders with a semantic
index. Render matrices and mesh vertices remain float32. When passed render uploads,
`runtime.detectClashes` uses the supplied buffers as provided. Older WASM binaries without the
translation exports use float32 matrices. Geometry limits and clash tolerances
are unchanged.

`await session.detectClashes(options)` checks prepared geometry for hard
interpenetration and clearance clashes. By default it excludes related pairs
with `ignoreHosted: true` (bit `1`), `ignorePathConnected: true` (bit `2`),
`ignoreSameAssembly: true` (bit `4`, parts of the same `IfcRelAggregates`
assembly), `ignoreConnected: false` (bit `8`) and `ignoreNonPhysical: true`
(bit `16`) — equivalent to `exclusionFlags: 23`. Pass `ignoreSameAssembly: false`
to check elements inside assemblies. `summary.excluded_pairs` reports how many
broad-phase overlapping candidate pairs were skipped by relationship exclusions
(`ignoreHosted`, `ignorePathConnected`, `ignoreSameAssembly`, `ignoreConnected`);
non-physical products excluded by `ignoreNonPhysical` are filtered before broad-phase.

`workBudget` defaults to `50_000_000`, `memoryLimitBytes` defaults to 128 MiB,
and `maxFindings` defaults to `10_000`.

## Curve sampling

By default, `prepare()`, snapshots and sessions use adaptive physical-unit curve
sampling (`{ chordErrorMetres: 0.0005, maxAngleRadians: 0.35, maxSegments: 4096 }`),
matching the Python and .NET bindings. Pass `render: { curveQuality: { chordErrorMetres: 0.001 } }`
to override it; optional `maxAngleRadians` and `maxSegments` default to `0.1` and
`4096` when supplying custom settings. Pass `render: { curveQuality: null }` for
legacy fixed-angle sampling. The cap is per
arc/sweep; exceeding it never relaxes the requested sampling. With diagnostics
off or `best_effort` the product is excluded and reported as `resource_limit`;
`strict` rejects the preparation with `IfcIntegerRangeError`.
Use geometry diagnostics to
observe unsupported or malformed input. Existing cleanup and float32 limits
still apply, so this is not a certified final-mesh error bound. These options
do not configure browser `convert()`.

The CLI supports `--curve-chord-error-metres`, `--curve-max-angle-radians` and
`--curve-max-segments` for OBJ, GLB, STEP and DXF. The last two require an explicit
chord error; the default CLI output is unchanged.

### Assign containers, types and materials

Use Express IDs from the same model. Each call returns `{ revision, ids }` and is independently undoable.

```ts
model.edit.setContainer({ ids: wallIds, containerId: upperStoreyId })
model.edit.setType({ ids: wallIds, typeId: wallTypeId })
model.edit.setMaterial({ ids: wallIds, materialId: steelId })
```

On a session, await the same methods directly, for example
`await session.setType({ ids: wallIds, typeId: wallTypeId })`.
Containment preserves world placement. A mapped type refreshes occurrence geometry and requires an existing placement. Material assignments replace direct associations.

## Additional queries and ownership

`await model.querySemantics([42, 18446744073709551615n])` returns owned authored
properties, quantities, materials and units with provenance. Call it before
`prepare()` seals the model. The result survives sealing and closure; IDs and
integer values are decimal strings. See the [shared semantic contract](../../docs/semantic-queries.md).

`await model.getGeoreferencing()` returns owned map metadata and explicit f64
matrices. Call it before `prepare()`; it does not change rendering. Check each
operation's status and use its representation context to choose the transform.
See [georeferencing and unit composition](../../docs/georeferencing.md).

Worker input ownership: pass `transferInput: true` to `openModelSession` or `prepareSnapshot` to transfer full ArrayBuffer/Uint8Array inputs. Successful posting detaches the buffer and every alias, even if parsing later fails. The default retains caller ownership. Uint8Array slices copy only their byteOffset/byteLength range into a new transferred buffer, leaving the original attached and excluding unrelated bytes. SharedArrayBuffer and detached inputs are rejected in transfer mode. File/Blob streaming and local execution are unchanged. This removes the worker input structured-clone byte copy; native parsing and WASM may still copy data.


### Session projection and lookup ownership

A model lazily retains one eager parsed projection shared by render preparation,
geometry batches, conversion and validation. Closing an iterator releases its work
state, while its projection remains available to the next consumer. The source
is immutable: selections, diagnostics and curve quality do not invalidate it.
Lossless IFC/JSON conversion and validation need topology rows omitted by the
geometry projection. Switching between these two projection modes frees the previous
projection **before** building the replacement; an active iterator prevents a
mode switch. Lossless conversion and validation remain available during an active
iterator: they use a temporary full projection, free it before returning, and
leave the iterator's borrowed projection intact. Outside this compatibility
case, validation shares the full cache and does not hold a second projection.
Repeated calls in the same mode reuse it. Georeferencing reads the
existing projection if present, otherwise parses only contexts, projects,
coordinate operations and their transitive references into a temporary file.
It does not create the full geometry projection.

`sharedCacheRetainedBytes` includes the projection's live allocator bytes and
file object, in addition to the existing render caches. `wasmPagesHighWater`
includes all actual linear-memory growth. Freed WASM pages stay committed until
the instance is released. Normal close/dispose destroys the projection before
the source record store. A failed build destroys unpublished projection state;
a failed prepare is terminal and closes the model. A trap follows the runtime's
poisoning guard: it abandons the entire instance without calling native cleanup,
and drops its linear memory and all cache references for garbage collection.

`entities.byGuid()` answers the first lookup with the existing native scan and
builds a JS hash index only on the second call, including when called after
sealing. A one-off query allocates no index and retains its previous cost
(about 0.2 ms for an early hit or 270-450 ms for a late hit/miss on model_1_arc).
The second lookup pays index construction (about 0.7-1.3 s on the measured
Windows desktop) and retains about 34 MiB of JS heap on that model. Subsequent
hits and misses use the hash; repeated early hits alone may not repay its cost.
The index preserves the first matching source row and exact decoded STEP text,
including leading U+FEFF string content. Invalid UTF-8 first attributes are
excluded from the index: they cannot match a UTF-8 query in the native byte scan.
Its size is bounded by the distinct
first-attribute strings in the model; missing queries add no entries. It does
not grow WASM memory or detach sealed views, and is excluded from WASM memory
statistics. Close, dispose, reopen and traps discard the index and lookup count.


Worker snapshots encode product structure as numeric columns and a deduplicated
string table. The receiving snapshot restores the same readonly object array on
first `productStructure` access and reuses that array thereafter. Disposal drops
either representation. `retainedByteLength()` counts the currently retained
representation without forcing decoding; it can change on that first access.
Local snapshots keep their existing object array. This is private worker
plumbing; the public snapshot fields and ABI layouts are unchanged.

### Net edit differences and download baselines

`model.edit.diff('original' | 'saved')` and `session.diff(baseline)` return
record changes from the opened file or the last acknowledged download. A record
is `added`, `modified`, or `removed`; modified attributes retain their original
and current raw STEP tokens. Identical statements disappear even after repeated
edits, undo, redo, or history clearing. `markSaved` retains stable body handles
for the acknowledged revision, including when a later branch discards its undo
entry. Only touched base slots and appended slots are compared; untouched model
rows are never scanned by the diff.

`session.getEditLedger(baseline)` maps that record truth to identity, property,
and structural rows. Current property users come from the core session reference
index, including occurrence overrides of type values. Structural changes remain
visible when field values happen to be equal. `getLedgerElements` supplies a
filtered, paged identity list for large shared definitions. Ledger record counts
and semantic row counts deliberately differ.


Contributor build commands, Zig/Wasmtime tests and ABI implementation notes live
in [docs/development.md](docs/development.md).


### Model and session mutation returns

| Operation | Synchronous model.edit | Awaited session |
| --- | --- | --- |
| setAttribute / setAttributes / setProperty | Named result, revision: bigint, bigint route IDs | Same named result |
| commit / deleteEntities / undo / redo / clearHistory | bigint revision | IfcMutationResult, contentRevision: bigint; legacy nested numeric revisions |
| addPropertySet | bigint set ID | IfcMutationResult, contentRevision: bigint; findPropertyByName for the new set ID |
| setPropertyValues | bigint last set ID | IfcMutationResult, contentRevision: bigint |
| saveBuffered | bytes + numeric opaque token | bytes + token + contentRevision: bigint; deprecated numeric revision |
| beginSave / nextSaveChunk / acceptSaveChunk / cancelSave / saveState | `{ token, byteLength, contentRevision }`, chunk or undefined, final-acceptance boolean, state | Same, awaited; worker chunks transfer |
| stampHeader | void, one undoable transaction | Promise<void> |

For `real32` payloads, range checks apply after rounding to float32 storage
precision. A positive value such as `1e-50` rounds to zero and is rejected for
positive measures; `2 ** -149` is representable. Use a `real64` payload when
smaller positive magnitudes are needed.

Host-side schema guards reject non-finite numbers, known positive/nonnegative
measure ranges, and schema-declared enum membership on the typed SDK mutation
paths, including indexed commits and local/worker sessions. They do not implement
every EXPRESS WHERE rule; full arbitrary cross-record domain validation remains
outside these inexpensive scalar guards. Integers still require bigint payloads.

`ifcEnumerationValues(typeName, schema?)` returns an owned readonly array of known
EXPRESS enum literals (or undefined for an unknown type). The default schema is
IFC4. Use it to populate a client-side enum picker; the SDK also enforces the
opened file's membership at mutation time. `ifcAttributeIndex(ifcClass, attribute,
schema?)` returns an attribute's zero-based position. Import both from
`@aectooling/slopifc-wasm/schema`: they need no model or WASM module, but they
carry about 450 KB of schema tables, which the main entry does not.
