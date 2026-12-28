import type { IfcConversionResult, IfcConvertOptions } from './conversion.types.js'
import type { IfcModel } from './model.types.js'
import type { IfcBootstrapOptions, IfcCreateModelOptions } from './authoring.js'
import type { IfcOwnedSnapshot } from '../snapshot/owned-snapshot.js'
import type { PrepareSnapshotOptions } from '../snapshot/snapshot.types.js'
import type {
  IfcModelSession,
  OpenSessionOptions,
} from '../snapshot/session.types.js'

export interface CreateSlopIfcOptions {
  /** Defaults to the `slopifc.wasm` colocated with the package entry point. */
  wasmUrl?: URL | string
  wasmBinary?: ArrayBuffer | Uint8Array
  /** Reuse an already compiled module, including across dedicated workers. */
  wasmModule?: WebAssembly.Module
  fetch?: typeof globalThis.fetch
  /**
   * Initial 64 KiB WebAssembly pages per model. Defaults to, and is raised to
   * at least, the pages that hold the 1 MiB Zig stack plus the module's static
   * data (read from its `dylink.0` section). The stack sits below static data,
   * so an overflow traps instead of overwriting it.
   */
  initialMemoryPages?: number
  /**
   * Must be at least the stack plus static data described above; a smaller
   * value throws `IfcInvalidArgumentError` naming the minimum. Defaults to
   * 65,535 pages so the top 64 KiB stays unmapped and a stack overflow always
   * traps.
   */
  maximumMemoryPages?: number
}

/** Byte sources accepted by {@link SlopIfcRuntime.open}. */
export type IfcSource = File | Blob | ArrayBuffer | Uint8Array

/** The part of a runtime that runs on the calling thread and needs no worker. */
export type SlopIfcEngine = Pick<SlopIfcRuntime, 'open' | 'createModel' | 'convert'>

/**
 * A compiled slopifc module.
 *
 * Compilation is shared; every opened model gets its own instance and linear
 * memory so models cannot invalidate each other's views.
 */
export interface SlopIfcRuntime {
  readonly version: string
  readonly abiVersion: number
  /**
   * Generate a 22-character IFC GlobalId synchronously without an open model.
   * Supply exactly 16 bytes for the same result as `model.edit.generateGlobalId`,
   * or omit them to use `crypto.getRandomValues`.
   */
  generateGlobalId(randomBytes?: Uint8Array): string
  open(
    input: IfcSource,
    options?: {
      /** Reported in errors; defaults to the `File` name when available. */
      sourceName?: string
    },
  ): Promise<IfcModel>
  /** Create a zero-entity model with an editable Part 21 envelope. */
  createModel(options?: IfcCreateModelOptions): Promise<IfcModel>
  /** Open, convert to JavaScript-owned Blobs, then close the temporary model. */
  convert(
    input: IfcSource,
    options: IfcConvertOptions,
  ): Promise<IfcConversionResult>
  /**
   * Open, prepare, copy renderer-ready buffers into owned ArrayBuffers, then
   * release the parser (and terminate the parser worker when used).
   */
  prepareSnapshot(
    input: IfcSource,
    options?: PrepareSnapshotOptions,
  ): Promise<IfcOwnedSnapshot>
  /** Open a parser that stays alive for render-first and lazy element queries. */
  openSession(
    input: IfcSource,
    options?: OpenSessionOptions,
  ): Promise<IfcModelSession>
  /** Bootstrap a clean IFC4 session and return the baseline bytes it opened. */
  createSession(bootstrap: IfcBootstrapOptions, options?: OpenSessionOptions): Promise<{ session: IfcModelSession; source: Blob }>
  /** Sessions use zero-based model IDs and align to a shared projected CRS when present.
   * Render uploads are already positioned by the caller. Do not mix the two forms. */
  detectClashes(models: readonly import('./clash.types.js').IfcClashModel[] | readonly IfcModelSession[], options?: import('./clash.types.js').IfcClashOptions & { alignment?: 'auto' | 'local' }): Promise<import('../core/clash.types.js').IfcClashReportSummaryAndRows>
  /**
   * M7 C1b: compare two independent IFC files with the v1 contract. Opens a
   * dedicated session on `from` (a parser worker by default in a window),
   * streams `to` into the same owner and runs the C1a engine there. The
   * report owns the session; `release()` disposes it.
   */
  compare(request: import('./compare.js').IfcFileCompareRequest): Promise<import('./compare.js').IfcCompareReport>
}
