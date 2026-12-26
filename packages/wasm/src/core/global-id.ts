import { entropyBytes } from './entropy.js'

const alphabet = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$'

/** Match edit/properties.zig globalId without instantiating a model or its WASM memory. */
export function generateGlobalId(randomBytes?: Uint8Array): string {
  const bytes = entropyBytes(16, randomBytes)
  // Four leading zero bits followed by 128 big-endian bits form 22 six-bit digits.
  let buffer = 0, bits = 4
  let id = ''
  for (const byte of bytes) {
    buffer = (buffer << 8) | byte
    bits += 8
    while (bits >= 6) {
      bits -= 6
      id += alphabet[(buffer >>> bits) & 63]
    }
  }
  return id
}
