// Compare the built WebAssembly package with cross_platform.py output.
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import assert from 'node:assert/strict'
import { createSlopIfc } from '../../../packages/wasm/dist/index.js'

const expected = JSON.parse(readFileSync(process.argv[2], 'utf8'))
const read = path => readFileSync(new URL('../../../' + path, import.meta.url))
const runtime = await createSlopIfc({ wasmBinary: read('packages/wasm/dist/slopifc.wasm') })
const model = await runtime.open(read('src/slopifc/testing/geometry.ifc.txt'), { sourceName: 'columns.ifc' })
const actual = {}
try {
  for (const outputName of Object.keys(expected)) {
    if (outputName === 'export.mtl') continue
    const options = outputName === 'faces.dxf'
      ? { format: 'dxf', dxf: { layers: 'product', geometry: 'faces', units: 'm' } }
      : outputName === 'tessellated.stp'
        ? { format: 'step', stepMode: 'tessellated' }
        : { format: outputName.split('.').at(-1) }
    const { output, sidecar } = await model.convert({ ...options, outputName })
    for (const file of [output, sidecar]) {
      if (!file) continue
      const bytes = new Uint8Array(await file.blob.arrayBuffer())
      actual[file === output ? outputName : 'export.mtl'] = createHash('sha256').update(bytes).digest('hex')
    }
  }
} finally {
  model.close()
}
assert.deepEqual(actual, expected)
console.log('All nine WebAssembly files matched the CLI')
