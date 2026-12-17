import type {
  AuthorRequest,
  AuthorResult,
  AuthorWorkerMessage,
  AuthorWorkerPhase,
  AuthorWorkloadKind,
} from './author'
import type {
  BenchRequest,
  BenchResult,
  EngineId,
  WorkerMessage,
  WorkerPhase,
} from './protocol'

function spawn(engine: EngineId): Worker {
  switch (engine) {
    case 'slopifc':
      return new Worker(new URL('../workers/slopifc.worker.ts', import.meta.url), {
        type: 'module',
      })
    case 'ifc-lite':
      return new Worker(new URL('../workers/ifclite.worker.ts', import.meta.url), {
        type: 'module',
      })
    case 'web-ifc':
      return new Worker(new URL('../workers/webifc.worker.ts', import.meta.url), {
        type: 'module',
      })
  }
}

function spawnAuthor(engine: EngineId): Worker {
  switch (engine) {
    case 'slopifc':
      return new Worker(
        new URL('../workers/slopifc.author.worker.ts', import.meta.url),
        { type: 'module' },
      )
    case 'ifc-lite':
      return new Worker(
        new URL('../workers/ifclite.author.worker.ts', import.meta.url),
        { type: 'module' },
      )
    case 'web-ifc':
      return new Worker(
        new URL('../workers/webifc.author.worker.ts', import.meta.url),
        { type: 'module' },
      )
  }
}

export interface RunOptions {
  engine: EngineId
  /** Each worker owns an independent transferred copy of the source bytes. */
  bytes: ArrayBuffer
  fileName: string
  wasmUrl?: string
  sampleRows: number
  onPhase: (phase: WorkerPhase) => void
  signal?: AbortSignal
}

/**
 * Run one engine in a freshly spawned worker and terminate it afterwards.
 *
 * A fresh worker per engine per run isolates worker-local state and model
 * allocations. Browser-wide HTTP and compiled-code caches remain shared.
 */
export function runOne(options: RunOptions): Promise<BenchResult> {
  const { engine, bytes, fileName, wasmUrl, sampleRows, onPhase, signal } =
    options

  return new Promise<BenchResult>((resolve) => {
    if (signal?.aborted) {
      resolve({ ok: false, engine, message: 'cancelled' })
      return
    }
    let worker: Worker
    try {
      worker = spawn(engine)
    } catch (error) {
      resolve({
        ok: false,
        engine,
        message: error instanceof Error ? error.message : String(error),
      })
      return
    }
    let settled = false
    const finish = (result: BenchResult) => {
      if (settled) return
      settled = true
      signal?.removeEventListener('abort', onAbort)
      worker.onmessage = null
      worker.onerror = null
      worker.onmessageerror = null
      worker.terminate()
      resolve(result)
    }
    function onAbort() {
      finish({ ok: false, engine, message: 'cancelled' })
    }

    worker.onmessage = (event: MessageEvent<WorkerMessage>) => {
      const message = event.data
      if (message.ok === 'phase') {
        onPhase(message.phase)
        return
      }
      finish(message)
    }
    worker.onerror = (event) => {
      finish({ ok: false, engine, message: event.message || 'worker failed' })
    }
    worker.onmessageerror = () => {
      finish({ ok: false, engine, message: 'could not read worker response' })
    }

    signal?.addEventListener('abort', onAbort, { once: true })
    if (signal?.aborted) {
      onAbort()
      return
    }

    const request: BenchRequest = {
      bytes,
      fileName,
      wasmUrl,
      sampleRows,
    }
    try {
      worker.postMessage(request, [bytes])
    } catch (error) {
      finish({
        ok: false,
        engine,
        message: error instanceof Error ? error.message : String(error),
      })
    }
  })
}

export interface AuthorRunOptions {
  engine: EngineId
  kind: AuthorWorkloadKind
  count: number
  wasmUrl?: string
  onPhase: (phase: AuthorWorkerPhase) => void
  signal?: AbortSignal
}

/** Run one author-from-scratch engine job in a freshly spawned worker. */
export function runAuthorOne(options: AuthorRunOptions): Promise<AuthorResult> {
  const { engine, kind, count, wasmUrl, onPhase, signal } = options

  return new Promise<AuthorResult>((resolve) => {
    if (signal?.aborted) {
      resolve({ ok: false, engine, message: 'cancelled' })
      return
    }
    let worker: Worker
    try {
      worker = spawnAuthor(engine)
    } catch (error) {
      resolve({
        ok: false,
        engine,
        message: error instanceof Error ? error.message : String(error),
      })
      return
    }
    let settled = false
    const finish = (result: AuthorResult) => {
      if (settled) return
      settled = true
      signal?.removeEventListener('abort', onAbort)
      worker.onmessage = null
      worker.onerror = null
      worker.onmessageerror = null
      worker.terminate()
      resolve(result)
    }
    function onAbort() {
      finish({ ok: false, engine, message: 'cancelled' })
    }

    worker.onmessage = (event: MessageEvent<AuthorWorkerMessage>) => {
      const message = event.data
      if (message.ok === 'phase') {
        onPhase(message.phase)
        return
      }
      finish(message)
    }
    worker.onerror = (event) => {
      finish({ ok: false, engine, message: event.message || 'worker failed' })
    }
    worker.onmessageerror = () => {
      finish({ ok: false, engine, message: 'could not read worker response' })
    }

    signal?.addEventListener('abort', onAbort, { once: true })
    if (signal?.aborted) {
      onAbort()
      return
    }

    const request: AuthorRequest = { kind, count, wasmUrl }
    try {
      worker.postMessage(request)
    } catch (error) {
      finish({
        ok: false,
        engine,
        message: error instanceof Error ? error.message : String(error),
      })
    }
  })
}
