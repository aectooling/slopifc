# IFC converter example

A minimal React + Vite cookbook for converting a local IFC file with the
public `@aectooling/slopifc-wasm` package. The page selects an output format and geometry
scopes, calls `runtime.convert()` in a short-lived worker, and downloads the
returned JavaScript-owned blobs. Files never leave the browser.

Geometry conversion explicitly opts into `geometry.diagnostics: 'best_effort'`.
The result shows attempted/exported/skipped counts, product outcomes and fallbacks;
an exported product is not necessarily complete. Enable **Strict geometry** to
reject incomplete or fallback geometry. The package API still defaults to `off`,
with its existing rejection behavior. Errors show counts observed before the
failure, which may cover only a prefix of the model; no output file is produced.

Best effort does not suppress fatal geometry or serializer failures. In the
current engine, STEP still rejects `model_0`, `model_1` and `model_190` during
geometry validation, while OBJ, DXF and GLB convert all three with reported
coverage. Use one of those formats if STEP fails; this example does not repair
or silently bypass the engine's geometry checks.

OBJ and MTL have separate download buttons: save both in the same directory.

## Run

```bash
./examples/ifc-converter/run.sh
```

Open <http://localhost:5175>. The script builds the canonical WASM artifact,
installs the pinned Bun dependencies, and starts Vite. The example resolves
`@aectooling/slopifc-wasm` directly from `packages/wasm/src`.

Pushes to `main` publish this app on the shared Cloudflare Worker at
`/converter/`. See [`examples/README.md`](../README.md) for the deploy workflow.

The relevant implementation is deliberately small:

- `src/App.tsx` owns the form, starts one worker per conversion, and downloads
  the `IfcConversionResult` output (plus the OBJ material sidecar when present).
- `src/ifc.worker.ts` creates the runtime, calls `runtime.convert()`, and posts
  the result back. The page terminates the worker as soon as it responds.

## Validation

After building `packages/wasm`, run `bun install --frozen-lockfile` and
`bun run check` here (lint, coverage-summary test, TypeScript and Vite build).
For real-model conversion without a browser:

```bash
bun run smoke ../../samples/2025_BIMfundamentals/model_0.ifc ../../samples/2025_BIMfundamentals/model_1.ifc ../../samples/2025_BIMfundamentals/model_190.ifc
```

Inputs must already be materialized; the smoke script never fetches LFS data.
It checks nonempty OBJ faces and reconciles serializer statistics with coverage.
CI wiring for this smoke script is a follow-up; no workflows are changed here.
