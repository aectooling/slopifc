// Reuse one parsed model. Check output before releasing each Blob.
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { createSlopIfc } from '../../../packages/wasm/dist/index.js'

const [path, wasm] = process.argv.slice(2)
const runtime = await createSlopIfc({ wasmBinary: readFileSync(wasm) })
const model = await runtime.open(readFileSync(path), { sourceName: 'model.ifc' })
try {
  const openPages = model.getMemoryStats().wasmPagesCurrent
  const pages = []
  const hashes = {}
  for (let pass = 0; pass < 5; pass++) {
    const round = {}
    for (const format of ['obj', 'dxf', 'step']) {
      const result = await model.convert({
        format,
        outputName: 'export.' + format,
        geometry: { diagnostics: 'best_effort' },
      })
      round[format] = model.getMemoryStats().wasmPagesCurrent
      const digests = []
      for (const file of result.sidecar ? [result.output, result.sidecar] : [result.output]) {
        const hash = createHash('sha256')
        for await (const chunk of file.blob.stream()) hash.update(chunk)
        digests.push(hash.digest('hex'))
      }
      if (pass === 0) hashes[format] = digests
      else assert.deepEqual(digests, hashes[format])
    }
    pages.push(round)
  }
  console.log(JSON.stringify({ openPages, pages, hashes }))
} finally {
  model.close()
}
