# slopifc Python example

A small command-line example for the Python `ctypes` binding. It parses an
IFC model and prints its schema, entity count, most common types, and walls.

## Build and run

Requires Zig and uv. From the repository root:

```bash
./examples/python/run.sh
```

The scripts build the native binding, set `PYTHONPATH` to
`packages/python/src`, and run Python through uv with `--locked`.
uv creates the example environment and installs the locked NumPy and
Matplotlib dependencies automatically. Both scripts work from any current
directory. Both use the bundled [Mill Studio demo](../ifc-viewer/public/sample.ifc) by default. To prepare
the environment separately:

```bash
uv sync --project examples/python --locked
```

Pass another IFC file as the first argument:

```bash
./examples/python/run.sh path/to/model.ifc
```

The example uses the portable `slopifc.open_bytes()` API for in-memory input.
You can exercise the path-based `slopifc.open()` API with `--path`:

```bash
./examples/python/run.sh --path path/to/model.ifc
```

The parsing script itself uses only Python's standard library and the compiled
slopifc binding. The shared example environment also includes dependencies for
the geometry script. For the installable package layout, see
[`packages/python/README.md`](../../packages/python/README.md).

## Geometry example


The geometry example uses the native Zig engine, retains shared geometry, joins
instances to IFC entities, and exports placed meshes with materials. It opts into
`GeometryOptions(diagnostics="best_effort")` and prints coverage before exporting.
Best-effort output may be incomplete; use `--strict` to reject incomplete geometry
and fallbacks. On failure the script prints the error and observed report counts,
then exits non-zero without writing output. Those counts may describe only part
of the model. 

```bash
./examples/python/run-geometry.sh --output /tmp/sample-building.obj
```

Optional PNG preview uses the same uv environment:

```bash
./examples/python/run-geometry.sh --output /tmp/sample-building.obj --preview /tmp/sample-building.png
```

To run directly through uv after building the native library:

```bash
zig build python -Doptimize=fast
PYTHONPATH=packages/python/src uv run --project examples/python --locked python examples/python/geometry.py --output /tmp/sample-building.obj
```

The script writes an OBJ and matching MTL, in metres and at the original world
placement, rotated to right-handed Y-up like the CLI: IFC `(x, y, z)` becomes
OBJ `(x, z, -y)`. Vertices and normals use the same rotation. Open them together
in a mesh viewer configured for Y-up. It also prints mesh/instance
counts, attempted/exported/skipped products, product outcomes, fallback counts,
a short list of IFC IDs, product-type totals, material count, and the
rebasing origin. OBJ cannot represent shared
mesh instances, so the example materializes placements only when exporting.
The Python geometry arrays retain IFC Z-up coordinates; the optional preview
shows those coordinates rebased around the model origin.

To use a smaller repository sample, disable opening subtraction, or supply your
own IFC file:

```bash
./examples/python/run-geometry.sh testdata/wall_with_opening.ifc --output /tmp/smaller-building.obj
./examples/python/run-geometry.sh --no-openings --output /tmp/sample-without-subtraction.obj
./examples/python/run-geometry.sh /path/to/model.ifc --output /tmp/model.obj
```

The script uses the geometry arrays after closing the source IFC file. See
[`docs/python.md`](../../docs/python.md#geometry) for the API and ownership rules.
