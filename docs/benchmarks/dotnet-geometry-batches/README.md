# .NET copied geometry batches — 2026-10-05

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/dotnet-geometry-batches/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

Windows x64, .NET SDK 10.0.301 targeting net8.0, Zig 0.16.0 ReleaseFast native
library. Baseline managed source is `ede5a30` (PR203); candidate adds only the .NET
adapter. Both control processes load byte-identical native DLLs, SHA-256
`df93eee8b2e4b424cfa3165f39b8d89855807a6d0ecee512bb8d2ac10a4930b8`.
No native geometry code, compiler mode or default flags changed.

## Default path

Nine fresh-process pairs alternate baseline/candidate order, with tiered JIT
compilation disabled (`DOTNET_TieredCompilation=0`). Each process opens once,
performs one identity/hash run and five warmups, then records nine samples.
Reported medians are medians of per-process medians. Garbage collection happens
outside each measured region; opening, hashing and geometry close are excluded.
The measured operation is the existing `PrepareGeometry()` plus `CopySnapshot()`.

| Model | Baseline | Candidate | Change |
| --- | ---: | ---: | ---: |
| 190 | 1.2855 ms | 1.3086 ms | +1.80% / +0.0231 ms |
| 109 | 39.9357 ms | 38.7783 ms | -2.90% / -1.1574 ms |

Every full snapshot JSON hash matched. Managed allocated bytes also matched:
240,672 on model190 and 6,938,528 on model109. The small positive 190 result is
reported without speculative optimization or a claim of zero overhead.

## Matching reported output

Batches always use the existing reported path. On model109, legacy full output
contains 2,206 instances but full best-effort reported output and batches both
contain 2,204. Door #20357 has items #20286 and #20306, each an eight-vertex,
36-index extrusion, fully removed by its openings (#20371 and #20387). Existing
`geom.zig` handles `EmptyMesh` as successful empty only when diagnostics are
active; legacy output keeps these two pieces. This adapter does not change that
preexisting behavior. Both reported modes have identical owned reports: 464
attempted products, 448 exported, 16 absent representations, 2 empty items, 142
opening fallbacks and 94 dropped-topology records. The first 32 detail records
also match exactly. See `model109-coverage.json`.

The initial stream timings in `default-and-initial-stream.json` compare a
1 MiB target against legacy full output and are retained as raw exploratory
evidence only; they are not an equivalent-output throughput comparison.

A final nine-pair comparison uses the same candidate binary, default geometry
flags and best-effort counters with capacity zero for both modes. The stream has
a 1 MiB target. Each pair alternates full/stream fresh-process order, with the
same warmup/sample method as above. See `matched-reported-stream.json`.

| Model109, equivalent reported output | Full snapshot | Six copied batches |
| --- | ---: | ---: |
| Total preparation + copy | 42.1895 ms | 41.7577 ms (-1.02%) |
| First usable copied geometry | 42.1895 ms | 5.8045 ms |
| Total managed allocation | 6,990,656 bytes | 7,151,680 bytes (+2.30%) |
| Emitted instances | 2,204 | 2,204 |

The main observed benefit is earlier usable output; the small throughput
variation is not a general speed guarantee. Batch copies incur additional
managed allocations. Full reported preparation also copies its final report;
the stream copies a report only on explicit request. Counts and detailed report
parity were checked separately, outside timing.

Managed allocations count total requested managed bytes during a pull sequence,
not peak live memory. Keeping returned snapshots is caller-owned retention.
In the control JSON, `NativeOutputPeakBytes` is the batch producer's output high
water; for full snapshots that same field holds `GetMemoryStats().AllocatedBytes`
(retained output capacity, not a full-preparation high water). These two native
counters are not directly comparable and exclude input/context/managed memory.

## Reproduction and verification

`Control.cs` is a standalone .NET8 console source. Reference the baseline or
candidate `packages/dotnet/SlopIfc/SlopIfc.csproj` from a temporary console project,
and stage the same ReleaseFast `slopifc_native.dll` beside both executables.
Compile with `BATCHES` defined for the candidate. Set
`DOTNET_TieredCompilation=0`, then run the console with a model path followed by
`default`, `reported` or `batches`. `inspect` produces the model109 coverage
comparison. Each invocation emits raw JSON; compare alternating fresh-process
runs rather than mixing two native DLLs in one process. Samples are the shared
`samples/2025_BIMfundamentals/model_190.ifc` and `model_109.ifc` corpus files.

Local correctness checks used the unchanged ReleaseSafe native dependency:
129 managed contract checks, including exact full/batch copied snapshot equality,
selection/dependency preservation, ABI layouts, strict/resource/cancel reports,
logical model close with two live iterator leases, early disposal and concurrent
pull/cancel/dispose. The managed Release build had zero warnings. Root and a
second independent reviewer found no remaining issues. Native cross-platform
execution and packaged-consumer checks remain for the .NET CI lane.
