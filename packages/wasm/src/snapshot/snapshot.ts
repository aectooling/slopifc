import { workerInput } from './input-transfer.js'
import {
  IfcEnvironmentError,
  IfcInvalidArgumentError,
  IfcParseError,
  restoreWorkerError,
} from '../errors.js'
import { fromSnapshotWire } from './owned-snapshot.js'
import type {
  ParserWorkerRequest,
  ParserWorkerOneShotPrepareRequest,
  ParserWorkerResponse,
} from './parser-worker-protocol.js'
import { prepareSnapshotOnRuntime } from './prepare-snapshot.js'
import { workerWasmUrl } from './worker-wasm-url.js'
import type { CreateSlopIfcOptions, IfcSource, SlopIfcEngine } from '../core/runtime.types.js'
import type { IfcOwnedSnapshot } from './owned-snapshot.js'
import type { PrepareSnapshotOptions, SnapshotWire } from './snapshot.types.js'

export type {
  PrepareSnapshotOptions,
  PrepareSnapshotPhase,
  PrepareSnapshotProgress,
  IfcSemanticWarningSummary,
  SnapshotWire,
} from './snapshot.types.js'
export type {
  IfcElementDataSnapshot,
  IfcElementDataOptions,
  IfcElementIdentitySnapshot,
  IfcElementDataResolver,
  IfcElementDataResolverCacheMetrics,
  IfcElementMaterialSnapshot,
  IfcElementPropertySetSnapshot,
  IfcElementValueSnapshot,
} from './element-data.js'
export { createElementDataResolver } from './element-data.js'
export type {
  IfcModelSession,
  IfcModelSessionCacheMetrics,
  IfcModelSessionMemoryStats,
  OpenSessionOptions,
} from './session.js'
export type {
  IfcGridAxisSnapshot,
  IfcGridSnapshot,
  IfcLevelSnapshot,
  IfcProductStructureSnapshot,
} from './grid-axes.js'
export type { IfcOwnedSnapshot } from './owned-snapshot.js'
export {
  cloneOwnedMetadataTable,
  cloneOwnedRenderData,
  collectSnapshotTransferables,
  createOwnedSnapshot,
  fromSnapshotWire,
  toSnapshotWire,
} from './owned-snapshot.js'
export {
  prepareSnapshotLocal,
  prepareSnapshotOnRuntime,
  snapshotFromModel,
  prepareSessionSnapshot,
} from './prepare-snapshot.js'

type WorkerSnapshotOptions = PrepareSnapshotOptions &
  Pick<
    CreateSlopIfcOptions,
    | 'wasmUrl'
    | 'wasmBinary'
    | 'wasmModule'
    | 'initialMemoryPages'
    | 'maximumMemoryPages'
  >

function workerWasmSource(
  options: WorkerSnapshotOptions,
  createOptions: CreateSlopIfcOptions,
): Pick<CreateSlopIfcOptions, 'wasmModule' | 'wasmBinary' | 'wasmUrl'> {
  if (options.wasmUrl !== undefined && options.wasmBinary !== undefined) {
    throw new IfcInvalidArgumentError('pass either wasmUrl or wasmBinary, not both')
  }
  if (
    options.wasmModule !== undefined &&
    (options.wasmUrl !== undefined || options.wasmBinary !== undefined)
  ) {
    throw new IfcInvalidArgumentError(
      'pass wasmModule by itself, without wasmUrl or wasmBinary',
    )
  }
  if (createOptions.wasmUrl !== undefined && createOptions.wasmBinary !== undefined) {
    throw new IfcInvalidArgumentError('pass either wasmUrl or wasmBinary, not both')
  }

  // Explicit snapshot sources override the runtime's creation source as a group.
  const source = options.wasmModule !== undefined ||
    options.wasmBinary !== undefined || options.wasmUrl !== undefined
    ? options
    : createOptions
  // Runtime creation retains its original source alongside its compiled module.
  if (source.wasmModule !== undefined) return { wasmModule: source.wasmModule }
  if (source.wasmBinary !== undefined) return { wasmBinary: source.wasmBinary }
  return {
    wasmUrl: workerWasmUrl(source.wasmUrl) ??
      new URL('../slopifc.wasm', import.meta.url).href,
  }
}

function shouldUseWorker(options: PrepareSnapshotOptions): boolean {
  if (options.worker === false) return false
  if (options.worker === true) return typeof Worker !== 'undefined'
  return typeof Worker !== 'undefined' && typeof window !== 'undefined'
}

function createParserWorker(
  workerUrl: PrepareSnapshotOptions['workerUrl'],
): Worker {
  if (workerUrl === undefined) {
    // Vite and webpack 5 only emit a bundled worker chunk when this
    // constructor is a single expression with a string-literal URL. A split
    // `new URL(...)` + `new Worker(url)` inlines parser.worker.ts as a
    // `data:video/mp2t` asset (the MIME type for `.ts`), and the viewer then
    // fails with "parser worker failed to start".
    return new Worker(new URL('../parser.worker.js', import.meta.url), {
      type: 'module',
    })
  }
  if (workerUrl instanceof URL) {
    return new Worker(workerUrl, { type: 'module' })
  }
  return new Worker(new URL(workerUrl, import.meta.url), { type: 'module' })
}

async function prepareSnapshotInWorker(
  input: IfcSource,
  options: WorkerSnapshotOptions,
  createOptions: CreateSlopIfcOptions,
): Promise<IfcOwnedSnapshot> {
  const payload = workerInput(input, options.transferInput)
  const wasmSource = workerWasmSource(options, createOptions)
  const worker = createParserWorker(options.workerUrl)
  try {
    await waitForWorkerReady(worker)
    const {
      worker: _workerFlag,
      workerUrl: _workerUrl,
      transferInput: _transferInput,
      onProgress,
      wasmModule: _wasmModule,
      wasmBinary: _wasmBinary,
      wasmUrl: _wasmUrl,
      initialMemoryPages: _initialMemoryPages,
      maximumMemoryPages: _maximumMemoryPages,
      ...prepareOptions
    } = options
    // postMessage cannot clone URL / function fields — only plain data.
    const workerOptions: NonNullable<ParserWorkerOneShotPrepareRequest['options']> = {
      ...prepareOptions,
      ...wasmSource,
      worker: false,
    }
    const initialMemoryPages =
      options.initialMemoryPages ?? createOptions.initialMemoryPages
    if (initialMemoryPages !== undefined) {
      workerOptions.initialMemoryPages = initialMemoryPages
    }
    const maximumMemoryPages =
      options.maximumMemoryPages ?? createOptions.maximumMemoryPages
    if (maximumMemoryPages !== undefined) {
      workerOptions.maximumMemoryPages = maximumMemoryPages
    }
    const request: ParserWorkerRequest = {
      type: 'prepare',
      source: payload.source,
      options: workerOptions,
    }
    const wire = await requestWorkerSnapshot(worker, request, onProgress, payload.transfer)
    return fromSnapshotWire(wire)
  } finally {
    worker.terminate()
  }
}

function waitForWorkerReady(worker: Worker): Promise<void> {
  return new Promise((resolve, reject) => {
    const onMessage = (event: MessageEvent<ParserWorkerResponse>) => {
      if (event.data?.type !== 'ready') return
      cleanup()
      resolve()
    }
    const onError = (event: ErrorEvent) => {
      cleanup()
      reject(new IfcEnvironmentError(event.message || 'parser worker failed to start'))
    }
    const onMessageError = () => {
      cleanup()
      reject(new IfcEnvironmentError('a parser worker message could not be deserialized'))
    }
    const cleanup = () => {
      worker.removeEventListener('message', onMessage)
      worker.removeEventListener('messageerror', onMessageError)
      worker.removeEventListener('error', onError)
    }
    worker.addEventListener('message', onMessage)
    worker.addEventListener('messageerror', onMessageError)
    worker.addEventListener('error', onError)
  })
}

function requestWorkerSnapshot(
  worker: Worker,
  request: ParserWorkerRequest,
  onProgress: PrepareSnapshotOptions['onProgress'],
  transfer: ArrayBuffer[],
): Promise<SnapshotWire> {
  return new Promise((resolve, reject) => {
    const onMessage = (event: MessageEvent<ParserWorkerResponse>) => {
      const message = event.data
      if (message?.type === 'ready') return
      if (message?.type === 'progress') {
        try {
          onProgress?.(message.progress)
        } catch (error) {
          cleanup()
          reject(error)
        }
        return
      }
      cleanup()
      if (message?.type === 'result') {
        resolve(message.snapshot)
        return
      }
      if (message?.type === 'error') {
        reject(restoreWorkerError(message))
        return
      }
      reject(
        new IfcParseError(
          'parser worker returned an unexpected response',
        ),
      )
    }
    const onError = (event: ErrorEvent) => {
      cleanup()
      reject(new IfcEnvironmentError(event.message || 'parser worker crashed'))
    }
    // Without this, a response that fails to deserialize never settles.
    const onMessageError = () => {
      cleanup()
      reject(new IfcEnvironmentError('a parser worker message could not be deserialized'))
    }
    const cleanup = () => {
      worker.removeEventListener('message', onMessage)
      worker.removeEventListener('messageerror', onMessageError)
      worker.removeEventListener('error', onError)
    }
    worker.addEventListener('message', onMessage)
    worker.addEventListener('messageerror', onMessageError)
    worker.addEventListener('error', onError)
    try {
      worker.postMessage(request, transfer)
    } catch (error) {
      cleanup()
      reject(error)
    }
  })
}

/**
 * Open + prepare an IFC into owned transferable buffers, then release the
 * parser. Uses a dedicated worker when available unless `worker: false`.
 */
export async function prepareSnapshot(
  runtime: SlopIfcEngine,
  input: IfcSource,
  options: WorkerSnapshotOptions = {},
  createOptions: CreateSlopIfcOptions = {},
): Promise<IfcOwnedSnapshot> {
  if (shouldUseWorker(options)) {
    return prepareSnapshotInWorker(input, options, createOptions)
  }
  return prepareSnapshotOnRuntime(runtime, input, options)
}
