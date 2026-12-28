# Opt-in georeferencing

Georeferencing is metadata, requested explicitly. It does not change rendering,
geometry preparation, OBJ/STEP/DXF export, or the existing model origin. No
georeferencing scan or allocation runs on those paths.

```python
with slopifc.open("model.ifc") as model:
    georeferencing = model.get_georeferencing()
    for operation in georeferencing["operations"]:
        if operation["status"] == "supported":
            matrix = operation["map_from_model_metres"]
```

```ts
// Request before prepare(), while the model is open.
const georeferencing = await model.getGeoreferencing()
const prepared = await model.prepare()
```

```csharp
using var model = IfcModel.Open("model.ifc");
JsonElement georeferencing = model.GetGeoreferencing();
```

Zig callers use `slopifc.georeferencing.read(allocator, &file)` and release the
owned `Report` with `deinit()`. Its `data` has the same shape as the JSON returned
by `fileJson` (free the sentinel slice with its allocator). Native C callers use
`slopifc_native_georeferencing`, `slopifc_native_georeferencing_json`, and
`slopifc_native_georeferencing_close`; the text getter borrows from the report.
All reports own their data independently of the file and survive file closure.
Allocation failure is an API error; malformed georeferencing produces a report.

## Choosing an operation

`operations` preserves each declared `IfcMapConversion`,
`IfcMapConversionScaled`, `IfcRigidOperation`, or IFC2X3 `ePSet_MapConversion`. Each has an ID, source and
target IDs, project ownership, projected CRS fields, raw STEP arguments, parsed
numeric parameters, units, and one of these statuses:

| Status | Meaning |
| --- | --- |
| `supported` | The two matrices are available. |
| `invalid` | A required reference, numeric value, placement, or unit cannot be used. |
| `unsupported` | The declared schema or coordinate operation is outside this API's supported subset. |
| `ambiguous` | Multiple operations share a source, or multiple projects own the context. |

Every other status has a `reason` and null matrices. `reason` strings may grow as
coverage expands. Missing conversion data never yields an identity transform.
An empty `operations` array means no supported kind of coordinate-operation
record was declared; it does not establish that the model is georeferenced.
`schema_supported` is false for missing and unknown schemas.

There is no automatically selected global operation. Match the representation's
`ContextOfItems` to `contexts[].id`, then use its `root_context_id` to find the
operation's `source_context_id`. Subcontexts inherit a direct root context;
malformed or cyclic parent references have a null root. Operations declared on
subcontexts are invalid. Multiple contexts can have different CRSs. A project
is associated through its `RepresentationContexts`, not by choosing the first
project in the file.

All IDs are decimal strings, preserving the full unsigned 64-bit range in every
binding. `raw_arguments` preserves omitted or unsupported values. Null parsed
parameters mean absent, nonnumeric, nonfinite, or outside the supported typed
coordinate subset; consult status and raw data.
For unsupported CRS-to-CRS chains, `source_context_id` retains the declared
SourceCRS ID even though it does not identify an engineering context.

## IFC2X3 property sets

The reader pairs `ePSet_MapConversion` and `ePSet_ProjectedCRS` attached by
`IfcRelDefinesByProperties` to the **same** project or site. A site requires
a single project in the file. The source is that project's unique root
`Model` context. Site placement, latitude and longitude do not supply another
transform. Competing project and site conversions for one context are
ambiguous. A missing CRS or missing CRS Name is invalid. A CRS alone creates
no operation. Other schemas ignore these sets.

The operation type is `ePSet_MapConversion`. Its `id` and `raw_arguments`
belong to the conversion set and `target_crs_id` identifies the CRS set.
Name, Description, GeodeticDatum, VerticalDatum, MapProjection and MapZone
come from text properties. MapUnit is a label, so `crs.map_unit_id` is null.
Use `target_metres_per_unit` for the output unit. Supported labels include
METRE, MILLIMETRE and FOOT (international foot). An absent MapUnit inherits
the project length unit. Unknown labels yield an unsupported operation.

Eastings, Northings and OrthogonalHeight must be `IfcLengthMeasure` single
values. Each explicit Unit overrides the project length unit for that
property. The returned parameters and matrices express all three offsets in
the target unit. For example, with a millimetre project and METRE target,
an Eastings value of 500000 without Unit and 500 with an explicit metre Unit
both give 500. The optional `IfcReal` axis components and Scale are unitless.
A scale of 0.001 maps one millimetre to 0.001 metres in this example.

## Matrix and unit composition

Both matrices are 16 doubles in **column-major** order, acting on column vectors.
Their output is in the target CRS's **MapUnit**, not necessarily metres.
Translations, georeferencing calculations, and returned matrices use f64.

Let `C` be the declared map conversion, `W` the source context's
WorldCoordinateSystem in project units, and `U` the project metres per unit:

```text
map_from_model_units  = C × inverse(W)
map_from_model_metres = C × inverse(W) × diag(1/U, 1/U, 1/U, 1)

C = translate(Eastings, Northings, OrthogonalHeight)
    × rotateZ(normalized XAxisAbscissa/XAxisOrdinate)
    × diag(Scale × FactorX, Scale × FactorY, Scale × FactorZ, 1)
```

For ordinary `IfcMapConversion`, all three factors are 1. Omitted Scale is 1;
omitted axis components default to (1, 0). Explicit zero-length axes, zero
scales/factors, and nonfinite results are invalid. Finite nonzero negative scales
or factors retain their declared reflection. Strict WCS decoding accepts valid
2D or 3D axis placements matching the context dimension.

`Scale` already converts source numeric units into target numeric units. **Do
not multiply by the project/target unit ratio again.** For example, a millimetre
project with a metre target normally declares Scale 0.001. Omitted MapUnit
inherits the project's length unit. `project_metres_per_unit` and
`target_metres_per_unit` make both units explicit; to obtain map coordinates in
metres, multiply the resulting XYZ by `target_metres_per_unit`.

For prepared geometry that was moved near the origin, use the renderer's
existing matrices to restore absolute engineering coordinates first:

```text
map point = map_from_model_metres × world_from_model × instance_matrix × vertex
```

Do not apply `world_from_model` again to points that are already absolute. The
context WCS is removed by the returned map matrix; do not apply it separately.
`contexts[].true_north` gives the root context's two direction ratios even
without a coordinate operation, including in IFC2X3. Missing or malformed
directions return `null`. True north is informational and is never another
rotation after map conversion.
Render vertices may already have f32 precision limits; f64 metadata cannot
restore precision lost during geometry preparation. Axis conversion performed
by a downstream viewer must also be undone before applying this IFC-coordinate
composition.

## Supported subset and costs

The API supports direct map conversion from a geometric representation context
to `IfcProjectedCRS` in IFC4 and IFC4X3 ADD2, including IFC4X3's anisotropic
`IfcMapConversionScaled`. It resolves SI length units and conversion-based
length units, with bounded cycle checks. Missing/ambiguous units, nonzero unit
offsets, wrong length dimensions, and invalid WCS references do not receive
fallback units or matrices.

`IfcRigidOperation` is supported in IFC4X3 ADD2 for direct root engineering
contexts and projected Cartesian targets. Both SELECT coordinates must be typed
`IfcLengthMeasure` scalars. The operation translates without rotation or scale;
the returned matrix is `translate(FirstCoordinate, SecondCoordinate, Height)`
times inverse WCS, followed by the existing project-unit adjustment for the
metre-input matrix. Omitted `Height` means no Z translation in this bounded API.
Omitted `MapUnit` inherits the project unit. Only equal project and target length
scales are supported; unequal units return `rigid_unequal_length_units` rather
than assuming a conversion. Its parsed values appear in `first_coordinate`,
`second_coordinate`, and `height`; map-conversion parameter fields remain null.
Omitted height remains null in metadata even though the matrix uses zero.

Angular rigid coordinates, CRS-to-CRS operation chains and geographic projection
between CRSs are unsupported. This API
does not validate the entire IFC file or claim an EPSG identifier matches its
descriptive fields. Geometry support for grid/linear placements is separate.

The native API inspects already parsed metadata. WASM makes a temporary semantic
projection of the open record store, omitting dense topology, and streams copied
JSON through the existing output bridge. The operation can allocate and grow
WASM memory, so it is rejected after `prepare()` seals the model, before any
allocation. Repeated calls recompute owned reports; nothing is cached on the
normal rendering path.

The formulas and WCS composition follow
[IfcMapConversion](https://standards.buildingsmart.org/IFC/RELEASE/IFC4_3/HTML/lexical/IfcMapConversion.htm),
[IfcMapConversionScaled](https://standards.buildingsmart.org/IFC/RELEASE/IFC4_3/HTML/lexical/IfcMapConversionScaled.htm),
[IfcGeometricRepresentationContext](https://standards.buildingsmart.org/IFC/RELEASE/IFC4_3/HTML/lexical/IfcGeometricRepresentationContext.htm),
and the independent [IfcOpenShell WCS example](https://docs.ifcopenshell.org/autoapi/ifcopenshell/api/georeference/edit_wcs/index.html).
The recorded IfcOpenShell comparison from the 2026-10-04 audit is kept in git
history: `docs/audits/2026-10-04-georeferencing.json` at e958067 (historical reference).

The rigid subset follows buildingSMART's [translation-only definition](https://raw.githubusercontent.com/buildingSMART/IFC4.3.x-development/master/docs/schemas/resource/IfcRepresentationResource/Entities/IfcRigidOperation.md)
and [projected CRS unit contract](https://raw.githubusercontent.com/buildingSMART/IFC4.3.x-development/master/docs/schemas/resource/IfcRepresentationResource/Entities/IfcProjectedCRS.md).
