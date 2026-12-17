# Grasshopper WP1 data benchmark

Measured 2026-11-08 on Windows, Rhino 8.36.26296.17001, .NET 8.0.33, Release.
Single samples with fresh semantic caches and warm file I/O; no geometry. Component
latencies include worker scheduling and GH publication. Picker coverage is excluded:
it starts only when the menu opens, on a separate cancellable worker.

`model_2_arc.ifc` is 105,747,040 bytes and has **589 IfcProducts**. The synthetic
fixture has **16,384 walls plus one storey**, with distinct property sets and
relationships. It does not establish a 10k-product real-model result.

| Property Value latency (ms) | Real: 589 products | Synthetic: 16,385 products |
| --- | ---: | ---: |
| Cold first semantic key | 2624.25 | 1707.46 |
| Warm second semantic key | 46.03 | 121.51 |
| Second Property Value component, same elements | 45.99 | 106.12 |
| Name only, before any semantic request | 29.98 | 76.36 |

The first key is `Pset_WallCommon.IsExternal` (44 / 16,384 found). The warm
second key is `Pset_WallCommon.LoadBearing` in the real model and
`Pset_WallCommon.Length` in the synthetic model (44 / 16,384 found). The second
component requests IsExternal again. Name finds 589 / 16,385 values and performs
**zero semantic queries**. Both warm semantic scenarios have **zero cache misses**,
including every synthetic wall, and perform no native extraction or JSON parsing.

Cold first-key phase timings (Stopwatch, ms; exclude scheduling/publication):

| Phase | Real | Synthetic |
| --- | ---: | ---: |
| Native lazy index + extraction + JSON encoding | 293.19 | 122.71 |
| Managed JSON decode (owned batch document) | 1497.30 | 844.72 |
| Managed row parsing + cache insertion | 790.21 | 585.58 |
| Managed key matching + selected Goo copy | 17.57 | 77.03 |

The native context constructor itself is below 1 ms; its relation index is lazy.
A separate fresh-model missing-ID query builds that index without expanding
properties: **58.84 / 12.19 ms**, excluding file open. This is an index
probe, including a tiny missing-row extraction/JSON decode, rather than an exact
subtraction from the first-key run. JSON decoding and managed row construction
dominate the cold request. Avoidable managed work removed: the complete DOM clone,
full-row copies for internal key/coverage consumers, repeated per-product project
unit parsing, and repeated qualified-key string construction. Public rows and
selected output Goo remain caller-owned. Native JSON encoding is included in the
native phase; the transient owned UTF-8 copy is included in managed decoding.

The shared session cache uses weighted LRU eviction with a **192 MiB estimated
retained-memory budget**, without an element-count cap. Conservative estimates
include cache bookkeeping, row/Goo storage, qualified keys and UTF-16 strings.
These runs retain **88.34 / 19.45 MiB**. Current request arrays, GH
outputs, transient JSON batches and the native index are separate working memory.
Parsing/individual native calls cannot be interrupted; cancellation is checked
between calls, batches and rows. All IFC work and coverage enumeration run on
workers. Event-pump gaps include GC/JIT and GH publication, not viewport frame rate.

Reproduce after staging the native runtime; raw JSON stays in ignored `raw/`:

```powershell
New-Item -ItemType Directory -Force docs/benchmarks/grasshopper-wp1/raw
dotnet run --project packages/dotnet/SlopIfc.Grasshopper.Tests -c Release -- --rhino "C:/Program Files/Rhino 8/System" --benchmark data --benchmark-file samples/2026_BIMprojects/model_2_arc.ifc --benchmark-output docs/benchmarks/grasshopper-wp1/raw/model_2_arc.json
dotnet run --project packages/dotnet/SlopIfc.Grasshopper.Tests -c Release -- --rhino "C:/Program Files/Rhino 8/System" --benchmark data-stress --benchmark-output docs/benchmarks/grasshopper-wp1/raw/synthetic-16384.json
```

Validation: 101,022 managed binding checks, 18 managed Rhino checks, and 368
Grasshopper host checks. Host regressions cover conflicting containment/type and
aggregate parents, inherited ambiguity, identical repeated parents, per-element
assignment conflicts, bare-key qualified candidates, lazy coverage/placeholder,
include-type input serialization, input disappearance/menu cancellation, closed
model menus, mutation isolation, >2,048 cached elements and warm reuse. Adversarial
self-review covered lifetime/threading, stale callbacks, cancellation, cache
ownership/budget accounting, null/tree alignment, ambiguity and benchmark boundaries.
