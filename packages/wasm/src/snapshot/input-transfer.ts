import { IfcInvalidArgumentError } from '../errors.js'
import type { IfcSource } from '../core/runtime.types.js'

const bufferByteLength = Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, 'byteLength')!.get!
const typedArrayName = Object.getOwnPropertyDescriptor(
  Object.getPrototypeOf(Uint8Array.prototype), Symbol.toStringTag,
)!.get!

export function isArrayBuffer(value: unknown): boolean {
  try {
    bufferByteLength.call(value)
    return true
  } catch { return false }
}

function isBlob(value: unknown): value is Blob {
  if (typeof Blob === 'undefined') return false
  try {
    Object.getOwnPropertyDescriptor(Blob.prototype, 'size')!.get!.call(value)
    return true
  } catch { return false }
}

export function requireAttached(buffer: ArrayBuffer): void {
  try { new Uint8Array(buffer) }
  catch { throw new IfcInvalidArgumentError('transferInput requires an attached input buffer') }
}

/** Full buffers transfer ownership; slices copy only their visible bytes. */
export function workerInput(source: IfcSource, transfer = false): { source: IfcSource; transfer: ArrayBuffer[] } {
  if (!transfer) return { source, transfer: [] }
  // Intrinsic brand checks accept foreign-window values without trusting a
  // caller-provided Symbol.toStringTag or a realm-specific constructor.
  if (isArrayBuffer(source)) {
    const buffer = source as ArrayBuffer
    // Constructing a view also rejects already detached buffers.
    requireAttached(buffer)
    return { source: buffer, transfer: [buffer] }
  }
  if (ArrayBuffer.isView(source)) {
    if (typedArrayName.call(source) !== 'Uint8Array' || !isArrayBuffer(source.buffer)) {
      throw new IfcInvalidArgumentError('transferInput requires an ArrayBuffer-backed Uint8Array')
    }
    requireAttached(source.buffer as ArrayBuffer)
    const bytes = source.byteOffset === 0 && source.byteLength === source.buffer.byteLength
      ? source : new Uint8Array(source)
    return { source: bytes, transfer: [bytes.buffer as ArrayBuffer] }
  }
  if (isBlob(source)) return { source, transfer: [] }
  throw new IfcInvalidArgumentError('transferInput requires ArrayBuffer, Uint8Array, File or Blob')
}
