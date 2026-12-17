/** Classic, single-disk ZIP. Sizes in the central directory are authoritative for streamed entries. */
const maxEntries = 10_000
const maxEntryBytes = 32 * 1024 * 1024
const maxTotalBytes = 128 * 1024 * 1024
const maxRatio = 100
const utf8 = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true })
const encoder = new TextEncoder()
const cp437 = 'ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■ '
function check(ok: unknown, message: string): asserts ok {
  if (!ok) throw new Error('ZIP: ' + message)
}

export function zipPath(name: string): string {
  const parts = name.replaceAll('\\', '/').split('/')
  check(parts[0] && !parts.includes('..') && !name.includes('\0'), 'unsafe path')
  const path = parts.filter(p => p && p !== '.').join('/')
  check(path && !/^[a-z]:/i.test(path), 'unsafe path')
  return path + (parts.at(-1) === '' ? '/' : '')
}

const table = Uint32Array.from({ length: 256 }, (_, i) => {
  for (let bit = 0; bit < 8; bit++) i = (i >>> 1) ^ ((i & 1) ? 0xedb88320 : 0)
  return i
})
function crc32(bytes: Uint8Array) {
  let crc = 0xffffffff
  for (const b of bytes) crc = (crc >>> 8) ^ table[(crc ^ b) & 255]!
  return (crc ^ 0xffffffff) >>> 0
}

function stream(bytes: Uint8Array, chunkSize = 65536) {
  let cursor = 0
  return new ReadableStream<Uint8Array<ArrayBuffer>>({
    pull(controller) {
      if (cursor === bytes.length) return controller.close()
      const end = Math.min(cursor + chunkSize, bytes.length)
      controller.enqueue(new Uint8Array(bytes.subarray(cursor, end)))
      cursor = end
    },
  })
}
async function inflate(bytes: Uint8Array, size: number) {
  const result = new Uint8Array(size)
  const reader = stream(bytes, 4096).pipeThrough(new DecompressionStream('deflate-raw')).getReader()
  let used = 0
  try {
    for (;;) {
      const chunk = await reader.read()
      if (chunk.done) break
      check(used + chunk.value.length <= size, 'inflated data exceeds declared size')
      result.set(chunk.value, used)
      used += chunk.value.length
    }
  } finally {
    await reader.cancel()
  }
  check(used === size, 'inflated size mismatch')
  return result
}

export async function readZip(bytes: Uint8Array): Promise<Map<string, Uint8Array>> {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.length)
  const u16 = (i: number) => view.getUint16(i, true)
  const u32 = (i: number) => view.getUint32(i, true)
  let end = bytes.length - 22
  const first = Math.max(0, end - 65535)
  while (end >= first && !(u32(end) === 0x06054b50 && end + 22 + u16(end + 20) === bytes.length)) end--
  check(end >= first, 'missing end of central directory')
  const count = u16(end + 10)
  const directory = u32(end + 16)
  check(u32(end + 4) === 0 && count === u16(end + 8), 'multi-disk archive')
  check(count <= maxEntries, 'entry count limit exceeded')
  check(directory + u32(end + 12) === end, 'invalid central directory bounds')

  let cursor = directory
  let total = 0
  const records = []
  const names = new Set<string>()
  for (let i = 0; i < count; i++) {
    check(cursor + 46 <= end && u32(cursor) === 0x02014b50, 'invalid central header')
    const flags = u16(cursor + 8), method = u16(cursor + 10)
    const crc = u32(cursor + 16), packed = u32(cursor + 20), size = u32(cursor + 24)
    const nameSize = u16(cursor + 28), local = u32(cursor + 42)
    check(u16(cursor + 34) === 0 && !(flags & ~0x080e), 'unsupported flags or disk')
    check(method === 8 || method === 0, 'unsupported compression method')
    const next = cursor + 46 + nameSize + u16(cursor + 30) + u16(cursor + 32)
    check(next <= end, 'truncated central entry')
    const rawName = bytes.subarray(cursor + 46, cursor + 46 + nameSize)
    const name = zipPath(flags & 0x800 ? utf8.decode(rawName) :
      Array.from(rawName, b => b < 128 ? String.fromCharCode(b) : cp437[b - 128]).join(''))
    check(!names.has(name), 'duplicate path ' + name)
    names.add(name)
    total += size
    check(size <= maxEntryBytes && total <= maxTotalBytes, 'uncompressed size limit exceeded')
    check(size <= packed * maxRatio, 'inflation ratio limit exceeded')
    check(method !== 0 || size === packed, 'STORE size mismatch')
    check(local + 30 <= directory && u32(local) === 0x04034b50, 'invalid local header')
    check(flags === u16(local + 6) && method === u16(local + 8), 'inconsistent local flags/method')
    const data = local + 30 + nameSize + u16(local + 28)
    let limit = data + packed
    check(limit <= directory && u16(local + 26) === nameSize &&
      rawName.every((b, j) => b === bytes[local + 30 + j]), 'invalid local entry')
    if (flags & 8) {
      // A descriptor can have an optional signature. Its CRC can also equal that signature.
      const matches = (p: number) => p + 12 <= directory && u32(p) === crc && u32(p + 4) === packed && u32(p + 8) === size
      if (!matches(limit)) {
        check(limit + 4 <= directory && u32(limit) === 0x08074b50 && matches(limit + 4), 'invalid data descriptor')
        limit += 4
      }
      limit += 12
    } else {
      check(crc === u32(local + 14) && packed === u32(local + 18) && size === u32(local + 22), 'local CRC/size mismatch')
    }
    records.push({ name, method, crc, packed, size, data, local, limit })
    cursor = next
  }
  check(cursor === end, 'central directory size mismatch')
  records.sort((a, b) => a.local - b.local)
  const entries = new Map<string, Uint8Array>()
  let previousEnd = 0
  for (const record of records) {
    check(record.local >= previousEnd, 'overlapping local entries')
    previousEnd = record.limit
    const packed = bytes.subarray(record.data, record.data + record.packed)
    const value = record.method === 8 ? await inflate(packed, record.size) : new Uint8Array(packed)
    check(crc32(value) === record.crc, 'CRC32 mismatch for ' + record.name)
    entries.set(record.name, value)
  }
  return entries
}

export async function writeZip(entries: ReadonlyMap<string, Uint8Array>, { compression = 'store' }: { compression?: 'store' | 'deflate' } = {}) {
  check(entries.size <= maxEntries, 'entry count limit exceeded')
  check(compression === 'store' || compression === 'deflate', 'unsupported compression')
  const paths = new Map<string, Uint8Array>()
  let total = 0
  for (const [path, bytes] of entries) {
    const name = zipPath(path)
    check(!paths.has(name), 'duplicate path ' + name)
    total += bytes.length
    check(bytes.length <= maxEntryBytes && total <= maxTotalBytes, 'uncompressed size limit exceeded')
    paths.set(name, bytes)
  }

  const records = []
  let offset = 0, directorySize = 0
  for (const path of [...paths.keys()].sort()) {
    const value = paths.get(path)!
    const name = encoder.encode(path)
    check(name.length <= 65535 && utf8.decode(name) === path, 'invalid filename')
    let packed = value, method = 0
    if (compression === 'deflate') {
      const compressed = stream(value).pipeThrough(new CompressionStream('deflate-raw'))
      const candidate = new Uint8Array(await new Response(compressed).arrayBuffer())
      // Keep the writer's output readable under the same inflation budget.
      if (value.length <= maxRatio * candidate.length) {
        method = 8
        packed = candidate
      }
    }
    records.push({ name, packed, size: value.length, method, offset, crc: crc32(value) })
    offset += 30 + name.length + packed.length
    directorySize += 46 + name.length
  }

  const result = new Uint8Array(offset + directorySize + 22)
  const view = new DataView(result.buffer)
  const u16 = (p: number, v: number) => view.setUint16(p, v, true)
  const u32 = (p: number, v: number) => view.setUint32(p, v, true)
  let central = offset
  for (const r of records) {
    u32(r.offset, 0x04034b50)
    u32(central, 0x02014b50)
    u16(central + 4, 20)
    for (const p of [r.offset + 4, central + 6]) {
      u16(p, 20)
      u16(p + 2, 0x0800)
      u16(p + 4, r.method)
      u16(p + 8, 33) // 1980-01-01
      u32(p + 10, r.crc)
      u32(p + 14, r.packed.length)
      u32(p + 18, r.size)
      u16(p + 22, r.name.length)
    }
    result.set(r.name, r.offset + 30)
    result.set(r.packed, r.offset + 30 + r.name.length)
    u32(central + 42, r.offset)
    result.set(r.name, central + 46)
    central += 46 + r.name.length
  }
  u32(central, 0x06054b50)
  u16(central + 8, records.length)
  u16(central + 10, records.length)
  u32(central + 12, directorySize)
  u32(central + 16, offset)
  return result
}
