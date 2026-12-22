/** Loading the WASM module and placing its memory, which a page does even when a worker runs the engine. */
import { IfcAbiError, IfcEnvironmentError, IfcInvalidArgumentError } from '../errors.js'
import type { CreateSlopIfcOptions } from './runtime.types.js'
import { checkOptionKeys, createKeys } from './option-keys.js'

const WASM_PAGE_BYTES = 65_536
/**
 * Default maximum when the caller sets none: one page short of 4 GiB. A
 * wrapped stack pointer (just below 2^32) then always lands in unmapped
 * memory and traps, even in an instance that has grown as far as it can.
 */
const DEFAULT_MAXIMUM_MEMORY_PAGES = 65_535
// Keep headroom for Zig allocator vtables imported through env.__indirect_function_table.
const WASM_FUNCTION_TABLE_ENTRIES = 64
/**
 * First table slot of the module's functions. Slot 0 is reserved so no
 * function has address 0: with a base of 0, the first address-taken
 * function compares equal to null wherever Zig stores it in an optional
 * function pointer (`?*const fn`). M7 C1b found this when the Compare
 * object's clock landed in slot 0 and its phase timers silently stopped.
 */
export const WASM_TABLE_BASE = 1
/**
 * Bytes reserved for the Zig shadow stack.
 *
 * 1 MiB leaves room for the serializers' chunk writers and deep placement or
 * mapped-item nesting. Boolean trees are walked without recursion.
 */
export const WASM_STACK_BYTES = 1 << 20
/** `WASM_DYLINK_MEM_INFO` from the `dylink.0` custom section. */
export interface WasmModuleMemoryInfo {
  /** Bytes of data and BSS the module places at `__memory_base`. */
  readonly memorySize: number
  /** log2 of the required `__memory_base` alignment. */
  readonly memoryAlignment: number
  /** Function-table slots the module places at `__table_base`. */
  readonly tableSize: number
}
/** Where the host places the stack, static data and initial heap of one instance. */
export interface WasmMemoryLayout {
  /** Initial `__stack_pointer`; the stack grows down towards address 0. */
  readonly stackPointer: number
  /** `__memory_base`; static data starts immediately above the stack. */
  readonly memoryBase: number
  /** First byte after static data. */
  readonly staticEnd: number
  /** Smallest initial memory that holds the stack and static data. */
  readonly minimumPages: number
  readonly initialPages: number
  readonly maximumPages: number
  readonly tableEntries: number
}
const moduleMemoryInfo = new WeakMap<WebAssembly.Module, WasmModuleMemoryInfo>()
/**
 * Read the static-data size the linker recorded in the module's `dylink.0`
 * section.
 *
 * The artifact is a position-independent wasm32 library, so the host chooses
 * `__memory_base`. Sizing the layout from the module itself keeps it correct
 * as static data grows; nothing here assumes a page count.
 */
export function readModuleMemoryInfo(module: WebAssembly.Module): WasmModuleMemoryInfo {
  const cached = moduleMemoryInfo.get(module)
  if (cached !== undefined) return cached
  const sections = WebAssembly.Module.customSections(module, 'dylink.0')
  if (sections.length !== 1) {
    throw new IfcAbiError(
      `slopifc.wasm must contain exactly one dylink.0 section, found ${sections.length}`,
    )
  }
  const bytes = new Uint8Array(sections[0]!)
  let cursor = 0
  const readU32 = (end: number) => {
    let value = 0
    for (let shift = 0; shift < 35; shift += 7) {
      if (cursor >= end) break
      const byte = bytes[cursor++]!
      value += (byte & 0x7f) * 2 ** shift
      if ((byte & 0x80) === 0) {
        if (value > 0xffffffff) break
        return value
      }
    }
    throw new IfcAbiError('slopifc.wasm has a malformed dylink.0 section')
  }
  while (cursor < bytes.length) {
    const kind = bytes[cursor++]!
    const length = readU32(bytes.length)
    const end = cursor + length
    if (end > bytes.length) {
      throw new IfcAbiError('slopifc.wasm has a truncated dylink.0 section')
    }
    if (kind === 1) {
      const info = {
        memorySize: readU32(end),
        memoryAlignment: readU32(end),
        tableSize: readU32(end),
      }
      // The loader places the module's functions at `WASM_TABLE_BASE` (1),
      // which is only valid for a table alignment of 2^0.
      const tableAlignment = readU32(end)
      if (tableAlignment !== 0) {
        throw new IfcAbiError(
          `slopifc.wasm requests an unsupported 2^${tableAlignment} table alignment; the loader places its functions at table slot ${WASM_TABLE_BASE}`,
        )
      }
      if (info.memoryAlignment > 16) {
        throw new IfcAbiError(
          `slopifc.wasm requests an unsupported 2^${info.memoryAlignment} data alignment`,
        )
      }
      moduleMemoryInfo.set(module, info)
      return info
    }
    cursor = end
  }
  throw new IfcAbiError('slopifc.wasm has no dylink.0 memory info')
}
/**
 * Place the shadow stack below static data ("stack first").
 *
 * The stack occupies `[0, stackBytes)` and grows down from `stackBytes`.
 * Static data starts at `stackBytes`; the Zig allocator grows memory for
 * everything else. An overflow therefore wraps the stack pointer below 0 and
 * the next frame access traps, instead of silently overwriting static data,
 * allocator state or the function table indices it holds. Without an explicit
 * maximum, memory stops one page short of 4 GiB so that this always holds.
 */
export function planMemoryLayout(
  info: WasmModuleMemoryInfo,
  requestedInitialPages: number | undefined,
  maximumPages: number | undefined,
  stackBytes = WASM_STACK_BYTES,
): WasmMemoryLayout {
  if (!Number.isSafeInteger(stackBytes) || stackBytes < 16 || stackBytes % 16 !== 0) {
    throw new IfcInvalidArgumentError('the WASM stack size must be a positive multiple of 16 bytes')
  }
  const alignment = 2 ** info.memoryAlignment
  const memoryBase = Math.ceil(stackBytes / alignment) * alignment
  const staticEnd = memoryBase + info.memorySize
  const minimumPages = Math.ceil(staticEnd / WASM_PAGE_BYTES)
  if (minimumPages > 65_535) {
    throw new IfcAbiError('slopifc.wasm static data does not fit in wasm32 memory')
  }
  if (maximumPages !== undefined && maximumPages < minimumPages) {
    throw new IfcInvalidArgumentError(
      `maximumMemoryPages (${maximumPages}) must be at least ${minimumPages} pages: this WASM artifact needs ` +
        `${stackBytes} stack bytes and ${info.memorySize} bytes of static data`,
    )
  }
  return {
    stackPointer: memoryBase,
    memoryBase,
    staticEnd,
    minimumPages,
    initialPages: Math.max(requestedInitialPages ?? minimumPages, minimumPages),
    maximumPages: maximumPages ?? DEFAULT_MAXIMUM_MEMORY_PAGES,
    // Slot 0 stays empty (`__table_base` = 1): a function placed there would
    // have address 0, which Zig reads as null in an optional function pointer.
    tableEntries: Math.max(WASM_FUNCTION_TABLE_ENTRIES, info.tableSize + WASM_TABLE_BASE),
  }
}
/** Validate options eagerly so misuse fails before any I/O. */
export function validateCreateOptions(options: CreateSlopIfcOptions): void {
  checkOptionKeys(options, createKeys, 'createSlopIfc()')
  const { initialMemoryPages, maximumMemoryPages } = options
  for (const [name, value] of [
    ['initialMemoryPages', initialMemoryPages],
    ['maximumMemoryPages', maximumMemoryPages],
  ] as const) {
    if (value === undefined) continue
    if (!Number.isSafeInteger(value) || value <= 0) {
      throw new IfcInvalidArgumentError(`${name} must be a positive integer`)
    }
    const pageLimit = name === 'initialMemoryPages' ? 65_535 : 65_536
    if (value > pageLimit) {
      throw new IfcInvalidArgumentError(
        `${name} must not exceed the wasm32 limit of ${pageLimit} pages`,
      )
    }
  }
  // The lower bound depends on the module's static data; planMemoryLayout()
  // raises a smaller initial size and rejects a maximum below it.
  if (
    initialMemoryPages !== undefined &&
    maximumMemoryPages !== undefined &&
    initialMemoryPages > maximumMemoryPages
  ) {
    throw new IfcInvalidArgumentError(
      `initialMemoryPages (${initialMemoryPages}) must not exceed maximumMemoryPages (${maximumMemoryPages})`,
    )
  }
  if (options.wasmUrl !== undefined && options.wasmBinary !== undefined) {
    throw new IfcInvalidArgumentError(
      'pass either wasmUrl or wasmBinary, not both',
    )
  }
  if (
    options.wasmModule !== undefined
    && (options.wasmUrl !== undefined || options.wasmBinary !== undefined)
  ) {
    throw new IfcInvalidArgumentError(
      'pass wasmModule by itself, without wasmUrl or wasmBinary',
    )
  }
}
/** Internal loader seam used by the environment-specific tests. */
export async function compileSlopIfcModule(
  options: CreateSlopIfcOptions = {},
): Promise<WebAssembly.Module> {
  if (options.wasmModule !== undefined) return options.wasmModule
  if (options.wasmBinary !== undefined) {
    return WebAssembly.compile(options.wasmBinary)
  }

  const wasmUrl = options.wasmUrl ?? new URL('../slopifc.wasm', import.meta.url)
  const url = wasmUrl instanceof URL ? wasmUrl : absoluteUrl(wasmUrl)

  if (url?.protocol === 'file:') {
    const nodeFsPromises = 'node:fs/promises'
    const { readFile } = (await import(/* @vite-ignore */ nodeFsPromises)) as {
      readFile(path: URL): Promise<Uint8Array>
    }
    return WebAssembly.compile(await readFile(url))
  }

  const fetchImpl = options.fetch ?? globalThis.fetch
  if (fetchImpl === undefined) {
    throw new IfcInvalidArgumentError(
      'no fetch implementation is available for the WASM URL',
    )
  }
  const loadError = (cause: string, options?: ErrorOptions) => new IfcEnvironmentError(
    `cannot load slopifc.wasm from ${url?.href ?? String(wasmUrl)}: ${cause}. Serve dist/slopifc.wasm with your app or pass wasmUrl; see "Bundlers and CDNs" in the @aectooling/slopifc-wasm README.`,
    options,
  )
  let response: Response
  try {
    response = await fetchImpl(wasmUrl)
  } catch (error) {
    throw loadError(error instanceof Error ? error.message : String(error), { cause: error })
  }
  if (!response.ok) {
    throw loadError(`the server answered ${response.status}`)
  }
  if (/^text\/html/i.test(response.headers.get('content-type') ?? '')) {
    throw loadError("the server answered with an HTML page, usually the app's fallback for a missing file")
  }

  // compileStreaming requires a native Response with exact MIME type
  // `application/wasm` (no parameters, canonical case in Node/V8); static
  // servers often omit or parameterize it. Streaming the response directly
  // avoids response.clone() buffering the WASM body twice.
  const streams = typeof Response !== 'undefined' &&
    response instanceof Response &&
    response.headers.get('content-type') === 'application/wasm' &&
    typeof WebAssembly.compileStreaming === 'function'
  try {
    return streams
      ? await WebAssembly.compileStreaming(response)
      : await WebAssembly.compile(await response.arrayBuffer())
  } catch (error) {
    throw loadError(error instanceof Error ? error.message : String(error), { cause: error })
  }
}
function absoluteUrl(value: string): URL | undefined {
  try {
    return new URL(value)
  } catch {
    return undefined
  }
}
