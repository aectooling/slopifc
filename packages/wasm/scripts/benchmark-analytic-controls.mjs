/** Alternate precompiled main/candidate WASM on default open/prepare workloads. */
import { readFile, writeFile, mkdir } from 'node:fs/promises'
import { createHash } from 'node:crypto'
import { performance } from 'node:perf_hooks'
import { fileURLToPath } from 'node:url'
import { dirname, resolve } from 'node:path'
import { createSlopIfc } from '../dist/index.js'
import { withoutDwarf } from './strip-dwarf.mjs'

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../../..')
const [baseline, destination = resolve(root, 'out/analytic/analytic-a1-wasm-controls.json')] = process.argv.slice(2)
if (!baseline) throw new Error('Usage: node benchmark-analytic-controls.mjs BASE_WASM [OUTPUT_JSON]')
const bytes = { base: withoutDwarf(await readFile(baseline)), candidate: withoutDwarf(await readFile(resolve(root, 'packages/wasm/dist/slopifc.wasm'))) }
const runtimes = Object.fromEntries(await Promise.all(Object.entries(bytes).map(async ([name, wasmBinary]) => [name, await createSlopIfc({ wasmBinary })])))
const pairs = Number(process.argv[4] ?? 25)
const warmups = Number(process.argv[5] ?? 3)
const report = { pairs, warmups, explicit_gc: typeof globalThis.gc === 'function', library_sha256: Object.fromEntries(Object.entries(bytes).map(([name, value]) => [name, createHash('sha256').update(value).digest('hex')])),
  binary_bytes: Object.fromEntries(Object.entries(bytes).map(([name, value]) => [name, value.length])), samples: [] }
const median = values => [...values].sort((a, b) => a - b)[Math.floor(values.length / 2)]
async function run(variant, source) {
  globalThis.gc?.()
  const start = performance.now()
  const model = await runtimes[variant].open(source)
  const opened = performance.now()
  try {
    const prepared = await model.prepare()
    const end = performance.now()
    const render = prepared.renderData
    const hash = createHash('sha256')
    for (const array of [...render.vertexChunks, ...render.indexChunks, render.instances.geometryIndices,
      render.instances.entityIndices, render.instances.matrices, render.entities.expressIDs, render.modelBounds, render.worldFromModel]) {
      hash.update(new Uint8Array(array.buffer, array.byteOffset, array.byteLength))
    }
    return { open_ms: opened - start, prepare_ms: end - opened, output_sha256: hash.digest('hex'),
      memory: model.getMemoryStats() }
  } finally { model.close() }
}
for (const sample of ['src/slopifc/testing/geometry.ifc.txt', 'samples/2025_BIMfundamentals/model_18.ifc', 'samples/2026_BIMprojects/model_1_structure.ifc']) {
  const source = await readFile(resolve(root, sample))
  const rows = { base: [], candidate: [] }
  for (let i = 0; i < warmups; i++) for (const variant of ['base', 'candidate']) await run(variant, source)
  for (let pair = 0; pair < pairs; pair++) {
    for (const variant of pair % 2 ? ['candidate', 'base'] : ['base', 'candidate']) rows[variant].push(await run(variant, source))
  }
  const medians = Object.fromEntries(Object.entries(rows).map(([variant, results]) => [variant,
    Object.fromEntries(['open_ms', 'prepare_ms'].map(key => [key, median(results.map(row => row[key]))]))]))
  const change_percent = Object.fromEntries(['open_ms', 'prepare_ms'].map(key => [key, (medians.candidate[key] / medians.base[key] - 1) * 100]))
  const hashes = new Set(Object.values(rows).flat().map(row => row.output_sha256))
  report.samples.push({ sample, rows, medians, change_percent, all_output_hashes_equal: hashes.size === 1 })
  console.log(sample, change_percent, 'matching output:', hashes.size === 1)
}
await mkdir(dirname(destination), { recursive: true })
await writeFile(destination, JSON.stringify(report, null, 2) + '\n')
