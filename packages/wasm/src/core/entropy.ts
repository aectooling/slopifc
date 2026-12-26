import { copyBytes } from '../abi/edit-values.js'
import { IfcEnvironmentError, IfcInvalidArgumentError, namedEditError } from '../errors.js'

/** Some edit helpers let the core validate a caller-supplied pool of variable size. */
export function randomPoolBytes(length: number, supplied?: Uint8Array): Uint8Array {
  if (supplied !== undefined) return copyBytes(supplied, 'randomBytes')
  const bytes = new Uint8Array(length)
  if (length > 0) {
    const crypto = globalThis.crypto
    if (typeof crypto?.getRandomValues !== 'function') {
      throw Object.assign(new IfcEnvironmentError('Host crypto.getRandomValues is unavailable. Supply randomBytes explicitly.'), {
        code: 'missing_entropy' as const, requiredRandomBytes: length,
      })
    }
    for (let offset = 0; offset < bytes.length; offset += 65536) crypto.getRandomValues(bytes.subarray(offset, offset + 65536))
  }
  return bytes
}

export function entropyBytes(length: number, input?: Uint8Array, exact = true): Uint8Array {
  // Validate the snapshot, so subclasses cannot fake the length.
  const bytes = randomPoolBytes(length, input)
  if (input !== undefined) {
    if (exact && bytes.length < length) namedEditError('insufficient_entropy', `Need at least ${length} random bytes`,
      { requiredRandomBytes: length }, 'Supply the requested number of random bytes or omit randomBytes for automatic entropy.')
    if (exact ? bytes.length !== length : bytes.length % 16 !== 0) throw new IfcInvalidArgumentError(`expected ${length} random bytes`)
  }
  return bytes
}
