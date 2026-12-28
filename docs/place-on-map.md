# Place an IFC model on a map from Python

Use an editable model with a single project, a single root Model context in
that project's RepresentationContexts, and an explicit length unit.

```python
import slopifc

with slopifc.open_for_edit("building.ifc") as model:
    review = model.place_on_map(
        crs="EPSG:25832",
        vertical_datum="DHHN2016",
        origin=(501688.0, 5961400.6, 7.5),
        turn=6.1,
        map_scale=0.9996,
    )
    print("Check these attributes:", review)
    model.save("placed.ifc")

with slopifc.open("placed.ifc") as file:
    for operation in file.get_georeferencing()["operations"]:
        print(operation["status"], operation["map_from_model_metres"])
```

- `crs` names the projected CRS. `vertical_datum` is optional. The caller
  supplies the projection information and coordinates. No EPSG lookup runs.
- `origin` gives Eastings, Northings and OrthogonalHeight in **metres** at
  the context's WorldCoordinateSystem origin. See the [matrix composition](georeferencing.md#matrix-and-unit-composition)
  for models with a nonidentity WCS.
- `turn` is counterclockwise in degrees from map east toward north to the
  model's positive X axis. Alternatively supply `x_axis=(0.994338, 0.106264)`.
  A nonzero direction is normalized. Omitting both aligns X with east.
- `map_scale` defaults to 1 and must be finite and positive. The stored Scale
  is metres per project unit times this factor. At 1, millimetres give 0.001
  and international feet give 0.3048. Conversion-based units use the declared
  factor and dimensions. Missing and ambiguous length units are rejected.
- The result is a tuple naming populated `TrueNorth`, `RefLatitude` and
  `RefLongitude` attributes to check. The call leaves these values alone.
  A map rotation alone cannot establish true north or geographic coordinates.

IFC4 and IFC4X3_ADD2 use IfcMapConversion and IfcProjectedCRS. IFC2X3 uses
project properties in ePSet_ProjectedCRS and ePSet_MapConversion, with an
explicit metre unit on each IfcLengthMeasure coordinate. IFC2X3 requires
project OwnerHistory.

Replacement removes prior operations on this context. In IFC2X3 it matches
both set names case-insensitively. A sole site conversion and its CRS are
replaced by project sets. Conversions on more than one owner (project and
site, or multiple sites) raise `ValueError` before changes are staged.
Replacement preserves other contexts, shared records
and unrelated property sets. Placement changes metadata only. It publishes
one undo step, accepts `expected_revision`, and leaves the previous placement
intact on failure. Save and reopen to read the edited georeferencing report.
