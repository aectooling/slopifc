import { readFileSync } from 'node:fs'
import { expect, it, vi } from 'vitest'
import { createSlopIfc, type EditValue, IfcEnvironmentError, IfcInvalidArgumentError } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

it('generates GlobalIds before opening a model and after closing it, matching the WASM encoder', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const seed = new Uint8Array(16).fill(7)
  const id = runtime.generateGlobalId(seed)
  expect(id).toBe('071mS71mS71mS71mS71mS7')
  expect(runtime.generateGlobalId(new Uint8Array(16))).toBe('0'.repeat(22))
  expect(runtime.generateGlobalId(new Uint8Array(16).fill(255))).toBe('3' + '$'.repeat(21))

  const model = await runtime.createModel()
  try {
    const offset = Uint8Array.from({ length: 18 }, (_, i) => i * 17).subarray(1, 17)
    const seeds = [seed, new Uint8Array(16), new Uint8Array(16).fill(255), offset]
    for (let bit = 0; bit < 128; bit++) {
      const bytes = new Uint8Array(16)
      bytes[bit >> 3] = 1 << (bit % 8)
      seeds.push(bytes)
    }
    for (const bytes of seeds) {
      expect(runtime.generateGlobalId(bytes)).toBe(model.edit.generateGlobalId(bytes))
    }
    expect(model.edit.getRevision()).toBe(0n)
  } finally {
    model.close()
  }
  expect(runtime.generateGlobalId(seed)).toBe(id)
})

it('uses fresh host entropy for each omitted seed and accepts explicit bytes without crypto', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.createModel()
  try {
    let calls = 0
    vi.stubGlobal('crypto', { getRandomValues(bytes: Uint8Array) {
      expect(bytes).toHaveLength(16)
      return bytes.fill(++calls)
    } })
    for (const n of [1, 2]) {
      expect(runtime.generateGlobalId()).toBe(model.edit.generateGlobalId(new Uint8Array(16).fill(n)))
    }
    expect(calls).toBe(2)
    vi.stubGlobal('crypto', undefined)
    for (const api of [runtime, model.edit]) {
      expect(() => api.generateGlobalId()).toThrow(IfcEnvironmentError)
      expect(() => api.generateGlobalId()).toThrow(expect.objectContaining({ code: 'missing_entropy', requiredRandomBytes: 16 }))
      expect(api.generateGlobalId(new Uint8Array(16).fill(7))).toBe('071mS71mS71mS71mS71mS7')
    }
  } finally {
    vi.unstubAllGlobals()
    model.close()
  }
})

it('rejects invalid GlobalId seeds with the same diagnostics as model.edit', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.createModel()
  try {
    for (const api of [runtime, model.edit]) {
      for (const length of [0, 15]) {
        expect(() => api.generateGlobalId(new Uint8Array(length))).toThrow(expect.objectContaining({
          code: 'insufficient_entropy', requiredRandomBytes: 16,
        }))
      }
      expect(() => api.generateGlobalId(new Uint8Array(17))).toThrow('expected 16 random bytes')
      for (const input of [null, 16, Array(16), new Uint16Array(8), new DataView(new ArrayBuffer(16))]) {
        // @ts-expect-error Exercise invalid JavaScript inputs.
        const generate = () => api.generateGlobalId(input)
        expect(generate).toThrow(IfcInvalidArgumentError)
        expect(generate).toThrow('randomBytes must be a Uint8Array')
      }
    }
  } finally {
    model.close()
  }
})

it('refuses a duplicate GlobalId at typed creation and aborts the transaction', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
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
