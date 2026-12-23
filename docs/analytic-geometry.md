# Owned analytic geometry queries (A1–A3)

`queryAnalytic(ids, options)`, Python `query_analytic`, .NET `QueryAnalytic`,
and `slopifc.analytic.Context.query` extract geometry without tessellation.
IDs are mandatory. Empty selects none; duplicates retain their first position.
Missing and non-product IDs have explicit `missing` and `wrong_type` entries.
Opening, rendering and geometry preparation do no analytic extraction. Results
own all their data and survive closing the model. WASM queries run before
`prepare()` seals the model, like semantic queries.

The version-1 JSON contains `format_version` and ordered `products`, each with
`express_id`, `status`, and `records`. All Express IDs are decimal strings.
Options select `axis`, `outline`, `prism`, `placement`, `box`, and `grid_axis`;
omitting the selection means all, an empty selection means none. Product order
is requested order; representation, item, grid-role and segment order is source
order. Derived records follow the source item that produced them.

Every candidate is returned separately. `source` is `authored` or `derived`;
`representation_identifier`, `representation_type`, and `source_item_id` retain
provenance. `reference` explains a derived construction. No authored candidate
is substituted for a derived candidate or vice versa. Future references may
describe space boundaries, alignment or structural-analysis geometry; none of
these is extracted in A1.

Coordinates are IFC world coordinates in metres, f64, without origin rebasing
or map-conversion/georeferencing application. Clients apply display offsets.
Object placement, solid/profile positions and mapped-item transforms compose
using the core placement implementation, including inverse MappingOrigin.
Curve2D coordinates lift to z=0 in their local frame: the authored elevation
of that frame is authoring-dependent and need not be the physical centre.
Angles are radians; authored angle and length units are resolved by core units.
Frame axes are normalized directions. Reconstruct a box corner as `origin +
x_axis * dx + y_axis * dy + z_axis * dz`, choosing each coordinate from zero or
its dimension. A composed nonuniform mapping can make that basis skew or
mirrored; clients must preserve the returned basis rather than assume a
right-handed orthogonal placement.

Curves contain typed exact segments and `closed`: `line` (endpoints), `polyline`
(points), `circle`, `arc`, and `ellipse`. Conics use centre, normal and x-axis,
radii, start angle and signed sweep; positive sweep follows the right-hand rule.
Composite and indexed curves preserve segment order and sense. Unsupported
curves/transforms are reported explicitly, never sampled or fitted. In
particular, the render mapper and its sampled `profile_curves` circle fitting
are not evidence that a source curve is exact. Outlines have an outer loop
and inner loops. Partial records must be inspected before using measurements.

## Derivations

Solid derivations are restricted to representations explicitly identified as
`Body` (case-insensitive). Missing identifiers and roles such as `Clearance`,
`Reference`, `Lighting` and `Annotation` produce no derived candidates. Mapped
items inherit the outer representation's role. Authored `Axis`, `FootPrint`
and `Box` paths remain separate from Body derivation.

* Linear members (column, beam, member, pile and subtypes): a straight extrusion
  gives a reference line along its actual extrusion vector. Parameterized
  profiles use `profile_origin`; arbitrary profiles use `area_centroid`, with
  voids subtracted. Composite profiles also use `area_centroid`: sum each
  child's net area and first moment in the profile coordinate system, including
  its own position. Only certified disjoint interiors are accepted; touching
  boundaries are allowed, including a child filling another child's void.
  Overlapping or unverified regions return `unsupported` with
  `composite_profile_overlap_or_unverified`, never a guessed union centroid.
  Multiple solids remain separate candidates. Revolutions
  give the arc of the reference point (`revolution_path`).
* Swept disks on any product give their exact `directrix`, trimmed in its own
  parameter domain by StartParam/EndParam, never by physical length guessed
  from a normalized parameter.
* Walls: authored Axis and a `profile_midline` only for a rectangle or simple
  parallelogram plan extruded vertically. A vertical extrusion vector is never
  a wall axis. Equal candidate lengths are ambiguous.
* Slabs, plates, spaces, coverings and footings: supported extrusion profiles
  give outlines, retaining voids. Existing vertical-sweep, horizontal-profile
  outlines keep their lower-base convention and existing JSON fields unchanged.
  Newly supported tilted profiles or nonvertical sweeps return the original
  profile plane, with an explicit `outline_plane` (origin and orthonormal
  x/y/z axes in world metres). This is the profile boundary, not a projection
  onto XY or a side silhouette. A horizontal profile swept obliquely still
  has a horizontal plane; a tilted profile swept vertically stays tilted.
  These new cases do not claim a vertical prism or its area/volume.
  Authored FootPrint curves are separate.
  A `FootPrint` extrusion (including representation type `SweptSolid`) supplies
  its profile as an authored outline, retaining solid/profile placement and
  voids, for any product class. If its profile is horizontal and sweep vertical,
  it also supplies an authored prism with analytic area/volume. Its outline
  stays at the authored profile plane; a downward prism uses the lower base.
  It never supplies a derived member/wall axis.
* Vertical extrusions give prisms: outline, base elevation, positive height,
  analytic net area and volume. A closed faceted-Brep space gives polyhedral
  volume and surface area (`polyhedron`), plus bounded, oriented `faces` when
  closure is verified (see below). Quantities are geometric and uncut;
  compare them with independently requested `Qto_SpaceBaseQuantities` through
  `querySemantics`, resolving quantity units there. Qto values are never copied.
* Placement gives any product's authored world frame. Boxes retain their
  authored corner, dimensions and world-oriented frame. Grid axes retain tag,
  U/V/W role and SameSense, with the grid's placement applied.

Boolean first operands and ignored openings carry `uncut: true`. A candidate
describes its source solid, not the post-Boolean physical product. `complete`
means extraction finished, not IFC validity or agreement with other candidates.
`partial` products contain incomplete records; `unsupported`, `malformed`,
`missing`, `ambiguous`, `cycle`, and `depth_limit` explain affected records.
One bad product does not fail a batch. Allocation failure fails atomically.
Traversal has a 32-record active-path limit, and a limit per product of 131,072 items and
records and 1,048,576 curve pieces. What lies beyond is reported as `depth_limit`; cycles are explicit and repeated
non-cyclic source items are retained. No sampling or implicit geometry fallback
is permitted to turn an unsupported result into a complete one.

## Native ownership

`slopifc_analytic_context_create` borrows an immutable file and indexes its
openings. After that the context does not change, so queries on it may overlap: keep
one context for many queries, and close it before the file. `slopifc_analytic_query`
polls a nullable token before each product and accepts a kind bitmask (axis=1, outline=2, prism=4, placement=8, box=16, grid_axis=32; all=63).
The result owns JSON independently of context/file. `slopifc_analytic_json`
returns a borrowed span until `slopifc_analytic_result_close`. Null close is
harmless. Output handles are cleared on failure. Status codes follow semantics:
1 invalid arguments, 3 source/schema failure, 5 allocation failure, 7 cancelled. New exports
are part of the native ABI.

## Supported exact subset and limits

The source reader supports IfcPolyline, IfcCircle, IfcEllipse,
IfcTrimmedCurve over a line or conic (parameter or Cartesian trims),
IfcCompositeCurve with segment SameSense, and IfcIndexedPolyCurve with
IfcLineIndex/IfcArcIndex. An unbounded IfcLine needs explicit sweep bounds;
it cannot be returned as a finite authored axis. Unsupported source curves,
including splines and pcurves, produce records with an explicit status.
Conics under affine transforms remain exact when their transformed principal
axes are orthogonal; other affine conics are explicitly unsupported.
Circular conics retain their circle/arc type when transformed radii agree to
1e-12 relative, allowing accumulated f64 placement rounding. Both v1 radius
fields then report the same canonical radius. Nonuniform scale above this
threshold produces an ellipse with independent radii; authored ellipses retain
their type even if their radii are nearly equal.

Profile loops and measurements support rectangle, rectangle hollow (without
rounded corners), circle, circle hollow, ellipse and arbitrary closed profiles
with optional voids. Other recognized parameterized profiles can still supply
their authored profile origin for a member axis; their unsupported outlines
and measurements are reported separately. Profile measurements are analytic
Green integrals, including circular/elliptical segments, and subtract holes
regardless of winding. They do not certify nonintersection or hole containment.
Faceted volumes require planar polygon faces, oppositely oriented holes, and
exactly two opposite incidences per source-coordinate edge. `area` means net
plan area for extrusion prisms and total surface area for polyhedra.

A3 adds optional fields to JSON v1; inapplicable fields are omitted:

* `outline_plane`: the explicit plane on newly supported extrusion outlines,
  using the same frame shape as `frame`. The actual curves remain world-space.
* `faces`: an array of outline-shaped faces, each with one `outer` closed
  polyline and zero or more oppositely oriented `inner` closed polylines.
  Bounds respect IFC Orientation. Coordinates include object placement and
  mapped-item transforms, including inverse MappingOrigin, reflection and
  nonuniform scale. Face order is source order; the outer bound comes first.
  Polylines repeat their first point at the end. No triangulation is returned.
  Winding follows the source, so it is not guaranteed outward: a reflecting
  mapping or an inside-out shell reverses it. Reported volume is always
  positive; compute the signed volume from the faces to orient them.
* `solid`: present on measured polyhedra. `true` requires verified closure
  and a complete face payload. Consumers must check both status and `solid`.
  Payloads are limited to 4,096 faces and 65,536 source bound vertices per
  record (before repeated closing points). Larger verified shells retain area
  and volume with `partial`, `solid: false`, no `faces`, and
  `polyhedron_face_limit`. Open/inconsistently incident shells retain area
  only, with `partial`, `solid: false`, no `faces`, null volume, and
  `polyhedron_not_closed`. Other malformed/unsupported face data still has
  its explicit failure status and reason; it never supplies a solid.

Composite-axis certification currently supports convex polyline outer/inner
loops, at most 128 vertices per loop, 128 holes per leaf, 128 leaf profiles and
32 active profile levels. It proves separation by polygon separating axes or
containment of an outer loop in another child's convex void. Curved or concave
combinations without such proof are explicitly unverified. Composite outlines
and prisms remain unsupported; a successful axis query need not make an
all-kind product complete. The four-corner wall midline rule is unchanged;
axes are never fitted to faceted or tessellated bodies.

Swept-disk bounds use native source parameter domains. A polyline with N points
has domain [0,N-1]; conics use assigned angle units. Composite domains concatenate
the parent intervals, including mixed line and conic intervals and reversed
segments. Unknown parameter domains (e.g. indexed curves with explicit sweep
bounds), implicit polygonal-sweep fillets, and unsupported bounded parents are
explicitly unsupported. Without sweep bounds, supported indexed curves are
returned exactly. Grid curves already follow SameSense; `same_sense` also retains
the authored flag, so clients must not reverse them a second time.

The core uses its strict shared project unit resolver: absent length units mean
metres, absent angular units mean radians, and invalid assigned units never
silently become metres/radians. Like the renderer, the shared resolver uses
the first project assignment, or a declared assignment in project-less fixtures;
multi-project files with different units require separate models. Coordinates
are finite f64; overflow in composition or measurement is `malformed`, never a
complete result containing nonfinite coordinates. Curve closure, Cartesian
trim checks, profile coplanarity and wall midline checks use 1e-7 of the local
feature size plus 64 f64 epsilons times coordinate magnitude for cancellation.
The feature size is the loop span/diameter, line extent or conic radius as
appropriate, in the coordinates being checked. For a 10 m profile authored in
millimetres this permits about 0.001 mm endpoint rounding, while a 1 mm opening
is rejected. Translation alone does not enlarge the feature-relative term.
Closure checks do not snap or fit source loops; Cartesian trims resolve to
parameters on their exact source curves. No curves are sampled.
Faceted-polyhedron incidence/planarity checks retain their
separate strict tolerances.
Undecodable UTF-8 metadata fields become null with `malformed` / `invalid_utf8`
on that record, so an invalid grid tag cannot corrupt the batch's JSON.

Each batch owns its arena, and no result is cached. .NET keeps one context, with its
openings index, for each model. Python and WASM create one for each query. A nonempty WASM query
uses the existing full source projection, including topology, without preparing
geometry. That first projection cost can scale with file size even for a small
selection. Empty IDs do not create that projection.

```python
with slopifc.open("model.ifc") as model:
    batch = model.query_analytic([42], kinds=["axis", "prism"])
# Inspect every candidate's source, reference, status and uncut fields.
```

```typescript
const batch = await model.queryAnalytic([42n], { kinds: ['axis', 'outline'] })
```

```csharp
JsonElement batch = model.QueryAnalytic([42], AnalyticKinds.Axis | AnalyticKinds.Prism);
```

The internal .NET `QueryAnalyticDocument` lets a synchronous A2 consumer dispose
the JSON document after reading it, avoiding a second DOM clone. Grasshopper
components, space boundaries, alignments and structural-analysis extraction
are outside A1.

The [A1 coverage, correctness and performance audit](audits/analytic-a1.md)
records the twelve requested samples, raw comparisons and default-path controls.

## Rhino and Grasshopper consumer (A2)

`SlopIfc.Rhino.AnalyticGeometryConverter` converts owned v1 records into exact
Rhino curves, planes, planar outlines, boxes and capped extrusion Breps with
holes. It has no Grasshopper dependency. World metres scale into document units;
record areas and volumes scale by the square and cube. Partial source records
keep null geometry and measurements, except explicit measurement-only polyhedra
retain their available measures. A3 verified polyhedral faces become one valid
closed Rhino solid, with inner bounds retained. Legacy records without faces
keep their measurements with an explicit conversion reason. Skew/mirrored
frames have no Plane; box Breps preserve the full returned basis.

Curve joins and closure use A1's whole-feature relative tolerance, including
the f64 allowance at the coordinate magnitude. A record marked closed is made
exactly closed within that bound before capping or extrusion. Larger gaps are
rejected before Rhino can adjust endpoints; document tolerance cannot enlarge
the closure bound.
Polyhedral face joins also cap document tolerance at the source curves'
`ClosureTolerance`, scaled to document units. Failed face caps/joins and results
that are not one valid closed solid remain measurement-only with an explicit
conversion status. Face boundaries do not populate Grasshopper's Curves output:
the solid, Area and Volume use the existing single record slot. New sloped
outlines publish their explicit Plane in the first outer/hole slot.

The [IFC Analytic component reference](../packages/dotnet/SlopIfc.Grasshopper/README.md#ifc-analytic-curves-room-volumes-and-frames)
describes Kind/Source selection, Auto class routing, tree slots, ordinary bake
and optional rebasing using Geometry's World from model. Native queries and IFC
identity metadata reads use slices of at most 128 products; conversion takes
place outside the model lease. No mesh preparation runs on this path.
The component message bar retains source/status counts. Runtime warnings report
incomplete/unsupported records and elements with no selected record; a fully
complete selection adds no warning.
See [A2 coverage and host verification](audits/analytic-a2.md) for the five-model
survey and reproducible benchmark command.
See [A3 coverage and source checks](audits/analytic-a3.md) for the four-model
before/after comparison, face-built volumes and WASM size change.
