# Binding parity test

Opens the same IFC files through every slopifc surface and fails when two of
them disagree:

```bash
python tests/parity/run.py
```

By default it reads every `.ifc` and `.ifc.txt` file in [`testdata/`](../../testdata).
Pass file paths to compare other small models instead. It does not build anything,
so rebuild first or you will test old libraries:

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
| Geometry, coordinate-to-origin off | yes | yes | yes | yes | yes |
| Geometry, coordinate-to-origin on | yes | yes | yes | yes | no |
| Geometry with no options passed | no | yes | yes | yes | no |
| Model origin for each geometry run | yes | yes | yes | yes | no |

Geometry means the exported product IDs and, for each product, the triangle count,
bounding box and absolute volume, all in world metres. Floats agree when
`|a - b| <= 1e-5 + 1e-6 * max(|a|, |b|)`. Everything else must be equal.

The C ABI has no defaults, because the caller always passes flags. The CLI is read
through the files it writes: JSON for data and OBJ for geometry. It has no
coordinate-to-origin option. Its JSON lists only sites, buildings, storeys and
`IfcElement` types, so a model with other products, such as `IfcSpace`, reports them
as missing from the CLI. OBJ is Y-up and in file units; the dumper converts it back.

Not compared: other attributes, property sets, materials, normals, editing and
validation. The fixtures with geometry are box-shaped, in metres and close to the
origin, so curves, unit conversion and distant coordinates are not covered.

## Differences

Each line names the file, section, entity, field and both values:

```text
DIFFERENT testdata/column.ifc: products: #20: name: wasm='Column', c='Example column'
```

One default differs and is not compared: WASM's `byType()` leaves subtypes out unless
asked, while the Python and .NET type queries include them. The dumper asks for them.

A known disagreement goes in `EXPECTED` in [`run.py`](./run.py) with its reason. It
is still printed, and an entry that no longer matches fails the run. Every run on the
default fixtures ends with a self-check: it changes one value in memory at a time and
fails unless the comparison reports exactly that change.
