import { afterEach, describe, expect, it, vi } from 'vitest'
import type { LoadedIfc, ViewerInstance, ViewerModel } from '../types'
import { elementClass, elementMatches, findElements, warmElementIndex } from './element-index'

const instance = (expressID: number, category: string): ViewerInstance => ({
  key: `${expressID}:0`, expressID, entityIndex: 0, category, levelExpressID: null, geometryIndex: 0, instanceIndex: 0,
  minElevation: 0, maxElevation: 1, minX: 0, maxX: 1, minZ: 0, maxZ: 1, opacity: 1,
})

/** A metadata table of three products: Name and GlobalId columns. */
const GUID = '2O2Fr$t4X7Zf8NOew3FLOH'
const rows = [[12, 'Core wall', GUID], [120, 'Door 12', '0aBcDeFgHiJkLmNoPqRsTu'], [7, 'Column', '3xYz']] as const
/** A UTF-8 metadata column as the snapshot holds it: one byte pool, offsets and a present flag per row. */
function utf8(values: readonly string[]) {
  const bytes = values.map(value => new TextEncoder().encode(value))
  const offsets = new Uint32Array(bytes.length + 1)
  bytes.forEach((value, row) => { offsets[row + 1] = offsets[row]! + value.length })
  const data = new Uint8Array(offsets[bytes.length]!)
  bytes.forEach((value, row) => data.set(value, offsets[row]!))
  return { kind: 'utf8', data, offsets, present: new Uint8Array(bytes.length).fill(1), get: (row: number) => values[row] }
}
const column = (index: 1 | 2) => utf8(rows.map(row => row[index]))
function fixture() {
  const model = {
    instances: [instance(12, 'IFCWALL'), instance(120, 'IFCDOOR'), instance(7, 'IFCCOLUMN'), instance(9, 'IFCSLAB')],
    levels: [], grids: [],
    rooms: [{ expressID: 50, name: 'G01 · Shop', levelExpressID: null, focusable: true }, { expressID: 51, name: 'G02 · Gone', levelExpressID: null, focusable: true }],
    unavailableIDs: new Set([9, 51]),
    liveIdentity: new Map([[7, { Name: 'Renamed column' }]]),
    snapshot: { metadata: { count: rows.length, expressIDs: rows.map(row => row[0]), column: (name: string) => name === 'Name' ? column(1) : name === 'GlobalId' ? column(2) : undefined } },
  } as unknown as LoadedIfc
  return { model, entry: { id: 'm', model } as ViewerModel }
}
const { model, entry } = fixture()
const ids = (query: string, limit?: number) => findElements([entry], {}, query, limit).shown.map(ref => ref.expressID)

/** A clock that stays put for `looks` reads, then jumps past any deadline: the slice runs out part way. */
function clockFor(looks: number) {
  let reads = 0
  vi.spyOn(performance, 'now').mockImplementation(() => reads++ < looks ? 0 : 1e9)
}
afterEach(() => { vi.restoreAllMocks(); vi.useRealTimers() })

describe('element index', () => {
  it('finds products and rooms, without deleted products', () => {
    expect(ids('#')).toEqual([12, 120, 7, 50])
    expect(ids('#9')).toEqual([])
  })

  it('matches name and #id in the tree, and class and GlobalId in the palette', () => {
    expect(elementMatches(model, undefined, new Map(), 12, 'ifcwall')).toBe(false)
    expect(ids('ifcwall')).toEqual([12])
    expect(ids('ifcdoor')).toEqual([120])
    expect(ids('2o2fr$t4')).toEqual([12])
    expect(ids('shop')).toEqual([50])
  })

  it('looks up #id and a whole GlobalId instead of scanning; three characters of a GlobalId match nothing', () => {
    expect(ids('#12')).toEqual([12])
    expect(ids('#9')).toEqual([])
    expect(ids(GUID)).toEqual([12])
    expect(findElements([entry], {}, GUID).total).toBe(1)
    expect(ids('2o2')).toEqual([])
    expect(ids('2o2f')).toEqual([12])
  })

  it('puts an exact id first, then names that start with the query, and counts past the limit', () => {
    expect(ids('12')).toEqual([12, 120])
    expect(ids('door')).toEqual([120])
    expect(ids('col')).toEqual([7])
    const broad = findElements([entry], {}, '#', 2)
    expect(broad.shown).toHaveLength(2)
    expect(broad.total).toBe(4)
    expect(broad.all().map(ref => ref.expressID)).toEqual([12, 120, 7, 50])
  })

  it('reads live names over the file, and ranks by them', () => {
    expect(ids('renamed')).toEqual([7])
    // Only #120's live name starts with the query: it ranks first, though #12 comes first in the model.
    const doc = { values: { '12:Name': JSON.stringify({ kind: 'string', value: 'A lift shaft' }), '120:Name': JSON.stringify({ kind: 'string', value: 'Lift door' }) } } as never
    expect(findElements([entry], { m: doc }, 'lift').shown.map(ref => ref.expressID)).toEqual([120, 12])
  })

  it('follows an identity an edit publishes in place, and the old name stops matching', () => {
    const { model, entry } = fixture()
    expect(findElements([entry], {}, 'core').shown.map(ref => ref.expressID)).toEqual([12])
    // edit-store adds to the live map in place: the property resolver holds the same map.
    model.liveIdentity!.set(12, { Name: 'Beam B1', GlobalId: '0zzzzzzzzzzzzzzzzzzzzz' })
    expect(findElements([entry], {}, 'beam').shown.map(ref => ref.expressID)).toEqual([12])
    expect(findElements([entry], {}, 'core').total).toBe(0)
    expect(elementMatches(model, undefined, new Map(), 12, 'core')).toBe(false)
    expect(elementMatches(model, undefined, new Map(), 12, 'beam')).toBe(true)
    expect(findElements([entry], {}, '0zzzzzzzzzzzzzzzzzzzzz').shown.map(ref => ref.expressID)).toEqual([12])
    expect(findElements([entry], {}, GUID).total).toBe(0)
  })

  it('leaves out a room that is no longer available', () => {
    const { entry } = fixture()
    expect(findElements([entry], {}, 'gone').total).toBe(0)
    expect(findElements([entry], {}, '#51').total).toBe(0)
  })

  it('searches what is built while the index fills, says so, binds Select all to that result, and finds the rest once warm', async () => {
    // 3000 products: three are lifts, at metadata rows 10, 1500 and 2500.
    const count = 3000
    const names = Array.from({ length: count }, (_, row) => [10, 1500, 2500].includes(row) ? `Lift ${row}` : `Filler ${row}`)
    const model = {
      instances: names.map((_, row) => instance(row + 1, 'IFCWALL')), levels: [], grids: [], rooms: [], unavailableIDs: new Set(), liveIdentity: new Map(),
      snapshot: { metadata: { count, expressIDs: names.map((_, row) => row + 1), column: (name: string) => name === 'Name' ? utf8(names) : undefined } },
    } as unknown as LoadedIfc
    const entry = { id: 'big', model } as ViewerModel
    // The slice runs out mid-work: its start, 12 steps of 256 products, then 6 of names (rows up to 1535) fit.
    clockFor(19)
    const early = findElements([entry], {}, 'lift')
    vi.restoreAllMocks()
    expect(early).toMatchObject({ total: 2, indexing: true })
    vi.useFakeTimers()
    const ready = vi.fn()
    warmElementIndex([entry], ready)
    await vi.runAllTimersAsync()
    expect(ready).toHaveBeenCalled()
    // The search runs again once warm and finds all three; the earlier result's Select all still means its two.
    expect(findElements([entry], {}, 'lift')).toMatchObject({ total: 3, indexing: false })
    expect(early.all().map(ref => ref.expressID)).toEqual([11, 1501])
  })

  it('follows a scene refresh: an authored product has its class and is found by it', () => {
    const { model, entry } = fixture()
    expect(elementClass(model, 300)).toBe('')
    // viewer-scene-refresh assigns new arrays onto the same model object.
    Object.assign(model, { instances: [...model.instances, instance(300, 'IFCWINDOW')], liveIdentity: new Map([[300, { Name: 'New window', GlobalId: '1abcdefghijklmnopqrstu' }]]) })
    expect(elementClass(model, 300)).toBe('IfcWindow')
    expect(findElements([entry], {}, 'ifcwindow').shown.map(ref => ref.expressID)).toEqual([300])
    expect(findElements([entry], {}, 'new window').shown.map(ref => ref.expressID)).toEqual([300])
    expect(findElements([entry], {}, '1abcdefghijklmnopqrstu').shown.map(ref => ref.expressID)).toEqual([300])
  })
})
