import type { IfcProductStructureSnapshot } from './grid-axes.js'

/** Internal worker payload. Numeric IDs already satisfy the public safe-number contract. */
export interface ProductStructureWire {
  readonly expressIDs: Float64Array
  /** NaN marks a null level. */
  readonly levelExpressIDs: Float64Array
  /** Three string-table indices per row: type entity, predefined type, type name. Zero is null. */
  readonly stringIndices: Uint32Array
  readonly strings: readonly string[]
}

export function encodeProductStructure(rows: readonly IfcProductStructureSnapshot[]): ProductStructureWire {
  const expressIDs = new Float64Array(rows.length)
  const levelExpressIDs = new Float64Array(rows.length)
  const stringIndices = new Uint32Array(rows.length * 3)
  const strings: string[] = []
  const interned = new Map<string, number>()
  const intern = (value: string | null) => {
    if (value === null) return 0
    let index = interned.get(value)
    if (index === undefined) { strings.push(value); index = strings.length; interned.set(value, index) }
    return index
  }
  rows.forEach((row, i) => {
    expressIDs[i] = row.expressID
    levelExpressIDs[i] = row.levelExpressID ?? NaN
    stringIndices[i * 3] = intern(row.typeEntity)
    stringIndices[i * 3 + 1] = intern(row.predefinedType)
    stringIndices[i * 3 + 2] = intern(row.typeName)
  })
  return { expressIDs, levelExpressIDs, stringIndices, strings }
}

export function decodeProductStructure(wire: ProductStructureWire): IfcProductStructureSnapshot[] {
  const string = (index: number) => index === 0 ? null : wire.strings[index - 1]!
  return Array.from(wire.expressIDs, (expressID, i) => ({
    expressID,
    levelExpressID: Number.isNaN(wire.levelExpressIDs[i]!) ? null : wire.levelExpressIDs[i]!,
    typeEntity: string(wire.stringIndices[i * 3]!),
    predefinedType: string(wire.stringIndices[i * 3 + 1]!),
    typeName: string(wire.stringIndices[i * 3 + 2]!),
  }))
}

export function productStructureWireBytes(wire: ProductStructureWire): number {
  return wire.expressIDs.byteLength + wire.levelExpressIDs.byteLength + wire.stringIndices.byteLength
    + wire.strings.reduce((sum, s) => sum + s.length * 2, 0)
}
