/** Compact value format v1 from edit/value.zig; canonical STEP stays in Zig. */
import { IfcError, IfcInvalidArgumentError, editErrorContext } from '../errors.js'
import { toExpressID } from '../core/values.js'

/** Edit IDs accept safe integer numbers or lossless u64 bigints. Zero is invalid. */
export function editEntityId(id: number | bigint): bigint {
  try {
    const normalized = toExpressID(id)
    if (normalized === 0n) throw new IfcInvalidArgumentError('entity ID must be greater than zero')
    return normalized
  } catch (error) {
    if (error instanceof IfcError) {
      error.code = 'invalid_entity_id'
      const recovery = typeof id === 'number' && Number.isInteger(id) && id > Number.MAX_SAFE_INTEGER
        ? 'Pass the original lossless ID as a bigint; do not convert an already rounded number.'
        : 'Use a positive whole-number entity ID within the unsigned 64-bit range.'
      error.message = `Invalid entity ID ${String(id)} (${typeof id}): ${id === 0 || id === 0n ? 'entity ID must be greater than zero' : typeof id === 'number' && id > Number.MAX_SAFE_INTEGER ? 'number is outside the safe integer range' : 'expected a positive whole number in the unsigned 64-bit range'}. Recovery: ${recovery}`
      error.receivedKind = typeof id
      error.expectedKind = 'positive u64 bigint or safe integer number'
    }
    return editErrorContext(error, {})
  }
}

/** Canonical write representation emitted by `toEditValue` and `copyEditValue`. */
export type EditValue =
  | { kind: 'omitted' | 'derived' }
  | { kind: 'integer'; value: bigint }
  | { kind: 'real32' | 'real64'; value: number }
  | { kind: 'boolean'; value: boolean }
  | { kind: 'logical'; value: boolean | 'unknown' }
  | { kind: 'string'; value: string; invalidUtf8?: true; rawBytes?: Uint8Array }
  | { kind: 'enumeration'; value: string }
  | { kind: 'binary'; bytes: Uint8Array; bitLength: bigint }
  | { kind: 'ref'; expressID: bigint | number }
  | { kind: 'typed'; name: string; value: EditValue }
  | { kind: 'list'; values: readonly EditValue[] }

/**
 * Value accepted by editing APIs. Accepts both canonical `EditValue` shapes and
 * read-shape `IfcValue` objects returned by `entity.get()` (`real`, `enum`,
 * `binary` with `value`/`bitLength: number`, `typed` with `typeName`/`values`).
 */
export type EditValueInput =
  | { kind: 'omitted' | 'derived' }
  | { kind: 'integer'; value: bigint }
  | { kind: 'real' | 'real32' | 'real64'; value: number }
  | { kind: 'boolean'; value: boolean }
  | { kind: 'logical'; value: boolean | 'unknown' }
  | { kind: 'string'; value: string; invalidUtf8?: boolean; rawBytes?: Uint8Array }
  | { kind: 'enum' | 'enumeration'; value: string }
  | { kind: 'binary'; bytes: Uint8Array; bitLength: bigint | number; value?: never }
  | { kind: 'binary'; value: Uint8Array; bitLength: bigint | number; bytes?: never }
  | { kind: 'ref'; expressID: bigint | number }
  | { kind: 'typed'; name: string; value: EditValueInput; typeName?: never; values?: never }
  | { kind: 'typed'; typeName: string; values: readonly EditValueInput[]; name?: never; value?: never }
  | { kind: 'list'; values: readonly EditValueInput[] }

/**
 * Copy caller arrays by index, never through their iterator, so an array
 * subclass or custom iterator cannot change which items are read.
 */
export function copyArray<T, U = T>(values: ArrayLike<T>, map?: (value: T, index: number) => U): U[] {
  const length = values.length
  const copy = new Array<U>(length)
  for (let index = 0; index < length; index++) copy[index] = map ? map(values[index]!, index) : values[index] as unknown as U
  return copy
}

/**
 * Read a caller string once, before revision checks. Objects with toString are
 * converted here; a missing or null value stays as is so validation refuses it
 * instead of writing the text 'undefined' or 'null'.
 */
export function copyText<T>(value: T): T | string {
  return value === undefined || value === null || typeof value === 'string' ? value : String(value)
}

/** Copy caller bytes. Non-views are refused rather than coerced (a number would become zero-filled bytes). */
// Intrinsic getters read a typed array's internal slots, so a subclass can't
// change the answer by overriding `buffer`, `length` or Symbol.toStringTag.
// They also work for arrays from another realm.
const typedArrayPrototype = Object.getPrototypeOf(Uint8Array.prototype) as object
const typedArrayName = Object.getOwnPropertyDescriptor(typedArrayPrototype, Symbol.toStringTag)!.get!

/** Only a real Uint8Array is accepted; a DataView or other view would be reinterpreted. */
export function copyBytes(bytes: Uint8Array, name: string): Uint8Array {
  if (typedArrayName.call(bytes) !== 'Uint8Array') throw new IfcInvalidArgumentError(`${name} must be a Uint8Array`)
  // One snapshot from internal slots: sizing and copying separately could race
  // with another worker growing a shared buffer (#370 final check, Sol).
  return new Uint8Array(bytes)
}

function invalidUtf8EditError(): IfcInvalidArgumentError {
  const error = new IfcInvalidArgumentError(
    'Cannot write a string value whose source bytes were not valid UTF-8 (lossy U+FFFD replacement). Recovery: Decode rawBytes using the source encoding (for example new TextDecoder("windows-1252").decode(value.rawBytes)) and pass the resulting string.',
  )
  error.code = 'invalid_value'
  return error
}

function normalizeBitLength(rawBits: bigint | number): bigint {
  if (typeof rawBits === 'bigint') return rawBits
  if (typeof rawBits === 'number' && Number.isSafeInteger(rawBits) && rawBits >= 0) {
    return BigInt(rawBits)
  }
  throw new IfcInvalidArgumentError('edit binary bitLength must be a non-negative bigint or safe integer')
}

function coerceWrappedEnum(wrapperName: unknown, child: EditValue): EditValue {
  if (typeof wrapperName !== 'string' || !child || typeof child !== 'object' || child.kind !== 'enumeration' || typeof child.value !== 'string') {
    return child
  }
  const upperWrapper = wrapperName.toUpperCase()
  const upperEnum = child.value.toUpperCase()
  if (upperWrapper === 'IFCBOOLEAN') {
    if (upperEnum === 'T') return { kind: 'boolean', value: true }
    if (upperEnum === 'F') return { kind: 'boolean', value: false }
  } else if (upperWrapper === 'IFCLOGICAL') {
    if (upperEnum === 'T') return { kind: 'logical', value: true }
    if (upperEnum === 'F') return { kind: 'logical', value: false }
    if (upperEnum === 'U') return { kind: 'logical', value: 'unknown' }
  }
  return child
}

/** Materialize and normalize caller-provided values (including read `IfcValue` shapes) before validation and publication. */
export function copyEditValue(value: EditValueInput, depth = 0): EditValue {
  if (value === null || typeof value !== 'object') {
    return value as unknown as EditValue
  }
  const kind = value.kind
  if (depth > 64 || (depth === 64 && (kind === 'list' || kind === 'typed'))) {
    throw new IfcInvalidArgumentError('edit value nesting exceeds 64')
  }
  switch (kind) {
    case 'typed': {
      const record = value as { name?: string; value?: EditValueInput; typeName?: string; values?: readonly EditValueInput[] }
      const rawName = record.name !== undefined ? record.name : record.typeName
      const name = copyText(rawName) as string
      let child: EditValue
      if (record.value !== undefined) {
        const copied = copyEditValue(record.value, depth + 1)
        if (copied === null || typeof copied !== 'object') {
          throw new IfcInvalidArgumentError('typed edit value child must be an edit value object')
        }
        child = copied
      } else if (record.values !== undefined) {
        const values = record.values
        if (!values || typeof values !== 'object' || typeof values.length !== 'number') {
          throw new IfcInvalidArgumentError('typed edit value must supply value or a single-element values array')
        }
        const copied = copyArray(values, item => copyEditValue(item, depth + 1))
        if (copied.length !== 1) {
          throw new IfcInvalidArgumentError(`typed edit value must wrap exactly one child value, received ${copied.length}`)
        }
        const single = copied[0]
        if (single === null || typeof single !== 'object') {
          throw new IfcInvalidArgumentError('typed edit value child must be an edit value object')
        }
        child = single
      } else {
        throw new IfcInvalidArgumentError('typed edit value must supply value or a single-element values array')
      }
      return { kind, name, value: coerceWrappedEnum(name, child) }
    }
    case 'list':
      return { kind, values: copyArray(value.values, child => copyEditValue(child, depth + 1)) }
    case 'binary': {
      const record = value as { bytes?: Uint8Array; value?: Uint8Array; bitLength: bigint | number }
      const maybeBytes = record.bytes
      const rawBytes = maybeBytes !== undefined ? maybeBytes : record.value
      return { kind, bytes: copyBytes(rawBytes as Uint8Array, 'binary edit value'), bitLength: normalizeBitLength(record.bitLength) }
    }
    case 'ref':
      return { kind, expressID: value.expressID }
    case 'omitted':
    case 'derived':
      return { kind }
    case 'string': {
      if (value.invalidUtf8 === true) throw invalidUtf8EditError()
      return { kind, value: copyText(value.value) as string }
    }
    case 'enum':
    case 'enumeration':
      return { kind: 'enumeration', value: copyText(value.value) as string }
    case 'real':
      return { kind: 'real64', value: value.value }
    case 'integer':
    case 'real32':
    case 'real64':
    case 'boolean':
    case 'logical':
      return { kind, value: value.value } as EditValue
    default:
      return { kind } as unknown as EditValue
  }
}

/**
 * Convert a read `IfcValue` (or an existing `EditValue`) into a caller-owned
 * canonical `EditValue`. Refuses strings flagged with `invalidUtf8: true`.
 */
export function toEditValue(value: EditValueInput): EditValue {
  return copyEditValue(value)
}

/** TextEncoder replaces unpaired UTF-16 surrogates; edit input must be exact. */
export function validateEditString(value: string): void {
  if (typeof value !== 'string') throw new IfcInvalidArgumentError(`edit string value must be a string, received ${value === null ? 'null' : typeof value}`)
  for (let i = 0; i < value.length; i++) {
    const unit = value.charCodeAt(i)
    if (unit >= 0xd800 && unit <= 0xdbff) {
      const low = value.charCodeAt(++i)
      if (!(low >= 0xdc00 && low <= 0xdfff)) throw new IfcInvalidArgumentError('edit string contains a lone UTF-16 surrogate')
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      throw new IfcInvalidArgumentError('edit string contains a lone UTF-16 surrogate')
    }
  }
}

const utf8 = new TextEncoder()
const maxLength = 0xffffffff

// One buffer per encoding keeps nested calls independent, even when a caller
// supplies getters. Reserve before accessing the view, since growth replaces it.
class Encoder {
  private bytes = new Uint8Array(128)
  private view = new DataView(this.bytes.buffer)
  private length = 0

  private ensure(count: number) {
    const required = this.length + count
    if (required > maxLength) throw new IfcInvalidArgumentError('edit value exceeds wasm32 byte length')
    if (required <= this.bytes.length) return
    const next = new Uint8Array(Math.max(required, Math.min(maxLength, this.bytes.length * 2)))
    next.set(this.bytes.subarray(0, this.length))
    this.bytes = next
    this.view = new DataView(next.buffer)
  }

  byte(value: number) {
    this.ensure(1)
    this.bytes[this.length++] = value
  }

  word(value: number) {
    if (!Number.isInteger(value) || value < 0 || value > maxLength) throw new IfcInvalidArgumentError('edit count/length must be u32')
    this.ensure(4)
    this.view.setUint32(this.length, value, true)
    this.length += 4
  }

  private blob(value: string) {
    validateEditString(value)
    // Prefix the UTF-8 byte count, which may differ from the UTF-16 length.
    this.ensure(4 + value.length)
    const start = this.length + 4
    const { read, written } = utf8.encodeInto(value, this.bytes.subarray(start))
    if (read === value.length) {
      this.view.setUint32(this.length, written, true)
      this.length = start + written
      return
    }
    this.length = start + written
    const tail = utf8.encode(value.slice(read))
    this.ensure(tail.length)
    this.view.setUint32(start - 4, written + tail.length, true)
    this.bytes.set(tail, start + written)
    this.length = start + written + tail.length
  }

  private integer(v: bigint, signed = false) {
    if (typeof v !== 'bigint') {
      const error = new IfcInvalidArgumentError('integer values must be bigint')
      Object.assign(error, { code: 'invalid_value', expectedKind: 'bigint', receivedKind: typeof v })
      throw error
    }
    if (v < (signed ? -(1n << 63n) : 0n) || v > (signed ? (1n << 63n) - 1n : (1n << 64n) - 1n)) throw new IfcInvalidArgumentError('edit integer is outside its 64-bit range')
    this.ensure(8)
    if (signed) this.view.setBigInt64(this.length, v, true)
    else this.view.setBigUint64(this.length, v, true)
    this.length += 8
  }

  value(value: EditValueInput, depth = 0): void {
    if (value === null || typeof value !== 'object') {
      throw new IfcInvalidArgumentError(`edit value must be an object, received ${value === null ? 'null' : typeof value}`)
    }
    if (depth > 64 || (depth === 64 && (value.kind === 'list' || value.kind === 'typed'))) throw new IfcInvalidArgumentError('edit value nesting exceeds 64')
    switch (value.kind) {
      case 'omitted': this.byte(0); break
      case 'derived': this.byte(1); break
      case 'integer': this.byte(2); this.integer(value.value, true); break
      case 'real':
      case 'real32': case 'real64': {
        this.byte(value.kind === 'real32' ? 3 : 4)
        const size = value.kind === 'real32' ? 4 : 8
        this.ensure(size)
        if (size === 4) this.view.setFloat32(this.length, value.value, true)
        else this.view.setFloat64(this.length, value.value, true)
        this.length += size
        break
      }
      case 'boolean': this.byte(5); this.byte(value.value ? 1 : 0); break
      case 'logical': this.byte(6); this.byte(value.value === 'unknown' ? 2 : value.value ? 1 : 0); break
      case 'string':
        if (value.invalidUtf8 === true) throw invalidUtf8EditError()
        this.byte(7); this.blob(value.value); break
      case 'binary': {
        const record = value as { bytes?: Uint8Array; value?: Uint8Array; bitLength: bigint | number }
        const maybeBytes = record.bytes
        const rawBytes = maybeBytes !== undefined ? maybeBytes : record.value
        const bytes = copyBytes(rawBytes as Uint8Array, 'binary edit value')
        const bits = normalizeBitLength(record.bitLength)
        if (bits < 0n || bits > 0xffffffffffffffffn || BigInt(bytes.length) !== (bits + 7n) / 8n) {
          throw new IfcInvalidArgumentError('edit binary byte count must equal ceil(bitLength / 8) for a u64 bit length')
        }
        const unused = Number((8n - bits % 8n) % 8n)
        if (unused !== 0 && (bytes[bytes.length - 1]! & ((1 << unused) - 1)) !== 0) {
          throw new IfcInvalidArgumentError('edit binary unused trailing bits must be zero')
        }
        this.byte(8); this.integer(bits)
        this.ensure(bytes.length)
        this.bytes.set(bytes, this.length)
        this.length += bytes.length
        break
      }
      case 'enum':
      case 'enumeration': this.byte(9); this.blob(value.value); break
      case 'ref': this.byte(10); this.integer(editEntityId(value.expressID)); break
      case 'typed': {
        const record = value as { name?: string; value?: EditValueInput; typeName?: string; values?: readonly EditValueInput[] }
        const name = record.name !== undefined ? record.name : record.typeName
        let child: EditValueInput
        if (record.value !== undefined) {
          child = record.value
        } else if (record.values !== undefined) {
          const values = record.values
          if (!values || typeof values !== 'object' || typeof values.length !== 'number') {
            throw new IfcInvalidArgumentError('typed edit value must supply value or a single-element values array')
          }
          if (values.length !== 1) {
            throw new IfcInvalidArgumentError(`typed edit value must wrap exactly one child value, received ${values.length}`)
          }
          child = values[0]!
        } else {
          throw new IfcInvalidArgumentError('typed edit value must supply value or a single-element values array')
        }
        this.byte(11); this.blob(name as string); this.value(child, depth + 1); break
      }
      case 'list': this.byte(12); this.word(value.values.length); for (const child of value.values) this.value(child, depth + 1); break
      default: throw new IfcInvalidArgumentError(`unknown edit value kind '${String((value as { kind: unknown }).kind)}'`)
    }
  }
  finish() {
    return this.bytes.subarray(0, this.length)
  }
}
export function encodeEditValue(value: EditValueInput): Uint8Array {
  try { const encoder = new Encoder(); encoder.value(value); return encoder.finish() }
  catch (error) { return editErrorContext(error, {}) }
}
/** Entity tuple: count + v1 values; tuple is excluded from container depth. */
export function encodeEditAttributes(values: readonly EditValueInput[]): Uint8Array {
  try {
    const encoder = new Encoder(); encoder.word(values.length)
    for (const value of values) encoder.value(value)
    return encoder.finish()
  } catch (error) { return editErrorContext(error, {}) }
}
