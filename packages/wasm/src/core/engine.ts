import {
  IfcAbiError,
  IfcEnvironmentError,
  IfcInvalidArgumentError,
  namedEditError,
  IfcParseError,
  IfcUnsupportedSchemaError,
} from '../errors.js'
import { runClash, withClashCancellation } from './clash.js'
import { createIfcModel } from './model.js'
import { checkOptionKeys, createKeys, createModelKeys, openKeys } from './option-keys.js'
import {
  createWasmConversionBridge,
  createWasmRawApi,
} from '../abi/raw-api.js'
import type {
  CreateSlopIfcOptions,
  IfcSource,
  SlopIfcEngine,
} from './runtime.types.js'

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
const WASM_TABLE_BASE = 1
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

/** Create one instance and its private memory according to `layout`. */
export async function instantiateSlopIfc(
  module: WebAssembly.Module,
  layout: WasmMemoryLayout,
) {
  const memory = new WebAssembly.Memory({
    initial: layout.initialPages,
    maximum: layout.maximumPages,
  })
  const table = new WebAssembly.Table({
    initial: layout.tableEntries,
    element: 'anyfunc',
  })
  const conversionBridge = createWasmConversionBridge(memory)
  const instance = await WebAssembly.instantiate(module, {
    env: {
      memory,
      __indirect_function_table: table,
      __stack_pointer: new WebAssembly.Global(
        { value: 'i32', mutable: true },
        layout.stackPointer,
      ),
      __memory_base: new WebAssembly.Global(
        { value: 'i32', mutable: false },
        layout.memoryBase,
      ),
      __table_base: new WebAssembly.Global({ value: 'i32', mutable: false }, WASM_TABLE_BASE),
      slopifc_wasm_emit: conversionBridge.emit,
    },
  })
  const raw = createWasmRawApi(instance, memory, conversionBridge)
  // The declared maximum is not introspectable from inside WebAssembly.
  raw.setEditMemoryLimit(layout.maximumPages)
  return raw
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

/**
 * The in-thread half of a runtime: everything that runs on this thread's own
 * WASM instances. The parser worker uses it directly, so nothing imported from
 * here may construct a worker: a bundler that finds the worker inside its own
 * graph cannot build it (`next build` fails, Turbopack never finishes).
 */
export function engineFromModule(
  module: WebAssembly.Module,
  options: CreateSlopIfcOptions,
  stackBytes = WASM_STACK_BYTES,
): SlopIfcEngine {
  const layout = planMemoryLayout(
    readModuleMemoryInfo(module),
    options.initialMemoryPages,
    options.maximumMemoryPages,
    stackBytes,
  )
  const engine: SlopIfcEngine = {
    async open(input, options = {}) {
      checkOptionKeys(options, openKeys, 'open()')
      const raw = await instantiateSlopIfc(module, layout)
      const memory = raw.memory
      const sourceName =
        options.sourceName ??
        (typeof File !== 'undefined' && input instanceof File
          ? input.name
          : 'model.ifc')
      let opened
      try {
        opened = await openSource(raw, input)
      } catch (error) {
        if (error instanceof Error) {
          error.message = `${sourceName}: ${error.message}`
        }
        throw error
      }
      return createIfcModel(raw, memory, opened.handle, {
        ...opened.info,
        sourceName,
      })
    },
    async createModel(options = {}) {
      checkOptionKeys(options, createModelKeys, 'createModel()')
      const { schema = 'IFC4', timestamp = new Date().toISOString() } = options
      const schemaID = ['IFC4', 'IFC2X3', 'IFC4X3_ADD2'].indexOf(schema)
      if (schemaID < 0) throw new IfcUnsupportedSchemaError(schema)
      if (typeof timestamp !== 'string') namedEditError('invalid_value', 'createModel timestamp must be an ISO 8601 string.', {}, 'Pass an ISO 8601 date-time string, or omit timestamp to use the current time.')
      const raw = await instantiateSlopIfc(module, layout)
      const { handle, info } = raw.createModel(schemaID, timestamp)
      return createIfcModel(raw, raw.memory, handle, { ...info, sourceName: 'model.ifc' })
    },
    async convert(input, options) {
      const model = await engine.open(input)
      try {
        return await model.convert(options)
      } finally {
        model.close()
      }
    },
    async detectClashes(models, options = {}) {
      const raw = await instantiateSlopIfc(module, layout)
      return withClashCancellation(options, async settings => runClash(raw, models, settings))
    },
  }
  return engine
}

/** Compile the module and wrap it, for a thread that needs no worker. */
export async function createEngine(options: CreateSlopIfcOptions = {}): Promise<SlopIfcEngine> {
  validateCreateOptions(options)
  return engineFromModule(await compileSlopIfcModule(options), options)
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
  if (
    typeof Response !== 'undefined' &&
    response instanceof Response &&
    response.headers.get('content-type') === 'application/wasm' &&
    typeof WebAssembly.compileStreaming === 'function'
  ) {
    return WebAssembly.compileStreaming(response)
  }
  return WebAssembly.compile(await response.arrayBuffer())
}

function absoluteUrl(value: string): URL | undefined {
  try {
    return new URL(value)
  } catch {
    return undefined
  }
}

/**
 * Copy source bytes into a WASM-owned buffer.
 *
 * `File`/`Blob` inputs stream chunk-by-chunk so the main thread never retains a
 * full-file `ArrayBuffer` alongside the WASM copy. Typed-array inputs are
 * copied once and may still be retained by the caller.
 */
async function openSource(
  raw: ReturnType<typeof createWasmRawApi>,
  input: IfcSource,
) {
  if (input instanceof Uint8Array) {
    return raw.open(input)
  }
  if (input instanceof ArrayBuffer) {
    return raw.open(new Uint8Array(input))
  }
  if (typeof Blob !== 'undefined' && input instanceof Blob) {
    const byteLength = input.size
    if (byteLength === 0) {
      throw new IfcInvalidArgumentError('the IFC source is empty')
    }
    if (byteLength > 0xffffffff) {
      throw new IfcInvalidArgumentError(
        'the IFC source exceeds the wasm32 4 GiB address space',
      )
    }
    const ptr = raw.allocSource(byteLength)
    try {
      await fillWasmFromBlob(raw.memory, ptr, byteLength, input)
    } catch (error) {
      try { raw.exports.slopifc_wasm_free(ptr, byteLength) } catch { /* Preserve the read error. */ }
      throw error
    }
    return raw.openAllocated(ptr, byteLength)
  }
  throw new IfcInvalidArgumentError(
    'open() expects a File, Blob, ArrayBuffer or Uint8Array',
  )
}

const BLOB_SLICE_BYTES = 16 * 1024 * 1024
const BLOB_SLICE_CONCURRENCY = 4
const BLOB_SLICE_THRESHOLD = 4 * 1024 * 1024

/**
 * Stream a Blob into the `byteLength`-byte allocation at `ptr`.
 *
 * `byteLength` is the size sampled before allocating. Each chunk is checked
 * against it before it is written, so a Blob whose stream yields more bytes
 * than its declared size can never write past the allocation into the heap.
 * Large Blobs use bounded concurrent `slice().arrayBuffer()` reads to avoid
 * tens of thousands of 64 KiB stream roundtrips while capping transient JS
 * buffers at `BLOB_SLICE_BYTES * BLOB_SLICE_CONCURRENCY` (64 MiB).
 */
async function fillWasmFromBlob(
  memory: WebAssembly.Memory,
  ptr: number,
  byteLength: number,
  blob: Blob,
): Promise<void> {
  const sizeMismatch = (actual: string) =>
    new IfcParseError(`read ${actual} IFC bytes but Blob.size is ${byteLength}`)

  if (byteLength >= BLOB_SLICE_THRESHOLD && typeof blob.slice === 'function') {
    const chunkCount = Math.ceil(byteLength / BLOB_SLICE_BYTES)
    let nextChunk = 0
    let hasFailed = false
    let failed: unknown
    const worker = async () => {
      while (!hasFailed) {
        const index = nextChunk++
        if (index >= chunkCount) return
        const start = index * BLOB_SLICE_BYTES
        const expected = Math.min(BLOB_SLICE_BYTES, byteLength - start)
        const buffer = await blob.slice(start, start + expected).arrayBuffer()
        if (hasFailed) return
        if (buffer.byteLength !== expected) {
          throw sizeMismatch(String(start + buffer.byteLength))
        }
        new Uint8Array(memory.buffer, ptr + start, expected).set(new Uint8Array(buffer))
      }
    }
    const workers = Array.from(
      { length: Math.min(BLOB_SLICE_CONCURRENCY, chunkCount) },
      () => worker().catch((error) => {
        if (!hasFailed) {
          hasFailed = true
          failed = error
        }
      }),
    )
    await Promise.all(workers)
    if (hasFailed) throw failed
    return
  }

  const stream =
    typeof blob.stream === 'function' ? blob.stream() : undefined
  if (stream !== undefined && typeof stream.getReader === 'function') {
    const reader = stream.getReader()
    let offset = 0
    try {
      while (true) {
        const { done, value } = await reader.read()
        if (done) break
        if (value === undefined || value.byteLength === 0) continue
        if (value.byteLength > byteLength - offset) {
          throw sizeMismatch(`more than ${offset + value.byteLength - 1}`)
        }
        new Uint8Array(memory.buffer, ptr + offset, value.byteLength).set(value)
        offset += value.byteLength
      }
    } catch (error) {
      reader.cancel().catch(() => {})
      throw error
    }
    if (offset !== byteLength) throw sizeMismatch(String(offset))
    return
  }

  // Environments without Blob.stream (older Node) fall back to one copy.
  const bytes = new Uint8Array(await blob.arrayBuffer())
  if (bytes.byteLength !== byteLength) throw sizeMismatch(String(bytes.byteLength))
  new Uint8Array(memory.buffer, ptr, byteLength).set(bytes)
}
