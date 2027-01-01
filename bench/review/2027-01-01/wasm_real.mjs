// Compare the same JS binding with two Zig builds. Run after building packages/wasm.
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { basename } from 'node:path'
import { createSlopIfc } from '../../../packages/wasm/dist/index.js'

const [before, after, ...paths] = process.argv.slice(2)
if (!paths.length) throw new Error('Expected before.wasm after.wasm and at least one IFC file')
const engines = await Promise.all([before, after].map(file =>
  createSlopIfc({ wasmBinary: readFileSync(file) }),
))

async function signature(file) {
  if (!file) return undefined
  const bytes = new Uint8Array(await file.blob.arrayBuffer())
  assert.equal(file.byteLength, bytes.length)
  return { name: file.name, bytes: bytes.length, sha256: createHash('sha256').update(bytes).digest('hex') }
}

for (const path of paths) {
  const data = readFileSync(path)
  const reference = new Map()
  for (const [i, engine] of engines.entries()) {
    const model = await engine.open(data)
    try {
      for (const format of ['json', 'obj', 'glb']) {
        const geometry = format === 'json' ? undefined : {
          diagnostics: 'best_effort',
          diagnosticCapacity: 100000,
        }
        const result = await model.convert({ format, geometry })
        if (geometry) assert.equal(result.report?.truncated, false)
        const record = {
          output: await signature(result.output),
          sidecar: await signature(result.sidecar),
          stats: result.stats,
          report: result.report,
        }
        if (i === 0) reference.set(format, record)
        else {
          assert.deepStrictEqual(record, reference.get(format), basename(path) + ' ' + format)
          console.log(basename(path), format, record.output.bytes, record.output.sha256)
        }
      }
    } finally {
      model.close()
    }
  }
}
