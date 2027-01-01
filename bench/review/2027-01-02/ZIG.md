# Zig 0.17.1 feature review

The project already pins [the current stable Zig toolchain](https://ziglang.org/download/)
in `build.zig.zon` and `scripts/release`. I checked each language change in the
[0.17 release notes](https://ziglang.org/download/0.17.0/release-notes.html)
against the source, the [0.17.1 reference](https://ziglang.org/documentation/0.17.1/)
and the standard library shipped with the compiler. The development snapshot
of 0.18 would change both the language and the benchmark baseline.

## Language

| Change | Applicability |
| --- | --- |
| Logical `@bitCast` representation | The STEP scanner casts comparison vectors to unsigned masks and takes `@ctz`. Lane zero is the low bit. Scalar paths remain for targets without a suggested vector width. Disk byte order stays explicit. |
| Formal grammar and language stabilization | Compiler and tooling work. No change to the separate STEP grammar. |
| C translation moving out of Zig | The engine exposes an explicit C ABI. There are no `@cImport` call sites in the core or CLI. |
| `@backingInt`, `@fromBackingInt` | Already used for tags and ABI values. No legacy enum conversion builtins remain under `src`. |
| `@SpirvType` | No SPIR-V target, host shader bindings or device-resident geometry pipeline. This builtin describes GPU interfaces. It cannot move arbitrary tokenization, topology or file writing loops onto a GPU. |
| `@divCeil` | Applied to bit-mask sizes, reference indexes, edit budgets, mesh subdivision and work scheduling. This avoids adding a bias to a possibly full-width numerator and removes three unreachable error handlers. Divisors are positive by construction. |
| `@hasDecl` for public declarations | The schema and split WebAssembly feature probes depend on public declarations. No private-hook discovery is needed. |
| Fixed-length slice coercion and dereferencing | Used for fixed-width vector reads, including the scanner's final overlapping block. Check the source length before subtracting the width, and mask earlier bytes in the last block. |
| Removed array repetition, `void{}`, captured `errdefer`, signed zero-bit integers and linkage variants | The pinned build already migrated. Continue using `@splat`, explicit error handling and public exports. |

## Library and build system

- `ArrayList.lockPointers` protects the slice borrowed by shading workers in
  safety builds. One team serves the preparation and writing passes of the
  whole operation. Every helper acknowledges completion before scratch can
  be reused. The single-threaded build needs no pool.
- New repair formatting uses `Allocator.print`. The remaining compatibility
  calls in unrelated code can move as their owners change. The formatting
  API alone does not change the allocation count.
- `findProgramLazy` and the run step's passthrough arguments power
  `zig build corpus-check`. Python is resolved only when the step runs.
  The step has side effects so a cached build cannot substitute for a new
  timing run. The other builds continue to work without a corpus or Python.
- The allocator safety checks, `std.lang.Optimize`, runtime safety query and
  build argument forwarding were already present. The deprecated scalar
  search predicate, stack fallback allocator and ZON parser have no engine
  call sites to migrate. Local bounded storage and explicit scratch budgets
  are still needed for cancellation, memory limits and WebAssembly.
- The type reflection, bit set, shared lock, float equality, formatting,
  URI, package resolution, build cache, build server and linker changes
  have no required migrations in these paths. Float identity checks that
  distinguish signed zero or NaN payloads continue to compare integer bits.
  No changes to target support, package contents or the C ABI are required.

The [compiler notes](https://ziglang.org/download/0.17.0/release-notes.html)
describe why LLVM loop vectorization remains disabled in this release.
Explicit SIMD plus scalar equivalence tests are useful on measured hot
paths. No distribution binary is forced to use this machine's CPU features.
The measurements cover Windows x86-64. WASI checks exercise portability,
not native ARM or big-endian performance.
