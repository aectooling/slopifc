#!/usr/bin/env bun
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { options, setup, fixture, row, report } from './access-common.mjs'

const repo = resolve(dirname(fileURLToPath(import.meta.url)), '../..')
const args = options(repo, 'wasm-aggregate')
const { runtime, environment } = await setup(args, 'packages/wasm/src/core/decode-value.ts')
const rows = []
for (const count of [1_000, 2_000, 4_000, 8_000]) {
  const source = fixture('#1=IFCWALL((' + Array.from({ length: count }, (_, i) => `#${i + 2}`).join(',') + '));')
  const model = await runtime.open(source)
  const samples = []
  try {
    for (let run = args.warmup ? -1 : 0; run < args.repeat; run++) {
      const entity = model.getEntities().at(0)
      const started = performance.now()
      const value = entity.get(0)
      const elapsed = performance.now() - started
      if (value.kind !== 'list' || value.values.length !== count ||
        value.values.some((item, i) => item.kind !== 'ref' || item.expressID !== BigInt(i + 2))) throw new Error('aggregate mismatch')
      if (run >= 0) samples.push(elapsed)
    }
  } finally { model.close() }
  rows.push(row({ id: String(count), count, metric: 'decode' }, source, samples))
}
await report(args, 'access.wasm-aggregate', environment, {
  counts: [1000, 2000, 4000, 8000], warmup_scope: 'one unmeasured decode per fixture when --warmup is supplied',
  timer_boundary: 'complete reference aggregate decode; entity lookup/opening/verification excluded',
}, rows)
