# `slopifc` (Python)

Python ctypes binding for [slopifc](../../README.md): IFC parsing and geometry
over the Zig-exported C ABI. Parsing has no required Python dependencies;
geometry uses optional NumPy.

> **Status: alpha.** Parsing, entity queries, and geometry preparation packaged
> with a native library for each supported platform.

## Contract

Entities are views into the owning `File` and must not outlive it. Parser queries
serialize with `File.close()`: an in-flight query finishes before its native
file storage is released. Type queries
include IFC2X3, IFC4, or IFC4X3 ADD2 subtypes by default. Structured attributes
return native Python values, including immutable `TypedValue` wrappers and
`BinaryValue(data: bytes, bit_length: int)`. Binary data is copied and remains
valid after the file closes. The parser C ABI is private to the wheel and may change
between releases. Geometry has a separate versioned native descriptor contract. See
[`docs/python.md`](../../docs/python.md).

## Development

```bash
# from repository root
zig build python -Doptimize=fast
pip install -e "./packages/python[dev]"
python -c "import slopifc; print(slopifc.__version__)"
pytest packages/python/tests
scripts/check-python-abi-symbols
```

Without pip, point `PYTHONPATH` at the src tree:

```bash
zig build python
PYTHONPATH=./packages/python/src python3 -c "import slopifc; print(slopifc.__version__)"
```

`zig build python` is Zig-only: it writes the native library into `zig-out/`
and copies the platform-specific file next to
`src/slopifc/__init__.py`. A wheel build invokes Zig through the Hatch build
hook and includes one `.so`, `.dylib`, or `.dll`.

## Layout

| Path | Contents |
| --- | --- |
| `src/slopifc/__init__.py` | public ctypes API |
| `src/slopifc/edit.py`, `edit_values.py` | native editing (`open_for_edit`, `create`, `EditableFile`) |
| `src/slopifc/_edit_abi.py` | private ctypes mirror of `include/slopifc_native.h` |
| `src/slopifc/_slopifc_core.*` | native library (gitignored; from `zig build python`) |
| `tests/` | smoke tests |
| `pyproject.toml` | installable package metadata (hatchling) |

## Editing

```python
with slopifc.open_for_edit("input.ifc") as model:
    model.set_attribute(9, "Name", "Exterior")
    model.set_property(9, "Pset_WallCommon", "IsExternal", True)
    model.save("edited.ifc")  # atomic install; the model then counts as saved

```

For a binary sink, `with model.write_to(stream, chunk_size=65536): pass`
delivers one chunk at a time and flushes before marking the revision saved.
Choose an integer from 1 through 1,048,576 bytes, or 0 for the 64 KiB
default. Use `mark_saved=False` to defer acknowledgement until your own
delivery succeeds. A failed sink may already contain a prefix. Use
`model.save(path)` for atomic replacement of an existing file.

Use [named edits, membership moves and referrers](../../docs/general-edits.md)
to update schedules and inspect incoming references with `model.referrers(id)`.

Compare immutable revisions within a session or use `slopifc.compare`
with views from two models.

```python
with slopifc.open_for_edit("source.ifc") as model:
    model.retain_point("before")
    model.set_attribute(110, "Name", "New name")
    with model.compare(from_point="before", categories=["attributes"]) as report:
        print(report.fast_path, report.hashed_base_rows)
        for page in report.pages("products"):
            print(page["rows"])
```

`EditableFile` runs the native edit ABI v3 that the wheel ships with its header
(`slopifc/include/slopifc_native.h`). See [editing](../../docs/python.md#editing).

### Named creation

Pass EXPRESS attribute names as keywords to `create_typed` or
`create_typed_at`. The current schema supplies the attribute order,
omitted optional values and derived slots. Positional tuples are also
supported. Use one form per call.

```python
with slopifc.create("IFC4") as model:
    with model.transaction() as tx:
        steel = tx.create_typed("IfcMaterial", Name="Steel")
        unit = tx.create_typed("IfcSIUnit", UnitType=slopifc.Enumeration("LENGTHUNIT"),
                               Name=slopifc.Enumeration("METRE"))
```

For bulk builders, `IfcProfileKind`, `IfcSweepKind` and `IfcProductKind`
provide integer constants such as `slopifc.IfcProductKind.SLAB` for byte columns.

### Project units

Bootstrap assigns length, area, volume and plane angle by default. Add any
subset of the following units in the same undo step.

```python
with slopifc.create("IFC4") as model:
    model.bootstrap("Pagoda", length_prefix="MILLI", units={"mass": "kg", "mass_density": "kg/m3"})
    model.save("pagoda.ifc")
```

The other accepted pairs are `time="s"`, `power="W"`, `pressure="kPa"`,
`temperature="C"`, `force="kN"`, `speed="m/s"`, `thermal_transmittance="W/m2K"`
and `flow="m3/h"`. Symbols are case sensitive. Derived units use metres
even in millimetre projects. Their factors are only assigned as project
units when requested.

### BIM commands

For wall, slab, space, roof and gable roof creation, pass `body_style_name`
with `body_rgba` to name the surface style. The editor reuses matching
names and colours across commands in the same session.

Run one native BIM v1 command per undoable revision. The result contains the
command's snake_case output fields and a `mutation` with revision and change
details. A query returns its decoded output without changing the model.

```python
with slopifc.create("IFC4") as model:
    seed = model.bootstrap("House", spatial=dict(site="Site", building="House", storey="Ground"))
    wall = model.execute_bim_command("create_straight_wall", {
        "storey_id": seed.created_ids.bootstrap.storey,
        "start": [0, 0], "end": [5, 0], "base_z": 0,
        "thickness": 0.2, "height": 3, "name": "South wall",
    })
    window = model.execute_bim_command("place_hosted_window", {
        "wall_id": wall.output["wall_id"], "offset_along_wall": 1,
        "sill_height": 0.9, "width": 1.2, "height": 1.2,
        "frame_width": 0.05, "frame_depth": 0.08, "name": "Window",
    }, expected_revision=wall.mutation.revision)
    info = model.execute_bim_query("recognize_wall", wall.output["wall_id"])
    assert info["opening_ids"] == [window.output["opening_id"]]
```

The same interface accepts `create_slab`, `create_roof`, `create_space`,
`create_grid`, `place_hosted_door`, `join_walls` and the other native commands.
Use metres for lengths. Omit `random_bytes` for OS entropy.

When moving a corridor wall, use `joints="keep"` to extend or shorten joined
partitions along their axes. Use `"part"` to disconnect all neighbours. Omit
`joints` to retain the existing rejoin distance limit.

```python
from slopifc import bim

move = bim.UpdateWall(wall_id=corridor, start=(0, 0.525), end=(9, 0.525), joints="keep")
out = model.execute_bim_command("update_wall", move).output
```

`out["changed"]` lists neighbours whose geometry changed. `out["parted_from"]`
lists disconnected neighbours. With `"keep"`, `out["left_behind"]` identifies
walls that could not follow, for example because a door would no longer fit.
All three lists contain wall IDs. One undo restores the whole edit.

For a rigid group move, use world axes and project length units.

```python
move = bim.MoveElements(ids=[wall_a, wall_b], by=(1, 0, 0))
out = model.execute_bim_command("move_elements", move).output
```

`out["ids"]` echoes the selected roots in order. Owned elements follow.
Internal joints and both end cuts survive. Every nonzero move removes
all boundary joints, even if the walls still touch. Each entry in
`out["parted"]` gives the deleted `relation_id`, `moved_id` and `outside_id`.

The bulk builders can participate in the same `with model.transaction() as tx`
as typed creation. For example, pass `tx.add_swept_solids(columns).row_ids` to
`tx.add_products` and publish once on context exit. Staged calls return provisional
`CreatedIds` directly. Set `expected_revision` on the transaction.

For batch product creation, supply `type_names` (such as `["IfcMember", "IfcDoor"]`)
to select schema classes by name. With both columns, a `None` entry in
`type_names` uses the corresponding `kinds` value. Other names override it.
Optional columns are
`tags`, `object_types`, `predefined_types`, `long_names`, `overall_heights`,
`overall_widths` and `extra_representations`. Each has one value per row.
Use `None` for an omitted value, for example `overall_heights=[None, 2.1]`.
Each extra representation entry is a list of shape representation IDs.
Use a parent element ID in `containers` to aggregate parts. For
`IfcOpeningElement`, supply the host element there instead. Each opening
creates its own `IfcRelVoidsElement` relationship. To reuse an
existing representation map in `add_mapped_items`, pass `representation_map`
in place of `items`.

## Geometry

Install `slopifc[numpy]` to enable geometry preparation:

```python
import slopifc

with slopifc.open("model.ifc") as model:
    geometry = model.prepare_geometry()

if len(geometry.instances):
    mesh = geometry.instance_mesh(0)
    print(mesh.vertices.shape, mesh.triangles.shape)
```

The owned arrays include shared meshes, instances, materials, IFC IDs, and
transforms in metres. They remain valid after the model closes. Instance matrices
are relative to the model's centre; `instance_mesh()` returns world coordinates,
and `geometry.world_from_model` restores them for raw matrices. See the
[geometry API](../../docs/python.md#geometry) and the
[runnable OBJ/MTL and PNG example](../../examples/python/README.md#geometry-example).
Parsing has no required Python dependencies; geometry requires NumPy.

### Drawn bodies

```python
facts = geometry.bodies()
for i in range(len(facts)):
    print(i, facts.area[i], facts.volume[i] if facts.closed[i] else "open")
```

Each row measures one instance in `geometry.instances` order, with the opening
cuts present in the drawing. Area is in m². Volume is in m³ and is NaN for
open or invalid bodies. See [drawn bodies](../../docs/drawn-bodies.md) for the
closure test and how multiple shapes of one product are handled.

### Workers and implicit instancing

```python
geometry = model.prepare_geometry(workers=4, implicit_instancing=True)
source_items = geometry.instances.representation_item_ids
```

Native threads tessellate products by default, and the result does not depend on
their number. `workers=None` chooses it from the model size and the logical CPUs,
at most eight; small models use no threads. Pass 1 for no threads or up to 32.
More workers use more memory. `workers` works together with selections, reports,
strict mode and `iter_geometry()`.

### Products left out

```python
if geometry.products.left_out:
    print(f"{geometry.products.left_out} of {geometry.products.with_body} products are missing")
if geometry.products.opening_fallbacks:
    print(f"{geometry.products.opening_fallbacks} products may have uncut openings")
```

`Geometry.products` counts the selected products with a body to build, those
present in the result and those missing from it, with diagnostics off too. Request
a report with `GeometryOptions(diagnostics="best_effort", diagnostic_capacity=64)`
to see why. Each batch counts its own products and `batches.products` the total.

`implicit_instancing=True` applies to full snapshots.
Implicit instancing first caches ordinary extrusions with identical loop
coordinates (up to 64 points), direction and depth. The snapshot owns up to
4,096 entries. Concurrent misses can compute the same extrusion twice.
After validation, matching uploaded vertices (including requested normals)
and local triangle indices share buffers across all shapes.
Geometry rows identify the first matching item,
and `instances.representation_item_ids` preserves the original ID for every
occurrence. Instances are regrouped by mesh, material and flags. With
`copy=False`, mesh buffers retain their native owner while regrouping may
allocate new NumPy metadata arrays.

Strict render preparation can accept bounded final placement quantization above the declared precision `P` (up to the 0.1 mm positional allowance when `P` is smaller); see the [render precision contract](../../docs/geometry-diagnostics.md#render-precision-contract) for route-specific source guarantees and thin-feature/shading trade-offs.

Python snapshots and batch iterators now use `CurveQuality.adaptive()` by
default. The sampler limits chord error to 0.5 mm and angular steps to
0.35 radians. Small curves can use fewer segments and broad curves may
need more. Mesh vertices, indices and triangle counts can change.

```python
geometry = model.prepare_geometry(workers=8)
legacy = model.prepare_geometry(slopifc.GeometryOptions(curve_quality=None))
```

For custom tolerances, pass `GeometryOptions(curve_quality=CurveQuality(0.001))`.
The constructor takes a chord error in metres and defaults to a 0.1 radian
angle limit and 4096 segments. Physical sampling requires unambiguous length
units. If the segment cap prevents sampling, best effort omits the product
and reports `resource_limit`. Strict mode raises. The tolerance applies to
curve samples before cleanup and float32 conversion. See the
[shared quality contract](../../docs/native-geometry.md#optional-curve-sampling-in-the-zig-core).

`model.iter_geometry(batches=slopifc.GeometryBatchOptions(...))` prepares owned
snapshots in batches with explicit native byte budgets. Use the iterator as a
context manager and consume each batch before requesting the next. See
[batch ownership, cancellation and memory accounting](../../docs/geometry-batches.md#native-and-python-adapters).

`model.query_semantics([42], include_type=True)` returns owned property, quantity,
material and unit data with explicit provenance. IDs and integer values remain
decimal strings. Empty IDs select none; no effective-value merge or unit
conversion is applied. See the [shared semantic contract](../../docs/semantic-queries.md).
