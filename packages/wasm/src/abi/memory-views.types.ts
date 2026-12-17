/** A `(pointer, element count)` pair as stored in every ABI descriptor. */
export interface Span {
  /** Byte offset into WASM linear memory. `0` together with `len === 0` means absent. */
  readonly ptr: number
  /** Element count — never a byte count. */
  readonly len: number
}

export type { ElementKind, ViewOf } from './typed-arrays.js'
