import {
  IfcInvalidArgumentError,
  namedEditError,
  IfcParseError,
  IfcUnsupportedSchemaError,
} from '../errors.js'
import { runClash, withClashCancellation } from './clash.js'
import { createIfcModel } from './model.js'
import { checkOptionKeys, createModelKeys, openKeys } from './option-keys.js'
import {
  createWasmConversionBridge,
  createWasmRawApi,
} from '../abi/raw-api.js'
import type {
  CreateSlopIfcOptions,
  IfcSource,
  SlopIfcEngine,
} from './runtime.types.js'
import { type WasmMemoryLayout, WASM_TABLE_BASE, WASM_STACK_BYTES, planMemoryLayout, readModuleMemoryInfo, validateCreateOptions, compileSlopIfcModule } from './wasm-module.js'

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
  roofQuery?: typeof import('./roof-at.js').roofAt,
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
      }, roofQuery)
    },
    async createModel(options = {}) {
      checkOptionKeys(options, createModelKeys, 'createModel()')
      const { schema = 'IFC4', timestamp = new Date().toISOString() } = options
      const schemaID = ['IFC4', 'IFC2X3', 'IFC4X3_ADD2'].indexOf(schema)
      if (schemaID < 0) throw new IfcUnsupportedSchemaError(schema)
      if (typeof timestamp !== 'string') namedEditError('invalid_value', 'createModel timestamp must be an ISO 8601 string.', {}, 'Pass an ISO 8601 date-time string, or omit timestamp to use the current time.')
      const raw = await instantiateSlopIfc(module, layout)
      const { handle, info } = raw.createModel(schemaID, timestamp)
      return createIfcModel(raw, raw.memory, handle, { ...info, sourceName: 'model.ifc' }, roofQuery)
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
