/**
 * Shared by copy-wasm.mjs (package dist) and examples/scripts/prepare-assets.mjs
 * (SPA public assets) so both ship the same stripped artifact.
 */
// Remove only compiler-produced DWARF custom sections. Keep the original bytes
// of code, data, linking metadata, function names and every other section.
export function withoutDwarf(bytes) {
  if (!bytes.subarray(0, 8).equals(Buffer.from([0, 97, 115, 109, 1, 0, 0, 0]))) {
    throw new Error('expected a WebAssembly v1 compiler artifact')
  }
  let cursor = 8
  function readU32(end) {
    let value = 0
    for (let index = 0; index < 5; index++) {
      if (cursor >= end) throw new Error('truncated WASM section length')
      const byte = bytes[cursor++]
      if (index === 4 && byte > 15) throw new Error('invalid WASM u32 length')
      value += (byte & 127) * 2 ** (7 * index)
      if ((byte & 128) === 0) return value
    }
    throw new Error('invalid WASM u32 length')
  }
  const kept = [bytes.subarray(0, 8)]
  while (cursor < bytes.length) {
    const start = cursor
    const id = bytes[cursor++]
    const length = readU32(bytes.length)
    const end = cursor + length
    if (end > bytes.length) throw new Error('truncated WASM section')
    let dwarf = false
    if (id === 0) {
      const nameLength = readU32(end)
      if (nameLength > end - cursor) throw new Error('truncated WASM section name')
      dwarf = bytes.toString('utf8', cursor, cursor + nameLength).startsWith('.debug_')
    }
    if (!dwarf) kept.push(bytes.subarray(start, end))
    cursor = end
  }
  return Buffer.concat(kept)
}
