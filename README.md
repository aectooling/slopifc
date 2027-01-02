# slopifc

An IFC parser, geometry engine, and serializer written in Zig, with Python,
WebAssembly, and .NET bindings. Application-level BIM workflows are out of scope.

## Status

- Supported syntax, schemas and validation limits are documented in
  [`docs/parser-contract.md`](./docs/parser-contract.md).
- Fully dependency-free: no OpenCASCADE, CGAL, TBB, or C++ runtime.
- Performance mechanisms and dated measurements are in
  [`docs/performance.html`](./docs/performance.html) and
  [`docs/benchmarks.md`](./docs/benchmarks.md).
- Implementation details and current limitations are in
  [`docs/internals.md`](./docs/internals.md).
- Known limitations and follow-up items are summarized in
  [`docs/known-limitations.md`](./docs/known-limitations.md).

## Usage

See the [local release guide](docs/packaging.md) for Python, npm, NuGet,
Grasshopper and the Cloudflare demo. Builds and checks run locally.
Install the binding for your project with the corresponding command.

```bash
npm install @aectooling/slopifc-wasm
python -m pip install slopifc
dotnet add package SlopIfc
```

| Surface | Doc |
|---|---|
| CLI (`slopifc`) | [`docs/cli.md`](./docs/cli.md) |
| Python (`import slopifc`) | [`docs/python.md`](./docs/python.md) |
| .NET 8 ([NuGet](https://www.nuget.org/packages/SlopIfc)) | [`packages/dotnet/README.md`](./packages/dotnet/README.md) |
| Grasshopper 1 beta (Rhino 8.21+, .NET 8) | [`packages/dotnet/SlopIfc.Grasshopper/README.md`](./packages/dotnet/SlopIfc.Grasshopper/README.md) |
| Public native ABI | [`docs/native-abi.md`](./docs/native-abi.md) |
| Owned semantic queries (Zig core) | [`docs/semantic-queries.md`](./docs/semantic-queries.md) |
| WebAssembly (browser) | [`docs/wasm.md`](./docs/wasm.md) |
| Parser, schema, and validation contract | [`docs/parser-contract.md`](./docs/parser-contract.md) |
| A house in four steps (Python, C#, TypeScript, Zig) | [`examples/house/README.md`](./examples/house/README.md) |
| IFC converter (React + Vite) | [`examples/ifc-converter/README.md`](./examples/ifc-converter/README.md) |
| IFC viewer (React + R3F) | [`examples/ifc-viewer/README.md`](./examples/ifc-viewer/README.md) |
| IFC engine comparison demo | [`examples/ifc-bench/README.md`](./examples/ifc-bench/README.md) |
| Hosted demos (Cloudflare Worker) | [`examples/README.md`](./examples/README.md) |

The viewer's [geometry issue notice](./examples/ifc-viewer/README.md#actionable-geometry-issues)
uses v2 product counts and cause guidance, selects affected elements in 3D,
and exports CSV or BCF 2.1 with referenced entity IDs and IFC-world viewpoints.
Meshless elements are marked "Not shown in 3D". Render precision omissions are
grouped under viewer limitations and excluded from default BCF exports.

Grasshopper's opt-in **Best-effort Breps** reconstructs analytic IFC solids,
including nested clipping/CSG, revolves, hollow pipes and supported reference
sweeps. Every result must pass the native mesh witness; conversion falls back
to planar regions, then the retained mesh, with an aligned status and reason.

Submodel `extract` transforms (CLI, native ABI, and WASM) retain spatial
ancestry, georeferencing (`IfcMapConversion` / `IfcCoordinateOperation` and
`TargetCRS`), attached ports, groups/systems/circuits/zones, documents,
classifications, and connectivity/boundary/structural links whose required
endpoints stay in the extract; dropped relationships attached to retained
entities are reported in the plan's `omissions` list. See
[`docs/cli.md#ifc-transforms`](./docs/cli.md#ifc-transforms) for the exact
preserve/trim/omit contract.

## Quick start

```bash
zig build
./zig-out/bin/slopifc convert testdata/wall_with_opening.ifc --output wall.obj
# Optional display copy with automatic simplification of dense meshes
./zig-out/bin/slopifc convert model.ifc -o preview.glb --mesh-preview
./zig-out/bin/slopifc convert model.ifc -o parts.dxf --dxf-layers product --dxf-units mm
./zig-out/bin/slopifc convert model.ifc -o surfaces.step --step-mode tessellated

./examples/house/run.sh python  # or csharp, typescript, zig
./examples/python/run.sh
# uv manages the Python example dependencies
./examples/python/run-geometry.sh --output /tmp/model.obj
./examples/wasm/run.sh          # → http://localhost:8080
./examples/ifc-converter/run.sh # → http://localhost:5175
./examples/ifc-viewer/run.sh    # → http://localhost:5173
./examples/ifc-bench/run.sh     # → http://localhost:5174
```

## Build

Use Zig 0.17.1, declared in [`build.zig.zon`](./build.zig.zon). Builds use the target's libc and do not require
OpenCASCADE, CGAL, TBB, GMP, MPFR, or libc++.

```bash
zig build                       # CLI + static library
zig build -Doptimize=safe
zig build test
zig build python -Doptimize=fast
zig build wasm

# Cross-compile (no target-specific geometry libs)
zig build -Dtarget=x86_64-linux-gnu -Doptimize=fast
zig build -Dtarget=x86_64-windows-gnu -Doptimize=fast
```

Outputs under `zig-out/`: `bin/slopifc`, `lib/libslopifc.a`.

## Optional benchmark models

This source snapshot includes the small test fixtures and viewer demo.
For corpus tests, download the [GNI BIM Dataset](https://doi.org/10.5281/zenodo.19722012)
and unpack the two model directories under `samples/`. For example, the viewer
test expects `samples/2025_BIMfundamentals/model_190.ifc`. The dataset is
licensed separately under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

## Benchmarks & tests

```bash
zig build test
python tests/parity/run.py     # bindings agree on the same files; build them first
python scripts/fuzz            # damaged files and random edits; run before a release

# Smoke parse bench — see bench/README.md for full recipes
uv sync --project bench/python --locked
zig build -Doptimize=fast
zig build python -Doptimize=fast
uv run --project bench/python python bench/python/run.py parse --limit 3 --warmup --repeat 2
```

The [binding parity test](./tests/parity/README.md) compares the CLI, C, Python, .NET
and WASM results for the same files.

Historical headline on an external 258-file corpus: **8.01×** vs IfcOpenShell.
Overview: [`docs/benchmarks.md`](./docs/benchmarks.md). Source of truth:
[`bench/README.md`](./bench/README.md).

## Internals

Limitations, performance techniques, and repository layout live in
[`docs/internals.md`](./docs/internals.md).

## Contributing

Open a PR. The repo is hosted at
[aectooling/slopifc](https://github.com/aectooling/slopifc).

Enable the [local pre-commit checks](docs/packaging.md#local-pre-commit-checks)
once per trusted clone with `git config --local core.hooksPath .githooks`.
The hook checks staged changes for secrets and runs the relevant tests.
Releases and demo deployments require separate, explicit commands.

## License

slopifc's original source code and documentation are available under the
[MIT License](./LICENSE). Bundled IFC schema material and model files retain
their existing rights and terms; see [Third-party notices](./THIRD_PARTY_NOTICES.md).
