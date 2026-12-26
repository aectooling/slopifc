import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc, type EditValue } from '../src/index.js'

it('refuses a duplicate GlobalId at typed creation and aborts the transaction', async () => {
  const runtime = await createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })
  const model = await runtime.createModel({ schema: 'IFC4X3_ADD2' })
  try {
    const value = model.edit.generateGlobalId(new Uint8Array(16).fill(7))
    const GlobalId: EditValue = { kind: 'string', value }
    const omitted: EditValue = { kind: 'omitted' }
    const duplicate = expect.objectContaining({
      code: 'duplicate_global_id', attributeIndex: 0, attributeName: 'GlobalId',
      receivedKind: value, message: expect.stringContaining(value),
    })
    expect(() => model.edit.transaction(tx => {
      tx.createTyped('IfcGroup', { GlobalId })
      tx.createTypedAt(tx.reserveIds(1), 'IfcGroup', [GlobalId, omitted, omitted, omitted, omitted])
    })).toThrow(duplicate)
    expect(model.edit.getRevision()).toBe(0n)
    const id = model.edit.createTyped('IfcGroup', { GlobalId })
    expect(() => model.edit.createTyped('IfcWall', { GlobalId })).toThrow(duplicate)
    expect(model.edit.getRevision()).toBe(1n)
    expect(model.getEntities().get(id)?.getString('GlobalId')).toBe(value)
    model.edit.undo()
    expect(model.edit.createTyped('IfcWall', { GlobalId })).toBeGreaterThan(id)
  } finally {
    model.close()
  }
})
