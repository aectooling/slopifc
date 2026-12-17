import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'
import { createSlopIfc, type IfcEditInspection } from '@aectooling/slopifc-wasm'
import { editFixture } from '../../e2e/edit-fixture-data'
import { createEditStore, inspectionFields } from '../stores/edit-store'
import { createViewerStore } from '../stores/viewer-store'
import type { LoadedIfc } from '../types'
import { ABSENT_FIELD, ledgerValue, netChanges, valueFromKey } from './change-ledger'
import { editValueKey } from './edit-values'

const encode = (text: string) => new TextEncoder().encode(text)
const wasmBinary = readFileSync(new URL('../../../../packages/wasm/dist/slopifc.wasm', import.meta.url))
const ids = [100, 4294967396]
const scalar = (value: string) => ({ kind: 'string' as const, value })
/** STEP records by ID: the raw text of each DATA statement, strings intact. */
function stepRecords(bytes: Uint8Array) {
  const text = new TextDecoder('latin1').decode(bytes)
  const data = text.slice(text.indexOf('\nDATA;') + 6, text.lastIndexOf('ENDSEC;'))
  const records = new Map<number, string>()
  let start = 0, quoted = false
  for (let i = 0; i < data.length; i++) {
    // A doubled quote toggles twice: the string stays open.
    if (data[i] === "'") quoted = !quoted
    else if (!quoted && data[i] === ';') {
      const record = data.slice(start, i + 1).trim(), id = /^#(\d+)\s*=/.exec(record)?.[1]
      expect(id, `unparsed statement ${record}`).toBeDefined()
      records.set(Number(id), record); start = i + 1
    }
  }
  return records
}

describe('net-change ledger against actual saved IFC files', () => {
  it.each([17, 2027])('matches independently reopened save diffs through randomized edits, undo, redo and saved exports (seed %s)', async seed => {
    let random = seed
    const next = (n: number) => { random = (Math.imul(random, 1664525) + 1013904223) >>> 0; return random % n }
    const runtime = await createSlopIfc({ wasmBinary })
    const source = encode(editFixture), session = await runtime.openSession(source, { worker: false })
    const snapshot = await session.prepareSnapshot({ render: false })
    const model = { name: 'random.ifc', session, snapshot, levels: [], grids: [], instances: [] } as unknown as LoadedIfc
    const workspace = createViewerStore()
    workspace.setState({ models: [{ id: 'a', model } as never], activeModelId: 'a', model })
    let baselineBytes = source
    const store = createEditStore(workspace)
    await store.getState().enter('a')
    const remember = async (id: number) => {
      const data = await session.inspectEdit(id), fields = inspectionFields(id, data)
      store.getState().remember('a', fields.fields, fields.scopes, fields.descriptors)
      return data
    }
    const readSaved = async (bytes: Uint8Array) => {
      const reopened = await runtime.openSession(bytes, { worker: false })
      const owned = await reopened.prepareSnapshot({ render: false })
      try {
        await reopened.enterEditing()
        return await Promise.all(ids.map(id => reopened.inspectEdit(id)))
      } finally { owned.dispose(); reopened.dispose() }
    }
    const sourceRecords = stepRecords(source)
    expect(sourceRecords.size).toBe(editFixture.match(/^#\d+\s*=/gm)!.length)
    let baseline = await readSaved(baselineBytes)
    const opened = baseline
    const fieldsOf = (data: IfcEditInspection, id: number) => Object.fromEntries(Object.entries(inspectionFields(id, data).fields).filter(([key]) => !key.startsWith('set:')))
    try {
      for (let step = 0; step < 120; step++) {
        const action = next(12), id = ids[next(ids.length)], data = await remember(id)
        if (action < 3) {
          const name = action === 0 ? 'Name' : 'Description', field = data.identity.find(field => field.name === name)!
          const value = scalar(next(3) === 0 ? name === 'Name' ? id === 100 ? 'Column one' : 'Column two' : '' : `value-${next(5)}`)
          await store.getState().commit([{ expressID: id, attribute: field.attribute, value }], { [`${id}:${name}`]: editValueKey(value) })
        } else if (action < 6) {
          const property = data.properties.find(property => property.name === (action === 5 ? 'Finish' : 'FireRating'))!
          const all = action === 4, value = { kind: 'typed' as const, name: action === 5 ? 'IFCTEXT' : 'IFCLABEL', value: scalar(next(3) === 0 ? action === 5 ? 'Paint' : 'REI 90' : `rating-${next(4)}`) }
          await store.getState().property([{ products: [BigInt(id)], propertySet: BigInt(property.set), property: BigInt(property.property), scope: all ? 'shared-definition' : 'products', value }], { [`${id}:${property.setName}:${property.name}`]: editValueKey(value), ...(all ? { [`set:${property.set}:${property.name}`]: editValueKey(value) } : {}) }, undefined, property.source)
        } else if (action === 6 && store.getState().documents.a.cursor) await store.getState().undo()
        else if (action === 7 && store.getState().documents.a.cursor < store.getState().documents.a.history.length) await store.getState().redo()
        else if (action === 8) {
          // Move the saved point as an acknowledged Export IFC does.
          const written = await session.saveBuffered({ expectedRevision: store.getState().documents.a.revision })
          await session.markSaved(written.token)
          await session.releaseSave(written.token)
          await store.getState().markExportSaved(model, written.revision)
          expect(store.getState().documents.a.savedAt).toBeDefined()
          baselineBytes = written.bytes.slice()
          baseline = await readSaved(baselineBytes)
        }
        else if (action === 9) await store.getState().addSet({ products: [BigInt(id)], name: `Review_${step}`, properties: [{ name: 'Phase', value: { kind: 'typed', name: 'IFCLABEL', value: scalar(`stage-${next(4)}`) } }] })
        else if (action === 10) await store.getState().clearHistory()
        const saved = await session.saveBuffered()
        const doc = store.getState().documents.a
        // Every record the core does not list as changed since open is
        // byte-identical in the exported file (the deleted receipt's check).
        const touched = new Set((await session.getEditLedger('original')).records.map(record => Number(record.expressID)))
        const savedRecords = stepRecords(saved.bytes)
        for (const [id, record] of sourceRecords) if (!touched.has(id)) expect(savedRecords.get(id), `seed ${seed}, step ${step}, untouched #${id}`).toBe(record)
        const actual = await readSaved(saved.bytes)
        await session.releaseSave(saved.token)
        // Reference is an independent parse of the downloaded baseline and the
        // current saved file, not the editor's cached values or history.
        for (const sinceOpen of [false, true]) {
          const reference = new Map<string, [string, string]>()
          for (let i = 0; i < ids.length; i++) {
            const before = fieldsOf((sinceOpen ? opened : baseline)[i], ids[i]), after = fieldsOf(actual[i], ids[i])
            for (const key of new Set([...Object.keys(before), ...Object.keys(after)])) if (before[key] !== after[key]) reference.set(key, [before[key] ?? ABSENT_FIELD, after[key] ?? ABSENT_FIELD])
          }
          const represented = new Map<string, [string, string]>()
          for (const row of netChanges(sinceOpen ? { ...doc, savedValues: doc.originalValues } : doc).filter(row => row.kind === 'value')) {
            for (const product of row.productIDs ?? [row.expressID]) represented.set(`${product}:${row.setName ? `${row.setName}:` : ''}${row.field}`, [row.before, row.after])
          }
          expect([...represented].sort(), `seed ${seed}, step ${step}, action ${action}, sinceOpen ${sinceOpen}`).toEqual([...reference].sort())
        }
      }
    } finally { snapshot.dispose(); session.dispose() }
  }, 60_000)

  it('roundtrips wrappers and 64-bit integers without rounding', () => {
    const value = { kind: 'typed' as const, name: 'IFCINTEGER', value: { kind: 'integer' as const, value: 9007199254740993n } }
    expect(valueFromKey(editValueKey(value))).toEqual(value)
    expect(ledgerValue(editValueKey(value))).toBe('9007199254740993')
  })
})
