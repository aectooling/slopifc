import { SLOPIFC_VERSION } from '../core/version.js'
import { IfcEnvironmentError } from '../errors.js'
import type { ParserWorkerResponse } from './parser-worker-protocol.js'

const HINT = 'Serve the worker file with your app or pass workerUrl; see "Bundlers and CDNs" in the @aectooling/slopifc-wasm README.'
/** A worker script that loads but is not the parser worker never reports. */
const START_TIMEOUT_MS = 60_000
const PROBE_TIMEOUT_MS = 5_000

export function shouldUseWorker(options: { worker?: boolean }): boolean {
  if (options.worker === false) return false
  if (options.worker === true) return typeof Worker !== 'undefined'
  return typeof Worker !== 'undefined' && typeof window !== 'undefined'
}

/** Where the worker is when no bundler rewrote the constructor below. */
function unbundledUrl(): URL {
  // Not a literal `new URL(...)`: a bundler would emit the raw file as an asset.
  const path = ['..', 'parser.worker.js'].join('/')
  return new URL(path, import.meta.url)
}

/** webpack replaces `import.meta.url` with this file's path on the build machine, which a page cannot load. */
const isBuildPath = () => import.meta.url.startsWith('file:') && typeof location === 'object' && location.protocol !== 'file:'

/** This module still sits in the package's own layout, so the default URL is exact. */
const isUnbundled = () => !isBuildPath() && /\/snapshot\/parser-worker\.js(?:[?#]|$)/.test(import.meta.url)

function isCrossOrigin(url: URL): boolean {
  return /^https?:$/.test(url.protocol) && typeof origin === 'string' && url.origin !== origin
}

function construct(url: URL | string | undefined): Worker {
  if (url !== undefined) return new Worker(url, { type: 'module' })
  // Vite and webpack 5 only emit a bundled worker chunk when this constructor
  // is a single expression with a string-literal URL. A split `new URL(...)` +
  // `new Worker(url)` inlines parser.worker.ts as a `data:video/mp2t` asset
  // (the MIME type for `.ts`), and the worker then fails to start.
  return new Worker(new URL('../parser.worker.js', import.meta.url), { type: 'module' })
}

/** Ask the server why the script did not load: the browser's event does not say. */
async function probe(url: URL): Promise<string> {
  try {
    const response = await fetch(url, { signal: AbortSignal.timeout(PROBE_TIMEOUT_MS) })
    response.body?.cancel().catch(() => {})
    if (!response.ok) return `the server answered ${response.status}`
    if (/^text\/html/i.test(response.headers.get('content-type') ?? '')) {
      return "the server answered with an HTML page, usually the app's fallback for a missing file"
    }
    return 'the file itself is served, so a module it imports is missing or a content security policy blocks it'
  } catch {
    return 'it could not be fetched (no connection, or no CORS headers)'
  }
}

const located = (event: ErrorEvent) => event.filename ? ` (${event.filename}:${event.lineno})` : ''

/** Why a worker that had started stopped. */
export function workerCrashMessage(event: ErrorEvent): string {
  return `the parser worker crashed${event.message ? `: ${event.message}${located(event)}` : ''}`
}

/**
 * Start the parser worker. `ready` settles in every case: it rejects with the
 * worker URL and a cause when the script does not load, fails while starting,
 * never reports, or belongs to another package version. `terminate` before that
 * leaves it pending: the caller has already told its own user why it stopped.
 */
export function startParserWorker(workerUrl: URL | string | undefined): { worker: Worker; ready: Promise<void>; terminate(): void } {
  const url = workerUrl !== undefined ? new URL(workerUrl, isBuildPath() ? location.href : import.meta.url)
    : isUnbundled() ? unbundledUrl() : undefined
  const from = url !== undefined ? ` from ${url.href}`
    : isBuildPath() ? ' that the bundler emitted'
    : ` that the bundler emitted for ${import.meta.url} (a bundler that emits none leaves it at ${unbundledUrl().href})`
  // Browsers refuse a cross-origin worker script but let a same-origin module
  // worker import one, given CORS headers. So the worker is then a blob that
  // only imports the real script, which keeps its own `import.meta.url`.
  const wrapper = url !== undefined && isCrossOrigin(url)
    ? URL.createObjectURL(new Blob([`import ${JSON.stringify(url.href)}`], { type: 'text/javascript' }))
    : undefined
  let worker: Worker
  try {
    worker = construct(wrapper ?? (workerUrl === undefined ? undefined : url))
  } catch (error) {
    throw new IfcEnvironmentError(`cannot start the parser worker${from}: ${error instanceof Error ? error.message : String(error)}. ${HINT}`, { cause: error })
  }
  let release = () => {}
  const ready = new Promise<void>((resolve, reject) => {
    release = () => {
      clearTimeout(timer)
      if (wrapper !== undefined) URL.revokeObjectURL(wrapper)
      worker.removeEventListener('message', onMessage)
      worker.removeEventListener('messageerror', onMessageError)
      worker.removeEventListener('error', onError)
    }
    const settle = (failure?: string) => {
      release()
      if (failure === undefined) resolve()
      else reject(new IfcEnvironmentError(`${failure}. ${HINT}`))
    }
    const onMessage = ({ data }: MessageEvent<ParserWorkerResponse>) => {
      if (data?.type !== 'ready') return
      settle(data.version === SLOPIFC_VERSION ? undefined
        : `the parser worker${from} is version ${data.version ?? 'unknown'}, but the package is ${SLOPIFC_VERSION}`)
    }
    const onMessageError = () => settle(`the parser worker${from} sent a message that could not be deserialized`)
    const onError = (event: ErrorEvent) => {
      // A script that ran and threw has a message; a load failure has none.
      if (event.message) return settle(`the parser worker${from} failed to start: ${event.message}${located(event)}`)
      clearTimeout(timer)
      if (url === undefined) return settle(`cannot load the parser worker${from}`)
      void probe(url).then(cause => settle(`cannot load the parser worker${from}: ${cause}`))
    }
    const timer = setTimeout(() => settle(`the parser worker${from} did not start within ${START_TIMEOUT_MS / 1000} seconds`), START_TIMEOUT_MS)
    worker.addEventListener('message', onMessage)
    worker.addEventListener('messageerror', onMessageError)
    worker.addEventListener('error', onError)
  })
  return { worker, ready, terminate: () => { release(); worker.terminate() } }
}
