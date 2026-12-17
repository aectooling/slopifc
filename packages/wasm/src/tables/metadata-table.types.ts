export interface IfcNumberColumn {
  readonly kind: 'number'
  readonly values: Float64Array
  readonly present: Uint8Array
}

export interface IfcIntegerColumn {
  readonly kind: 'integer'
  readonly values: BigInt64Array
  readonly present: Uint8Array
}

export interface IfcRefColumn {
  readonly kind: 'ref'
  readonly expressIDs: BigUint64Array
  /** `0xffffffff` where a present reference could not be resolved. */
  readonly entityIndices: Uint32Array
  readonly present: Uint8Array
}

export interface IfcUtf8Column {
  readonly kind: 'utf8'
  readonly data: Uint8Array
  /** `count + 1` entries into {@link data}. */
  readonly offsets: Uint32Array
  readonly present: Uint8Array
  get(index: number): string | undefined
}

export type IfcMetadataColumn =
  | IfcNumberColumn
  | IfcIntegerColumn
  | IfcRefColumn
  | IfcUtf8Column

/**
 * Structure-of-arrays metadata for bulk filtering, tables and analysis.
 *
 * Rows are addressed by position; {@link entityIndices} maps a row back to the
 * dense entity index shared with render data.
 */
export interface IfcMetadataTable {
  readonly count: number
  readonly entityIndices: Uint32Array
  readonly expressIDs: BigUint64Array
  readonly typeIDs: Uint16Array
  readonly columnNames: readonly string[]
  column(name: string): IfcMetadataColumn | undefined
}
