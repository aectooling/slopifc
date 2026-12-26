# Placing and replacing a triangle mesh in Python

`EditableFile.place_geometry` creates a product in a storey.
`EditableFile.replace_product_geometry` changes the body of an existing occurrence
and keeps its product ID. Both take the same asset mapping. You can build it from
Python lists without NumPy or trimesh.

## One mesh

This example places a triangle, then gives it a translucent blue style.

```python
import slopifc
from slopifc.edit import mesh_asset

vertices = [(0, 0, 0), (1, 0, 0), (0, 1, 0)]
triangles = [(0, 1, 2)]
with slopifc.create("IFC4") as model:
    seed = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"})
    storey = seed.created_ids.bootstrap.storey
    asset = mesh_asset(vertices, triangles)
    placed = model.place_geometry(asset, storey_id=storey, name="Panel")
    product_id = placed.created_ids.row_ids[0]
    blue = mesh_asset(vertices, triangles, rgba=(0.1, 0.3, 0.9, 0.8))
    model.replace_product_geometry(product_id, blue)
    data = model.save_buffered().bytes
```

`mesh_asset` borrows the input sequences. Keep them unchanged during the edit.
The default is an open mesh. Pass `closed=True` for a watertight solid with
consistent winding. A supplied colour covers both faces by default. Use
`double_sided=False` for the positive side only.

The first asset in the example is equivalent to this complete unstyled mapping.

```python
asset = {
    "positions": [0, 0, 0, 1, 0, 0, 0, 1, 0],
    "indices": [0, 1, 2],
    "offsets": [0, 0], "closed": [0], "materials": [-1],
    "name_offsets": [0], "parts": [0], "groups": [0, 1],
}
```

## Column reference

Use **Z-up metres** for vertices and node translations, even in a millimetre
project. The binding converts them to project units. The separate placement
arguments (`position` on placement and `local_placement["position"]` on
replacement) use project units. All indices and offsets start at zero.

Use Python numbers in flat sequences or lists of rows of the indicated width.
For NumPy arrays, use the exact dtypes below, native byte order and C-contiguous
storage. Vector columns accept flat arrays or shape `(rows, width)`. Byte
columns also accept `bytes`, and boolean flags accept booleans.

### Required columns

Each part is one triangle mesh. A group combines one or more parts for placement
as a unit. Let P be the number of parts, G the number of groups and M the number
of colours.

| Key | Type and shape | Meaning |
| --- | --- | --- |
| `positions` | float64 or float32, V × 3 | Finite XYZ vertices, concatenated in part order. |
| `indices` | uint32, T × 3 | Each triangle has three distinct vertex indices **local to its part**. |
| `offsets` | uint32, P × 2 | Start vertex and start triangle of each part. Start with (0, 0), increase both counts strictly and omit the end pair. Each part needs vertices and triangles. |
| `closed` | uint8, P | 0 for an open surface, 1 for a closed solid. The caller determines watertightness. |
| `materials` | int32, P | Colour row in `rgba`, or -1 for no style. |
| `name_offsets` | uint64, M + 1 | Nondecreasing byte boundaries in `names`, starting at 0 and ending at its byte length. Use [0] without colours or M + 1 zeros for unnamed colours. |
| `parts` | uint32, K | Part indices concatenated in group order. A part can be reused across groups, once per group. |
| `groups` | uint64, G + 1 | Boundaries into `parts`, from 0 through K. Each group must be nonempty. |

For two separate triangles with three vertices each, use `offsets=[0, 0, 3, 1]`
and `indices=[0, 1, 2, 0, 1, 2]`. With `parts=[0, 1]`, use `groups=[0, 2]`
to combine them or `groups=[0, 1, 2]` for two groups.

### Optional colours and instances

Omit all three colour columns for an unstyled asset. If you supply colours,
include a flag for each one. For example, one unnamed red material uses
`rgba=[1, 0, 0, 1]`, `material_flags=[1]`, `name_offsets=[0, 0]` and
`materials=[0]` for the part that uses it.

| Key | Type and shape | Meaning |
| --- | --- | --- |
| `rgba` | float64, M × 4 | Finite red, green, blue and opacity in [0, 1]. Alpha 1 is opaque. |
| `material_flags` | uint8, M | 0 for IFC POSITIVE, 1 for BOTH. No other flag values are valid. |
| `names` | uint8, B | Concatenated UTF-8 names without separators. Equal consecutive name offsets give an unnamed style. Defaults to empty bytes. |

By default each group appears once at the origin, so the instance count N equals
G. To specify instances, supply `nodes` and `positions_xyz` together. For example,
`nodes=[0, 0]` and `positions_xyz=[(0, 0, 0), (2, 0, 0)]` place a single group twice.

| Key | Type and shape | Meaning |
| --- | --- | --- |
| `nodes` | uint32, N | Group index per instance. Every group must appear at least once. |
| `positions_xyz` | float64, N × 3 | Finite XYZ translation in metres for each explicit node. |
| `axes`, `refs` | float64, N × 3 each | With explicit nodes, supply both Z and X directions together or omit both for identity orientation. Use finite, nonzero, nonparallel directions. |
| `scales` | float64, N × 3 | Positive finite XYZ scale factors. Defaults to (1, 1, 1). |
| `mirrored` | uint8, N | 1 reverses the local Y axis. Defaults to 0. |

Validation runs during placement or replacement. A missing required column,
out-of-range index, invalid flag or inconsistent boundary raises
`slopifc.IfcEditError` and leaves the committed model unchanged. Use
`error.code` and, when available, `error.column` and `error.request_index`
to locate a rejected value.
