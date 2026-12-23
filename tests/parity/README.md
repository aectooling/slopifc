# Binding parity test

Opens the same IFC files through every slopifc surface and fails when two of
them disagree:

```bash
python tests/parity/run.py
```

By default it reads every `.ifc` and `.ifc.txt` file in [`testdata/`](../../testdata).
Pass file paths to compare other small models instead. It does not build anything,
so rebuild first or you will test old libraries. On Windows, use Git Bash:

```bash
zig build -Doptimize=fast             # CLI
zig build native -Doptimize=fast      # C ABI
zig build python -Doptimize=fast      # Python, which also needs NumPy for geometry
zig build wasm -Dwasm-optimize=fast   # WASM in Node
(cd packages/wasm && bun install --frozen-lockfile && SLOPIFC_SKIP_ZIG_BUILD=1 bun run build)
python scripts/build-dotnet-package --rid win-x64 --native-only   # .NET; use your own RID
```

A surface that is missing, unbuilt or crashes fails the run. To leave one out on
purpose, name it: `--skip dotnet`. The skip is printed. Names are `c`, `python`,
`dotnet`, `wasm` and `cli`.

## What is compared

| | C | Python | .NET | WASM | CLI |
|---|---|---|---|---|---|
| Schema, entity count, count per type | yes | yes | yes | yes | yes |
| Each product's Express ID, type, GlobalId, Name | yes | yes | yes | yes | yes, see below |
| Property sets of each product | yes | yes | yes | no | no |
| Six attribute columns of products and properties | yes | yes | yes | no | no |
| Geometry, coordinate-to-origin off | yes | yes | yes | yes | yes |
| Geometry, coordinate-to-origin on | yes | yes | yes | yes | no |
| Geometry with no options passed | no | yes | yes | yes | no |
| Model origin for each geometry run | yes | yes | yes | yes | no |

Geometry means the exported product IDs and, for each product, the triangle count,
bounding box and signed volume, all in world metres. Floats agree when
`|a - b| <= 1e-5 + 1e-7 * max(|a|, |b|)`. Everything else must be equal.

Property sets and columns are compared as digests, one for each product and column.
Each dumper writes the values in one text form and hashes it: `$` for no value, `T`
and `F`, integers and Express IDs in decimal, reals as `r` and their bits in hex, a
quote before text, `(a,b)` for a list, `IFCLABEL(...)` around a typed value of a
column, and `{id,type,...}` for a nested property. A property set is what `psets()` in
Python returns: the occurrence's values over those of its type, without most units and
measure types. The .NET dumper resolves names with `Find`. The WASM API has no tables.

The C ABI has no defaults, because the caller always passes flags. The CLI is read
through the files it writes: JSON for data and OBJ for geometry. It has no
coordinate-to-origin option. Its JSON lists only sites, buildings, storeys and
`IfcElement` types, so a model with other products, such as `IfcSpace`, reports them
as missing from the CLI. A solid that belongs to no product is extra in its OBJ. OBJ is Y-up and in file units; the dumper converts it back.

Not compared: other attributes, units and measure types of properties, materials, normals, editing and
validation. The fixtures with geometry are box-shaped, in metres and close to the
origin, and none is rotated or mirrored, so those placements, curves, unit conversion
and distant coordinates are not covered.

## Differences

Each line names the file, section, entity, field and both values:

```text
DIFFERENT testdata/column.ifc: products: #20: name: wasm='Column', c='Example column'
```

With no geometry options, Python, .NET and WASM all move the model to the origin.
`DEFAULT_MODE` in [`run.py`](./run.py) records this, and the run fails if a binding
stops doing so.

One default differs between the bindings, and the test knows about it: WASM's
`byType()` leaves subtypes out unless asked, while the Python and .NET type queries
include them. The dumper asks for them.
