/**
 * The shared workload every engine performs, and the helpers that keep the
 * three implementations honest.
 *
 * ## The file workflow
 *
 * 1. **init** — after worker imports have loaded, construct the API and
 *    compile/instantiate WASM where applicable.
 * 2. **parse** — turn the file bytes into a queryable model.
 * 3. **extract** — enumerate every `IfcProduct` instance (subtypes included)
 *    and read three attributes off each one: its IFC class, `GlobalId` and
 *    `Name`, accumulating a per-class histogram along the way.
 * 4. **point** — repeatedly perform a deterministic sample of Express-ID
 *    lookups and read the same three fields from every result.
 * 5. **typeQuery** — repeatedly query common and seeded long-tail exact product
 *    types, consuming every matching ID.
 * 6. **editPrepare** — prepare an editable model handle from the post-query
 *    state (reopening after `prepare()` sealing for slopifc, constructing
 *    `StoreEditor` for ifc-lite, or resolving high-water ID / OwnerHistory for
 *    web-ifc).
 * 7. **editRename** — rename `Name` on a deterministic sample of products
 *    (up to `EDIT_RENAME_COUNT`).
 * 8. **editPset** — attach one shared five-property `IfcPropertySet` to a
 *    deterministic product set (up to `EDIT_PSET_COUNT`), using collision-free
 *    GUIDs and a shared OwnerHistory policy across adapters. When two or more
 *    products exist, one shared control product is excluded from both edits.
 * 9. **save** — serialize the complete edited model to ISO-10303-21 STEP bytes.
 *
 * Query validation/warm-up, building the deterministic plans, capturing
 * baseline verification fields, round-trip verification of the saved bytes,
 * sorting, hashing, building the sample table, counting total entities and
 * disposal happen outside timers.
 */

import type { QueryTotals, SampleRow, TypeCount } from './protocol'

/** The root class enumerated by the workload. */
export const PRODUCT_ROOT = 'IFCPRODUCT'

/** Attributes read off each product during the timed `extract` phase. */
export const PRODUCT_ATTRIBUTES = ['GlobalId', 'Name'] as const

/** Rows shipped back for the proof-of-work table. */
export const SAMPLE_ROWS = 12

/** Histogram rows rendered before the "+N more" fold. */
export const HISTOGRAM_ROWS = 10

/** Fixed operation budget so every engine and measured run does equal work. */
export const POINT_QUERY_COUNT = 2_048

/** Number of present exact product classes sampled for the type workload. */
export const TYPE_QUERY_CLASS_COUNT = 12

/** Common classes model UI filters; the remaining slots cover the long tail. */
export const TYPE_QUERY_COMMON_COUNT = 8

/** Minimum steady-state sample window for each query workload. */
export const QUERY_BENCHMARK_MIN_MS = 250

/** Maximum number of products renamed in the attribute-edit phase. */
export const EDIT_RENAME_COUNT = 1_000

/** Maximum number of products attached to the shared property set. */
export const EDIT_PSET_COUNT = 5_000

/** Prefix for the deterministic property set authored by the pset edit phase. */
export const BENCH_PSET_NAME = 'Pset_IfcBenchWrite'

/** Fixed STEP header timestamp so exports stay deterministic. */
export const BENCH_STEP_TIMESTAMP = '20260101T000000'
export const BENCH_ISO_TIMESTAMP = '2026-01-01T00:00:00Z'

const IFC_GUID_ALPHABET =
  '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$'

export type BenchPropertyIfcType =
  | 'IfcLabel'
  | 'IfcInteger'
  | 'IfcLengthMeasure'
  | 'IfcBoolean'
  | 'IfcText'

export interface BenchPropertySpec {
  readonly name: string
  readonly ifcType: BenchPropertyIfcType
  readonly value: string | number | boolean
}

export const BENCH_PSET_PROPERTIES: readonly BenchPropertySpec[] = [
  { name: 'Phase', ifcType: 'IfcLabel', value: 'Review' },
  { name: 'Count', ifcType: 'IfcInteger', value: 7 },
  { name: 'Length', ifcType: 'IfcLengthMeasure', value: 1.25 },
  { name: 'Approved', ifcType: 'IfcBoolean', value: true },
  { name: 'Note', ifcType: 'IfcText', value: 'IFC bench write' },
]

export interface PointQuery {
  expressId: number
}

export interface TypeQuery {
  type: string
  includeSubtypes: boolean
}

export interface QueryPlan {
  points: PointQuery[]
  types: TypeQuery[]
}

export interface RenameEdit {
  expressId: number
  newName: string
}

export interface EditPlan {
  /** Shared untouched control product Express ID (`null` when `< 2` products). */
  controlId: number | null
  /** Deterministic products to rename (sorted ascending by expressId). */
  renames: RenameEdit[]
  /** Deterministic products attached to `psetName` (sorted ascending). */
  psetTargets: number[]
  /** Collision-resistant deterministic property set name for this source file. */
  psetName: string
  /** 32-byte deterministic entropy (`[0..16)` pset GUID, `[16..32)` rel GUID). */
  psetRandomBytes: Uint8Array
  /** Expected 22-character IFC GlobalId for the new `IfcPropertySet`. */
  psetGuid: string
  /** Expected 22-character IFC GlobalId for the new `IfcRelDefinesByProperties`. */
  relGuid: string
}

export interface QueryCycleResult extends QueryTotals {
  /** A consumed value that keeps every query result observable to the runtime. */
  checksum: number
}

let querySink = 0

/** Repeat complete deterministic cycles until the measurement is long enough. */
export function measureQueryCycles(
  cycle: () => QueryCycleResult,
  minimumMs = QUERY_BENCHMARK_MIN_MS,
): QueryTotals {
  const totals: QueryTotals = {
    pointLookups: 0,
    typeQueries: 0,
    typeMatches: 0,
  }
  let checksum = querySink
  const started = performance.now()
  do {
    const result = cycle()
    totals.pointLookups += result.pointLookups
    totals.typeQueries += result.typeQueries
    totals.typeMatches += result.typeMatches
    checksum = mix(checksum, result.checksum)
    if (
      result.pointLookups === 0 &&
      result.typeQueries === 0 &&
      result.typeMatches === 0
    ) {
      break
    }
  } while (performance.now() - started < minimumMs)
  querySink = checksum
  return totals
}

function mix(seed: number, value: number): number {
  let next = (seed ^ value) >>> 0
  next = Math.imul(next ^ (next >>> 16), 0x7feb352d)
  next = Math.imul(next ^ (next >>> 15), 0x846ca68b)
  return (next ^ (next >>> 16)) >>> 0
}

function mixString(seed: number, text: string): number {
  let state = mix(seed, text.length)
  for (let index = 0; index < text.length; index += 1) {
    state = mix(state, text.charCodeAt(index))
  }
  return state
}

function nextRandom(state: number): number {
  let next = state || 0x9e3779b9
  next ^= next << 13
  next ^= next >>> 17
  next ^= next << 5
  return next >>> 0
}

/** Deterministic 22-character IFC GlobalId from a positive integer index. */
export function benchGuid(index: number): string {
  return String(index).padStart(22, '0')
}

/**
 * Encode 16 big-endian bytes into a valid 22-character IFC GlobalId
 * (matching buildingSMART base-64 encoding and `slopifc`'s `globalId`).
 */
export function encodeIfcGuid(bits: Uint8Array): string {
  let value = 0n
  for (let index = 0; index < 16; index += 1) {
    value = (value << 8n) | BigInt(bits[index] ?? 0)
  }
  const chars = new Array<string>(22)
  for (let index = 21; index >= 0; index -= 1) {
    chars[index] = IFC_GUID_ALPHABET[Number(value & 63n)]
    value >>= 6n
  }
  return chars.join('')
}

/** Deterministic 16-byte-per-UUID entropy for slopifc authoring helpers. */
export function benchEntropy(first: number, count: number): Uint8Array {
  const bytes = new Uint8Array(count * 16)
  const view = new DataView(bytes.buffer)
  for (let i = 0; i < count; i += 1) {
    view.setUint32(i * 16 + 12, (first + i) >>> 0)
  }
  return bytes
}

/**
 * Build deterministic 32-byte entropy seeded from `seed` across all 128 bits
 * of each UUID block, so distinct input models yield non-colliding IFC GUIDs.
 */
function seededEntropyPair(seed: number): Uint8Array {
  const bytes = new Uint8Array(32)
  const view = new DataView(bytes.buffer)
  let state = seed || 0x9e3779b9
  for (let word = 0; word < 8; word += 1) {
    state = nextRandom(state)
    view.setUint32(word * 4, state)
  }
  return bytes
}

function toBytes(source: ArrayBuffer | Uint8Array): Uint8Array {
  return source instanceof Uint8Array ? source : new Uint8Array(source)
}

const STEP_ESCAPE_RE =
  /''|\\X2\\(?:[\dA-Fa-f]{4})*\\X0\\|\\X4\\(?:[\dA-Fa-f]{8})*\\X0\\|\\P[A-Z]\\|\\S\\(?:''|[\s\S])|\\X\\[\dA-Fa-f]{2}|\\[NF]\\|\\\\|\r|\n/g

const latin1Decoder = new TextDecoder('latin1')
const utf8FatalDecoder = new TextDecoder('utf-8', { fatal: true })
const textEncoder = new TextEncoder()
const codePageDecoders = new Map<string, TextDecoder | null>()

function decodeCodePageByte(page: string, byte: number): string {
  if (byte < 160 || page === 'iso-8859-1') {
    return String.fromCharCode(byte)
  }
  let decoder = codePageDecoders.get(page)
  if (decoder === undefined) {
    try {
      decoder = new TextDecoder(page)
    } catch {
      decoder = null
    }
    codePageDecoders.set(page, decoder)
  }
  return decoder !== null
    ? decoder.decode(new Uint8Array([byte]))
    : String.fromCharCode(byte)
}

function decodePayloadBytes(slice: Uint8Array, hasNonAscii: boolean): string {
  if (!hasNonAscii) return latin1Decoder.decode(slice)
  try {
    return utf8FatalDecoder.decode(slice)
  } catch {
    return latin1Decoder.decode(slice)
  }
}

/**
 * Decode an ISO 10303-21 STEP string payload (inside the surrounding `'...'`
 * quotes) into its logical Unicode text.
 */
export function decodeStepString(rawInner: string): string {
  let page = 'iso-8859-1'
  return rawInner.replace(STEP_ESCAPE_RE, (token) => {
    if (token === "''") return "'"
    if (token === '\\\\') return '\\'
    if (token === '\\N\\' || token === '\\F\\' || token === '\r' || token === '\n') {
      return ''
    }
    if (token.startsWith('\\P')) {
      const code = token.charCodeAt(2)
      if (code >= 65 && code <= 73) {
        page = `iso-8859-${code - 64}`
      }
      return ''
    }
    if (token.startsWith('\\S\\')) {
      const operand = token === "\\S\\''" ? 0x27 : token.charCodeAt(3)
      return decodeCodePageByte(page, operand + 128)
    }
    if (token.startsWith('\\X\\')) {
      return decodeCodePageByte(page, Number.parseInt(token.slice(3), 16))
    }
    if (token.startsWith('\\X2\\')) {
      const hex = token.slice(4, -4)
      let out = ''
      for (let i = 0; i < hex.length; i += 4) {
        const unit = Number.parseInt(hex.slice(i, i + 4), 16)
        if (unit >= 0xd800 && unit <= 0xdbff && i + 4 < hex.length) {
          const low = Number.parseInt(hex.slice(i + 4, i + 8), 16)
          if (low >= 0xdc00 && low <= 0xdfff) {
            out += String.fromCharCode(unit, low)
            i += 4
            continue
          }
          out += '\uFFFD'
          continue
        }
        out += unit >= 0xd800 && unit <= 0xdfff ? '\uFFFD' : String.fromCharCode(unit)
      }
      return out
    }
    const hex = token.slice(4, -4)
    let out = ''
    for (let i = 0; i < hex.length; i += 8) {
      const cp = Number.parseInt(hex.slice(i, i + 8), 16)
      out +=
        cp >= 0 && cp <= 0x10ffff && !(cp >= 0xd800 && cp <= 0xdfff)
          ? String.fromCodePoint(cp)
          : '\uFFFD'
    }
    return out
  })
}

type StepHeaderToken =
  | { kind: 'ident'; value: string }
  | { kind: 'string'; value: string }
  | { kind: 'punct'; value: string }

function createStepHeaderScanner(bytes: Uint8Array) {
  let pos =
    bytes.length >= 3 &&
    bytes[0] === 0xef &&
    bytes[1] === 0xbb &&
    bytes[2] === 0xbf
      ? 3
      : 0

  const next = (): StepHeaderToken | null => {
    const len = bytes.length
    while (pos < len) {
      const b = bytes[pos]
      // Whitespace
      if (b <= 0x20) {
        pos += 1
        continue
      }
      // Block comment /* ... */
      if (b === 0x2f /* / */ && pos + 1 < len && bytes[pos + 1] === 0x2a /* * */) {
        pos += 2
        while (
          pos + 1 < len &&
          !(bytes[pos] === 0x2a && bytes[pos + 1] === 0x2f)
        ) {
          pos += 1
        }
        pos = pos + 1 < len ? pos + 2 : len
        continue
      }
      // Quoted string '...'
      if (b === 0x27 /* ' */) {
        const start = pos + 1
        pos = start
        let hasEscape = false
        let hasNonAscii = false
        while (pos < len) {
          const c = bytes[pos]
          if (c === 0x27) {
            if (pos + 1 < len && bytes[pos + 1] === 0x27) {
              hasEscape = true
              pos += 2
              continue
            }
            break
          }
          if (c === 0x5c || c === 0x0a || c === 0x0d) hasEscape = true
          if (c >= 0x80) hasNonAscii = true
          pos += 1
        }
        const end = pos
        if (pos >= len) return null
        pos += 1 // consume closing quote
        const raw = decodePayloadBytes(bytes.subarray(start, end), hasNonAscii)
        return {
          kind: 'string',
          value: hasEscape ? decodeStepString(raw) : raw,
        }
      }
      // Identifier [A-Za-z_][A-Za-z0-9_]*
      if (
        (b >= 0x41 && b <= 0x5a) ||
        (b >= 0x61 && b <= 0x7a) ||
        b === 0x5f
      ) {
        const start = pos
        pos += 1
        while (pos < len) {
          const c = bytes[pos]
          if (
            (c >= 0x41 && c <= 0x5a) ||
            (c >= 0x61 && c <= 0x7a) ||
            (c >= 0x30 && c <= 0x39) ||
            c === 0x5f
          ) {
            pos += 1
          } else {
            break
          }
        }
        return {
          kind: 'ident',
          value: latin1Decoder.decode(bytes.subarray(start, pos)).toUpperCase(),
        }
      }
      pos += 1
      return { kind: 'punct', value: String.fromCharCode(b) }
    }
    return null
  }

  return { next }
}

/**
 * Extract the literal schema identifier from a STEP file's `HEADER;`
 * `FILE_SCHEMA((...))` record without relying on engine-specific schema
 * aliasing (e.g. `IFC4X3_ADD2` vs `IFC4X3`). Honors single-quoted strings
 * (including `''` and backslash escapes) and `/* ... *\/` block comments so
 * quoted `ENDSEC;` strings or commented-out `FILE_SCHEMA` tokens are never
 * mistaken for the real header record.
 */
export function extractStepFileSchema(source: ArrayBuffer | Uint8Array): string {
  const scanner = createStepHeaderScanner(toBytes(source))

  // Locate the real `HEADER;` section start (must precede `DATA;`, `ENDSEC;`, or `#`).
  let inHeader = false
  let token = scanner.next()
  while (token !== null) {
    if (token.kind === 'punct' && token.value === '#') {
      return ''
    }
    if (token.kind === 'ident' && token.value === 'HEADER') {
      const semi = scanner.next()
      if (semi !== null && semi.kind === 'punct' && semi.value === ';') {
        inHeader = true
        break
      }
      return ''
    }
    if (
      token.kind === 'ident' &&
      (token.value === 'DATA' || token.value === 'ENDSEC')
    ) {
      const semi = scanner.next()
      if (semi !== null && semi.kind === 'punct' && semi.value === ';') {
        return ''
      }
      token = semi
      continue
    }
    token = scanner.next()
  }
  if (!inHeader) return ''

  let foundSchema: string | null = null
  let terminated = false

  const skipHeaderEntity = (): boolean => {
    const open = scanner.next()
    if (open === null || open.kind !== 'punct' || open.value !== '(') {
      return false
    }
    let depth = 1
    while (depth > 0) {
      const tok = scanner.next()
      if (tok === null) return false
      if (tok.kind === 'punct') {
        if (tok.value === '(') depth += 1
        else if (tok.value === ')') depth -= 1
      }
    }
    const semi = scanner.next()
    return semi !== null && semi.kind === 'punct' && semi.value === ';'
  }

  while (true) {
    const head = scanner.next()
    if (head === null) break
    if (head.kind !== 'ident') return ''
    if (head.value === 'ENDSEC') {
      const semi = scanner.next()
      if (semi !== null && semi.kind === 'punct' && semi.value === ';') {
        terminated = true
        break
      }
      return ''
    }
    if (
      head.value === 'DATA' ||
      head.value === 'HEADER' ||
      head.value === 'ANCHOR' ||
      head.value === 'REFERENCE' ||
      head.value === 'SIGNATURE'
    ) {
      return ''
    }
    if (head.value === 'FILE_SCHEMA') {
      const openOuter = scanner.next()
      const openInner = scanner.next()
      if (
        openOuter?.kind !== 'punct' ||
        openOuter.value !== '(' ||
        openInner?.kind !== 'punct' ||
        openInner.value !== '('
      ) {
        return ''
      }
      const schemas: string[] = []
      let sep = scanner.next()
      while (sep !== null) {
        if (sep.kind !== 'string') return ''
        const normalized = normalizeType(sep.value)
        if (normalized === '') return ''
        schemas.push(normalized)
        const nextTok = scanner.next()
        if (nextTok?.kind === 'punct' && nextTok.value === ',') {
          sep = scanner.next()
          continue
        }
        if (nextTok?.kind === 'punct' && nextTok.value === ')') {
          break
        }
        return ''
      }
      const closeOuter = scanner.next()
      const semi = scanner.next()
      if (
        schemas.length === 0 ||
        closeOuter?.kind !== 'punct' ||
        closeOuter.value !== ')' ||
        semi?.kind !== 'punct' ||
        semi.value !== ';'
      ) {
        return ''
      }
      if (foundSchema !== null) {
        // Duplicate FILE_SCHEMA records are malformed.
        return ''
      }
      foundSchema = schemas.join(',')
      continue
    }
    if (!skipHeaderEntity()) return ''
  }

  return terminated && foundSchema !== null ? foundSchema : ''
}

/**
 * Scan every STEP quoted string literal in `source` (skipping `/* ... *\/`
 * comments and decoding STEP escapes such as `\X\HH`, `\X2\...\X0\`,
 * `\X4\...\X0\`, `\S\`, `\P..\`, `''`, and `\\`) to check whether any string
 * decodes to one of `targets`. Uses a zero-allocation byte comparison on
 * ordinary unescaped literals so large files scan in a single fast pass.
 */
export function containsAnyStepStringLiteral(
  source: ArrayBuffer | Uint8Array,
  targets: readonly string[],
): boolean {
  if (targets.length === 0) return false
  const haystack = toBytes(source)
  const len = haystack.length
  const targetBytes = targets.map((text) => textEncoder.encode(text))
  const targetSet = new Set(targets)

  let i = 0
  while (i < len) {
    const b = haystack[i]
    if (b !== 0x27 /* ' */ && b !== 0x2f /* / */) {
      i += 1
      continue
    }
    // Skip STEP block comments /* ... */ so apostrophes inside comments never desync strings.
    if (b === 0x2f) {
      if (i + 1 < len && haystack[i + 1] === 0x2a /* * */) {
        i += 2
        while (
          i + 1 < len &&
          !(haystack[i] === 0x2a && haystack[i + 1] === 0x2f)
        ) {
          i += 1
        }
        i = i + 1 < len ? i + 2 : len
      } else {
        i += 1
      }
      continue
    }

    // Quoted string literal starting after opening `'`.
    const start = i + 1
    i = start
    let hasEscape = false
    let hasNonAscii = false
    while (i < len) {
      const c = haystack[i]
      if (c === 0x27) {
        if (i + 1 < len && haystack[i + 1] === 0x27) {
          hasEscape = true
          i += 2
          continue
        }
        break
      }
      if (c === 0x5c /* \ */ || c === 0x0a || c === 0x0d) hasEscape = true
      if (c >= 0x80) hasNonAscii = true
      i += 1
    }
    const end = i
    if (i < len) i += 1

    if (!hasEscape) {
      const rawLen = end - start
      for (let t = 0; t < targetBytes.length; t += 1) {
        const needle = targetBytes[t]
        if (rawLen !== needle.length) continue
        let matched = true
        for (let j = 0; j < rawLen; j += 1) {
          if (haystack[start + j] !== needle[j]) {
            matched = false
            break
          }
        }
        if (matched) return true
      }
    } else {
      const raw = decodePayloadBytes(haystack.subarray(start, end), hasNonAscii)
      if (targetSet.has(decodeStepString(raw))) return true
    }
  }
  return false
}

/** Check whether any decoded STEP string literal in `source` equals `text`. */
export function containsStepStringLiteral(
  source: ArrayBuffer | Uint8Array,
  text: string,
): boolean {
  return containsAnyStepStringLiteral(source, [text])
}

export async function sha256Hex(canonical: string): Promise<string> {
  const digest = await crypto.subtle.digest(
    'SHA-256',
    new TextEncoder().encode(canonical),
  )
  return [...new Uint8Array(digest)]
    .map((byte) => byte.toString(16).padStart(2, '0'))
    .join('')
}

export interface CollectedProduct {
  expressId: number
  type: string
  globalId: string
  name: string
}

/**
 * Accumulates the workload's output while an engine iterates its products.
 *
 * Kept allocation-light on the hot path: retain three string references per
 * product plus a map bump, matching what a real application scan would do.
 */
export class ProductCollector {
  private readonly expressIds: number[] = []
  readonly globalIds: string[] = []
  readonly samples: SampleRow[] = []
  private readonly recordTypes: string[] = []
  private readonly recordNames: string[] = []
  private readonly counts = new Map<string, number>()
  private named = 0

  constructor(private readonly sampleLimit: number) {}

  add(expressId: number, type: string, globalId: string, name: string): void {
    this.expressIds.push(expressId)
    this.globalIds.push(globalId)
    this.recordTypes.push(type)
    this.recordNames.push(name)
    this.counts.set(type, (this.counts.get(type) ?? 0) + 1)
    if (name !== '') this.named += 1
    if (this.samples.length < this.sampleLimit) {
      this.samples.push({ expressId, type, globalId, name })
    }
  }

  get productCount(): number {
    return this.globalIds.length
  }

  get namedCount(): number {
    return this.named
  }

  /** Lookup map of every collected product by Express ID (outside hot timers). */
  productMap(): Map<number, CollectedProduct> {
    const map = new Map<number, CollectedProduct>()
    for (let index = 0; index < this.expressIds.length; index += 1) {
      map.set(this.expressIds[index], {
        expressId: this.expressIds[index],
        type: this.recordTypes[index],
        globalId: this.globalIds[index],
        name: this.recordNames[index],
      })
    }
    return map
  }

  /** Descending by count, then by class name, so ties render identically. */
  histogram(): TypeCount[] {
    return [...this.counts]
      .map(([type, count]) => ({ type, count }))
      .sort((a, b) => b.count - a.count || a.type.localeCompare(b.type))
  }

  private sortedRecords(): CollectedProduct[] {
    return this.expressIds
      .map((expressId, index) => ({
        expressId,
        type: this.recordTypes[index],
        globalId: this.globalIds[index],
        name: this.recordNames[index],
      }))
      .sort((left, right) => left.expressId - right.expressId)
  }

  private seedFor(records: readonly { expressId: number; type: string }[]): number {
    let state = mix(0x811c9dc5, records.length)
    for (const record of records) {
      state = mix(state, record.expressId)
      for (let index = 0; index < record.type.length; index += 1) {
        state = mix(state, record.type.charCodeAt(index))
      }
    }
    return state
  }

  /**
   * Build the same pseudo-random query plan regardless of engine traversal order.
   * Sorting and sampling are deliberately outside the query timers.
   */
  queryPlan(): QueryPlan {
    const records = this.sortedRecords()
    let state = this.seedFor(records)

    const points: PointQuery[] = []
    if (records.length > 0) {
      for (let index = 0; index < POINT_QUERY_COUNT; index += 1) {
        state = nextRandom(state)
        points.push({ expressId: records[state % records.length].expressId })
      }
    }

    const rankedTypes = [...this.counts]
      .sort(
        ([leftType, leftCount], [rightType, rightCount]) =>
          rightCount - leftCount || leftType.localeCompare(rightType),
      )
      .map(([type]) => type)
    const commonTypes = rankedTypes.slice(0, TYPE_QUERY_COMMON_COUNT)
    const tailTypes = rankedTypes.slice(TYPE_QUERY_COMMON_COUNT).sort()
    for (let index = tailTypes.length - 1; index > 0; index -= 1) {
      state = nextRandom(state)
      const swap = state % (index + 1)
      ;[tailTypes[index], tailTypes[swap]] = [
        tailTypes[swap],
        tailTypes[index],
      ]
    }

    return {
      points,
      types: [
        ...commonTypes,
        ...tailTypes.slice(
          0,
          Math.max(0, TYPE_QUERY_CLASS_COUNT - commonTypes.length),
        ),
      ].map((type) => ({
        type,
        includeSubtypes: false,
      })),
    }
  }

  /**
   * Build the same deterministic edit plan regardless of engine traversal order.
   *
   * When at least two products exist, the highest-Express-ID product is
   * reserved as a shared untouched control excluded from both renames and
   * property-set attachment. Property-set identity (`psetName`, `psetGuid`,
   * `relGuid`) is deterministically derived from the source product state plus
   * `sourceEntityCount` so re-feeding a saved benchmark output never collides
   * with earlier benchmark GUIDs or set names.
   */
  editPlan(
    sourceEntityCount = 0,
    sourceBytes?: ArrayBuffer | Uint8Array,
  ): EditPlan {
    const records = this.sortedRecords()
    let identitySeed = mix(this.seedFor(records), sourceEntityCount)
    const existingGuids = new Set<string>()
    for (const record of records) {
      existingGuids.add(record.globalId)
      identitySeed = mixString(identitySeed, record.globalId)
      identitySeed = mixString(identitySeed, record.name)
    }

    let salt = 0
    let psetRandomBytes: Uint8Array
    let psetGuid: string
    let relGuid: string
    let psetName: string
    do {
      const attemptSeed = mix(identitySeed, (0x6a09e667 + salt) >>> 0)
      psetRandomBytes = seededEntropyPair(attemptSeed)
      psetGuid = encodeIfcGuid(psetRandomBytes.subarray(0, 16))
      relGuid = encodeIfcGuid(psetRandomBytes.subarray(16, 32))
      const tag = ((salt === 0 ? identitySeed : attemptSeed) >>> 0)
        .toString(16)
        .padStart(8, '0')
      psetName = `${BENCH_PSET_NAME}_${tag}`
      salt += 1
    } while (
      psetGuid === relGuid ||
      existingGuids.has(psetGuid) ||
      existingGuids.has(relGuid) ||
      (sourceBytes !== undefined &&
        containsAnyStepStringLiteral(sourceBytes, [
          psetGuid,
          relGuid,
          psetName,
        ]))
    )

    if (records.length === 0) {
      return {
        controlId: null,
        renames: [],
        psetTargets: [],
        psetName,
        psetRandomBytes,
        psetGuid,
        relGuid,
      }
    }

    const controlId =
      records.length >= 2 ? records[records.length - 1].expressId : null
    const editable =
      records.length >= 2 ? records.slice(0, records.length - 1) : records

    let state = mix(this.seedFor(records), 0x517cc1b7)
    const renameCount = Math.min(EDIT_RENAME_COUNT, editable.length)
    const indices = editable.map((_, index) => index)
    // Partial Fisher-Yates over the editable pool to sample `renameCount` products.
    for (let index = 0; index < renameCount; index += 1) {
      state = nextRandom(state)
      const pick = index + (state % (indices.length - index))
      ;[indices[index], indices[pick]] = [indices[pick], indices[index]]
    }
    const renames: RenameEdit[] = indices
      .slice(0, renameCount)
      .sort((left, right) => left - right)
      .map((recordIndex) => {
        const expressId = editable[recordIndex].expressId
        return {
          expressId,
          newName: `Bench Renamed ${expressId}`,
        }
      })

    const psetCount = Math.min(EDIT_PSET_COUNT, editable.length)
    const psetTargets = editable
      .slice(0, psetCount)
      .map((record) => record.expressId)

    return {
      controlId,
      renames,
      psetTargets,
      psetName,
      psetRandomBytes,
      psetGuid,
      relGuid,
    }
  }

  /** SHA-256 over the complete requested output, independent of walk order. */
  async recordDigest(): Promise<string> {
    const records = this.globalIds.map((globalId, index) =>
      JSON.stringify([
        globalId,
        this.recordTypes[index],
        this.recordNames[index],
      ]),
    )
    return sha256Hex(records.sort().join('\n'))
  }
}

type PointResult = [number, string, string, string]

interface TypeResult {
  query: TypeQuery
  expressIds: number[]
}

/** Captures one validation cycle and hashes it outside the measurement timer. */
export class QueryCollector {
  private readonly points: PointResult[] = []
  private readonly types: TypeResult[] = []

  addPoint(
    expressId: number,
    type: string,
    globalId: string,
    name: string,
  ): void {
    this.points.push([expressId, type, globalId, name])
  }

  addType(query: TypeQuery, expressIds: Iterable<number>): void {
    this.types.push({ query, expressIds: [...expressIds] })
  }

  totals(): QueryTotals {
    return {
      pointLookups: this.points.length,
      typeQueries: this.types.length,
      typeMatches: this.types.reduce(
        (total, result) => total + result.expressIds.length,
        0,
      ),
    }
  }

  async digest(): Promise<string> {
    const pointRows = this.points.map((result) => JSON.stringify(['p', ...result]))
    const typeRows = this.types.map(({ query, expressIds }) =>
      JSON.stringify([
        't',
        query.type,
        query.includeSubtypes,
        [...expressIds].sort((left, right) => left - right),
      ]),
    )
    return sha256Hex([...pointRows, ...typeRows].join('\n'))
  }
}

export type NormalizedScalar = string | number | boolean

export interface VerifiedPropertyEntry {
  name: string
  ifcType: string
  value: NormalizedScalar
}

export interface EditBaseline {
  schema: string
  entityCount: number
  /**
   * Shared OwnerHistory policy across all adapters: the first pset target's
   * `OwnerHistory` ref when present, otherwise the lowest-Express-ID
   * `IfcOwnerHistory` in the model, otherwise `null`.
   */
  ownerHistoryId: number | null
  /** Untouched `Description` attribute for every source product (`null` for `$`, `''` for `''`). */
  productDescriptions: ReadonlyMap<number, string | null>
}

export interface VerifiedPropertySetRecord {
  expressId: number
  globalId: string
  name: string
  ownerHistoryId: number | null
  properties: readonly VerifiedPropertyEntry[]
  relExpressId: number
  relGlobalId: string
  relOwnerHistoryId: number | null
  relatedIds: Iterable<number>
}

interface VerifiedProductRow {
  expressId: number
  globalId: string
  type: string
  name: string
  description: string | null
}

/**
 * Captures the re-parsed output of the edit + save workflow outside the timers,
 * verifies preservation of schema, entity count, product attributes and newly
 * authored property-set identity/ownership, and hashes the verified record set.
 */
export class EditCollector {
  private baseline: EditBaseline | null = null
  private savedSchema: string | null = null
  private savedEntityCount: number | null = null
  private readonly products: VerifiedProductRow[] = []
  private readonly productsById = new Map<number, VerifiedProductRow>()
  private pset: {
    expressId: number
    globalId: string
    name: string
    ownerHistoryId: number | null
    properties: VerifiedPropertyEntry[]
    relExpressId: number
    relGlobalId: string
    relOwnerHistoryId: number | null
    relatedIds: number[]
  } | null = null

  setBaseline(baseline: EditBaseline): void {
    this.baseline = baseline
  }

  setSavedMeta(schema: string, entityCount: number): void {
    this.savedSchema = normalizeType(schema)
    this.savedEntityCount = entityCount
  }

  addProduct(
    expressId: number,
    type: string,
    globalId: string,
    name: string,
    description: string | null,
  ): void {
    const row: VerifiedProductRow = {
      expressId,
      globalId,
      type,
      name,
      description,
    }
    this.products.push(row)
    this.productsById.set(expressId, row)
  }

  setPropertySet(record: VerifiedPropertySetRecord): void {
    this.pset = {
      expressId: record.expressId,
      globalId: record.globalId,
      name: record.name,
      ownerHistoryId: record.ownerHistoryId,
      properties: [...record.properties].sort((a, b) =>
        a.name.localeCompare(b.name),
      ),
      relExpressId: record.relExpressId,
      relGlobalId: record.relGlobalId,
      relOwnerHistoryId: record.relOwnerHistoryId,
      relatedIds: [...record.relatedIds].sort((left, right) => left - right),
    }
  }

  /**
   * Verify that the saved STEP file persisted every requested edit without
   * dropping records, changing the schema, mutating untouched product
   * `GlobalId`/`Name`/`Description` values, or masking a missing write with an
   * existing property set.
   */
  verify(plan: EditPlan, sourceProducts: ProductCollector): void {
    if (this.baseline === null) {
      throw new Error('edit verification is missing baseline model metadata')
    }
    if (this.savedSchema === null || this.savedEntityCount === null) {
      throw new Error('edit verification is missing saved model metadata')
    }

    const expectedSchema = normalizeType(this.baseline.schema)
    if (expectedSchema !== '' && this.savedSchema !== expectedSchema) {
      throw new Error(
        `saved IFC changed schema: expected ${expectedSchema}, got ${this.savedSchema}`,
      )
    }

    const expectedAdded =
      plan.psetTargets.length > 0 ? BENCH_PSET_PROPERTIES.length + 2 : 0
    const expectedEntityCount = this.baseline.entityCount + expectedAdded
    if (this.savedEntityCount !== expectedEntityCount) {
      throw new Error(
        `saved IFC changed total entity count: expected ${expectedEntityCount}, got ${this.savedEntityCount}`,
      )
    }

    const sourceMap = sourceProducts.productMap()
    if (this.products.length !== sourceMap.size) {
      throw new Error(
        `saved IFC changed product count: expected ${sourceMap.size}, got ${this.products.length}`,
      )
    }

    const renameById = new Map<number, string>(
      plan.renames.map((edit) => [edit.expressId, edit.newName]),
    )

    for (const [expressId, source] of sourceMap) {
      const saved = this.productsById.get(expressId)
      if (saved === undefined) {
        throw new Error(`saved IFC dropped product #${expressId}`)
      }
      if (saved.type !== source.type) {
        throw new Error(
          `saved IFC changed class on #${expressId}: expected ${source.type}, got ${saved.type}`,
        )
      }
      if (saved.globalId !== source.globalId) {
        throw new Error(
          `saved IFC changed GlobalId on #${expressId}: expected "${source.globalId}", got "${saved.globalId}"`,
        )
      }
      const expectedName = renameById.get(expressId) ?? source.name
      if (saved.name !== expectedName) {
        throw new Error(
          `saved IFC Name mismatch on #${expressId}: expected "${expectedName}", got "${saved.name}"`,
        )
      }
      const expectedDescription =
        this.baseline.productDescriptions.get(expressId) ?? null
      if (saved.description !== expectedDescription) {
        throw new Error(
          `saved IFC mutated untouched Description on #${expressId}: expected ${JSON.stringify(expectedDescription)}, got ${JSON.stringify(saved.description)}`,
        )
      }
    }

    if (plan.psetTargets.length > 0) {
      if (this.pset === null) {
        throw new Error(
          `saved IFC is missing newly authored property set ${plan.psetName} (${plan.psetGuid})`,
        )
      }
      if (this.pset.globalId !== plan.psetGuid) {
        throw new Error(
          `saved IFC property set GlobalId mismatch: expected "${plan.psetGuid}", got "${this.pset.globalId}"`,
        )
      }
      if (this.pset.relGlobalId !== plan.relGuid) {
        throw new Error(
          `saved IFC property relationship GlobalId mismatch: expected "${plan.relGuid}", got "${this.pset.relGlobalId}"`,
        )
      }
      if (this.pset.name !== plan.psetName) {
        throw new Error(
          `saved IFC property set Name mismatch: expected "${plan.psetName}", got "${this.pset.name}"`,
        )
      }
      if (this.pset.ownerHistoryId !== this.baseline.ownerHistoryId) {
        throw new Error(
          `saved IFC property set OwnerHistory mismatch: expected ${this.baseline.ownerHistoryId ?? 'null'}, got ${this.pset.ownerHistoryId ?? 'null'}`,
        )
      }
      if (this.pset.relOwnerHistoryId !== this.baseline.ownerHistoryId) {
        throw new Error(
          `saved IFC property relationship OwnerHistory mismatch: expected ${this.baseline.ownerHistoryId ?? 'null'}, got ${this.pset.relOwnerHistoryId ?? 'null'}`,
        )
      }

      const expectedProps = [...BENCH_PSET_PROPERTIES]
        .map((prop) => [prop.name, normalizeType(prop.ifcType), prop.value])
        .sort((a, b) => String(a[0]).localeCompare(String(b[0])))
      const actualProps = this.pset.properties.map((prop) => [
        prop.name,
        normalizeType(prop.ifcType),
        prop.value,
      ])
      if (JSON.stringify(actualProps) !== JSON.stringify(expectedProps)) {
        throw new Error(
          `saved IFC property set values mismatch: got ${JSON.stringify(actualProps)}`,
        )
      }
      if (
        this.pset.relatedIds.length !== plan.psetTargets.length ||
        this.pset.relatedIds.some((id, index) => id !== plan.psetTargets[index])
      ) {
        throw new Error(
          `saved IFC property set targets mismatch: expected ${plan.psetTargets.length} products, got ${this.pset.relatedIds.length}`,
        )
      }
    }
  }

  async digest(): Promise<string> {
    const metaRow = JSON.stringify([
      'meta',
      this.savedSchema ?? '',
      this.savedEntityCount ?? 0,
    ])
    const productRows = this.products
      .map((row) =>
        JSON.stringify([
          'e',
          row.expressId,
          row.globalId,
          row.type,
          row.name,
          row.description,
        ]),
      )
      .sort()
    const psetRows =
      this.pset === null
        ? []
        : [
            JSON.stringify([
              'ps',
              this.pset.globalId,
              this.pset.name,
              this.pset.ownerHistoryId,
              this.pset.properties.map((prop) => [
                prop.name,
                normalizeType(prop.ifcType),
                prop.value,
              ]),
              this.pset.relGlobalId,
              this.pset.relOwnerHistoryId,
              this.pset.relatedIds,
            ]),
          ]
    return sha256Hex([metaRow, ...productRows, ...psetRows].join('\n'))
  }
}

/** Engines spell IFC classes differently (`IfcWall` vs `IFCWALL`). */
export function normalizeType(type: string): string {
  return type.trim().toUpperCase()
}

/** Engines return `undefined`, `null` or `''` for a missing attribute. */
export function normalizeAttribute(value: unknown): string {
  return typeof value === 'string' ? value : ''
}

/** Preserve distinction between omitted `$` (`null`) and explicit empty string `''`. */
export function normalizeOptionalAttribute(value: unknown): string | null {
  return typeof value === 'string' ? value : null
}

/** Normalize typed property values returned across engines on round-trip parse. */
export function normalizePropertyScalar(
  ifcType: string,
  value: unknown,
): NormalizedScalar {
  const upper = normalizeType(ifcType)
  if (upper === 'IFCBOOLEAN' || upper === 'IFCLOGICAL') {
    if (typeof value === 'boolean') return value
    if (typeof value === 'string') {
      const token = value.trim().toUpperCase()
      if (token === '.T.' || token === 'T' || token === 'TRUE') return true
      if (token === '.F.' || token === 'F' || token === 'FALSE') return false
    }
    return Boolean(value)
  }
  if (typeof value === 'bigint') return Number(value)
  if (typeof value === 'number') return value
  if (upper === 'IFCINTEGER' || upper.endsWith('MEASURE') || upper === 'IFCREAL') {
    const parsed = Number(value)
    if (Number.isFinite(parsed)) return parsed
  }
  return typeof value === 'string' ? value : String(value ?? '')
}
