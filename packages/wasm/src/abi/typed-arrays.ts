/** Single source of truth for WASM view element kinds and JS typed arrays. */
type TypedArrayByKind = {
  u8: Uint8Array
  u16: Uint16Array
  u32: Uint32Array
  i64: BigInt64Array
  u64: BigUint64Array
  f32: Float32Array
  f64: Float64Array
}

export type ElementKind = keyof TypedArrayByKind
export type ViewOf<K extends ElementKind> = TypedArrayByKind[K]
export type AnyTypedArray = TypedArrayByKind[ElementKind]

export type TypedArrayConstructor = {
  [K in ElementKind]: new (length: number) => TypedArrayByKind[K]
}[ElementKind]
