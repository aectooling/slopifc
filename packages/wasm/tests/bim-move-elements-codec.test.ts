import { expect, it } from 'vitest'
import { encodeEditValue, type EditValue } from '../src/abi/edit-values.js'
import { bimEditor } from '../src/core/bim-authoring.js'
import type { IfcModel, IfcMoveElementsResult } from '../src/index.js'
import { isSessionEditRead, sessionEditMethods } from '../src/snapshot/session-edit.js'
import { dispatchSessionEdit } from '../src/snapshot/session-edit-dispatch.js'

it('copies the session request and sends opcode 27 with lossless refs, three reals and no entropy', async () => {
  const large = (1n << 64n) - 1n
  const list = (...values: EditValue[]): EditValue => ({ kind: 'list', values })
  const ref = (expressID: bigint): EditValue => ({ kind: 'ref', expressID })
  const real = (value: number): EditValue => ({ kind: 'real64', value })
  const request = list(
    { kind: 'integer', value: 27n },
    list(list(ref(large), ref(5n)), list(real(1), real(-2), real(0.5))),
  )
  const edit = bimEditor((command, payload, options) => {
    expect(command).toBe(true)
    expect(options).toEqual({ expectedRevision: 7n })
    expect(encodeEditValue(payload())).toEqual(encodeEditValue(request))
    return { revision: 8n, fields: [[large, 5n], [[22n, 5n, 11n], [23n, large, 12n]]] }
  }, () => { throw new Error('Unexpected entropy request') })
  const session = sessionEditMethods(async call => {
    await Promise.resolve()
    expect(isSessionEditRead(call.method)).toBe(false)
    return dispatchSessionEdit({ edit } as IfcModel, structuredClone(call))
  })
  const ids = [large, 5]
  const by: [number, number, number] = [1, -2, 0.5]
  const options = { expectedRevision: 7n }
  const pending = session.moveElements({ ids, by }, options)
  ids.reverse()
  by.fill(0)
  options.expectedRevision = 0n
  const result: IfcMoveElementsResult = await pending
  expect(result).toEqual({
    revision: 8n, ids: [large, 5n],
    parted: [
      { relationId: 22n, movedId: 5n, outsideId: 11n },
      { relationId: 23n, movedId: large, outsideId: 12n },
    ],
  })
})

it('refuses lossy, out-of-range or coerced element IDs before calling the native command', () => {
  const edit = bimEditor((_command, payload) => {
    payload()
    throw new Error('Unexpected native call')
  }, () => { throw new Error('Unexpected entropy request') })
  for (const id of [0, -1n, 1.2, Number.MAX_SAFE_INTEGER + 1, 1n << 64n, '17', true, null]) {
    expect(() => edit.moveElements({ ids: [id as never], by: [0, 0, 0] }))
      .toThrowError(expect.objectContaining({ code: 'invalid_entity_id' }))
  }
})
