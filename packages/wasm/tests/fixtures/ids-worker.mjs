import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createSlopIfc } from '../../dist/index.js'
import { compileIds } from '../../dist/ids/index.js'

const data = new URL('../../../../testdata/ids/', import.meta.url)
const xml = await readFile(new URL('walls.ids', data), 'utf8')
const wasmBinary = await readFile(new URL('../../dist/slopifc.wasm', import.meta.url))
const runtime = await createSlopIfc({ wasmBinary })
const source = await readFile(new URL('IFC4.ifc.txt', data))
const reports = []
for (const worker of [false, true]) {
  const session = await runtime.openSession(source, { worker })
  try {
    const result = await session.runIds(compileIds(xml))
    assert.equal(result.verdict, 'pass')
    // Separate model owners have separate pin stamps.
    const { stamp, ...content } = result
    reports.push(JSON.stringify(content))
  } finally {
    session.dispose()
  }
}
assert.equal(reports[0], reports[1])

const { benchmarkInputs } = await import('./ids-benchmark.mjs')
const bench = benchmarkInputs(source.toString().replaceAll('\r\n', '\n'), xml)
const compiled = compileIds(bench.program)
const session = await runtime.openSession(new TextEncoder().encode(bench.source), { worker: false })
try {
  const times = []
  for (let i = 0; i < 7; i++) {
    const start = performance.now()
    const report = await session.runIds(compiled)
    times.push(performance.now() - start)
    assert.equal(report.verdict, 'pass')
    assert.equal(report.specifications.length, 20)
    assert.ok(report.specifications.every((s) => s.passedCount === 1000))
  }
  const warm = times.slice(1).sort((a, b) => a - b)
  const median = (warm[2] + warm[3]) / 2
  console.log('WASM cold ' + times[0].toFixed(3) + ' ms, warm median ' + median.toFixed(3) + ' ms')
  assert.ok(median < 50)
} finally {
  session.dispose()
}
