# Geometry coverage in the Zig core

Geometry reporting is opt-in. Pass a `geom.diagnostics.Report` through
`geom.ConvertGeomOptions.diagnostics` to the grouped walkers and geometry
serializers, or to `native_geometry.buildReported` for prepared render buffers.
`native_geometry.buildSelectedReported` additionally accepts the same optional
Express ID selection as `buildSelected`; its counters cover selected products.
C geometry descriptors are unchanged; report JSON uses the breaking version-2
contract shared by every adapter. Native/Python/.NET
render preparation keeps its existing off/best-effort defaults. Text conversion
(OBJ/DXF/STEP, including WASM `convert`) now uses internal best-effort accounting
when no report is supplied. Unsupported or malformed Boolean leaves, cycles and
opening failures can therefore leave successful siblings instead of aborting the
unreported conversion. STEP best effort can write a partial model; strict still
rejects incomplete coverage before any geometry bytes.
Default CLI conversion uses the same exclusion/output policy and retains its
status-3 policy for failed coverage. Off and best effort produce the same
geometry, consistent with the preparation contract introduced by #298. WASM
diagnostics off still omits the public report; request best effort and a detail
capacity to inspect exclusions such as `boolean_depth`. Strict reports that
reason and rejects. A handled geometry failure does not trap or close the WASM
model, which remains usable for metadata and later conversions.
Native, Python, .NET, WASM and CLI callers use the same
[owned report adapters](geometry-report-bindings.md).

The default `building` scope includes elements, represented sites and other
`IfcProduct` instances with a `Body` representation, such as road parts,
referents, alignments and storeys. `IfcSpace`, `IfcSpatialZone` and
`IfcExternalSpatialElement` use the `analytical` scope. Subtraction
features use the `void` scope. Linear placements can resolve length-based
stations on polylines and supported alignment curves. For products selected
by `Body`, a linear or grid placement that cannot be resolved counts as
`unsupported_placement` and the product is skipped. Axis-only alignments
and unrepresented spatial containers stay outside the attempted count.
Mesh export also skips `IfcAnnotation` bodies declared as points, point
clouds, curves, geometric curve sets or 2D annotations. Surface annotations
such as road markings and solid `IfcProxy` bodies remain in scope.

Physical geometry prefers `Body`. If it finds no supported Body item, it
can still use `Body-FallBack` or a representation with an unrecognized or
missing identifier. Using one of these alternatives records
`representation_fallback`. The fallback skips the other
[IFC shape representation identifiers](https://ifc43-docs.standards.buildingsmart.org/IFC/RELEASE/IFC4x3/HTML/lexical/IfcShapeRepresentation.htm)
case-insensitively, including `Axis`, `FootPrint`, `Reference` and `Clearance`.
An element with only these representations counts as empty and produces
no item diagnostics, even in strict mode. For example, a wall can supply
only its axis while its parts supply the bodies. Unsupported Body items
still count as unsupported.

In the analytical scope, spaces prefer `FootPrint` over `Body` even when
diagnostics are off. The grouped walker includes all supported items in
the selected representations, including meshes and mapped items.

```zig
var details: [64]geom.diagnostics.Record = undefined;
var report = geom.diagnostics.Report{
    .mode = .best_effort,
    .records = &details,
};
const options = geom.ConvertGeomOptions{ .diagnostics = &report };
```

## Damaged values

Some exporters write numbers such as `nan`, `-1.#IND` or `1.2.3`. Such a value
does not stop a file from opening through C, .NET, Python or WebAssembly:

| Call | Effect of a damaged number, enumeration or nesting |
| --- | --- |
| Open, and reads of other values | None |
| Read of the value | Fails with a parse error; C, .NET and Python name the record |
| `validate` | Reports a parse failure; WebAssembly throws `IfcParseError` |
| Tables, semantic queries | Leave the item out and count it, or mark it `malformed` |
| Geometry in best effort, and batches unless strict | Leaves out the products that need the record |
| Geometry in strict mode, preparation without diagnostics | Fails with a parse error that names the record |
| Analytic queries, and clash queries with a source file | Fail with a parse error; C, .NET and Python name the record |
| Clash queries in WebAssembly | Use the products that were drawn |

A product needs a record when its placement or its representation refers to it,
directly or through other records. All other products are the same as in a file
without the affected ones. Each product left out has the reason
`invalid_geometry` with the detail `invalid_attribute`, and `sub_id` is the
damaged record, or one of them if the product needs several; batch reports only
count it. A damaged opening leaves its host uncut (`opening_fallback`). A
damaged relationship that cuts a product leaves it out, and one that aggregates
products leaves out the parts, each with all parts below it. If its references
are damaged too, it leaves out all products. A damaged project, unit
assignment, unit or representation context leaves out all products. Names,
colours, property sets and owner history leave out none.

In an edited model, an edit that replaces or deletes the damaged record repairs
it. Preparation and refresh of an edited model are best effort.

The command line reads every value on opening, so it refuses such a file.

## Reports in Zig

The caller owns the report and record storage. An empty record slice requests
counters only. `observed_count` counts **distinct `(product_id, reason, detail)`
keys** (also keyed by solid ID for `non_planar_face`). `stored_count` is the number retained, and `truncated()` says that some
keys did not fit. Exhausting record storage neither stops preparation nor loses
counter accuracy. Records aggregate before storage is capped, so repeated mapped
geometry cannot consume the capacity with copies of the same product's cause.
All JSON entity IDs, including failure IDs, are decimal strings; Zig uses `u64`.
Initialize a fresh report for each operation and read it after workers finish.
Text preparation publishes products in IFC source order, independent of worker
count. Render preparation also walks products in source order. Within a product,
records have deterministic reason/detail enum order; late final-validation causes
are appended or merged after the walk.

Each record identifies the **first affected occurrence** of its cause:

| Field | Meaning |
| --- | --- |
| `product_id` | Selected element. `0` denotes standalone-solid fallback without a product. |
| `item_id` | First representation item reached from the product, including the outer mapped item; `0` for product-level issues or an unknown item. |
| `source_id` | Outermost `IfcRepresentationMap` when mapped; otherwise the leaf item; `0` when unavailable. |
| `sub_id` | Offending face, bound, loop, point, profile, opening, placement or operand when known; otherwise `0`. |
| `reason` / `detail` | Broad category and snake_case cause. `unspecified` means that the site cannot establish a more precise cause. |
| `origin` | Attribution from the single pure Zig `origin(reason, detail)` function: `model`, `engine`, `tolerance`, or `unknown`. |
| `occurrences` | Item/edge occurrences in **this product** with this reason/detail, including cache replay. Nested faces/points do not each increment it. |
| `chord_error_metres` | Optional positive float (omitted when zero/not applicable). When adaptive Boolean coarsening recovers from a `resource_limit`, reports the largest allowed curve chord deviation in metres across the coarsened items of this product. |
| `max_deviation_metres` | Optional positive float. For `non_planar_face`, the largest measured deviation among the solid's faces in metres. Omitted when a physical length cannot be established. |

The first IDs remain stable when more occurrences merge. A product can have
several details for the same reason. Each product/reason/detail has one record,
except that [warped faces](#warped-polygon-faces) have one per source solid.
`absent_representation` keeps its existing
meaning and remains a product-level record; it does not make an empty element
an error. The [binding contract](geometry-report-bindings.md#version-2-contract)
defines the exact JSON and migration from v1.

Products have one outcome: `complete`, `partial`, `empty`, `unsupported`, or
`failed`. `complete` means the selected representation walk and tessellation
observed no discarded geometry. It is not EXPRESS validation or a guarantee
that the geometry backend implements every IFC semantic rule. A product with
emitted and rejected parts is `partial`. An absent representation and a valid
boolean result with no surface are `empty`; an absent representation has its
own reason. A present unsupported item is not treated as absent geometry.
Present empty or malformed representation aggregates produce a failed outcome.

`counts.reasons[reason]` counts **distinct products** with that reason, regardless
of the number of leaves, mappings or details. `counts.origins[origin]` counts
distinct products with at least one cause of that origin. A product may appear
in several reasons and origins, so those totals are not additive outcome counts.
`counts.fallback_products` similarly counts products using at least one fallback.
Standalone records use product ID `0` as one unknown-product bucket; they do
not increase attempted/exported/skipped product outcomes.

These field paths refer to the shared JSON contract. Zig's internal `Counts`
keeps its flat item counters, `fallback_count` and `occurrence_reasons`; the JSON
writer nests those occurrence counters. Its `reasons`, `origins` and
`fallback_products` are the distinct-product counters.

`counts.occurrences` preserves the v1 walk/event accounting. Its attempted,
emitted, empty, unsupported, failed and partial item counters include **every
selected leaf occurrence**, even a cached mapped leaf. Broken representation
edges count as failed items because their leaves cannot be reached.
`counts.occurrences.reasons` counts each reason once per leaf/edge event even if
that leaf has several details. `fallback_events` counts affected
item/placement/representation events rather than discarded faces or openings.
These counters are exact at capacity zero and when the record list truncates.

For example, one product using a map ten times, with two different missing-point
IDs in each leaf, has one `dropped_topology/missing_reference` record with ten
occurrences and the first point ID. Its affected-product reason count is one,
and its occurrence reason count is ten. If another distinct detail occurs in
all ten leaves, a second record also has ten occurrences; the occurrence reason
count is still ten, because the reason is counted once per leaf.

Exported/emitted counts describe meshes produced during the walk; strict or
fatal failure can still reject the operation's output. A final render rejection
records the failing product and first representation item, preserving mapped-source
attribution through final validation. In best effort it excludes
every instance of that product: none of its instances, uploads or bounds are
published, and the product moves from its walked outcome to `failed` (and from
exported to skipped) without recounting its items. Strict rejects the result.
The fatal `failure` value rejects the entire result in both modes; a `complete`
walk count does not authorize publishing its buffers.
Text exporters consume the same source walker, selection, scopes and opening
policy, with product-local precision checks. They do not consume the GLB upload
or automatic frame. World f64 text coordinates can represent a product GLB
excludes, or lose a small triangle which GLB retains in local f32 coordinates.
These are explicit format differences, not reasons to force coverage equal.
Text triangles with zero area are removed and reported as `dropped_topology`;
a product with surviving triangles becomes partial. If none survive it is
excluded with `invalid_geometry`. A failed f64 materialization/precision proof
also excludes the whole product. It moves from its walked outcome to `failed`,
from exported to skipped, and retains its walked item counters. Best effort
keeps valid siblings and leaves `failure` null: that field means whole-result
failure, not the absence of product failures. Off and best-effort text conversions
succeed after completing the partial file, including coordinate refusals.
WASM's default `convert` succeeds without a public report; reported CLI best
effort returns status 0. The failed-product records retain `invalid_geometry`.
Strict sets `failure` and rejects before bytes. Default CLI conversion continues to return
status 3 for failed coverage. Whole-result errors, including STEP with no
geometry to export, remain failures in best effort.

Standalone export fallback is recorded as `bare_solid_fallback` with product
ID zero. These candidate solids are outside the selected-product/item counters;
strict mode rejects that fallback before writing geometry.

`best_effort` preserves successful siblings and reports unsupported geometry,
malformed items, mapping cycles/depth, skipped opening operations, lost profile
voids and topology. An alternate representation retains the original preferred
representation's failures. Identity or partial placement fallback is recorded.
Missing or unusable extrusion directions are recorded as direction fallbacks.
Cache hits replay every cached reason/detail and first nested ID. A finite
cause catalog bounds the keys. Cache values use four sparse causes and product
records allocate lazily only for affected geometry; successful
items allocate no diagnostic records. Late validation retains compact per-product
key/origin summaries, independent of the caller's record capacity. `strict` rejects incomplete
or fallback output with `IncompleteGeometry` and frees its geometry; its report
remains readable. Successful empty output is accepted.

`product_observer` continues to receive walked and final product outcomes.
`record_observer` receives product aggregates and late occurrence deltas;
collectors merge those deltas by product/reason/detail and retain the first IDs.

A limit that belongs to one product is not fatal in best effort: an algorithmic
work budget or mesh size limit for one of its items, its per-product scratch or
mesh byte limit, a curve segment cap, or a coordinate or matrix of that product
that cannot be represented in the final f32 render data. The product is excluded
and counted as failed, with a `resource_limit` record naming the product and the
item being prepared. For profiles and faces with thousands of holes see [slabs
with many holes](opening-performance.md#slabs-with-many-holes). The number of
items in a product is no such limit. Mapped items may nest 16 deep. Final
precision or placement proofs that fail exclude the product with
`invalid_geometry`. The reviewed render-frame displacement and distinct-point
rejections use `render_precision`/engine; ambiguous source, text and planarity
failures retain `precision_loss`/unknown. Strict rejects all of these.

### Render precision contract

Render preparation (native, WASM and GLB) uses SI metres and binary32 vertex
fields/matrices. Measured source routes (ordinary faceted meshes, measured
extrusions and sweeps) retain their source construction checks, while final
source-witness routes (such as mapped profiles with voids) independently enforce
the selected product context's declared precision `P`; a shared mesh cannot
borrow another occurrence's context. Where `P` is below what binary32 can store
(Revit declares 1e-9 m), best effort and off accept the rounding of that storage
in these routes: they replace `P` with `B`, defined below, taken over the stored
local coordinates. Distance from the origin adds nothing to it, its 0.1 mm cap
still refuses local coordinates too large to store accurately, and strict keeps
`P`.
Completed-local-mesh to SI upload rounding participates in the render budget. Placement-only Boolean
routes instead reference the completed local f32 CSG mesh (zero upload bound
when units are metres), not the authored Boolean surface. Legacy routes retain
their existing shape/placement screens and do not establish a separate authored
source-to-upload bound at `P`. Source planarity, representation selection,
openings and Boolean proofs are unchanged. OBJ/STEP/DXF use an f64 writer path with
their own allowance for storage rounding, described below.

The first render proof stage uses #327's budget
`B = max(P, min(0.0001 m, 2 * sqrt(ulp(x)^2 + ulp(y)^2 + ulp(z)^2)))`.
Here `P` is declared precision in metres and the binary32 bins come from rendered
coordinate bounds (`forBounds`); the additional allowance is capped at 0.1 mm.
Best effort and diagnostics-off preparation retain these established successful
proofs and immutable uploaded fields, indices and matrices. When a final render
proof is inconclusive, a second stage in `geom/render_tolerance.zig` bounds all
supported binary32 evaluations against the ideal f64 placement. Its recovery
admission limit, `displacement_metres = 0.001`, is **1 mm Euclidean displacement**
in SI world space. IFC context Precision governs source construction; it is not
an accuracy requirement on final GPU positions. The measured source/upload
residual is included in this budget, rather than discarded. Translation is
cancelled before comparing local coordinates so a large global offset cannot
hide local collapse. Invalid context, units, source selection, source witnesses,
opening/Boolean construction and resource failures retain their own gates.

The former coordinate-bin and relative bounds remain fast compatibility proofs
and remain the unchanged strict policy. They do not decide a best-effort
rounding-only exclusion. Completed-mesh SI upload proofs have the same bounded
render alternative; this grants no new source/CSG approval. No geometry or matrix
is repaired, welded, retessellated or rewritten by this alternative.

Recovery requires finite positions and coefficients, valid immutable indices,
remaining positively oriented rendered support, and nonzero volume for closed
solids, including completed Boolean results. Reversal/collapse of a facet wider
than the displacement budget is refused. Resolved facets (altitude greater than
twice that budget) retain the five-degree geometric facet cone. Narrower facets
can have large relative angular changes while every position stays within 1 mm;
retained vertex normals continue to drive shading. An inconclusive proof over
other association/contraction/DAZ/FTZ evaluations alone is not an actual loss.
The recovery interval covers association, contraction and DAZ/FTZ as well as the
canonical expression, allowing tiny uncertainty within 1 mm. Distinct points on
different triangles need not remain bitwise distinct; actual loss is assessed
per facet and closed solid.

For example, on a tilted 3 mm plate one end vertex can round to a different
binary32 grid line than the vertex directly above it. At 4.2 km the spacing is
about 0.49 mm. This can turn an end facet by more than five degrees even when
all eight corners move less than 1 mm and the plate retains its thickness.
At 8.3 km the same two vertices may round to the same grid line again. Distance
alone therefore cannot predict a `render_precision` exclusion.

When an extrusion, tapered extrusion, revolution or CSG
primitive has a Position whose binary32 spacing exceeds 1 mm, preparation
keeps the translation in f64 and builds the mesh in that local frame. A
Boolean uses its first operand's frame for both operands. Mapped occurrences
compose the map with the local shift before storage. Profile voids and openings
use the same frame as the outer ring. Final render positions must still meet
the displacement and facet checks above.

When strict GLB or render preparation rebases the render origin, it can also
store a plain extrusion without opening cuts relative to its Position when
the binary32 spacing there exceeds a quarter of `P`. Mapped instances share
vertices only when they use the same storage frame. The precision tests still
apply. An item too large to store at `P` is refused.

This earlier shift can avoid a rounding problem even when the default
conversion loses a thin extrusion. Check the report for the mode you export.

When sampling an extruded conic or indexed arc, the change in height of an
interior sample over the chord between its neighbours may be bounded by the
sampling tolerance. Rounding must preserve the turn. Authored corners and
arc endpoints keep their usual checks.

The 1 mm limit covers the eleven controlled millimetre/metre member scenarios
through 5 km extent without using context Precision as a visibility setting.
It is a spatial resolution contract, not a relative-thickness or arbitrary-zoom
promise. Use source/OBJ geometry for fidelity below the render resolution.

Admission and output honesty remain separate. Actual loss during SI upload or
final placement makes a retained product `partial`, using the existing
`dropped_topology` reason. `render_sliver` has tolerance origin only for lost
source altitude at most **0.1 mm**, retaining #327's clean-up classification cap;
larger loss uses `render_damage`/engine. The 1 mm admission limit does not enlarge
that notice threshold. Rounding that changes positions without losing topology
keeps the walked complete/partial outcome and adds no error diagnostic. No
Reason or Detail ordinals, report JSON fields, or viewer categories change.
Indices remain immutable for sharing and instancing; zero-area triangles draw
nothing. Occurrence counts name affected triangles. No remaining support or
closed volume, non-finite output or displacement beyond budget still excludes
the product. Baseline-visible damage keeps its existing treatment.

Strict retains the exact previous budgets, proof order, outcomes and reasons,
including rejection of actual incomplete output. Its placement budget remains
`B = max(P, min(0.0001 m, 2 * sqrt(ulp(x)^2 + ulp(y)^2 + ulp(z)^2)))`, with the
existing source-at-P, supported-orientation, facet-cone and distinct-seam gates.
Best effort and off alone use the additional bounded-displacement admission.

OBJ/STEP/DXF place vertices in f64, but the local mesh they place is stored in
binary32. Many exporters declare a precision below what that storage can hold
(Revit writes 1e-9 m; 1e-5 in a millimetre file is 1e-8 m). Best effort and off
therefore admit measured and placement-only meshes at `max(P, storage rounding)`: the world
displacement of one binary32 bin per local coordinate, capped at 0.1 mm. It
depends only on the mesh's local coordinates, not on distance from the origin.
STEP matches a local mesh to its analytic candidate after placing both in f64.
The two meshes round independently, so the per-axis match tolerance is the
larger of `P` and the sum of their storage allowances (at most 0.2 mm for
the sum). Edge, orientation and triangle-area checks are unchanged. Strict
mode and files with an unusable length unit keep `P` for admission and
matching. Profiles with voids that use the authenticated source witness
also keep `P` for admission.
STEP still writes the whole model as tessellated AP242 when any product can't be a
B-Rep, so a model can change representation when it gains such a product.

Automatic GLB frame selection preflights both frames before retrying placement.
The historical alternate can be retained only if it loses no occurrence that
can render in the preferred frame. A product unusable in both frames cannot
trigger a retry. Explicit native and viewer frames do not retry this way. Partial/sliver counts can legitimately differ
between explicit frames, selected builds and whole-model builds.

The shared origin is the midpoint of uploaded **primary** geometry bounds:
building and analytical products. Subtraction features (openings and voiding
features) still cut hosts, remain in semantic metadata, and retain their requested
render geometry for the viewer's optional room-mode overlays and other consumers.
They cannot displace a mixed-scope primary frame. A void-only request uses its
own geometry bounds. Published model bounds still enclose every retained scope.
The midpoint minimizes the maximum coordinate magnitude of the primary axis
bounds, and it stays the origin whenever it rejects no product. Void overlays are
independently proved in that same frame and can still fail as a last resort.
`model_origin` and `world_from_model` continue to expose the exact f64 restoration
translation. Three/viewer roots restore it before Z-up conversion; BCF cameras,
anchors and georeferencing use restored world metres, not a hardcoded origin.

Binary32 placement starts to lose the 1 mm budget some 10 km from the origin, so
one stray product would otherwise cost every other product its place. When the
midpoint rejects products, preparation also tries the middle of the products in
the fullest cube of 64, 32 and 16 km, and keeps the origin that rejects the
fewest. The midpoint wins a tie, then the wider cube, then the lower
coordinates; product order and threads have no part in it. Only primary products
count, unless the request has none, so distant openings cannot move the origin
away from the building. Products that are still too far away are reported as
`render_precision`. Strict mode and a scene that keeps the origin of an earlier
revision never move it. One limit remains: positions are measured from the first
product in the file, so if that one is some 1e13 m away the rest is still lost.

Every batch chooses its own origin by the same rule from its own products. A
stray product can only affect the batch it is in, so smaller batches can keep
products that a whole-model preparation reports.

Faceted items, advanced breps and swept areas whose own coordinates lie so far
from their origin that binary32 storage would exceed half the 1 mm budget are
stored about a local anchor instead. The anchor stays in the f64 item transform,
as it does for swept disks. A single item that is itself too wide still fails.

See the [corpus and mesh evidence](benchmarks/render-precision/README.md).

Allocation failure of the caller's allocator, whole-result byte and u32 limits
(render data, batch output and context caps), a non-finite shared origin or
model bounds, internal consistency failures and cancellation remain fatal in
both modes. `report.failure` distinguishes `out_of_memory`, `resource_limit`
and `cancelled`; a fatal error may leave only a partial report. When the product
and item being prepared are known, the fatal error also records them, and
`Report.failure_product_id`/`failure_item_id` retain them even if detail storage
is exhausted. Structural
mapping/boolean depth guards are coverage failures, so best effort can retain
unaffected siblings. The core does not allocate a record for a successful item,
retain per-vertex diagnostics, or run another model-wide diagnostic pass.
Render representability is checked after origin rebasing, so finite large world
coordinates are accepted when the final local buffers and matrices are finite.

## Warped polygon faces

The CLI can [split eligible warped faces](cli.md#repairing-warped-faces)
into planar triangles in a separate IFC file. Conversion alone leaves the
input untouched and applies the checks below.

For an emitted `IfcPolygonalFaceSet` or `IfcFacetedBrep` (including the subtype
with voids), `invalid_geometry` / `non_planar_face` identifies a model defect.
Best effort keeps the mesh and counts the item and product as partial. Strict
preparation rejects it. The record's `sub_id` is the source solid ID. Distinct
solids on the same product get separate records in first-use order. Reusing
one solid through several maps increments its `occurrences`. Several warped
faces on that solid contribute a single maximum per occurrence. A host
retains opening defects such as `invalid_direction` with the cutter's ID.
Only the host's own faces contribute to its deviation. An occurrence fully
removed by opening subtraction contributes no face diagnostic or occurrence
count to a surviving copy's record.

The measurement uses the original binary64 coordinates before welding, product
placement or mapping, so scaling an instance does not change the reported
fabrication dimension. For a four-corner face without holes, measure the
perpendicular distance of each corner to the plane through the other three
and take the largest. A rectangular pane with one corner lifted 10 mm thus
reports `0.01` m. For other polygons and faces with holes, choose the
lexicographically first outer vertex, the vertex farthest from it, then the
outer vertex making the largest triangle with those two. Break ties by
lexicographic order. Measure every outer and inner vertex against that plane.
This takes linear work in the number of corners. It estimates the departure
from an authored plane, not the minimum thickness of a slab enclosing the points.

Compare each lift to the finest declared precision on the product's paths
to the item, including parent contexts. If one mapped context omits precision,
use the finest value declared by the others. Render precision certification
can still report `precision_loss` for that combination. Only when no precision
is available does the face check use `1e-5` project units.
The diagnostic requires a strict excess, allowing `1e-10` relative rounding
at equality. For a reference triangle with edge vectors `u,v`, let `A` be
the length of their cross product, `L²` their larger squared length and
`e` 32 times binary64 machine epsilon. Skip a plane if `A ≤ e L²`.
Ignore distances up to `e` times the larger of the tested point's maximum
absolute coordinate and the largest absolute component of the reference
points and edges multiplied by `max(1, L²/A)`.

For a quad, a reference triangle must also have a shortest altitude above
the same precision to prove a defect. A plane through its longest edge and
the fourth corner fits all four points within that altitude. This rules out
false positives from three almost collinear corners. The smallest such altitude
bounds the quad's measured lift, including in the reported maximum. When the cap applies, allow four times binary64 machine
epsilon times the largest reference vertex projection scale along the
altitude for the comparison only.

Subtracting rounded coordinates can put an exact lift at file precision just
over the threshold, for example `100.00001 − 100`. For the comparison only,
allow for this rounding along the plane's unit normal `n`. Define `S(p)`
as the sum of `|nᵢ pᵢ|` over the three coordinates of point `p`. The allowance
is four times binary64 machine epsilon times the larger of the tested
point's `S` and the largest reference vertex `S` multiplied by `max(1, L²/A)`.
Cache the greatest adjusted lift separately so a distant face cannot hide a
smaller, better resolved excess on another face. Report the **unadjusted**
maximum converted with the project length unit. Absent units mean metres.

With diagnostics on or off, a measurably warped quad with two safe interior
diagonals uses the shorter source-space diagonal, even below file precision.
For the longer length `D`, squared lengths within `e × D × max(D,M)` are
tied, where `M` is the largest absolute corner coordinate. Choose a corner
in X, Y, Z order. On each axis keep all remaining corners within
`e × max(D, M_axis)` of their minimum, where `M_axis` is the largest absolute
coordinate on that axis across the quad. Break any remaining tie by exact
lexicographic order. Use the diagonal through that corner. This keeps a
rounded coordinate tie independent of ring start and winding.

A concave or nearly degenerate projection keeps the existing ear and
sliver checks. Planar faces, hole
bridging and larger polygons keep their triangulation. This rule does not
pair faces or guarantee thickness for unrelated polygons. Failed cuts keep
their existing diagnostics. The check applies to these representation items,
excluding Boolean operands, surface models and advanced surface definitions.

## Indexed faces with a point contact

On an indexed face with holes, an outer boundary may trace an additional
cutout and return to the same vertex. When ordinary bridging fails, the
exporter can recover a single such contact among at most 512 corners.
Both visits must have exactly the same 3D coordinates. The two cycles
must be simple, run in opposite directions and enclose a cutout that
touches the perimeter only at that point. The other holes must stay
inside the material and apart from the cutout.

The checks run on the projected source and again after rounding to local
binary32 coordinates. The triangles must preserve winding and the net
projected area. True crossings, ambiguous contacts and overlaps still
follow the existing failure path. Successful triangulation leaves the
IFC records unchanged.

## Reason/detail attribution reference

This is the complete supported pair catalog in `geom/diagnostics.zig`.
`unspecified` is available for every reason for callers and genuinely ambiguous
sites; production sites use more precise details whenever they can establish
them. Origin describes the observed cause, not an EXPRESS validation verdict or
a guarantee that another engine would accept the model. Failure-only loop inspection distinguishes self-intersections/non-planarity
(model) from simple planar triangulation failures (engine). Loop classification
reads original source points before f32 welding; welding-induced failures remain
engine-origin. A shared per-face budget of 131,072 operations covers every ring,
plane scan, containment test and ring-pair intersection (at most 2,048 vertices
per ring and 256 holes). Scanning stops on the first established model cause;
exhaustion reports `classification_limit`. Fallback triangulation does not restart
classification for each bound. Hole crossings/outside vertices, enclosing holes,
and overlapping/nested holes are model causes with the offending bound ID.
Profile-hole failures use the same configuration check. A projected crossing
requires established coplanarity; ambiguous planes remain unknown. Exact
consecutive duplicates report `duplicate_points` rather than a crossing. Planarity respects
valid declared 3D context precisions, with transform stretch and a conservative
f64 roundoff allowance. Missing declarations use a `1e-5` source-unit diagnostic
tolerance. With several contexts, deviations above every declared tolerance are
model defects; intermediate deviations stay `precision_loss`/unknown. Context
inspection is capped at 64 declarations. No successful path runs these checks.
Precision/CSG failures retain `unknown` when the observed evidence is ambiguous.
`absent_representation` retains record origin `unknown` for compatibility but is
excluded from `counts.origins`: an aggregate whose parts export is not a fault.
An opening's disjoint-bounds evidence is reported only when the existing path
actually falls back, so diagnostics do not change retry or strict decisions.

A tessellated opening with an omitted `Closed` flag may cut the host if its
faces prove a closed solid. An open sheet still fails. On an otherwise
complete `IfcPolygonalFaceSet` host, a zero-thickness fold can obstruct
the ordinary solid check. The opening operation can normalize opposing
coplanar layers in a connected shell with paired directed edges, provided
the rebuilt boundary passes winding checks and preserves signed volume to
a relative tolerance of `1e-10`. This can remove a visible double-sided
flap from a cut host. The normalization is confined to the host and does
not edit the IFC source. The original uncut geometry remains in use when
an opening misses the host.

An item refused as incomplete reports the cause already recorded for one of its
parts, such as `triangulation_failed` on a face of a Boolean operand. Otherwise
its extrusion profiles are classified, and an authored defect names the profile
curve at fault. A sound source reports `precision_loss`.

A file without a length unit is read in metres. An assigned unit that cannot be
resolved, such as a conversion that refers to itself, stops render preparation
of faceted items with `invalid_attribute`, because their metres are unknown.
OBJ and STEP need no scale to write a shape. They still export it in model
units, which their unit label then calls metres, so check the size of such files.

Render preparation checks a mapped extrusion with voids before it chooses how to
read it, so the choice cannot decide validity. The profile type must be `.AREA.`
(`invalid_attribute`, profile ID) and the depth positive (`invalid_dimension`).
The points and arcs of each boundary, also inside a composite curve, must be
two-dimensional (`invalid_point`). Indexed segments must be a list of
`IfcLineIndex` and `IfcArcIndex` values, each starting at the index where the one
before it ended (`invalid_index`). Both name the curve that holds the error. Each boundary must close, and its composite segments must meet,
within the declared precision or 1e-7 model units, whichever is smaller
(`invalid_composite_closure`, boundary ID). A derived profile must meet these
rules in every profile that it comes from. Direct extrusions and OBJ/STEP keep
closing a gap with a straight line. They report a gap of 1e-7 or more in a
voided profile, as `invalid_index` where segments skip an edge.

Storing an extrusion as f32 moves each vertex on its own. Unless both caps
remain an exact translation along an axis, the stored solid is proved before it
is used: both caps face outwards, one plane separates them, and no two sides
cross, within one ring or between rings. A solid that fails is built again near
the origin and otherwise refused as `precision_loss`. When the sweep leans more
than 45 degrees from the cap normal, rendering proves it again where the matrix
places it, and refuses a failure as `render_precision`.

| Reason | Detail | Origin | Meaning | What to check in the authoring tool (model origin) |
| --- | --- | --- | --- | --- |
| `absent_representation` | `unspecified` | unknown (excluded from origin counts) | No direct representation; ordinary for aggregates with exported parts. | — |
| `unsupported_item` | `unspecified` | engine | No more precise cause was observable at this site. | — |
| `unsupported_item` | `unsupported_type` | engine | The engine does not implement the supplied entity/operator type. | — |
| `unsupported_item` | `unsupported_curve` | engine | The curve/segment form is outside the implemented mapping path. | — |
| `unsupported_item` | `unsupported_curve_parameter` | engine | A reparameterized composite segment has no implemented parameter mapping. | — |
| `unsupported_item` | `depth_limit` | engine | The bounded swept-disk curve traversal reached its depth limit. | — |
| `invalid_geometry` | `invalid_attribute` | model | The product needs a record that cannot be read; `sub_id` names it. The product is left out whole. See [Damaged values](#damaged-values). | Repair the value in the named record, or export the file again. |
| `invalid_geometry` | `disconnected_directrix` | model | Consecutive swept-disk rail segments do not join, or an internal transition is discontinuous. | Repair the gap or transition; no bridging edge is invented. |
| `invalid_geometry` | `invalid_composite_closure` | model | The final composite transition declares closure but the bounded rail endpoints differ. Best effort retains the explicit rail as partial. Also a profile or half-space boundary that does not return to its first point. | Correct the final transition to DISCONTINUOUS for an open bar. Close the named boundary. |
| `invalid_geometry` | `bend_radius` | model | A circular directrix bend radius is at or below the disk radius. | Increase the bend radius or correct the section radius. |
| `invalid_geometry` | `invalid_index` | model | A swept-disk indexed rail refers outside its point list or has malformed indices. Also a boundary of a voided profile whose segments do not continue one another. | Repair the named segment indices. |
| `invalid_geometry` | `invalid_point` | model | A swept-disk rail point is non-finite, not 3D, or cannot define the requested circle. Also a boundary of a mapped voided profile whose points or arcs are not 2D. | Repair the point/arc definition. |
| `invalid_geometry` | `cycle` | model | A swept-disk directrix recursively references itself. | Remove the cyclic reference. |
| `invalid_geometry` | `invalid_direction` | model | A rail/placement direction is unusable, reverses at a join, or contradicts declared tangent continuity, or the faces of a closed shell point inward. | Repair the direction or transition, or reverse the faces of the shell. |
| `invalid_geometry` | `non_reference_member` | model | A composite segment member is not an entity reference. | Repair the segment list. |
| `unsupported_item` | `unsupported_profile` | engine | The profile form is outside the implemented mapping path. | — |
| `invalid_geometry` | `unspecified` | unknown | Reserved for callers. The core reports `source_walk` when no stage recorded a cause. | — |
| `invalid_geometry` | `invalid_attribute` | model | A required attribute has an invalid value, shape or declared semantics. | Check the named entity’s required attributes, units and declared geometry semantics. |
| `invalid_geometry` | `invalid_dimension` | model | A supplied length, radius, angle or other dimension is unusable. | Check positive dimensions, radius/angle ranges and unit assignments. |
| `invalid_geometry` | `invalid_placement` | model | A supplied placement or transform cannot form a valid finite frame. | Check the element/type placement, axes and finite transform values. |
| `invalid_geometry` | `triangulation_failed` | engine | The bounded triangulator could not complete; the inspected configuration was planar, with simple rings and valid, disjoint contained holes. | — |
| `invalid_geometry` | `render_precision` | engine | Render-frame rounding could not preserve placement, distinct points, edges or declared absolute precision. The product is not displayed; IFC and text exports retain it. | Viewer limitation; no model repair is implied. |
| `invalid_geometry` | `precision_loss` | unknown | Geometry could not pass a coordinate, topology or final precision proof; source degeneracy and engine representation loss may be indistinguishable. | — |
| `missing_reference` | `unspecified` | model | No more precise cause was observable at this site. | Inspect the referenced element and dependency chain; the engine could not localize the model defect further. |
| `missing_reference` | `missing_reference` | model | A required referenced entity is absent or unresolved. | Audit/re-export the referenced entity and its owning element; repair broken links. |
| `invalid_representation` | `unspecified` | unknown | No more precise cause was observable at this site. | — |
| `invalid_representation` | `invalid_attribute` | model | A required attribute has an invalid value, shape or declared semantics. | Check the named entity’s required attributes, units and declared geometry semantics. |
| `invalid_representation` | `non_reference_member` | model | An aggregate or reference attribute contains a non-reference value. | Rebuild the owning topology/representation and re-export valid entity references. |
| `invalid_representation` | `empty_representation` | model | A present representation has no usable item aggregate. | Regenerate the element/type Body representation with its intended items. |
| `invalid_representation` | `unexpected_type` | model | A referenced entity has the wrong type for this topology/representation edge. | Rebuild the relationship/topology so it references the required IFC entity type. |
| `mapping_cycle` | `unspecified` | model | No more precise cause was observable at this site. | Inspect the referenced element and dependency chain; the engine could not localize the model defect further. |
| `mapping_cycle` | `cycle` | model | A placement, mapped-representation or Boolean dependency repeats on its active path. | Break cyclic placement/type/mapping/Boolean dependencies and re-export. |
| `mapping_depth` | `unspecified` | engine | No more precise cause was observable at this site. | — |
| `mapping_depth` | `depth_limit` | engine | A structural mapping/Boolean nesting guard was reached. | — |
| `unsupported_placement` | `unspecified` | engine | No more precise cause was observable at this site. | — |
| `unsupported_placement` | `unsupported_type` | engine | The engine does not implement the supplied entity/operator type. | — |
| `invalid_placement` | `unspecified` | model | No more precise cause was observable at this site. | Inspect the referenced element and dependency chain; the engine could not localize the model defect further. |
| `invalid_placement` | `invalid_placement` | model | A supplied placement or transform cannot form a valid finite frame. | Check the element/type placement, axes and finite transform values. |
| `invalid_placement` | `missing_reference` | model | A required referenced entity is absent or unresolved. | Audit/re-export the referenced entity and its owning element; repair broken links. |
| `invalid_placement` | `non_reference_member` | model | An aggregate or reference attribute contains a non-reference value. | Rebuild the owning topology/representation and re-export valid entity references. |
| `placement_cycle` | `unspecified` | model | No more precise cause was observable at this site. | Inspect the referenced element and dependency chain; the engine could not localize the model defect further. |
| `placement_cycle` | `cycle` | model | A placement, mapped-representation or Boolean dependency repeats on its active path. | Break cyclic placement/type/mapping/Boolean dependencies and re-export. |
| `extrusion_direction_fallback` | `unspecified` | unknown | No more precise cause was observable at this site. | — |
| `extrusion_direction_fallback` | `invalid_direction` | model | Extrusion direction is missing, non-finite or unusable; fallback was used. | Supply a finite, nonzero extrusion direction consistent with the profile. |
| `representation_fallback` | `unspecified` | unknown | No more precise cause was observable at this site. | — |
| `representation_fallback` | `alternate_representation` | unknown | A non-preferred representation was used; attribution alone cannot establish fault. | — |
| `bare_solid_fallback` | `unspecified` | unknown | No more precise cause was observable at this site. | — |
| `bare_solid_fallback` | `standalone_solid` | unknown | A standalone solid was exported without a selected product. | — |
| `profile_void_fallback` | `unspecified` | unknown | No more precise cause was observable at this site. | — |
| `profile_void_fallback` | `invalid_attribute` | model | A required attribute has an invalid value, shape or declared semantics. | Check the named entity’s required attributes, units and declared geometry semantics. |
| `profile_void_fallback` | `unsupported_profile` | engine | The profile form is outside the implemented mapping path. | — |
| `profile_void_fallback` | `triangulation_failed` | engine | The bounded triangulator could not complete; the inspected configuration was planar, with simple rings and valid, disjoint contained holes. | — |
| `profile_void_fallback` | `invalid_point` | model | Point coordinates are malformed, incomplete or unusable. | Repair point coordinates and remove non-finite or incomplete coordinate values. |
| `profile_void_fallback` | `too_few_points` | model | A loop/ring has too few usable points to form its geometry. | Repair the face/profile loop so it contains at least three distinct valid points. |
| `profile_void_fallback` | `unsupported_curve` | engine | The curve/segment form is outside the implemented mapping path. | — |
| `profile_void_fallback` | `invalid_index` | model | A coordinate/index mapping is malformed or outside the available points. | Rebuild the tessellated face indices and point-list mapping. |
| `profile_void_fallback` | `invalid_dimension` | model | A supplied length, radius, angle or other dimension is unusable. | Check positive dimensions, radius/angle ranges and unit assignments. |
| `profile_void_fallback` | `non_reference_member` | model | An aggregate or reference attribute contains a non-reference value. | Rebuild the owning topology/representation and re-export valid entity references. |
| `profile_void_fallback` | `missing_reference` | model | A required referenced entity is absent or unresolved. | Audit/re-export the referenced entity and its owning element; repair broken links. |
| `profile_void_fallback` | `coincident_vertices` | unknown | Coincident vertices left insufficient support: a profile, topology or void was omitted; harmlessness is not established. | — |
| `face_void_fallback` | `unspecified` | unknown | No more precise cause was observable at this site. | — |
| `face_void_fallback` | `unsupported_void` | engine | The face-void operation is not implemented by this path. | — |
| `face_void_fallback` | `empty_bound` | model | A supplied face, bound, loop or face aggregate is empty or malformed. | Recreate the empty face, bound or loop and re-export the element. |
| `opening_fallback` | `unspecified` | unknown | No more precise cause was observable at this site. | — |
| `opening_fallback` | `unsupported_opening` | engine | The opening geometry/operation cannot be represented by the selected engine path. | — |
| `opening_fallback` | `resource_limit` | engine | An engine work, size or scratch/output budget was reached. | — |
| `opening_fallback` | `boolean_operation_failed` | unknown | CSG failed after supported parsing; input topology and engine failure are not distinguishable here. | — |
| `opening_fallback` | `invalid_placement` | model | A supplied placement or transform cannot form a valid finite frame. | Check the element/type placement, axes and finite transform values. |
| `opening_fallback` | `missing_reference` | model | A required referenced entity is absent or unresolved. | Audit/re-export the referenced entity and its owning element; repair broken links. |
| `opening_fallback` | `invalid_attribute` | model | A required attribute has an invalid value, shape or declared semantics, or the opening needs a record that cannot be read. `sub_id` names it, and the host stays uncut. | Check the named entity’s required attributes, units and declared geometry semantics. |
| `opening_fallback` | `alternate_representation` | unknown | A non-preferred representation was used; attribution alone cannot establish fault. | — |
| `opening_fallback` | `non_reference_member` | model | An aggregate or reference attribute contains a non-reference value. | Rebuild the owning topology/representation and re-export valid entity references. |
| `opening_fallback` | `empty_representation` | model | A present representation has no usable item aggregate. | Regenerate the element/type Body representation with its intended items. |
| `opening_fallback` | `opening_no_intersection` | model | The opening removes nothing from any Body item of its host. | Check the host relationship, placement and depth. Verify whether the host already has a void before moving the opening. |
| `unsupported_boolean` | `unspecified` | engine | No more precise cause was observable at this site. | — |
| `unsupported_boolean` | `unsupported_type` | engine | The engine does not implement the supplied entity/operator type. | — |
| `unsupported_boolean` | `unsupported_operator` | engine | The Boolean operator is valid IFC but not implemented by this engine path. | — |
| `unsupported_boolean` | `unsupported_operand` | engine | A Boolean operand form is outside the supported engine path. | — |
| `invalid_boolean` | `unspecified` | unknown | No more precise cause was observable at this site. | — |
| `invalid_boolean` | `invalid_attribute` | model | A required attribute has an invalid value, shape or declared semantics. | Check the named entity’s required attributes, units and declared geometry semantics. |
| `invalid_boolean` | `missing_reference` | model | A required referenced entity is absent or unresolved. | Audit/re-export the referenced entity and its owning element; repair broken links. |
| `invalid_boolean` | `non_reference_member` | model | An aggregate or reference attribute contains a non-reference value. | Rebuild the owning topology/representation and re-export valid entity references. |
| `invalid_boolean` | `invalid_placement` | model | A supplied placement or transform cannot form a valid finite frame. | Check the element/type placement, axes and finite transform values. |
| `boolean_cycle` | `unspecified` | model | No more precise cause was observable at this site. | Inspect the referenced element and dependency chain; the engine could not localize the model defect further. |
| `boolean_cycle` | `cycle` | model | A placement, mapped-representation or Boolean dependency repeats on its active path. | Break cyclic placement/type/mapping/Boolean dependencies and re-export. |
| `boolean_depth` | `unspecified` | engine | No more precise cause was observable at this site. | — |
| `boolean_depth` | `depth_limit` | engine | A structural mapping guard or the node limit of a Boolean tree was reached. | — |
| `boolean_failed` | `unspecified` | unknown | No more precise cause was observable at this site. | — |
| `boolean_failed` | `boolean_operation_failed` | unknown | CSG failed after supported parsing; input topology and engine failure are not distinguishable here. | — |
| `boolean_failed` | `resource_limit` | engine | An engine work, size or scratch/output budget was reached. | — |
| `dropped_topology` | `unspecified` | unknown | No more precise cause was observable at this site. | — |
| `dropped_topology` | `too_few_points` | model | A loop/ring has too few usable points to form its geometry. | Repair the face/profile loop so it contains at least three distinct valid points. |
| `dropped_topology` | `triangulation_failed` | engine | The bounded triangulator could not complete; the inspected configuration was planar, with simple rings and valid, disjoint contained holes. | — |
| `dropped_topology` | `missing_reference` | model | A required referenced entity is absent or unresolved. | Audit/re-export the referenced entity and its owning element; repair broken links. |
| `dropped_topology` | `invalid_point` | model | Point coordinates are malformed, incomplete or unusable. | Repair point coordinates and remove non-finite or incomplete coordinate values. |
| `dropped_topology` | `non_reference_member` | model | An aggregate or reference attribute contains a non-reference value. | Rebuild the owning topology/representation and re-export valid entity references. |
| `dropped_topology` | `unexpected_type` | model | A referenced entity has the wrong type for this topology/representation edge. | Rebuild the relationship/topology so it references the required IFC entity type. |
| `dropped_topology` | `empty_bound` | model | A supplied face, bound, loop or face aggregate is empty or malformed. | Recreate the empty face, bound or loop and re-export the element. |
| `dropped_topology` | `invalid_index` | model | A coordinate/index mapping is malformed or outside the available points. | Rebuild the tessellated face indices and point-list mapping. |
| `dropped_topology` | `unsupported_type` | engine | The engine does not implement the supplied entity/operator type. | — |
| `dropped_topology` | `zero_area_triangle` | tolerance | Precision checks removed triangles with zero stored area. | — |
| `dropped_topology` | `coincident_vertices` | unknown | Coincident vertices left insufficient support: a profile, topology or void was omitted; harmlessness is not established. | — |
| `dropped_profile` | `unspecified` | unknown | No more precise cause was observable at this site. | — |
| `dropped_profile` | `invalid_point` | model | Point coordinates are malformed, incomplete or unusable. | Repair point coordinates and remove non-finite or incomplete coordinate values. |
| `dropped_profile` | `too_few_points` | model | A loop/ring has too few usable points to form its geometry. | Repair the face/profile loop so it contains at least three distinct valid points. |
| `dropped_profile` | `unsupported_curve` | engine | The curve/segment form is outside the implemented mapping path. | — |
| `dropped_profile` | `invalid_index` | model | A coordinate/index mapping is malformed or outside the available points. | Rebuild the tessellated face indices and point-list mapping. |
| `dropped_profile` | `invalid_dimension` | model | A supplied length, radius, angle or other dimension is unusable. | Check positive dimensions, radius/angle ranges and unit assignments. |
| `dropped_profile` | `non_reference_member` | model | An aggregate or reference attribute contains a non-reference value. | Rebuild the owning topology/representation and re-export valid entity references. |
| `dropped_profile` | `missing_reference` | model | A required referenced entity is absent or unresolved. | Audit/re-export the referenced entity and its owning element; repair broken links. |
| `dropped_profile` | `coincident_vertices` | unknown | Coincident vertices left insufficient support: a profile, topology or void was omitted; harmlessness is not established. | — |
| `dropped_profile` | `invalid_attribute` | model | A required attribute has an invalid value, shape or declared semantics. | Check the named entity’s required attributes, units and declared geometry semantics. |
| `out_of_memory` | `unspecified` | engine | No more precise cause was observable at this site. | — |
| `out_of_memory` | `out_of_memory` | engine | The caller allocator could not provide memory. | — |
| `resource_limit` | `unspecified` | engine | No more precise cause was observable at this site. | — |
| `resource_limit` | `resource_limit` | engine | An engine work, size or scratch/output budget was reached. When adaptive Boolean coarsening recovers with a coarser mesh, `chord_error_metres` records the allowed curve chord deviation in metres. | — |
| `resource_limit` | `product_scratch_limit` | engine | The product exceeded its temporary geometry memory limit. | — |
| `resource_limit` | `product_mesh_limit` | engine | The product exceeded its mesh memory limit. | — |
| `resource_limit` | `sweep_intersection_limit` | engine | The swept disk exceeded 2,828 sampled segments for intersection checks. | — |
| `cancelled` | `unspecified` | engine | No more precise cause was observable at this site. | — |
| `cancelled` | `cancelled` | engine | The caller requested cancellation. | — |

| `invalid_geometry` | `missing_reference` | model | A required referenced entity is absent or unresolved. | Audit/re-export the referenced entity and its owning element; repair broken links. |
| `invalid_geometry` | `too_few_points` | model | A loop/ring has too few usable points to form its geometry. | Repair the face/profile loop so it contains at least three distinct valid points. |
| `invalid_geometry` | `alignment` | engine | Prepared group/source alignment failed an engine invariant. | — |
| `invalid_geometry` | `source_witness` | engine | Prepared geometry failed the engine source-witness proof. | — |
| `invalid_geometry` | `missing_precision` | engine | The engine cannot certify this route without declared precision. | — |
| `invalid_geometry` | `all_degenerate_triangles` | engine | No triangles survived the final stored-coordinate topology proof. | — |
| `invalid_geometry` | `self_intersecting_loop` | model | Non-adjacent loop edges cross. | Repair crossing edges in the named face/profile loop; rebuild its boundary and re-export. |
| `invalid_geometry` | `non_planar_loop` | model | Loop vertices exceed the documented plane tolerance. | Flatten/rebuild the named loop in its intended plane; check point coordinates and units. |
| `invalid_geometry` | `non_planar_face` | model | An emitted polygon exceeds its representation precision. `sub_id` names the solid and `max_deviation_metres` gives the largest deviation. | Check the corners and units. Flatten the faces or model intentional folds as separate planar faces. |
| `invalid_geometry` | `source_walk` | unknown | The source walk produced no usable geometry without a more specific observable cause. | — |
| `invalid_geometry` | `hole_outside_boundary` | model | A hole crosses, lies outside, or encloses the outer boundary beyond declared precision. | Rebuild the named inner bound fully inside its outer boundary. |
| `invalid_geometry` | `overlapping_holes` | model | Inner bounds cross, penetrate or share an interior beyond declared precision. | Separate or combine the named overlapping inner bounds. |
| `invalid_geometry` | `duplicate_points` | model | Exact consecutive duplicates are the only observed loop defect. | Remove repeated consecutive points from the named loop. |
| `invalid_geometry` | `degenerate_ring` | model | The ring has no nonzero area. | Rebuild with three distinct non-collinear points. |
| `face_void_fallback` | `triangulation_failed` | engine | The bounded triangulator could not complete; the inspected configuration was planar, with simple rings and valid, disjoint contained holes. | — |
| `face_void_fallback` | `multiple_outer_bounds` | model | Several surviving bounds explicitly mark themselves as outer. | Keep one IfcFaceOuterBound per face and mark inner rings as IfcFaceBound. |
| `face_void_fallback` | `resource_limit` | engine | An engine work, size or scratch/output budget was reached. | — |
| `invalid_boolean` | `unexpected_type` | model | A referenced entity has the wrong type for this topology/representation edge. | Rebuild the relationship/topology so it references the required IFC entity type. |
| `dropped_topology` | `self_intersecting_loop` | model | Non-adjacent loop edges cross. | Repair crossing edges in the named face/profile loop; rebuild its boundary and re-export. |
| `dropped_topology` | `non_planar_loop` | model | Loop vertices exceed the documented plane tolerance. | Flatten/rebuild the named loop in its intended plane; check point coordinates and units. |
| `dropped_topology` | `welded_collapse` | engine | f32 welding collapsed an otherwise triangulated face. | — |
| `dropped_topology` | `degenerate_ring` | model | The supplied ring has no nonzero area. | Rebuild the boundary with three distinct non-collinear points and valid winding. |
| `dropped_topology` | `precision_loss` | unknown | The available context precisions or source arithmetic cannot establish planarity reliably. | — |
| `dropped_topology` | `classification_limit` | engine | Failure-path configuration inspection exhausted its shared operation, vertex or ring budget. | — |

| `profile_void_fallback` | `hole_outside_boundary` | model | A hole crosses, lies outside, or encloses the outer boundary beyond declared precision. | Rebuild the named inner bound fully inside its outer boundary. |
| `profile_void_fallback` | `overlapping_holes` | model | Inner bounds cross, penetrate or share an interior beyond declared precision. | Separate or combine the named overlapping inner bounds. |
| `profile_void_fallback` | `duplicate_points` | model | Exact consecutive duplicates are the only observed loop defect. | Remove repeated consecutive points from the named loop. |
| `profile_void_fallback` | `self_intersecting_loop` | model | Non-adjacent edges cross in an established plane. | Repair crossing edges in the named loop. |
| `profile_void_fallback` | `non_planar_loop` | model | The loop/configuration exceeds every declared plane tolerance. | Flatten or rebuild the named boundary. |
| `profile_void_fallback` | `degenerate_ring` | model | The ring has no nonzero area. | Rebuild with three distinct non-collinear points. |
| `profile_void_fallback` | `classification_limit` | engine | Failure classification exhausted its shared work or size budget. | — |
| `profile_void_fallback` | `precision_loss` | unknown | Declared precision does not establish the failed configuration reliably. | — |
| `face_void_fallback` | `hole_outside_boundary` | model | A hole crosses, lies outside, or encloses the outer boundary beyond declared precision. | Rebuild the named inner bound fully inside its outer boundary. |
| `face_void_fallback` | `overlapping_holes` | model | Inner bounds cross, penetrate or share an interior beyond declared precision. | Separate or combine the named overlapping inner bounds. |
| `face_void_fallback` | `duplicate_points` | model | Exact consecutive duplicates are the only observed loop defect. | Remove repeated consecutive points from the named loop. |
| `face_void_fallback` | `self_intersecting_loop` | model | Non-adjacent edges cross in an established plane. | Repair crossing edges in the named loop. |
| `face_void_fallback` | `non_planar_loop` | model | The loop/configuration exceeds every declared plane tolerance. | Flatten or rebuild the named boundary. |
| `face_void_fallback` | `degenerate_ring` | model | The ring has no nonzero area. | Rebuild with three distinct non-collinear points. |
| `face_void_fallback` | `classification_limit` | engine | Failure classification exhausted its shared work or size budget. | — |
| `face_void_fallback` | `precision_loss` | unknown | Declared precision does not establish the failed configuration reliably. | — |
| `dropped_topology` | `hole_outside_boundary` | model | A hole crosses, lies outside, or encloses the outer boundary beyond declared precision. | Rebuild the named inner bound fully inside its outer boundary. |
| `dropped_topology` | `overlapping_holes` | model | Inner bounds cross, penetrate or share an interior beyond declared precision. | Separate or combine the named overlapping inner bounds. |
| `dropped_topology` | `duplicate_points` | model | Exact consecutive duplicates are the only observed loop defect. | Remove repeated consecutive points from the named loop. |

Hole configuration scans use the larger of declared precision and the numeric
projection floor. Subprecision crossings, gaps, endpoint contacts and shared
edges remain `precision_loss`/unknown unless stronger evidence exists. Identical
or nearly identical holes can still be `overlapping_holes`/model when a sampled
point lies farther than precision inside both rings. These failure-only scans,
including all vertex and interior-witness checks, share one classification budget;
exhaustion returns `classification_limit` without changing geometry.

Sparse cache issue values retain four `(reason, detail, sub_id)` causes. Terminal
causes rank first, then model, unknown, engine and tolerance; stable catalog order
breaks ties so replay/merge selects the same kept set regardless of arrival order.
Repeated kept keys preserve their first subentity IDs. Every reason bit survives;
a reason with no retained detail appears as `unspecified`, or as `source_walk`
for `invalid_geometry`, without inventing an origin count for a lost cause. Product/origin aggregation is exact for retained
causes independently of public record capacity. `counts.occurrences.detail_overflow`
counts item/edge reporting events whose sparse cause set lost any detail (not the
number of lost keys). Cached replay repeats that signal for each affected item.
`truncated` is true for sparse overflow as well as public record-capacity loss;
`observed_count` counts the retained/synthetic keys, not unknowable lost details.
Successful geometry allocates no diagnostic payload; internal report-off
accounting skips detailed aggregation. Uncatalogued pairs safely become
`unspecified` in every build mode.

## Performance observations

### Historical v1 observations

Windows x64, Zig 0.16.0 ReleaseFast, render flags `0x188`: 21 alternating
preparation runs after two warmup rounds, excluding parsing, hashing and cleanup.
All exposed geometry payload hashes matched across modes.

| Input | Reporting off | Counters only | 128 detail records |
| --- | ---: | ---: | ---: |
| BIMfundamentals model 190 | 1.234 ms | 1.317 ms | 1.340 ms |
| BIMfundamentals model 109 | 36.255 ms | 37.219 ms | 37.225 ms |
| BIMfundamentals model 93 | 95.929 ms | 97.995 ms | 98.046 ms |
| 5,000 repeated mapped columns | 4.606 ms | 6.816 ms | 6.796 ms |

Reporting costs about 2–7% on these real models and 48% on the small repeated
fixture, where per-occurrence coverage and placement checks dominate. Scratch
high-water, retained cache bytes and render payload bytes were identical across
modes. The 128-record cap retained 128 of 146 observed reasons on model 93.
Models 109 and 93 reported 94 and 140 partially supported leaves respectively,
with `dropped_topology` reasons and unchanged geometry output.

Separate production-path controls against the boolean-fix baseline `029418d`
preserved every parse, OBJ/material and native geometry hash. Native preparation
plus Python snapshot copying measured about 1% faster to 2.3% slower on the three
real models. A 25-pair confirmation on mapped columns measured 4.395 versus
4.508 ms, a 0.113 ms (2.6%) increase with overlapping ranges. These observations
do not establish zero overhead or predict other models and platforms.

The repeated fixture retained one 336-byte master with 4,999 hits and one miss;
all 5,000 requests still clone that payload before final render sharing. That is
1,680,000 copied mesh bytes for one final shared geometry. The existing clone
path is unchanged; optimizing its ownership is a separate, measurable change.

### Shell face inner bounds

Shell `IfcFace` bounds are triangulated together as a polygon with holes. A
surviving `IfcFaceOuterBound` selects the outer ring; without one, the
largest area ring selects it. Bound Orientation is applied before projection
in the face plane. Degenerate rings are skipped and report `dropped_topology`.
Triangles that collapse to repeated vertex indices after position welding are
also skipped and report `dropped_topology`, including when the entire face is
lost. Successful hole cuts do not report `face_void_fallback`.

If hole cutting rejects the topology, the shell collector triangulates each
bound separately, applying each bound's Orientation (including reversing false
orientations), and reports `face_void_fallback` (and `dropped_topology` from
the rejected cut). This preserves visible geometry for malformed input. Staging
prevents triangles from a rejected hole cut from entering the mesh. Existing
strict mode rejection and cached mapped occurrence attribution still apply.

### V2 comparison (2026-11-08)

Final geometry controls compare freshly built main `4478919` (including #314
and the later Grasshopper changes) with the rebased v2 fixes. Zig 0.17.1,
Windows x64, ReleaseFast. Historical timing observations below compare
`3e6f8e0` with `a023208`, using flags `0x188`. The paired driver alternates
executable order, parses once per child, warms every report mode twice, then
times preparation only (excluding parsing, hashing and disposal). Raw JSONL/JSON
belongs in ignored output directories or CI artifacts. See the
[driver and commands](benchmarks/geometry-diagnostics/README.md#version-2-comparison).

The x64 hot-structure regression tests cap sparse issue/cache/product storage:

| Structure | main `3e6f8e0` | Reviewed v2 head | Fixed v2 |
| --- | ---: | ---: | ---: |
| `Issues` | 4 B | 1,072 B | 72 B |
| `Product` | 360 B | 6,968 B | 776 B |
| late-validation `Summary` | — | 216 B | 32 B |
| `ItemMesh` | 424 B | 1,512 B | 512 B |
| mesh cache `Entry` | 128 B | 1,192 B | 192 B |
| `Record` (reported geometry only) | 24 B | 48 B | 48 B |

Detailed product records allocate lazily only for affected geometry, then free
at commit, using the preparation context allocator. Diagnostic allocation failure
remains a fatal out-of-memory error and releases geometry. Off-mode preparation keeps outcome/reason-presence accounting needed
by source selection but never builds detail records. Sparse issue overflow keeps
every reason bit and prioritizes terminal/model evidence in four slots; any lost
detail sets `counts.occurrences.detail_overflow` and `truncated`.

Model `model_1_arc.ifc` (3,060,718 instances), capacity 5,000: **775 records**,
with no truncation (main stores 3,551 v1 occurrence records). Outcomes equal main: 33,410 complete, 505 partial, 132 empty,
12 unsupported and 4 failed; 33,915 products export.

| Reason | Affected products | Occurrences |
| --- | ---: | ---: |
| `absent_representation` | 132 | 132 |
| `invalid_geometry` | 5 | 8 |
| `face_void_fallback` | 26 | 26 |
| `opening_fallback` | 6 | 6 |
| `unsupported_boolean` | 12 | 12 |
| `boolean_failed` | 4 | 4 |
| `dropped_topology` | 495 | 3,363 |

Origins count distinct fault-affected products: **model 80, engine 88,
tolerance 438, unknown 11** (origins may overlap). All 26 `face_void_fallback`
records now carry `hole_outside_boundary`/model, naming four offending bounds
(`#1399024`, `#1526648`, `#1900878`, `#2271130`). This moves exactly 26 products
from engine attribution to model attribution compared with `a023208` (54 model,
114 engine). Their maximum outside distances are approximately 0.165–0.732,
exceeding the declared 0.01 precision; the precision-aware contact checks preserve
these counts. They also retain the matching `dropped_topology` detail. No inspected
failing loop exceeds the model's declared `0.01` planarity tolerance. Ordinary
absent representations contribute no fault origins. Two unspecified invalid
geometry records retain unknown provenance because the failed source walk
provides no more specific proof. Sparse `detail_overflow` is zero on this model.

Main and v2 have identical occurrence counters and product outcomes. Reports
are byte-identical at 1/4 OBJ workers; capacity 0/1/5,000 changes storage only.
Strict CLI status is 3 and geometry output is empty in both revisions.
Using the same output basename `model.obj`, OBJ and MTL are byte-identical to
main `4478919`:

- OBJ SHA-256: `5404649c57b85d29ce0944137e71f61e43459c94afa1ee000add2027ca63b3d4`
- MTL SHA-256: `c4bee911061beee6d93cf4a71fec2a8a1f8e72527e51a049f603b74827e78e9b`

Historical full copied native snapshots from `a023208` (flags `0x1a8`,
including openings) matched main `3e6f8e0` with off/best-effort reporting: Revit SHA-256
`b9c8cd738759be4f357629067ad2d5ca463f587b35ef8845f75d4fb5834e4579`,
mapped fixture `1469059f2ab917c4832ce47c93ec9306227f317603c84f33d44ace337d5ecefa`.

Validation: full core/native fast and safe suites each pass 1,292 tests
(3 skipped); WASI wasm32/Wasmtime 50.0.1 passes 219 (1 skipped). WASM passes
412 (8 skipped), typecheck/build/package/packed consumer checks; Python passes
245 (1 skipped); .NET passes 101,054 managed checks.
Earlier Grasshopper/Windows host compilation and 18 Rhino managed checks are
historical observations. Viewer passes 221 tests (1 skipped), lint/build/structural gate and five
Chrome browser tests (one optional performance test skipped); converter passes
two tests, lint and build. Public native/Python symbol checks, Zig formatting
and `git diff --check origin/main` pass. Linux/macOS and an actual Rhino host
session were not run locally.

15 alternating executable pairs, two warmup rounds per mode. The mapped
fixture uses 21 timed rounds per child (315 samples/mode/revision); Revit
uses one (15 samples/mode/revision). Times are milliseconds, median [min–max].

| Fixture / mode | main `3e6f8e0` | Historical head `a023208` | Observed median change |
| --- | ---: | ---: | ---: |
| 5,000 mapped columns / off | 30.837 [24.185–41.473] | 30.618 [24.155–47.528] | -0.71% |
| 5,000 mapped columns / summary | 30.667 [23.965–52.397] | 30.470 [24.684–53.796] | -0.65% |
| 5,000 mapped columns / detail128 | 30.599 [23.627–43.389] | 30.498 [24.601–50.096] | -0.33% |
| Revit arc / off | 1553.466 [1498.952–1702.906] | 1550.389 [1410.652–1842.482] | -0.20% |
| Revit arc / summary | 1520.770 [1467.697–1688.952] | 1524.682 [1495.752–1771.234] | +0.26% |
| Revit arc / detail128 | 1508.361 [1435.105–1836.009] | 1550.298 [1472.885–1779.663] | +2.78% |

5,000 mapped columns: median paired off change -0.58%; v2 slower in 7/15 pairs. Revit arc: median paired off change -0.22%; v2 slower in 6/15 pairs.

These historical medians are near the run-to-run noise floor and do not establish
performance parity or a speedup. An independent review measured mapped off mode
at **+2.4%** (median of medians), slower in **10/16 pairs**; another review found
parity inconclusive. A small disabled-path cost remains possible, consistent with
the larger structures above. These Windows measurements do not predict every
workload or platform. Count aggregation now passes `Counts` by pointer to avoid
an unnecessary large value copy; no speedup is claimed for that small change.
Payload fingerprints match across both revisions and all measured report modes.
