# Native geometry ABI v2

[`include/slopifc_geometry.h`](../include/slopifc_geometry.h) declares geometry
exports shared by `slopifc_native` and the Python wheel's `_slopifc_core` library.
The same header is included in wheels under `slopifc/include/`. These functions use ordinary C
pointers and fixed-width integers and have no Python or NumPy dependency.

`slopifc_geometry_abi_version()` returns `2`. Check it before preparing geometry,
and check `abi_version` and `descriptor_size` on the returned descriptor. An
incompatible layout will require a new geometry ABI version. Native clients
open files with the [public parser ABI](native-abi.md), and .NET callers use the
[`SlopIfc` package](../packages/dotnet/README.md).

With normals enabled, add `SLOPIFC_CREASE_NORMALS` (Python `crease_normals`,
.NET `CreaseNormals`, TypeScript `creaseNormals`) to split vertices where
adjacent faces meet at more than 30 degrees. Smooth fans use corner-angle
weighting. GLB exports use this shading automatically. Interactive preparation
keeps the original shared indices by default for topology operations. A box
uses 24 vertices instead of 8 with this option, adding 384 bytes to the
interleaved vertex payload. The triangle positions and winding are unchanged.

For pull-based preparation with byte budgets, use the
[owned batch API](geometry-batches.md#native-and-python-adapters). It takes the
same options, and its handles have a separate close function.

1. Obtain a file handle using `slopifc_native_open_path` or
   `slopifc_native_open_bytes` in `slopifc_native`. Python compatibility callers
   can continue using `_slopifc_core` and `slopifc_open_bytes`.
2. Fill a `SlopIfcGeometryOptions` (version 1, size 64) and call
   `slopifc_native_geometry_prepare(file, &options, token, &geometry, &report)`.
   The token may be null, and so may the report with diagnostics off.
3. Read `slopifc_geometry_descriptor(geometry)` and its borrowed spans.
4. Release the geometry with `slopifc_geometry_close(geometry)` exactly once.

Preparation borrows the input file only for the duration of the call. The
geometry result owns all output arrays and names, independently of the file.
Closing the file after preparation does not invalidate geometry. Geometry
handles may coexist and have no global singleton. Do not close a handle during
an active call or use a non-null handle after it has been released. Closing null
is a no-op; obtaining the descriptor of null returns null.

The output handles are cleared before preparation, and the geometry stays null on
failure. Statuses are the `SlopIfcStatus` values in both libraries: success `0`,
invalid input/options `1`, unsupported schema `3`, allocation failure `5`,
cancelled `7`, geometry or size limit failure `8`, and strict incomplete `9`.
`slopifc_last_error()` supplies a thread-local UTF-8 message. Consume it
before another operation on that thread overwrites it.

Unsupported boolean operators/operands, malformed booleans, cycles, and trees of
more than 65,536 nodes skip the affected item with diagnostics off or in best
effort, as do product-local work limits and failed final precision checks for
their product; preparation succeeds without that geometry. Strict preparation
rejects them. Remaining preparation failures, including whole-result size
limits, return `SLOPIFC_GEOMETRY_ERROR` (`8`) with the reason in the error
message.
A difference that removes the whole solid succeeds with empty geometry.
Geometry exporters count that product as successfully evaluated to empty,
separately from unresolved Body geometry; no operand is restored as fallback.

`DIFFERENCE`, `UNION` and `INTERSECTION` accept every closed solid that the
engine can tessellate, including `IfcFacetedBrep`, and nest to any depth within
the node limit. `IfcBooleanClippingResult` only permits `DIFFERENCE`.
Self-intersecting and degenerate profiles, shells with gaps and solids that
overlap themselves are rejected. Operations are evaluated on closed solids, and
the result is one closed boundary without internal faces. Faces merge when they
are closer than the declared precision. Mesh coordinates remain float32. A part
of a result, or a gap in it, that is too thin for them is reported as
`invalid_geometry` / `precision_loss`; strict preparation rejects the item, and
best effort leaves out the part or closes the gap. An item is
limited to 64 MiB of scratch memory and a fixed amount of work. Exceeding a
limit fails without publishing an approximate or uncut replacement.

Boxed half-spaces (`IfcBoxedHalfSpace`) can clip a solid when the enclosure
contains the solid's bounding box. Partial enclosures are unsupported.

Polygonal half-spaces (`IfcPolygonalBoundedHalfSpace`) cut on a plane, with a
convex or concave boundary of lines and circle or ellipse arcs. A curved base
surface is an unsupported operand. A boundary that crosses itself fails the
operation. Gaps in a boundary are closed by a straight line and reported as
`invalid_geometry` / `invalid_composite_closure`.

Geometry flags use the values in the header. At least one scope is required.
Unknown bits are rejected. Geometry uses the same preparation implementation,
per-product scratch limits and 512 MiB vertex/index capacity budget as WASM.
The engine can omit products it cannot tessellate; success does not certify
complete geometric coverage of an IFC file. See [product counts](#product-counts).

Set `selected` to one to tessellate only the Express IDs in `express_ids`,
intersected with the enabled scopes. Input IDs are borrowed during
the call. Zero IDs selects nothing; duplicates and input order do not change
output, and missing IDs are ignored. Type filters can use the existing bulk type
queries to obtain IDs.
Dependencies such as openings, placements, units and material styles remain
available even when unselected. Bounds and rebasing describe the selected
geometry. Traversal follows file order; final tables retain their existing
batch ordering. Selection applies to render preparation, not file conversion.

`mode` and `diagnostic_capacity` select a
[geometry coverage report](geometry-diagnostics.md) with bounded details and
strict or best-effort preparation. `instancing` set to one shares identical
meshes between representation items.

## Workers

Threads tessellate products and assembly keeps file order, so the result does
not depend on the number of workers. This holds for whole models, selections,
reports, strict preparation and batches.

`workers` counts the caller's thread and may be at most 32. Zero is automatic:
one worker per 32 products, up to the number of logical CPUs and at most eight.
A model with fewer than 64 products is prepared on the calling thread alone.
Set one to use no threads. More workers use more memory: each has its own scratch
and holds the products it has finished ahead of assembly. If no thread can start,
the calling thread does all the work. Running out of memory on any thread fails
the call.

## Product counts

The descriptor counts products with diagnostics off too. `products_with_body` is
the number of selected products with a body to build, `products_emitted` those
present in the result and `products_left_out` those missing from it, for example
because of an unsupported item or a work limit. Products without a body, or cut
away entirely by openings, are not counted. A product that lost only some of its
items counts as emitted; a report lists the lost items.

## Plane-angle units

Circle trim parameters and revolved-solid angles use the plane-angle unit in
`IfcProject.UnitsInContext`. Unit names such as `DEGREE` are labels, not conversion
rules: radians, SI prefixes and bounded conversion chains determine the scale.
An absent angle unit defaults to radians; only project-less fixtures may use a
standalone unit assignment. Unrelated declarations cannot override a project's
assignment, including an omitted assignment.

Malformed assignments, cyclic/deep conversion chains, inconsistent dimensions or
SI kinds, nonpositive/nonfinite factors, and nonzero conversion offsets cannot
supply an angular scale. Angle-dependent geometry records `invalid_geometry` in
reported mode, and strict mode rejects incomplete output. These checks run only
when a circle trim or revolution needs an angle; length-unit behavior and ordinary
mesh preparation are unchanged. Converted revolutions must fit one positive turn
(with the existing full-turn numerical tolerance).

These rules follow the units specified for
[IfcCircle parameters](https://standards.buildingsmart.org/IFC/RELEASE/IFC4/ADD2_TC1/HTML/schema/ifcgeometryresource/lexical/ifccircle.htm)
and [IfcRevolvedAreaSolid.Angle](https://standards.buildingsmart.org/IFC/RELEASE/IFC4/ADD2_TC1/HTML/schema/ifcgeometricmodelresource/lexical/ifcrevolvedareasolid.htm).

## Optional curve sampling in the Zig core

`geom.curve_quality.Options` requires `chord_error_metres` and optionally accepts
`max_angle_radians` (default `0.1`) and `max_segments` (default `4096`). The error
and angle must be finite and positive, the angle cannot exceed pi, and the cap
must be at least three. These options control segment selection for circle and
hollow-circle profiles, rounded rectangle corners, indexed arcs, trimmed
circles, straight swept-disk rings, and revolution sweeps. The cap applies to
each sampled arc or sweep, not to a whole model or composite profile.

Use `PreparationContext.initWithQuality(allocator, file, cache_budget, options)`
for the core walkers, or `native_geometry.buildSelectedReportedQuality` with
the existing selection/report arguments followed by the optional options.
The context resolves units once and retains one immutable quality for its
whole cache lifetime. Existing entrypoints pass `null` and retain their existing
sampling. Native, Python and .NET adapters expose these options as described below;
WASM and CLI adapters are maintained separately.

The chord error is a **physical-unit curve-sampling control**, not a certified
final-mesh Hausdorff error. Segment selection uses stable sagitta inversion and
a conservative bound on the composed mapping/placement stretch. Existing
profile cleanup, triangulation tolerances, floating-point arithmetic, and final
float32 storage still apply; choosing a smaller tolerance cannot override those
limits. Nonuniform mappings tighten the local sampling tolerance. Rigid mapped
masters share a fixed tolerance with a small conservative allowance for rotation
roundoff; mappings above that allowance sample independently.

Absent length units mean metres. Unusable assigned units, including cyclic
conversion chains or inconsistent dimensions, prevent affected curved items
from being sampled and are visible in geometry diagnostics. An ambiguous model
whose strict unit scale differs from the existing output conversion is rejected
for these curved items too; the legacy unit resolver is unchanged. Best-effort
reports expose the loss and strict preparation rejects it. Invalid options fail
with `InvalidOptions`. The cap never weakens the requested sampling: a product
that exceeds the segment cap or representable storage size is excluded with a
`resource_limit` record with diagnostics off or in best-effort mode, and strict
preparation fails with `GeometryTooLarge`.

Native callers can point `curve_quality` in `SlopIfcGeometryOptions` at a
`SlopIfcCurveQuality`, for full preparation and for batches. The 32-byte descriptor requires version 1, size 32 and zero reserved bits;
its two doubles are the chord error and angle, followed by a uint32 segment cap.
Every supplied field is explicit. A null descriptor retains legacy sampling.

The quality descriptor is borrowed only during the call; iterators resolve and copy
it once when created. Later changes to caller storage cannot change cached
sampling. In strict mode a cap failure during a pull is a terminal resource
error; best effort excludes the capped product and records `resource_limit`.
Coverage is available through the existing report API. Geometry and report ownership,
cancellation and batch memory budgets keep their existing contracts.

Python uses `GeometryOptions(curve_quality=CurveQuality(0.001))`; .NET uses
`new GeometryOptions { CurveQuality = new CurveQualityOptions {
ChordErrorMetres = 0.001 } }`. These work for both full and batch preparation.
Python and .NET default to adaptive sampling for full and batch preparation
(0.5 mm chord error, 0.35 radians). Pass `GeometryOptions(curve_quality=None)`
or `new GeometryOptions { CurveQuality = null }` for legacy sampling. A null
native descriptor also selects legacy sampling, which uses a deflection of
0.1 file units for revolved solids.

## Descriptor layout and arrays

The ABI supports 64-bit targets. `SlopIfcSpan` is 16 bytes, with a pointer
at offset 0 and a uint64 **element count** at offset 8. Empty spans have a null
pointer and zero count. The render descriptor is 512 bytes, aligned to 8 bytes.
Its first four fields are uint32 version, size, feature flags, and vertex stride.
Six uint32 count/reserved fields follow. The first span starts at byte 40;
subsequent spans follow in the order declared in the header, and the three uint64
product counts come last. `reserved0` is zero.
Feature flag `0x01` indicates per-mesh bounds. Native tests and Python tests check
layout; native and WASM output columns are compared on the same fixture.

| Spans | Element type |
| --- | --- |
| `vertex_chunks`, `index_chunks` | `SlopIfcSpan`, each pointing to float32 vertex values or uint32 indices |
| Geometry offsets, counts, chunk indices | uint32 |
| `geometry_bounds` | float32, six values per mesh, min XYZ then max XYZ |
| `geometry_representation_item_ids` | uint64 |
| Instance geometry, material, entity indices | uint32 |
| `instance_matrices` | float32, 16 column-major values per instance |
| Instance and batch flags | uint8 |
| Batch geometry, material, offsets, counts | uint32 |
| `material_rgba` | float32, four values per material |
| `material_name_data`, `material_name_offsets` | UTF-8 bytes and uint32 offsets, with a final sentinel offset |
| `entity_express_ids`, `entity_type_ids` | uint64 Express IDs and uint16 generated schema type IDs |
| `model_origin`, `world_from_model` | float64, 3 values and 16 column-major values |
| `model_bounds` | float32, min XYZ then max XYZ |

Vertex stride is 6 for XYZ plus normal XYZ, or 3 for positions only. Geometry
vertex offsets count vertices, not scalar values. Index offsets count indices.
Triangle indices address the selected chunk's vertex pool. Subtract the mesh's
vertex offset to obtain local triangle indices. Instance entity indices join to
the compact `entity_express_ids` table, not to parser record order.

Coordinates and translations use metres. The model transform restores the
origin translation without performing a geographic CRS conversion. Instance
flags are reflected `0x01`, transparent `0x02`, and non-rigid `0x04`. Repeated
geometry remains shared. A C# consumer can copy buffers into managed arrays or
retain the geometry handle while accessing read-only spans.

## Display material selection

An item's explicit surface style takes priority over its product's associated
material color. Layer, constituent and profile sets provide one representative
display material: the first member that resolves to a material. Profile-set
usage follows `ForProfileSet`; tapering usage uses that same start set. Profile
members with offsets share their inherited material reference. Missing or
wrong-type profile members are skipped, allowing a later valid member to supply
the color. The same selection runs in indexed and scan-based paths.

This representative color does not describe separate material regions within
a composite section. The source profile/material relationships remain available
through the semantic APIs. The attribute links follow
[IfcMaterialProfile](https://standards.buildingsmart.org/IFC/RELEASE/IFC4/ADD2_TC1/HTML/schema/ifcmaterialresource/lexical/ifcmaterialprofile.htm)
and [IfcMaterialProfileSetUsage](https://standards.buildingsmart.org/IFC/RELEASE/IFC4/ADD2_TC1/HTML/schema/ifcmaterialresource/lexical/ifcmaterialprofilesetusage.htm).
