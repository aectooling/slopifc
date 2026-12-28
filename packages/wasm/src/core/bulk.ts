import { IfcAbiError, IfcInvalidArgumentError } from '../errors.js'
import { copyArray, editEntityId, type EditValue } from '../abi/edit-values.js'
import type { IfcMutationOptions } from './named-editor.js'

export type IfcCleanupOptions = IfcMutationOptions & { dryRun?: boolean }
export type IfcCleanupResult = {
  revision: bigint
  removedIds: bigint[]
  updatedIds: bigint[]
  created: { id: bigint; globalId: string }[]
}
type IDs = readonly (number | bigint)[]
export type IfcDropScope = { products: IDs } | { types: IDs } | 'sharedDefinition'
export type IfcTableValue = (
  | { kind: 'missing' | 'omitted' | 'derived' }
  | { kind: 'ref'; expressID: bigint }
  | { kind: 'integer'; value: bigint }
  | { kind: 'real'; value: number }
  | { kind: 'string' | 'enumeration'; value: string }
  | { kind: 'stringBytes'; bytes: Uint8Array }
  | { kind: 'binary'; bytes: Uint8Array; bitLength: bigint }
  | { kind: 'list' | 'typed'; values: IfcTableValue[] }
) & { measure?: string }
export type IfcColumnTable = { columns: IfcTableValue[][]; skipped: bigint }
const setKinds = ['properties', 'quantities', 'predefined'] as const
const propertyKinds = ['single', 'enumerated', 'list', 'bounded', 'table', 'reference', 'complex', 'quantity', 'complexQuantity', 'attribute'] as const
export type IfcTableProperty = {
  id: bigint; name: string; type: string; kind: typeof propertyKinds[number]
  values: IfcTableValue[]; members: number[]; unit: number | undefined; definedUnit: number | undefined
}
export type IfcPropertyTable = {
  products: { id: bigint; assignments: { relationshipId: bigint; typeId: bigint; set: number }[] }[]
  sets: { id: bigint; name: string; type: string; kind: typeof setKinds[number]; members: number[] }[]
  properties: IfcTableProperty[]
  units: { id: bigint; type: string; unitType: string; prefix: string; name: string }[]
  skipped: bigint
}

export const enum BulkOp { Purge, Member, Products, Types, Shared, Properties, Columns }
export function bulkIds(ids: IDs): Extract<EditValue, { kind: 'list' }> {
  return { kind: 'list', values: copyArray(ids, id => ({ kind: 'ref', expressID: editEntityId(id) })) }
}
export function columnInput(columns: readonly (string | number)[]): Extract<EditValue, { kind: 'list' }> {
  return { kind: 'list', values: copyArray(columns, (column): EditValue => {
    if (typeof column === 'string' && column.length) return { kind: 'string', value: column }
    if (typeof column === 'number' && Number.isInteger(column) && column >= 0 && column <= 0xffffffff) return { kind: 'integer', value: BigInt(column) }
    throw new IfcInvalidArgumentError('Expected an attribute name or zero-based column index')
  }) }
}

const decoder = new TextDecoder('utf-8', { ignoreBOM: true })
const none = 0xffffffff

/** Decode the fixed-width semantic rows while their WASM allocation is live. */
export function bulkOutput(view: DataView, out: number) {
  const u32 = (p: number) => view.getUint32(p, true)
  const id = (p: number) => view.getBigUint64(p, true)
  const header = id(out)
  function span(index: number, stride: number) {
    const ptr = u32(out + 8 + index * 8), length = u32(out + 12 + index * 8)
    if (ptr + length * stride > view.byteLength) throw new IfcAbiError('Bulk result outside memory')
    function rows<T>(read: (p: number) => T, first = 0, count = length): T[] {
      if (!count) return []
      if (first + count > length) throw new IfcAbiError('Invalid bulk range')
      const result = new Array<T>(count)
      for (let i = 0; i < count; ++i) result[i] = read(ptr + (first + i) * stride)
      return result
    }
    return { ptr, length, rows }
  }
  function cleanup(): IfcCleanupResult {
    return { revision: header, removedIds: span(0, 8).rows(id), updatedIds: span(1, 8).rows(id),
      created: span(2, 32).rows(p => ({ id: id(p), globalId: decoder.decode(new Uint8Array(view.buffer, p + 8, 22)) })) }
  }
  function data() {
    const values = span(0, 24), pool = span(2, 1)
    function bytes(p: number) {
      const start = u32(p), count = u32(p + 4)
      if (start + count > pool.length) throw new IfcAbiError('Invalid bulk text')
      return new Uint8Array(view.buffer, pool.ptr + start, count)
    }
    const text = (p: number) => decoder.decode(bytes(p))
    const symbols = span(1, 8).rows(text)
    function value(p: number): IfcTableValue {
      const result = payload(p)
      const measure = u32(p + 16)
      if (measure !== none) result.measure = symbols[measure]!
      return result
    }
    function payload(p: number): IfcTableValue {
      switch (u32(p + 20)) {
        case 0: return { kind: 'omitted' }
        case 1: return { kind: 'derived' }
        case 2: return { kind: 'integer', value: view.getBigInt64(p, true) }
        case 3: return { kind: 'real', value: view.getFloat64(p, true) }
        case 4: return { kind: 'string', value: text(p + 8) }
        case 5: return { kind: 'stringBytes', bytes: bytes(p + 8).slice() }
        case 6: return { kind: 'enumeration', value: text(p + 8) }
        case 7: return { kind: 'ref', expressID: id(p) }
        case 8: return { kind: 'binary', bitLength: id(p), bytes: bytes(p + 8).slice() }
        case 9: case 10: return { kind: u32(p + 20) === 9 ? 'list' : 'typed', values: values.rows(value, u32(p), u32(p + 4)) }
        case 11: return { kind: 'missing' }
        default: throw new IfcAbiError('Invalid bulk value')
      }
    }
    return { text, symbols, cells: (first: number, count: number) => values.rows(value, first, count) }
  }
  function columns(count: number, size: number): IfcColumnTable {
    const { cells } = data()
    return { skipped: header, columns: Array.from({ length: count }, (_, i) => cells(i * size, size)) }
  }
  function properties(): IfcPropertyTable {
    const { text, symbols, cells } = data()
    const assignments = span(4, 24), members = span(6, 4)
    const unit = (p: number) => u32(p) === none ? undefined : u32(p)
    const named = (p: number) => ({ id: id(p), name: text(p + 8), type: symbols[u32(p + 16)]! })
    return {
      skipped: header,
      products: span(3, 16).rows(p => ({ id: id(p), assignments: assignments.rows(
        q => ({ relationshipId: id(q), typeId: id(q + 8), set: u32(q + 20) }), u32(p + 8), u32(p + 12)) })),
      sets: span(5, 32).rows(p => ({ ...named(p), kind: setKinds[u32(p + 20)]!, members: members.rows(u32, u32(p + 24), u32(p + 28)) })),
      properties: span(7, 48).rows(p => ({ ...named(p), kind: propertyKinds[u32(p + 20)]!,
        values: cells(u32(p + 24), u32(p + 28)), members: members.rows(u32, u32(p + 32), u32(p + 36)),
        unit: unit(p + 40), definedUnit: unit(p + 44) })),
      units: span(8, 40).rows(p => ({ id: id(p), unitType: text(p + 8), prefix: text(p + 16), name: text(p + 24), type: symbols[u32(p + 32)]! })),
    }
  }
  return { cleanup, columns, properties }
}
