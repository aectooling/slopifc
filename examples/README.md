# Examples

| Path | What it is |
| --- | --- |
| [`ifc-viewer/`](ifc-viewer/) | Browser IFC viewer (React + R3F) |
| [`ifc-converter/`](ifc-converter/) | Local IFC → OBJ / STEP / DXF converter |
| [`ifc-bench/`](ifc-bench/) | slopifc vs ifc-lite vs web-ifc workflow bench |
| [`python/`](python/) | Thin Python binding demo |
| [`wasm/`](wasm/) | Minimal `@aectooling/slopifc-wasm` metadata page |

The three Vite apps are static SPAs. They depend on `zig build wasm` and stage
`slopifc.wasm` into `public/` before Vite runs, with DWARF debug sections
removed (`scripts/prepare-assets.mjs`; the same strip as the npm package). `./run.sh` in each directory
does that for local development.
