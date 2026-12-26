# Memory limits for TypeScript transforms

Pass `memoryLimitBytes` in the second argument to `planTransform` on a model
or session. It accepts an integer from 1 through 4,294,967,295 bytes. The
default is **96 MiB** (100,663,296 bytes). Invalid values throw
`IfcInvalidArgumentError` before planning starts.

```ts
const plan = await target.planTransform(
  { kind: 'merge', donor },
  { memoryLimitBytes: 256 * 1024 * 1024 },
)
try {
  if (plan.conflict) throw new Error(plan.conflict.kind)
  console.log(plan.outputRows, plan.scratchPeakBytes, plan.pinnedBytes)
  await target.writeTransform(plan, chunk => output.write(chunk))
} finally {
  await plan.release()
}
```

Each plan keeps its own `plan.memoryLimitBytes` for planning, reading report
pages and every write. Raising the limit allocates no memory up front.
Release the plan when finished to free its retained data.

For merges, the limit covers both input snapshots' metadata (`pinnedBytes`),
three 1 MiB relay buffers and target scratch, including staged donor rows,
the retained plan and the output chunk. `scratchPeakBytes` includes the
relay reservation and excludes pins. Writing stages the donor again, so a
plan that just fits may need a smaller `chunkBytes` when writing.
Extract and strip use the same option for scratch and count their single
snapshot separately. The limit does not cap total process memory, loaded
models, allocator overhead or output retained by the sink.

Check `IfcTransformError.reason` to decide what to do next.

- `MemoryLimit` means the plan exceeded its configured capacity. The message
  gives the limit in bytes. Plan again with a larger limit or smaller inputs.
  If a write fails, check `incomplete` and discard any partial output before
  retrying.
- `OutOfMemory` means an allocation failed independently of the plan budget.
  Check the runtime's `maximumMemoryPages` and available WASM memory.
  Raising the plan limit cannot increase the wasm32 address space.
