# Session cache controls

JavaScript session caches keep selected-element results, shared property
definitions and materials. The default still retains entries until disposal.
For a long-lived session, callers can clear them explicitly or choose a limit:

```ts
const session = await runtime.openSession(source, { maxCacheEntries: 256 })
const snapshot = await session.prepareSnapshot()
const selected = await session.getElementData(expressID)
await session.clearCache()
// selected remains owned and valid; future queries can decode it again.
snapshot.dispose()
session.dispose()
```

`maxCacheEntries` is an optional non-negative safe integer. The element cache
shares one limit across plain and `{ includeContext: true }` reads; each variant
of an Express ID occupies a separate entry. Definitions and materials each have
one cache per variant, and the limit applies separately to every such cache.
For example, a limit of 256 allows at most 256 element entries in total, plus
256 plain definitions, 256 context definitions, 256 plain materials and 256
context materials. Context caches are created lazily. Eviction follows insertion
order within each cache, and hits do not change that order. Zero disables these
entry caches; there is no global LRU or reduced default limit. Each variant's
small project-unit map stays cached until clearing or disposal. The standalone
`createElementDataResolver` accepts the same cap as its optional third argument
for its definition/material caches and exposes `clearCache()`.

Limits count entries, not bytes. Caller-held snapshots, in-flight requests,
native parser/index storage, WASM memory and GPU resources are separate.
Eviction cannot invalidate a snapshot. A low limit can increase repeated decoding
when the working selection set is larger than the cap. With caching disabled,
repeated concurrent requests are no longer coalesced by the element cache.

Call `clearCache()` after preparation and await it before inspecting counts. The
local session orders earlier resolutions before the clear and later resolutions
after it. Worker sessions send the operation through the existing ordered worker
queue. Earlier requests still complete with owned results. Old replies cannot
restore stale cache metrics, and a failed older request cannot remove a newer
request for the same ID. Clearing also releases cached project units; hit/miss
counters remain cumulative for the session lifetime.

The profile and performance controls are recorded alongside this change. On the
initial 5,000-element synthetic controls, repeated selection retained a stable
entry count and disposal returned JavaScript heap near its prior level. Unique
definitions retained about 7.4 MB in warm load cycles. Node heap measurements
after explicit GC are estimates of total JavaScript heap, not exact cache bytes
or browser heap measurements. Existing browser CI continues to exercise actual
load/unload, picking, clipping and worker disposal.
