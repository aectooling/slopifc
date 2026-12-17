# Package contributor guide

## Layout

| Path | Contents |
| --- | --- |
| `src/index.ts` | public API barrel |
| `src/index-internal.ts` | internal barrel for tests; not in `exports` |
| `src/abi/` | private ABI descriptors, status codes and checked memory views |
| `src/core/` | runtime/model/entity API, option validation and value decoding |
| `src/tables/` | render, metadata and semantic-index descriptor adapters |
| `src/snapshot/` | owned snapshots, retained sessions and lazy element data |
| `src/parser.worker.ts` | worker entry point for snapshots and sessions |
| `src/three/` | optional adapter, published as `@aectooling/slopifc-wasm/three` |
| `tests/` | smoke tests, the wasm32 ABI layout probe and packed-consumer fixtures |

The core never imports `three`; it is an optional peer dependency of the
`/three` subpath only.

Strict render preparation can accept bounded final placement quantization above the declared precision `P` (up to the 0.1 mm positional allowance when `P` is smaller); see the [render precision contract](../../../docs/geometry-diagnostics.md#render-precision-contract) for route-specific source guarantees and thin-feature/shading trade-offs.


## Building and package checks

```bash
bun install
bun run typecheck
bun run test
bun run build       # clean dist, build/copy WASM, emit JS and declarations
bun run check:pack  # pack a throwaway tarball and verify its contents
bun run check       # all of the above
```

`zig build wasm` stays a Zig-only step writing to `zig-out/wasm/slopifc.wasm`;
copying it into `dist/` is the package build's job. Set
`SLOPIFC_SKIP_ZIG_BUILD=1` to reuse an artifact a previous step already built.
Package builds omit DWARF debug sections from the copied WASM download, keeping
the compiler artifact, executable sections and function names unchanged. Set
`SLOPIFC_WASM_KEEP_DEBUG=1` to retain DWARF in the package for source debugging.
Builds regenerate `dist/` so deleted or renamed source modules cannot survive
in the package. The pack check rejects emitted modules without matching source
files, as well as missing public entry points or unexpected assets.


### Zig WASM tests and module dependencies

From the repository root, compile and run the focused 32-bit WASI suite with
Zig 0.17.1 and [Wasmtime 50.0.1](https://github.com/bytecodealliance/wasmtime/releases/tag/v50.0.1):

```sh
zig build test-wasm32 -Doptimize=safe
wasmtime run --dir . zig-out/test/skip-tally-wasm32-tests.wasm
```

The Linux CI step downloads that pinned Wasmtime release and verifies its
SHA-256 before running it. Node 22's WASI previously crashed part-way through
this suite on both Linux and Windows. Wasmtime completes all 220 tests: 219
pass and one is skipped. `parseFile accepts files larger than 64 MiB` needs
`realPathFileAlloc`, which Zig 0.17.1's WASI I/O backend explicitly rejects with
`OperationUnsupported`; it still runs on native targets. This focused suite
does not replace the native Zig tests or the package's browser-ABI tests.

The modules under `src/slopifc/wasm/` have one-way dependencies:
`base_types` → `memory` → descriptor `types` → `column_storage` / `model` →
feature/export modules → `wasm_abi.zig`. Arrows mean "used by". ABI-driving
`*_test.zig` modules and `testing.zig` sit above the export modules; only the
ABI root discovers those tests. The memory bounds unit test stays with memory.

## Edit diff wire format

The additive `slopifc_wasm_edit_diff` export returns a borrowed version-1 binary
span, copied by the TS adapter before the next diff/reference query. The
little-endian header is u32 version, u32 record count, u64 current revision, u64
baseline revision. Each record contains u64 express ID, u32 kind (0 modified,
1 added, 2 removed), u32 geometry-affecting flag, nullable length-prefixed UTF-8
old/new statements, then u32 attribute count and entries of u32 attribute index
plus nullable old/new tokens. A nullable length of `0xffffffff` means absent.
