# JavaScript session cache controls

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/session-caches/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

Base: PR195 `a91b3b2448674aa9a3f0ced24d83302c4c89c0ce`.
Candidate runtime: `38633e4`.
Both JavaScript packages use the same unchanged parent-checkout WASM binary,
5,410,685 bytes, SHA256
`97f962a59b5194527b9305e47ea7e03489ad64965f9b10614f73ab7967453ef3`.
This isolates JavaScript cache behavior; no native code or ABI changed. Node runs
on the same Windows Ryzen AI MAX+395 host as the earlier roadmap controls.

## Default-path controls

The timing driver uses three warmups and 25 alternating paired samples, one
runtime per JavaScript package, and explicit GC outside the measured interval.
Each sample selects 5,000 products with distinct property definitions, followed
by 15,000 cache hits. Opening, native preparation and output hashing are excluded.
All decoded-output hashes and native memory counters agree between the packages.

| Run | 5,000 cold selections | 15,000 hot selections |
|---|---:|---:|
| Initial base → candidate | 88.582 → 91.423 ms (+3.21%) | 1.274 → 1.303 ms (+2.27%) |
| Reversed package/runtime load order | 88.067 → 88.038 ms (-0.03%) | 1.288 → 1.256 ms (-2.43%) |

The initial cold difference did not repeat after reversing load order. Individual
initial cold samples ranged 74.58–96.83 ms for base and 76.71–113.32 ms for the
candidate. Both runs are retained; these controls do not establish zero overhead.
No speculative specialization or default-cache reduction was added.

## Retention and clearing

Each retention run uses three load/unload cycles and three selection passes over
5,000 products. Separate fixtures share one definition or have 5,000 definitions.
The harness retains no returned snapshots. Node heap readings follow explicit GC
and are estimates of total JavaScript heap, not exact cache payload bytes or
browser heap measurements. Input, native/WASM storage and GPU allocations are
separate.

In the final unique-definition cycle, the default candidate retained about
7.33 MB above its prepared JavaScript heap; the optional 128-entry cap retained
about 0.34 MB. Explicit clearing reduced the default heap from 13.10 to 5.96 MB,
with all three entry counts zero and project units released. Repeated queries
without new selections and repeated load/unload cycles did not show continuing
growth.

The cap has a deliberate hit-rate cost on this full working-set scan: default
element hits/misses are 10,000/5,000; cap128 has 0/15,000. With one shared
definition, its 14,999/1 definition hit/miss count remains high even under the
cap. Limits stay opt-in, apply independently to the three named caches, and do
not bound a caller's retained snapshots or in-flight request storage.

## Reproduction and verification

Build both JavaScript packages with their normal package commands and reuse the
same WASM binary. Run `default_timing.mjs` with `SLOPIFC_BASE`, `SLOPIFC_CAND` and
`SLOPIFC_OUTPUT`; the reversed control reverses runtime/package load order only.
Run `retention.mjs` with `SLOPIFC_LIBRARY` and `SLOPIFC_OUTPUT`; optionally set
`SLOPIFC_CACHE_LIMIT=128`. Use Node `--expose-gc` on an idle host. Raw files retain
the source and binary hashes, individual samples and full counters.

TypeScript checking, all 190 WASM tests, package build/contents, installed Node
and TypeScript consumers, Vite bundling and all three example consumer typechecks
passed. Two independent adversarial reviews are clean. The worker regression
executes the production dispatcher and real WASM over an in-process structured
clone transport; actual browser lifecycle coverage remains in PR195's CI lane.
The consumer checker initially hit a pre-existing encoded Windows short-path
problem; rerunning with an ordinary long temporary path passed. That script fix
is tracked separately from cache behavior.
