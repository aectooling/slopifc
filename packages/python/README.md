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
    model.save("edited.ifc")  # atomic install, then acknowledgement

```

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

`EditableFile` runs the native edit ABI v1 that the wheel ships with its header
(`slopifc/include/slopifc_native.h`). See [editing](../../docs/python.md#editing).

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
transforms in metres. They remain valid after the model closes. See the
[geometry API](../../docs/python.md#geometry) and the
[runnable OBJ/MTL and PNG example](../../examples/python/README.md#geometry-example).
Parsing has no required Python dependencies; geometry requires NumPy.

### Parallel snapshots and implicit instancing

```python
geometry = model.prepare_geometry(workers=4, implicit_instancing=True)
source_items = geometry.instances.representation_item_ids
```

Both controls are optional and independent. The defaults are one worker and
no implicit instancing. They apply to full snapshots with diagnostics off
and support both legacy and adaptive curve sampling. Selections, reports and batch
iteration use the original preparation API.

With 2–32 workers, native threads tessellate products concurrently. Final precision
checks run concurrently for snapshots with at least 64 instances. Assembly,
source witnesses, exclusions and loss reporting retain their original order. Each worker has its own
scratch and mesh allocation limits, so peak memory can rise with worker
count. Very small selections of eligible products may run serially.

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

For physical curve sampling, pass
`slopifc.GeometryOptions(curve_quality=slopifc.CurveQuality(0.001))` to full or
batch preparation. The chord error is in metres; optional `max_angle_radians`
and `max_segments` default to 0.1 and 4096. A cap never weakens the requested
sampling: by default the capped product is omitted (`resource_limit` in a
best-effort report), and `diagnostics="strict"` raises. This controls curve samples, not final-mesh distance after
cleanup and float32 conversion. Omit quality to keep legacy sampling. See the
[shared quality contract](../../docs/native-geometry.md#optional-curve-sampling-in-the-zig-core).

For lighter interactive previews of curve-heavy models, use the adaptive preset.

```python
options = slopifc.GeometryOptions(curve_quality=slopifc.CurveQuality.adaptive())
geometry = model.prepare_geometry(options, workers=8)
```

The sampler takes fewer steps on small radii and more on broad curves when
needed to meet the chord tolerance. You can also combine custom
`CurveQuality` values with workers and implicit instancing.
The preset uses a 0.5 mm chord error and a 0.35 radian angle limit. Opening cuts
remain enabled. Check coverage and accuracy on your models before using
preview meshes for quantities or export.

`model.iter_geometry(batches=slopifc.GeometryBatchOptions(...))` prepares owned
snapshots in batches with explicit native byte budgets. Use the iterator as a
context manager and consume each batch before requesting the next. See
[batch ownership, cancellation and memory accounting](../../docs/geometry-batches.md#native-and-python-adapters).

`model.query_semantics([42], include_type=True)` returns owned property, quantity,
material and unit data with explicit provenance. IDs and integer values remain
decimal strings. Empty IDs select none; no effective-value merge or unit
conversion is applied. See the [shared semantic contract](../../docs/semantic-queries.md).
