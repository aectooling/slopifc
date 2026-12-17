/** Independent test reader; checks local and central directory structure. */
export function readStoreZip(bytes: Uint8Array): Map<string, Uint8Array> {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  const files = new Map<string, Uint8Array>()
  const decoder = new TextDecoder()
  let cursor = 0
  while (view.getUint32(cursor, true) === 0x04034b50) {
    if (view.getUint16(cursor + 8, true) !== 0) throw new Error('Expected store-only ZIP')
    const size = view.getUint32(cursor + 18, true)
    const nameLength = view.getUint16(cursor + 26, true)
    const extraLength = view.getUint16(cursor + 28, true)
    const name = decoder.decode(bytes.subarray(cursor + 30, cursor + 30 + nameLength))
    const start = cursor + 30 + nameLength + extraLength
    files.set(name, bytes.slice(start, start + size))
    cursor = start + size
  }
  const directory = cursor
  for (const [name] of files) {
    if (view.getUint32(cursor, true) !== 0x02014b50) throw new Error('Missing central directory')
    const nameLength = view.getUint16(cursor + 28, true)
    if (decoder.decode(bytes.subarray(cursor + 46, cursor + 46 + nameLength)) !== name) throw new Error('Central filename mismatch')
    const local = view.getUint32(cursor + 42, true)
    if (view.getUint32(local, true) !== 0x04034b50) throw new Error('Invalid local offset')
    if (view.getUint32(local + 14, true) !== view.getUint32(cursor + 16, true)) throw new Error('CRC mismatch')
    cursor += 46 + nameLength + view.getUint16(cursor + 30, true) + view.getUint16(cursor + 32, true)
  }
  if (view.getUint32(cursor, true) !== 0x06054b50 || view.getUint16(cursor + 10, true) !== files.size || view.getUint32(cursor + 16, true) !== directory || view.getUint32(cursor + 12, true) !== cursor - directory || cursor + 22 !== bytes.length) throw new Error('Invalid end of ZIP directory')
  return files
}
