// Exercise the public JS binding against the native geometry coverage results.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { createSlopIfc } from '../../../packages/wasm/dist/index.js'

const [web, gni] = process.argv.slice(2)
if (!web || !gni) throw new Error('Expected web-ifc and GNI corpus directories')
const wasmBinary = readFileSync(new URL('../../../packages/wasm/dist/slopifc.wasm', import.meta.url))
const engine = await createSlopIfc({ wasmBinary })
const records = readFileSync(new URL('geometry.jsonl', import.meta.url), 'utf8').trim().split('\n')
const rows = records.map(line => JSON.parse(line))
const models = rows.filter(r => /kleine_Wohnung|ISSUE_129_|ifcbridge-model01|Viadotto Acerno|model_[12]_arc/.test(r.model))
assert.equal(models.length, 6)
for (const row of models) {
  const dir = row.model.startsWith('model_') ? gni : web
  const model = await engine.open(readFileSync(join(dir, row.model)))
  try {
    for (const format of ['obj', 'glb']) {
      const geometry = { diagnostics: 'best_effort', diagnosticCapacity: 100000 }
      const result = await model.convert({ format, geometry })
      const { counts, truncated, failure } = result.report
      assert.equal(truncated, false)
      assert.equal(failure, null)
      assert.equal(counts.products.failed, 0)
      assert.equal(counts.occurrences.failed_items, 0)
      assert.equal(counts.exported_products, row[format].after.objects)
      assert.equal(counts.occurrences.emitted_items, row[format].after.items.emitted_items)
      console.log(row.model, format, result.output.byteLength, counts.exported_products)
    }
  } finally {
    model.close()
  }
}
