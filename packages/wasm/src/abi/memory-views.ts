import { IfcAbiError, IfcClosedModelError } from '../errors.js'
import type { ElementKind, Span, ViewOf } from './memory-views.types.js'

export type { ElementKind, Span, ViewOf } from './memory-views.types.js'

export const BYTES_PER_ELEMENT: Readonly<Record<ElementKind, number>> = {
  u8: 1,
  u16: 2,
  u32: 4,
  i64: 8,
  u64: 8,
  f32: 4,
  f64: 8,
}

const CONSTRUCTORS = {
  u8: Uint8Array,
  u16: Uint16Array,
  u32: Uint32Array,
  i64: BigInt64Array,
  u64: BigUint64Array,
  f32: Float32Array,
  f64: Float64Array,
} as const satisfies {
  [K in ElementKind]: new (
    buffer: ArrayBufferLike,
    byteOffset?: number,
    length?: number,
  ) => ViewOf<K>
}

export function isAbsent(span: Span): boolean {
  return span.ptr === 0 && span.len === 0
}

/**
 * A read-only window onto a sealed model's linear memory.
 *
 * The buffer identity is captured on construction. Every view creation
 * re-checks it, so a `memory.grow()` that slipped past the sealing contract is
 * reported as an ABI error instead of silently handing out detached arrays.
 */
export class SealedMemory {
  readonly buffer: ArrayBuffer
  #detached = false

  constructor(
    buffer: ArrayBuffer,
    private readonly reread?: () => ArrayBuffer,
  ) {
    this.buffer = buffer
  }

  /** Revoke guarded access. Borrowed WASM buffers are detached separately by the owner. */
  detach(): void {
    this.#detached = true
  }

  get isDetached(): boolean {
    return this.#detached || this.buffer.byteLength === 0
  }

  assertUsable(): void {
    // An explicit close wins. Otherwise a replaced buffer means memory grew
    // behind the sealing contract; its old buffer is detached too, so check
    // replacement before treating a zero-length buffer as closed.
    if (this.#detached) {
      throw new IfcClosedModelError()
    }
    const current = this.reread?.()
    if (current !== undefined && current !== this.buffer) {
      throw new IfcAbiError(
        'WASM linear memory was replaced while sealed views were alive',
      )
    }
    if (this.buffer.byteLength === 0) {
      throw new IfcClosedModelError()
    }
  }

  /**
   * Create a typed-array view over a descriptor span.
   *
   * Validates alignment and bounds; `expectedLength` is checked when the
   * descriptor's counts imply one.
   */
  view<K extends ElementKind>(
    kind: K,
    span: Span,
    what: string,
    expectedLength?: number,
  ): ViewOf<K> {
    this.assertUsable()
    const size = BYTES_PER_ELEMENT[kind]
    if (span.ptr === 0 && span.len > 0) {
      throw new IfcAbiError(`${what}: null pointer with ${span.len} elements`)
    }
    if (expectedLength !== undefined && span.len !== expectedLength) {
      throw new IfcAbiError(
        `${what}: expected ${expectedLength} elements, descriptor declares ${span.len}`,
      )
    }
    if (span.ptr % size !== 0) {
      throw new IfcAbiError(
        `${what}: pointer ${span.ptr} is not ${size}-byte aligned`,
      )
    }
    const end = span.ptr + span.len * size
    if (span.ptr < 0 || span.len < 0 || end > this.buffer.byteLength) {
      throw new IfcAbiError(
        `${what}: span [${span.ptr}, ${end}) is outside linear memory of ${this.buffer.byteLength} bytes`,
      )
    }
    const Ctor = CONSTRUCTORS[kind]
    return new Ctor(this.buffer, span.ptr, span.len) as ViewOf<K>
  }

  /**
   * Like {@link view}, but returns `undefined` for an absent span. Used for
   * optional columns such as geometry bounds.
   */
  optionalView<K extends ElementKind>(
    kind: K,
    span: Span,
    what: string,
    expectedLength?: number,
  ): ViewOf<K> | undefined {
    if (isAbsent(span)) return undefined
    return this.view(kind, span, what, expectedLength)
  }
}

/** True when a previously exposed view no longer references live memory. */
export function isViewDetached(view: ArrayBufferView): boolean {
  return view.byteLength === 0
}

/** Decode a borrowed UTF-8 span into a JavaScript string. */
const decoder = new TextDecoder('utf-8', { fatal: false })
// Building short strings from char codes beats TextDecoder's per-call
// overhead (GlobalIds are 22 bytes); past about 32 bytes TextDecoder wins.
const ASCII_FAST_MAX = 32

export function decodeUtf8Range(
  data: Uint8Array,
  start: number,
  end: number,
  textDecoder: TextDecoder = decoder,
): string {
  const len = end - start
  if (len === 0) return ''
  if (len <= ASCII_FAST_MAX) {
    let out = ''
    let i = start
    const end4 = end - 3
    while (i < end4) {
      const b0 = data[i]!
      const b1 = data[i + 1]!
      const b2 = data[i + 2]!
      const b3 = data[i + 3]!
      if ((b0 | b1 | b2 | b3) >= 0x80) {
        return textDecoder.decode(data.subarray(start, end))
      }
      out += String.fromCharCode(b0, b1, b2, b3)
      i += 4
    }
    while (i < end) {
      const b = data[i]!
      if (b >= 0x80) return textDecoder.decode(data.subarray(start, end))
      out += String.fromCharCode(b)
      i += 1
    }
    return out
  }
  return textDecoder.decode(data.subarray(start, end))
}

export function decodeUtf8(bytes: Uint8Array): string {
  return decodeUtf8Range(bytes, 0, bytes.length)
}

/**
 * Read one entry out of a UTF-8 pool addressed by a `count + 1` offset array.
 */
export function readPooledString(
  data: Uint8Array,
  offsets: Uint32Array,
  index: number,
): string | undefined {
  if (index < 0 || index + 1 >= offsets.length) return undefined
  const start = offsets[index]!
  const end = offsets[index + 1]!
  if (end < start || end > data.length) {
    throw new IfcAbiError(
      `utf8 pool offsets [${start}, ${end}) at index ${index} are out of range for ${data.length} bytes`,
    )
  }
  return decodeUtf8Range(data, start, end)
}
