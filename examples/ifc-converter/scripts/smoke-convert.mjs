// Run after building packages/wasm. Accepts materialized IFC paths; never fetches LFS data.
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { basename } from 'node:path'
import { createSlopIfc } from '../../../packages/wasm/dist/index.js'

const paths = process.argv.slice(2)
if (paths.length === 0) throw new Error('Usage: node scripts/smoke-convert.mjs model.ifc [more.ifc ...]')
const runtime = await createSlopIfc({
  wasmBinary: await readFile(new URL('../../../packages/wasm/dist/slopifc.wasm', import.meta.url)),
})
for (const path of paths) {
  const bytes = await readFile(path)
  assert(!bytes.subarray(0, 80).toString().startsWith('version https://git-lfs.github.com/spec/v1'), `${path} is an LFS pointer`)
  const result = await runtime.convert(new File([bytes], basename(path)), {
    format: 'obj', geometry: { scopes: ['building'], subtractOpenings: true, diagnostics: 'best_effort' },
  })
  assert(result.report)
  assert.equal(result.report.failure, null)
  assert(result.stats.exported > 0)
  assert.match(await result.output.blob.text(), /^f /m)
  assert.equal(result.stats.attempted, result.stats.exported + result.stats.skipped)
  const c = result.report.counts
  assert.equal(c.attempted_products, Object.values(c.products).reduce((sum, count) => sum + count, 0))
  assert.deepEqual(result.stats, { attempted: c.attempted_products, exported: c.exported_products, skipped: c.skipped_products })
  console.log(JSON.stringify({ model: basename(path), bytes: result.output.byteLength, stats: result.stats, products: c.products, fallbacks: c.fallback_count }))
}
