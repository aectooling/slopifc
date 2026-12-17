#!/usr/bin/env bun
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { options, setup, fixture, row, report } from './access-common.mjs'

const repo = resolve(dirname(fileURLToPath(import.meta.url)), '../..')
const args = options(repo, 'wasm-selection')
const { runtime, environment } = await setup(args, 'packages/wasm/src/core/entities.ts')
const rows = []
for (const count of [1_000, 2_000, 4_000, 8_000]) {
  const source = fixture(Array.from({ length: count }, (_, i) => `#${i * 2 + 1}=IFCWALL($);#${i * 2 + 2}=IFCCARTESIANPOINT((0.,0.));`).join(''))
  const model = await runtime.open(source)
  const samples = { at: [], iterator: [] }
  try {
    for (let run = args.warmup ? -1 : 0; run < args.repeat; run++) {
      // Independent fresh selections prevent indexed access from warming the iterator control.
      for (const metric of run % 2 === 0 ? ['at', 'iterator'] : ['iterator', 'at']) {
        const selection = model.getEntities().byType('IFCWALL')
        const started = performance.now()
        let sum = 0
        if (metric === 'at') {
          for (let i = 0; i < count; i++) sum += selection.at(i).getEntityIndex()
        } else {
          for (const entity of selection) sum += entity.getEntityIndex()
        }
        const elapsed = performance.now() - started
        if (sum !== count * (count - 1)) throw new Error('selection checksum mismatch')
        if (run >= 0) samples[metric].push(elapsed)
      }
    }
  } finally { model.close() }
  for (const metric of ['at', 'iterator']) rows.push(row({ id: `${count}/${metric}`, count, entity_count: count * 2, metric }, source, samples[metric]))
}
await report(args, 'access.wasm-selection', environment, {
  counts: [1000, 2000, 4000, 8000], warmup_scope: 'one unmeasured traversal per fixture and metric when --warmup is supplied',
  order: 'alternate at/iterator by round; each uses an independent fresh selection',
  timer_boundary: 'sequential .at including first cache allocation, or streaming iteration; includes entity-index checksum; creation/opening/verification excluded',
  cache_bytes_per_selected_row: 4,
}, rows)
