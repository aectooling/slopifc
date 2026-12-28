import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc } from '../src/index.js'

it('reads IFC2X3 property sets in the immutable and edited projections', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(readFileSync(new URL('../../../src/slopifc/testing/georeferencing-ifc2x3.ifc.txt', import.meta.url)))
  try {
    const report = await model.getGeoreferencing()
    expect(report.schema_supported).toBe(true)
    expect(report.operations).toHaveLength(1)
    const op = report.operations[0]!
    expect(op.status).toBe('supported')
    expect(op.crs?.name).toBe('EPSG:4095')
    const m = op.map_from_model_metres!
    expect([0, 1, 2].map(i => m[i]! * 10 + m[12 + i]!)).toEqual([651283.4, 1172346.8, 6])
    const rename = (value: string) => model.edit.transaction(tx => {
      tx.stageAttributes([{ expressID: 17, attribute: 2, value: { kind: 'string', value } }])
    })
    rename('Unrelated')
    expect((await model.getGeoreferencing()).operations).toEqual([])
    rename('ePSet_MapConversion')
    expect((await model.getGeoreferencing()).operations[0]?.map_from_model_metres).toEqual(m)
  } finally {
    model.close()
  }
})
