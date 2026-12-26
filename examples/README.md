# Examples

The [live demo](https://slopifcdemo.aecdoc.com/) serves the three web apps
from one Cloudflare Worker. Run `python scripts/release build site` from the
repository root to prepare a local build and run the deployment checks.
See [the release guide](../docs/packaging.md#update-the-cloudflare-demo-independently)
for the separate public deployment step.

| Path | What it is |
| --- | --- |
| [`ifc-viewer/`](ifc-viewer/) | Browser IFC viewer (React + R3F) |
| [`ifc-converter/`](ifc-converter/) | Local IFC → OBJ / STEP / DXF converter |
| [`ifc-bench/`](ifc-bench/) | slopifc vs ifc-lite vs web-ifc workflow bench |
| [`house/`](house/) | A small house in four short steps (build, read, change, draw), in Python, C#, TypeScript and Zig |
| [`python/`](python/) | Thin Python binding demo |
| [`wasm/`](wasm/) | Minimal `@aectooling/slopifc-wasm` metadata page |

The three Vite apps are static SPAs. They depend on `zig build wasm` and stage
`slopifc.wasm` into `public/` before Vite runs, with DWARF debug sections
removed (`scripts/prepare-assets.mjs`; the same strip as the npm package). `./run.sh` in each directory
does that for local development.
