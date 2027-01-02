// Run one conversion per Node process. Measure before digesting the result.
import { readFileSync } from 'node:fs'
import { createHash } from 'node:crypto'
import { createSlopIfc } from '../../../packages/wasm/dist/index.js'
const [path, format] = process.argv.slice(2)
const runtime = await createSlopIfc({
  wasmBinary: readFileSync(new URL('../../../packages/wasm/dist/slopifc.wasm', import.meta.url)),
})
const model = await runtime.open(readFileSync(path), { sourceName: 'model.ifc' })
try {
  const afterOpenKiB = process.resourceUsage().maxRSS
  const geometry = format === 'ifc' || format === 'json' ? {} : { geometry: { diagnostics: 'best_effort' } }
  const result = await model.convert({ format, outputName: 'export.' + format, ...geometry })
  const afterExportKiB = process.resourceUsage().maxRSS
  const files = result.sidecar ? [result.output, result.sidecar] : [result.output]
  const hashes = []
  for (const file of files) {
    const hash = createHash('sha256')
    for await (const chunk of file.blob.stream()) hash.update(chunk)
    hashes.push(hash.digest('hex'))
  }
  console.log(JSON.stringify({ format, afterOpenKiB, afterExportKiB, bytes: result.output.byteLength, hashes }))
} finally {
  model.close()
}
