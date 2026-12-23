// Node/V8, fresh instance per sample, interleaved ABBA blocks. Package must be built.
// node bench/wasm/reference-index-build.mjs before.wasm after.wasm model.ifc output.json [blocks=3]
import { readFile, writeFile } from 'node:fs/promises'
import { performance } from 'node:perf_hooks'
import assert from 'node:assert/strict'
import { instantiateSlopIfc } from '../../packages/wasm/dist/core/engine.js'
import { planMemoryLayout, readModuleMemoryInfo } from '../../packages/wasm/dist/core/wasm-module.js'

const [before, after, input, output, blocks = '3'] = process.argv.slice(2)
assert(Number.isInteger(Number(blocks)) && Number(blocks) >= 2, 'at least two ABBA blocks are required')
const binaries = await Promise.all([before, after].map(path => readFile(path)))
const modules = await Promise.all(binaries.map(bytes => WebAssembly.compile(bytes)))
const layouts = modules.map(module => planMemoryLayout(readModuleMemoryInfo(module), undefined, undefined))
const source = await readFile(input)
assert(source.byteLength > 1_000_000, 'materialize the model, not its LFS pointer')
const runs = []
for (let block = 0; block < Number(blocks); block++) for (const variant of [0, 1, 1, 0]) {
  const raw = await instantiateSlopIfc(modules[variant], layouts[variant])
  const { handle } = raw.open(source)
  const start = performance.now()
  raw.editPrepare(handle)
  const ms = performance.now() - start
  const row = { block, variant: variant ? 'after' : 'before', ms, info: raw.editIndexInfo(handle) }
  if (runs.length) for (const field of ['segmentBytes', 'deltaBytes', 'filterBytes', 'coveredTargets', 'edges', 'scannedBodies']) assert.equal(row.info[field], runs[0].info[field], field)
  runs.push(row); console.log(JSON.stringify(row))
  raw.close(handle)
}
const median = values => { const sorted = [...values].sort((a, b) => a - b); return (sorted[Math.floor((sorted.length - 1) / 2)] + sorted[Math.floor(sorted.length / 2)]) / 2 }
const summary = Object.fromEntries(['before', 'after'].map(variant => { const values = runs.filter(r => r.variant === variant).map(r => r.ms); return [variant, { samples: values.length, medianMs: median(values), minMs: Math.min(...values), maxMs: Math.max(...values) }] }))
await writeFile(output, JSON.stringify({ runtime: process.version, v8: process.versions.v8, before, after, input, order: 'ABBA', summary, runs }, null, 2) + '\n')
console.log(JSON.stringify(summary))
