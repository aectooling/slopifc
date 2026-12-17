# slopifc WASM package example

## Author an IFC project

Build the WASM package, then create an IFC project with units, contexts and a
site, building and storey.

```bash
(cd packages/wasm && bun run build)
node examples/wasm/author-from-scratch.mjs new-project.ifc IFC4
```

The example also accepts `IFC2X3` and `IFC4X3_ADD2` as the schema argument.

## Author a small building

Extrude the walls and slab of a one-room building, map one chair definition
four times, revolve a planter, add a mesh sculpture, and place them all on the
ground storey. The example saves the file, reopens it and validates it.

```bash
(cd packages/wasm && bun run build)
node examples/wasm/author-building.mjs building.ifc IFC4
```

With IfcOpenShell installed, `python bench/bulk-write/verify-sdk-building.py`
writes all three schemas and checks each product's geometry bounds in
IfcOpenShell.

## Read and convert a model in the browser

A minimal browser-side IFC metadata viewer using only the public
`@aectooling/slopifc-wasm` package. It does not instantiate WebAssembly, access linear
memory, or call raw ABI exports.

## Run

```bash
(cd packages/wasm && bun install --frozen-lockfile)
./examples/wasm/run.sh
```

Open <http://localhost:8080/examples/wasm/>. The script builds the canonical
WASM artifact and package, then serves the repository so the example can import
`packages/wasm/dist/index.js` directly.

The page accepts an IFC file or its inline IFC4 sample. It opens the model in an
isolated WASM instance, prepares zero-copy identity metadata, shows a type
histogram and entity sample, and lazily decodes typed attributes only when an
entity is selected. It can also convert the source to IFC, JSON, OBJ + MTL,
geometry STEP, DXF or GLB and exposes the returned JavaScript-owned Blobs as explicit
save buttons. Loading another file disposes the prepared model first; that
closes its WASM instance and detaches its retained typed-array views.

Geometry conversions opt into best effort and show coverage, including partial,
unsupported and failed product outcomes and fallbacks. Output can be incomplete;
select **strict geometry** to reject incomplete output. IFC/JSON conversions do
not accept geometry options. The inline sample is metadata-only; use a geometric
model such as `testdata/wall_with_opening.ifc` for geometry conversion.
STEP has additional geometry checks and can still fail in best-effort mode;
the error shows counts observed before the failure, which may cover only part
of the model and do not mean a file was exported. Try OBJ or GLB for those models.

This example intentionally focuses on metadata and conversion rather than 3D
rendering. For rendering, see the [viewer example](../ifc-viewer/README.md)
and the package’s optional [Three.js adapter](../../packages/wasm/README.md).
