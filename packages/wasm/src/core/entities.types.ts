import type { IfcValue } from './values.types.js'

/**
 * A lazy view of one IFC entity.
 *
 * Nothing is materialised until a getter is called; the package never builds a
 * JavaScript object per entity while iterating or projecting.
 */
export interface IfcEntity {
  /** Stable zero-based row slot; edits can leave inactive gaps. */
  getEntityIndex(): number
  getExpressID(): bigint
  getTypeID(): number
  getTypeName(): string
  getAttributeCount(): number

  get(indexOrName: number | string): IfcValue
  getString(indexOrName: number | string): string | undefined
  /** Lossless 64-bit integer access. */
  getInteger(indexOrName: number | string): bigint | undefined
  /**
   * Real values, and integers that fit in the safe range. An unsafe integer
   * throws `IfcIntegerRangeError` instead of losing precision.
   */
  getNumber(indexOrName: number | string): number | undefined
  getRef(indexOrName: number | string): IfcEntity | undefined
  /** A JavaScript-owned copy of the source line; never a parser-data view. */
  rawLine(): Uint8Array
}

/**
 * A WASM-side selection that stays unmaterialised until it is iterated.
 */
export interface IfcEntitySelection extends Iterable<IfcEntity> {
  getCount(): number
  has(expressID: bigint | number): boolean
  at(index: number): IfcEntity
  /**
   * Express IDs of every match, in entity-row order, as a fresh caller-owned
   * array: a `Uint32Array` when every returned ID fits in 32 bits (including
   * empty selections and edited models), and a `BigUint64Array` only when an
   * ID exceeds `0xffffffff`.
   */
  expressIDs(): Uint32Array | BigUint64Array
}

export interface IfcEntityStore extends Iterable<IfcEntity> {
  /** Look up by IFC Express ID. Numbers must be non-negative safe integers. */
  get(expressID: bigint | number): IfcEntity | undefined
  /** Look up by dense entity index — the render-data join key. */
  at(entityIndex: number): IfcEntity | undefined
  /**
   * Look up by GlobalId, as native `find_element_by_guid` does: only types
   * that carry a GlobalId count, a query that is not 22 UTF-8 bytes never
   * matches, and of duplicates the last record in STEP output order wins.
   */
  byGuid(guid: string): IfcEntity | undefined
  byType(
    type: string,
    options?: { includeSubtypes?: boolean },
  ): IfcEntitySelection
  /**
   * Express IDs of every live entity, in slot order, as a fresh caller-owned
   * array: a `Uint32Array` when every ID fits in 32 bits, and a `BigUint64Array`
   * only when an ID exceeds `0xffffffff`.
   */
  expressIDs(): Uint32Array | BigUint64Array
}
