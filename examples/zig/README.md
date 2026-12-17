# Author a two-storey IFC building in Zig

The [example](author-building.zig) bootstraps a model, adds another storey, and
authors two walls, an I-shaped column, a revolved solid, a tetrahedral mesh,
a door, a window, a beam, a slab and eight mapped furniture instances. It streams the resulting file through
the same bounded save writer used by the editor.

From the repository root with Zig 0.17.1, build the opt-in core authoring module
with the example. Replace `author-building` with `author-building.exe` on Windows.

```sh
zig build-exe -O ReleaseFast -lc --dep slopifc_authoring \
  -Mroot=examples/zig/author-building.zig \
  -Mslopifc_authoring=src/slopifc/authoring_api.zig \
  -femit-bin=author-building
./author-building building.ifc IFC4 8
```

The schema argument also accepts `IFC2X3` and `IFC4X3_ADD2`. The last argument
sets the number of furniture instances. The example gets entropy from the host
and uses the returned bootstrap Body and OwnerHistory IDs.

Each bulk builder stages a transaction on the overlay. Call `begin()` before
staging and `commit(base)` afterward. Use the returned entity IDs after commit.
Use `abort()` to discard the staged batch, or `undo()` and `redo()` after commit.
Positions, depths and angles use project units. The bootstrap uses metres and
radians by default. See [section 9 of the write/edit plan](../../docs/plans/ifc-write-edit.md#9-from-scratch-and-bulk-creation)
for the supported output types and column conventions.

## Verify the three schemas

With the WASM SDK built (`bun run build` in `packages/wasm`) and IfcOpenShell
installed in the executing Python environment, run this from the repository root.
Set `ZIG` to the compiler path if Zig is outside `PATH`.

```sh
python bench/bulk-write/verify-authoring.py
```

The script runs the example for each schema, validates with the existing
IfcOpenShell oracle, and compares the production WASM parser and prepared
geometry with expected world-space vertices for rotated, scaled and mirrored
maps and a rotated door with an oblique extrusion. It also checks the authored
graph, revolution bounds and mesh triangles. Additional fixtures compare
strict preparation with IfcOpenShell for a circle and a rectangle just beyond
the builder's axis clearance margin, the minimum authoring angle, a full turn
in degree units, and a radian turn inside the full-turn tolerance. The
slopifc instance validator checks for any diagnostic beyond the same schema's
empty-model coverage diagnostics.

Polyline profiles with voids have their own comparison. It writes each schema
in metres and millimetres, validates with the oracle, and compares strict
preparation with IfcOpenShell. Extrusions must match vertex sets and volumes,
and cap probes must find each opening, including holes inside a concave
outline. Revolutions compare bounds and Pappus volumes.

```sh
python bench/bulk-write/verify-profile-voids.py
```

## Run the authoring benchmarks

```sh
zig build-exe -target wasm32-freestanding -fno-entry -rdynamic -O ReleaseFast \
  --dep slopifc_authoring -Mroot=bench/bulk-write/authoring-bench.zig \
  -Mslopifc_authoring=src/slopifc/authoring_api.zig -femit-bin=authoring-bench.wasm
node bench/bulk-write/authoring-bench.mjs authoring-bench.wasm IFC4 products
node bench/bulk-write/authoring-bench.mjs authoring-bench.wasm IFC4 mapped
node bench/bulk-write/authoring-bench.mjs authoring-bench.wasm IFC4 mapped-rotated
```

The default workloads build 100,000 products and 1,000,000 mapped items. The
`mapped-rotated` workload gives every instance a distinct angle around Z. They
use the Zig builders and production writer in a benchmark-only WASM module.
Each command emits JSON for the first batch and for a repeat after undo,
acknowledged save and history clear on the same instance. Input generation is
outside the timed interval. The report splits checks, interning, real and string
formatting, record assembly, bookkeeping, commit, memory growth and streamed
delivery. It reports STEP body bytes, requested metadata, committed linear
memory and reserve slack. The host copies each bounded save chunk into reusable
memory so host delivery can be timed alongside save.
