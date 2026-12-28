# Python (`import slopifc`)

`File.validate(max_diagnostics=1000, work_budget=None)` returns an owned partial
validation report as a dictionary. See [validation reports](validation-api.md)
for outcomes, limits, and lifetime rules.

A ctypes binding over a Zig shared library. Entities are views into the owning
file. Close files explicitly or use a context manager. After that, every read of
the file, or of an entity from it, raises `RuntimeError("file is closed")`. So
does an iteration that the close interrupts. `close()` returns at once: a read
that is running on another thread finishes, and the native memory is freed with
the last read or geometry iterator that uses it.
If `KeyboardInterrupt` interrupts a geometry iterator's `close()`, retain the
object and retry the close. Python finalization is best effort: an interruption
before its retry guard is established, or another interruption during its retry,
can leave a native allocation unreleased.

The installable package lives in [`packages/python/`](../packages/python/).

## Build and run

Build the binding and run the complete example:

```bash
./examples/python/run.sh
```

Or build and install the package yourself:

```bash
zig build python -Doptimize=fast
pip install -e ./packages/python
python3 -c "import slopifc; print(slopifc.__version__)"
```

Without pip, set `PYTHONPATH` to the src tree:

```bash
zig build python -Doptimize=fast
PYTHONPATH=./packages/python/src python3 -c "import slopifc; print(slopifc.__version__)"
```

`packages/python/src/slopifc/__init__.py` lives in the source tree; the native
library (`.so`, `.dylib`, or `.dll`) is copied next to it by `zig build python`.

## Quick example

```python
import slopifc
f = slopifc.open("testdata/rich.ifc")
f.schema, len(f)              # ('IFC4', 16)
walls = f.by_type("IfcWall")
for w in walls:
    info = w.get_info()
    print(info["type"], info["GlobalId"], info["Name"])
# IFCWALL 0hlbzyqa16BeGRMTUy_NEt Wall 1
# IFCWALL 3oRNWGaz9FJOiqHKQFWu2H Wall 2
# ...
```

`slopifc.open()` reads paths in Python and passes the bytes to the native
parser, so the same code works on Linux, macOS, and Windows. It accepts string,
bytes, and path-like paths, also Windows paths of more than 260 characters.
`slopifc.open_bytes()` parses an in-memory byte
string.

Opening indexes the records and does not parse every value. A malformed number,
enumeration or nesting raises `RuntimeError` with the ID of the record when it is
read, and `validate()` reports it. Damage to the file structure or to a string
still fails at `open()`. Geometry with `diagnostics="best_effort"`, and
`iter_geometry()` unless it is strict, leave out the products that
[need a damaged record](geometry-diagnostics.md#damaged-values). Other geometry
calls and `query_analytic()` raise `ValueError` with its ID. `psets()` and `table()`
leave damaged or dangling items out and issue a warning with their number.

## Type and value behavior

`File.by_type(name)` and `File.fast_by_type_ids(name)` include schema subtypes
by default. Pass `include_subtypes=False` for exact-type lookup. Both methods
match names without regard to case, keep source-file order, and return no
duplicates. A name that no supported schema has raises `ValueError`, also in
`table()`, `psets()` and `GeometryOptions(entity_types=...)`. A type that only
another supported schema has returns an empty result, so `by_type("IfcAlignment")`
works on an IFC4 file. On an [unsupported schema release](#unsupported-schema-releases), the default raises
`ValueError`.

`Entity.is_a()` returns the concrete IFC type name. `Entity.is_a(name)` checks
the concrete type and its IFC2X3, IFC4, or IFC4X3 ADD2 ancestors. Like `by_type()`,
it raises `ValueError` for a name that no supported schema has, and it is `False`
for a type that only another supported schema has.

Entities are equal, and have the same hash, when they come from the same open file
and have the same Express ID. Every call that takes an ID also takes an entity of
that file, or the decimal string that the JSON reports use. It raises `ValueError`
for an entity of another file and for a number outside the unsigned 64-bit range,
and `TypeError` for any other type.

Entity attributes map to Python values as follows:

| IFC value | Python value |
| --- | --- |
| omitted or derived | `None` |
| integer | `int` |
| real | `float` |
| decoded string | `str`. See below for text that is not UTF-8. |
| boolean or logical | `True`, `False`, or `"UNKNOWN"` for `.U.` |
| other enum | `str`, without surrounding dots |
| reference | `Entity`, or `None` for a missing target. Lists retain the original positions. Explicit `by_id` lookups still raise `KeyError` on a miss. |
| aggregate | `list` |
| typed wrapper | immutable `TypedValue(type_name, values)` |

`TypedValue.values` is always a tuple. Aggregates may contain nested
aggregates and typed wrappers. Attribute reads, `get_info()`, `table()` and
`psets()` give the same values, for parsed and edited models. STEP writes booleans
like enumeration items, so `.T.`, `.F.` and `.U.` are read as such wherever they
occur; no enumeration in a supported schema has an item with one of these names.

Some files hold raw text in another encoding, although STEP does not allow it. Such
bytes do not fail a read: Python keeps them as surrogate escapes. Get the text with
the encoding the author used:

```python
name = wall.Name.encode("utf-8", "surrogateescape").decode("cp1252")
```

Writing the escaped string back raises `ValueError`, because the file that slopifc
writes would not be valid either. Attributes that an edit does not touch keep
their bytes.

### Properties and columns

Reading attributes one by one is slow on a large model. Two calls read many
entities at once, from a parsed file or an `EditableFile`, without NumPy:

```python
with slopifc.open("model.ifc") as f:
    psets = f.psets()                    # every IfcProduct
    psets[42]["Pset_WallCommon"]["FireRating"]
    f.psets("IfcWall")
    f.psets([42, 43], include_type=False)
    columns = f.table("IfcWall", ["GlobalId", "Name", "Tag"])
    list(zip(columns["id"], columns["Name"]))
```

`psets()` returns `{id: {set name: {property name: value}}}`. The inner dicts
follow IfcOpenShell's `get_psets`: values of the type come first, the product's
own values replace them, and `"id"` is the ID of the set. Enumerated and list
values are lists. Bounded, table, reference and complex properties are dicts with
their attributes; complex ones have their members under `"properties"`. Booleans
are `bool` and an unknown logical is `"UNKNOWN"`. Differences from IfcOpenShell:
`"type"` is the upper-case name that `Entity.type` returns, references and units
are Express IDs, reference properties are included, and only products, other
objects and type objects have sets here, not materials or profiles.

A property without a value is `None`, and it still hides the type's value. Sets
without a name are merged under `""`. In IFC4X3 files the `Specification` of a
property appears as `"Description"`.

Both calls take a type name with its subtypes, Express IDs or entities of the same
file. `table()` returns `"id"` and one list per column. Columns are attribute names,
positions or `"type"`. Values are as in the table above, except that a reference
is an Express ID and `None` stands in for an attribute the entity does not have.

`query_semantics()` returns the same properties as nested JSON with units,
measure types, provenance and materials. Use it for small selections.

### Unsupported schema releases

Generated schema support covers IFC2X3 (`IFC2X3`, `IFC2X3TC1`), IFC4
(`IFC4`, `IFC4ADD2`, `IFC4ADD2TC1`), and IFC 4.3 ADD2 (`IFC4X3_ADD2`). Files that
declare another release, such as `IFC4X3`, `IFC4X3_ADD1`, `IFC4X3_RC2` or
`IFC4X2`, still open, but slopifc does not know their type hierarchy or
attributes and does not guess them from a similar release.

| Operation | Result on an unsupported schema |
| --- | --- |
| `by_id`, iteration, `entity[index]`, `entity.is_a()` | work |
| `by_type()` and `fast_by_type_ids()` with `include_subtypes=False` | work |
| `by_type(name)`, `fast_by_type_ids(name)` | raise `ValueError`, also for a type that has no subtypes |
| `entity.is_a(name)` | compares the concrete type only, so `is_a("IfcProduct")` is `False` for a wall, and so is any unknown name |
| `by_guid(guid)` | returns `None` |
| `entity.Name` and other named attributes | known only for some common types; the rest raise `AttributeError` and list positional names such as `_0` |
| `validate()` | reports the unsupported schema in the `bind` phase |
| `prepare_geometry()`, `iter_geometry()` (require NumPy), `query_analytic()`, `detect_clashes()` | raise `ValueError` |
| `query_semantics()`, `psets()`, `table()` | raise `RuntimeError` |
| `open_for_edit()`, `open_for_edit_bytes()` | raise `IfcEditError` |

```python
with slopifc.open("bridge.ifc") as model:  # FILE_SCHEMA(('IFC4X2'))
    for wall in model.by_type("IfcWall", include_subtypes=False):
        print(wall.id, wall[2])
```


## Editing

`slopifc.open_for_edit(path)`, `slopifc.open_for_edit_bytes(data)` and
`slopifc.create(schema="IFC4", ...)` return an `EditableFile`: a native edit
session over the [edit ABI v3](plans/ifc-write-edit-m5/bindings.md) in
`include/slopifc_native.h`, which the wheel ships. Each method is atomic,
publishes at most once and mirrors its `@slopifc/wasm` counterpart in
snake_case (`set_attribute`, `set_property`, `add_property_set`, `undo`,
`diff`, `get_edit_ledger`, `inspect_edits` ...).

For walls, hosted doors and windows, roofs and other building elements, see
the [Python BIM command reference](python-bim.md). It covers all 25
`execute_bim_command` inputs, optional `slopifc.bim` types and output IDs.
For example, read a placed door with `result.output["door_id"]` and its
revision with `result.mutation.revision`. The native keys remain available.

```python
import slopifc
from slopifc import TypedValue

with slopifc.open_for_edit("input.ifc") as model:
    model.set_attribute(9, "Name", "Exterior", expected_revision=model.get_revision())
    model.add_property_set({"products": [9], "name": "Pset_Audit", "properties": [
        {"name": "Status", "value": TypedValue("IFCLABEL", "Reviewed")},
    ]})
    model.save("reviewed.ifc")
```

- IDs and revisions are unsigned 64-bit ints. Mutations return a
  `MutationResult` (`content_revision`, `editing`, `change`, and
  `property_set_id`, routes, removed/updated/created IDs where they apply);
  named edits return `NamedEditResult(revision, products)`. `to_json()` gives
  the TS field names with 64-bit values as decimal strings. Inspection, ledger,
  scope, semantics and validation return the native JSON, like
  `File.query_semantics`.
- Values: `None`, `bool`, `int`, `float` and `str` map to omitted, boolean,
  integer, real64 and string. `Real32` (or NumPy `float32`), `Enumeration`,
  `Logical` (with `Logical.UNKNOWN`), `Ref`, `DERIVED`, `TypedValue` and
  `BinaryValue` cover the rest. Request dicts may use the TS field names and
  the TS `EditValue` JSON (`{"kind": "ref", "expressID": "9"}`); see
  `slopifc.edit_values`.
- Failures raise `IfcEditError` (a `RuntimeError`) with a stable `code` and
  the TS `IfcEditErrorDetails` fields in `details`. File errors name the path and
  the cause, column errors the column. Subclasses include
  `StaleRevisionError`, `ReferencedEntityError` (every holder and target
  pair) and `UnsupportedOperationError`.
- `save(path)` streams into a temporary beside the resolved destination,
  renames it atomically and marks the model saved; `no_replace=True` refuses
  an existing file atomically. It returns the installed file's byte count and
  SHA-256 as written; the file is not read again. After any error the old file
  is in place and the model stays unsaved. Saves of one process take turns for
  the destination check and the rename, also when their paths differ, and a
  waiting save sees a cancellation when its turn comes. `save_buffered()`, `mark_saved()`, `release_save()` and
  `write_to(stream)` follow the TS `saveBuffered` protocol. The stream must
  return a positive byte count for each write. Short writes are retried.
  A write returning zero or `None`, a write exception or a failed flush raises
  `ExternalOutcomeUnknownError` and leaves the saved baseline alone.
- `with model.transaction() as tx:` stages `create_typed`, `create_typed_at`,
  `reserve_ids` and `stage_attributes` and publishes once on exit. A staged
  failure aborts the transaction even if caught inside the block. A transaction
  begun by hand and then dropped is aborted by the model's next call.
- Mutation results carry the edit counters in `state`. `history_bytes` is only in
  `get_state()`, because counting it takes longer as history grows.
  `apply_commands` runs ordered property and named commands in one staged
  transaction. Builders (`add_triangle_meshes`, `add_swept_solids`,
  `add_products`, `add_mapped_items`, `add_analytic_breps`) pin C-contiguous
  NumPy columns of the stated dtype and report dtype, byte order or
  contiguity mismatches instead of copying. Polyline profiles in
  `add_swept_solids` take `ring_points` (`ringPoints`), `ring_offsets`, and
  `profile_ring_offsets` (outer outline first, then optional void holes for
  extrusions) with at most 100,000 corners without holes, or 16,384 corners
  with holes (bounded by 4,000,000 edge comparisons and 16,000,000 sweep
  steps), and coordinates within the binary32 range. In `add_products`,
  `predefined_types` populates `PredefinedType`, `ShapeType`, or (in IFC2X3)
  `OperationType` (such as on `IfcTransportElement`).
- `add_storeys(building_id, [{"name": "Upper", "elevation": 3.5}])` adds
  storeys at building-local Z elevations in project units and returns their
  IDs in `created_ids.row_ids`. In `add_products`, kind `8` creates an
  `IfcSpace` aggregated under its storey. Attach a polyline extrusion from
  `add_swept_solids`, pass `names` for `Name`, and call
  `set_attribute(space_id, "LongName", "Meeting room")` for `LongName`.
- `EditableFile` implements the `slopifc.IfcReader` protocol shared with
  `File`. Reads observe the committed revision; entities re-resolve on each
  read. Semantics and validation run on the live revision. Geometry,
  analytics and georeferencing are served from the opening bytes while the
  content equals them (revision zero, or edits undone) and otherwise raise
  `UnsupportedOperationError`, until the native M4 projections are exported.
- The native owner has its own mutex, so methods may be called from several
  threads. `close()` returns immediately and cancels operations in flight.
  `CancellationToken` cancels long reference-index, semantic and builder work.

### Share a shape between products

In IFC4 and IFC4X3, `add_products` accepts one live `IfcProductDefinitionShape`
ID per row in `shapes`. Repeat the ID to share the entire definition. Each
product still gets its own placement and GlobalId. The same column works
on a model and inside a transaction, including definitions staged earlier
in that transaction. NumPy arrays must be C-contiguous with dtype `uint64`.

For example, reuse the representation of an existing panel in the editable
model, with `panel_id` and `storey_id` taken from that model.

```python
shape = model.by_id(panel_id).Representation.id
with model.transaction() as tx:
    panels = tx.add_products({
        "type_names": ["IfcCovering", "IfcCovering"],
        "predefined_types": ["FLOORING", "FLOORING"],
        "containers": [storey_id, storey_id],
        "placements": [(1, 0, 0), (2, 0, 0)],
        "shapes": [shape, shape],
    })
```

Omit `items`, `item_offsets` and `extra_representations` throughout the batch.
`body_context` is optional and checked if supplied. IFC2X3 requires a separate
definition per product and rejects `shapes`. See the
[file-size comparison](shared-product-shapes.md#file-size-with-repeated-floor-panels).

### Connect distribution ports

Use the product and placement IDs returned by `add_products` in the same
transaction. For two pipes in IFC4 or IFC4X3, connect the outlet of the
first to the inlet of the second.

```python
with model.transaction() as tx:
    pipes = tx.add_products(pipe_columns)  # two rows
    ports = tx.add_ports({
        "owners": pipes.row_ids,
        "owner_placements": pipes.placement_ids,
        "positions": [(0, 0, 1000), (0, 0, 0)],
        "directions": [(0, 0, 1), (0, 0, -1)],
        "names": ["Outlet", "Inlet"],
        "flow_directions": ["SOURCE", "SINK"],
        "predefined_types": ["PIPE", "PIPE"],
        "system_types": ["CHILLEDWATER", "CHILLEDWATER"],
        "connections": [(0, 1)],
    })
```

Supply one owning `IfcElement` ID, its matching object placement ID and a local XYZ
position in model units per port. Repeat both IDs for multiple ports on
one element. The caller supplies the placement because staged products are
private until publication. The builder checks consistency across repeated
owners. It does not verify element membership or placement ownership.
Native reference checks enforce the schema attribute types, which allow
the broader `IfcObjectDefinition` for a modern nest owner.
Optional directions are nonzero local Z vectors. Omit the column for
default axes. Equal frames share geometry within a call. Each port has
its own local placement. Lists and NumPy arrays work as columns.

Names and enumeration columns are optional and accept `None` entries.
For IFC2X3, supply the scalar `owner_history` ID and omit `predefined_types`
and `system_types`. Each port then gets an `IfcRelConnectsPortToElement`.
Modern schemas get one `IfcRelNests` per distinct owner in the call, in
first-seen order, with members in input order.

Optional `connections` are zero-based pairs of port rows in this call,
ordered from RelatingPort to RelatedPort on **different elements**. Each
port may appear once in each role. For these ordinary directed connections,
the relating port must allow SOURCE and the related port must allow SINK.
SOURCEANDSINK permits either role. Explicit predefined types and system
types must match across the pair. Omitted values, `None` and NOTDEFINED
impose no constraint and are never inferred. The builder checks these
rules before staging. It does not check geometric alignment or model
internal flow paths. Each pair creates an `IfcRelConnectsPorts`.
The returned `PortIds` contains `row_ids`, `placement_ids`, `attachment_ids`
and `connection_ids` in those orders. All IDs are provisional. A staging
error aborts the transaction, including earlier work. Native typed creation
checks forward references at publication.

Run [the pipe benchmark](../bench/python/ports.py) with the source package
on `PYTHONPATH` to compare against `create_typed_many`. It includes column
or row preparation and excludes publication from both timings.

## Private native ABI

The parser C ABI belongs to the Python wheel. It has no third-party
compatibility promise. The `slopifc_geometry_*` exports have a separate
[versioned geometry contract](native-geometry.md). `scripts/check-python-abi-symbols` checks each built
native library against the functions the binding calls.

The schema and attribute-name string exports return an owned,
non-null string on success, including when the value is empty. Allocation
failure returns null and sets `slopifc_last_error()` to `OutOfMemory`; a
successful metadata call leaves the previous error unchanged. The Python binding raises
`MemoryError` for that null result and releases successful results through
the owned-holder operation.

`slopifc_python_entity_type` borrows its string from the file, and
`slopifc_python_text` returns short text in a buffer of the calling thread. Both
return null for a missing entity or a closed file; the second also for every value
that is not short text without NUL, which a descriptor query then reads.

Calls that take about a microsecond go through `ctypes.PyDLL`, which keeps the GIL.
Giving it up costs more than such a call, and beside a busy Python thread each read
would wait up to 5 ms to get it back. Longer calls release it.

Validation and georeferencing error text is copied into a caller-owned
1024-byte buffer during the native call, so a reentrant Python signal handler
cannot replace the error before the binding reads it.

`slopifc_file_query_type_ids` returns the match count, or `UINT64_MAX` when a
subtype query meets a schema without generated tables. That result writes no IDs
and sets `slopifc_last_error()`.

`slopifc_entity_query_value` accepts a path of unsigned 64-bit indices. The
first index selects an entity attribute and each later index selects a list or
typed-wrapper child. It writes one caller-owned descriptor and allocates no
memory. Text pointers borrow UTF-8 bytes from the open file and become invalid
when the file is freed.

The distributed wheels are 64-bit. The descriptor has 8-byte alignment and
this layout:

| Field | C-compatible type | Offset |
| --- | --- | ---: |
| `kind` | `uint8_t` | 0 |
| reserved | 7 bytes | 1 |
| `child_count` | `uint64_t` | 8 |
| `integer` | `int64_t` | 16 |
| `real` | `double` | 24 |
| `text_ptr` | 64-bit pointer | 32 |
| `text_len` | 64-bit `size_t` | 40 |
| `ref_id` | `uint64_t` | 48 |
| `binary_ptr` | 64-bit pointer | 56 |
| `binary_len` | 64-bit `size_t` | 64 |
| `bit_length` | `uint64_t` | 72 |

The descriptor size is 80 bytes. `slopifc_c_abi_version()` returns 8. Kind
values are omitted 0, derived 1, integer 2, real 3, string 4, enum 5,
reference 6, list 7, typed wrapper 8, and binary 9.
Status 0 means success. Error statuses are null file 1, missing entity 2, empty
path 3, invalid attribute 4, scalar child access 5, child out of range 6, and
null output descriptor 7. A value that cannot be read gives 9 for malformed
text and 10 for exhausted memory; `slopifc_last_error()` names the record. The
function clears the descriptor before returning an error. `slopifc_entity_query_children` writes a range of the descriptors of one
collection, or of the entity's attributes when the path is empty.

Binary descriptors borrow `binary_ptr` from the open file and pair it with a
significant bit length. Python copies that span and returns immutable
`BinaryValue(data: bytes, bit_length: int)`, so the Python value remains valid
after `File.close()`.

## Example script

```bash
./examples/python/run.sh path/to/model.ifc
./examples/python/run.sh --path path/to/model.ifc
```

See [`examples/python/README.md`](../examples/python/README.md) and
[`packages/python/README.md`](../packages/python/README.md) for more detail.

The Hatch build hook runs `zig build python-release` and includes the matching
`.so`, `.dylib`, or `.dll` in the wheel.

## Clash detection

`File.detect_clashes()` and `EditableFile.detect_clashes()` check pairs in one
model using native meshes. NumPy is optional. This example builds three walls
and checks the middle one for overlap and for gaps under 100 mm.

```python
import slopifc

with slopifc.create("IFC4") as model:
    seed = model.bootstrap("Example", spatial=dict(site="S", building="B", storey="Ground"))
    for name, y in [("A", 0), ("B", 0.1), ("C", 0.35)]:
        model.execute_bim_command("create_straight_wall", {
            "storey_id": seed.created_ids.bootstrap.storey,
            "start": (0, y), "end": (5, y), "base_z": 0,
            "thickness": 0.2, "height": 3, "name": name,
        })
    wall = next(w for w in model.by_type("IfcWall") if w.Name == "B")
    report = model.detect_clashes(set_a=[wall], tolerance=0.005, clearance=0.1)

if report.partial:
    raise RuntimeError("Finding limit reached")
for clash in report:
    print(clash.a.name, clash.b.name, clash.kind, round(clash.distance, 3), clash.point)
```

For an existing file, use `with slopifc.open("building.ifc") as model:` and
call `model.detect_clashes(model.by_type("IfcWall"), model.by_type("IfcBeam"))`.
Each side accepts Express IDs, `Ref` values or entities from that model.
`None` includes all eligible products, while `[]` selects none. Overlapping
sets are allowed. Each unordered pair appears at most once, in Express ID
order, so `clash.a` may come from either selection.

- Distances and world coordinates are in **metres**, including for a file
  authored in millimetres. A hard clash has a positive `depth` at least
  `tolerance` (default 0.001). A positive `clearance` adds gap checks, and
  `detect_hard=False` requests only those checks. `distance` is the penetration
  depth or clearance gap. The inapplicable `depth` or `clearance` is `None`.
- Containment checks are on. Set `check_containment=False` to disable them.
  Hosted pairs, path connections, members of one assembly and non-physical
  products are excluded by default. Adjust `ignore_hosted`,
  `ignore_path_connected`, `ignore_same_assembly`, `ignore_non_physical` and
  `ignore_connected` (default `False`) to change these filters.
- `ClashReport` is an indexable sequence of `Clash` objects, hard clashes first.
  Its `clashes` tuple, element metadata (`express_id`, `global_id`, `ifc_class`,
  `name`, `storey`, `storey_global_id`, optional `elevation`), `point`, `bounds_min`,
  `bounds_max`, `witness_a`, `witness_b` and `raw_json` survive model close.
  Editable models serialize the committed revision in memory for each check.
  This includes unsaved changes and leaves the saved baseline untouched.
- Check `report.partial` even for an empty result. The default `max_clashes`
  is 10,000. `fail_when_limited=True` raises `GeometryError` instead of returning
  a truncated list. Exceeding `work_budget` (default 50 million engine steps)
  or `memory_limit_bytes` (default unlimited) also raises `GeometryError` with
  status 10. The report includes `work`, `peak_bytes` and `excluded_pairs`.
- Geometry coverage is separate from the finding limit. Only tessellated
  products participate. Use `geometry=slopifc.GeometryOptions(diagnostics="best_effort")`
  to inspect `report.geometry_report["counts"]`, or `diagnostics="strict"`
  to reject incomplete geometry. With both sets supplied, geometry preparation
  defaults to their union unless you specify `geometry.express_ids`.
  `workers` controls geometry preparation.
- Pass `cancellation=token` with a `slopifc.CancellationToken()`. Calling
  `token.cancel()` from another thread requests cancellation during editable
  snapshot serialization, geometry preparation and detection. Cancellation
  raises `IfcEditCancelledError`. Release the token with `token.release()` when done.

## Geometry

Install the optional NumPy dependency:

```bash
python -m pip install "slopifc[numpy]"
```

```python
import slopifc

with slopifc.open("model.ifc") as model:
    geometry = model.prepare_geometry()
    for express_id in geometry.entities.express_ids:
        print(model.by_id(int(express_id)).get_info())

# Geometry is owned by Python and remains valid after model.close().
mesh = geometry.mesh(0)                 # one unique mesh, local coordinates
placed = geometry.instance_mesh(0)     # one placement, original world coordinates
print(mesh.vertices.shape)             # (vertex_count, 3)
print(mesh.triangles.shape)            # (triangle_count, 3), local uint32 indices
print(placed.vertices)
```

Geometry preparation uses the same Zig builder as WASM. It exposes the engine's
existing tessellation support; it does not add support for every IFC geometry
representation. Products without supported mesh output are omitted. With the
default diagnostics, a product whose geometry fails final precision checks or
its own work limit is also omitted; `diagnostics="strict"` raises instead.
An empty result is valid, so check `len(geometry.instances)` before requesting a mesh.
The input file remains available for queries and repeated preparations.

For real models with unsupported geometry, opt into
`GeometryOptions(diagnostics="best_effort", diagnostic_capacity=100)` and inspect
`geometry.report["counts"]`. It includes attempted/exported/skipped products,
complete/partial/empty/unsupported/failed outcomes and fallbacks. Exported does
not imply complete. `diagnostics="strict"` rejects incomplete or fallback output;
`GeometryError.report` retains coverage on failure. The default is `"off"`.
Capacity defaults to zero (counters only); `truncated` indicates omitted detail
records. Fatal errors remain fatal with best effort. The
[geometry example](../examples/python/README.md#geometry-example) prints coverage
and exposes strict mode as `--strict`.

`GeometryOptions` defaults to building scope, opening subtraction, normals,
and per-mesh bounds. `analytical=True` and `void=True` add those scopes;
`building=False, void=True` extracts openings separately. At least one scope
must be enabled. Set `include_normals=False` for position-only buffers and
`include_bounds=False` to omit per-mesh bounds. Model bounds are always present.

`express_ids=[20, 42]` and `entity_types=["IfcWall", "IfcColumn"]` select products
before tessellation. Types are unioned and include descendants by default;
set `include_subtypes=False` for exact types. IDs, types and scopes intersect.
Omit a filter (`None`) to leave it unrestricted; an empty list selects nothing.
IDs and types that the file does not have produce no matches, and repeated IDs do not duplicate output.
Selection preserves unselected dependencies, including a selected wall's
openings. Bounds and coordinate rebasing cover the selected geometry. Output
keeps the existing batch order, independently of the order of supplied IDs.

All positions, bounds, and translations are in **metres**. By default, as in .NET
and WASM, the builder subtracts the centre of the world bounds from instance
translations. `model_origin` records that centre and `world_from_model` restores
it. This restores original IFC placements; it does not perform a map-projection
or EPSG transformation.

Code that reads `instances.matrices` or `model_bounds` directly must therefore
apply `world_from_model` to get world coordinates; `instance_mesh()` already does:

```python
world = geometry.world_from_model @ geometry.instances.matrices[i]
world_bounds = geometry.model_bounds + geometry.model_origin
```

Each batch from `iter_geometry()` has its own origin. Pass
`coordinate_to_origin=False` to keep world placements, which was the default in
earlier versions. Matrices are `float32`, so products far from the origin can
then be omitted.

| Data | Shape and meaning |
| --- | --- |
| `vertex_chunks` | Tuple of `float32` arrays `(N, 6)` for positions and normals, or `(N, 3)` for positions only |
| `index_chunks` | Tuple of `uint32` arrays; triangle indices address vertices within the corresponding chunk |
| `geometries` | Offsets, counts, chunk indices, representation item IDs, and optional `(N, 2, 3)` bounds |
| `instances` | Geometry/material/entity indices, `(N, 4, 4)` matrices, and flags |
| `batches` | Contiguous instance runs grouped by geometry, material, and flags |
| `materials` | `(N, 4)` float32 RGBA and a tuple of UTF-8 names |
| `entities` | uint64 Express IDs and generated uint16 schema type IDs |
| `model_bounds` | `(2, 3)` min/max in rebased model coordinates |
| `model_origin` | Three float64 values in metres |
| `world_from_model` | `(4, 4)` float64 transform from rebased model to original world placement |

Python matrices are indexed by `[row, column]` and act on column vectors.
Instance matrices are indexed by `[instance, row, column]`. The wrapper converts
native column-major storage into that indexing convention.

`geometry.mesh(i)` returns positions, optional normals, and local triangle
indices for unique mesh `i`. `geometry.instance_mesh(i)` applies the placement,
restores the world origin, transforms normals, and corrects triangle winding
for reflected placements. Pass `world_coordinates=False` to keep rebased
coordinates. Instance flags are reflected `0x01`, transparent `0x02`, and
non-rigid `0x04`.

Join an instance to its IFC entity with:

```python
row = int(geometry.instances.entity_indices[instance_index])
express_id = int(geometry.entities.express_ids[row])
```

Arrays are read-only. Use `.copy()` to edit them. By default the wrapper copies
used native buffers once and frees the native geometry handle before returning;
preparation temporarily retains both native output and the Python copy.
Pass `copy=False` to `prepare_geometry()` to retain native numeric buffers through
NumPy base owners, including derived views. Arrays survive file closure, and
Python geometry has no `close()` requirement. Material names and reports still
copy; mesh index rebasing and placed meshes also allocate. The final view releases
native storage, with cleanup deferred if the model lock is contended. See
[retained ownership and cleanup](geometry-batches.md#native-and-python-adapters).
Repeated representation maps remain instanced until the caller asks for placed
meshes.

Reads of one file may run on several threads. Geometry preparation and
`query_semantics()` take turns on one file; independent files run concurrently.

The complete [geometry example](../examples/python/geometry.py) exports OBJ/MTL
and can render a PNG preview. See [example commands](../examples/python/README.md).
The [native geometry ABI](native-geometry.md) is independent of NumPy and is
also used by the [.NET binding](../packages/dotnet/README.md).

## Georeferencing

`File.get_georeferencing()` returns owned map metadata and explicit f64 matrices.
Check each operation's status; this does not change geometry coordinates.
See [units, WCS composition, and supported operations](georeferencing.md).
