import { execFile } from 'node:child_process'
import { createServer, type Server } from 'node:http'
import type { AddressInfo } from 'node:net'
import { fileURLToPath } from 'node:url'
import { promisify } from 'node:util'
import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from 'vitest'
import { startParserWorker } from '../src/snapshot/parser-worker.js'

const run = promisify(execFile)

// Bun runs the packaged worker in a real Worker; vitest's Node has none.
describe.concurrent('worker session', () => {
  it.each([
    'streams geometry and reads elements as an in-thread session does',
    'allows metadata-only prepareSnapshot() after iterGeometry().close()',
    'refuses option keys it does not know',
    'accepts every option prepareSnapshot documents',
    'reads the runtime options once and names a broken WASM file',
    'names a worker file that does not load',
    'rejects pending calls and the iterator when the worker crashes',
    'aborts an open that is starting or running',
    'rejects calls in flight when the session is disposed',
  ])('%s', async (name) => {
    await run('bun', [fileURLToPath(new URL('fixtures/worker-session.mjs', import.meta.url)), name], { timeout: 30_000 })
  }, 35_000)
})

describe('worker start', () => {
  const created: { url: string; worker: EventTarget }[] = []
  class StubWorker extends EventTarget {
    constructor(url: URL | string) { super(); created.push({ url: String(url), worker: this }) }
    terminate() {}
  }
  let server: Server
  let base = ''
  beforeAll(async () => {
    server = createServer((request, response) => {
      if (request.url === '/fallback.js') response.writeHead(200, { 'content-type': 'text/html; charset=utf-8' }).end('<!doctype html>')
      else if (request.url === '/served.js') response.writeHead(200, { 'content-type': 'text/javascript' }).end('import "./gone.js"')
      else response.writeHead(404).end()
    })
    await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve))
    base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`
  })
  afterAll(() => server.close())
  afterEach(() => { vi.unstubAllGlobals(); vi.useRealTimers(); created.length = 0 })

  it.each([
    ['/missing.js', 'the server answered 404'],
    ['/fallback.js', 'answered with an HTML page'],
    ['/served.js', 'a module it imports is missing'],
  ])('explains why %s did not load', async (path, cause) => {
    vi.stubGlobal('Worker', StubWorker)
    const { ready } = startParserWorker(base + path)
    created[0]!.worker.dispatchEvent(new Event('error'))
    await expect(ready).rejects.toThrow(`cannot load the parser worker from ${base}${path}: `)
    await expect(ready).rejects.toThrow(cause)
  })

  it('loads a cross-origin script through a same-origin module', async () => {
    vi.stubGlobal('Worker', StubWorker)
    vi.stubGlobal('origin', 'https://app.example')
    startParserWorker('https://app.example/parser.worker.js').terminate()
    const cdn = startParserWorker('https://cdn.example/parser.worker.js')
    expect(created[0]!.url).toBe('https://app.example/parser.worker.js')
    expect(created[1]!.url).toMatch(/^blob:/)
    expect(await (await fetch(created[1]!.url)).text()).toBe('import "https://cdn.example/parser.worker.js"')
    cdn.terminate()
  })

  // webpack and Next.js replace import.meta.url with a path on the build machine.
  it('does not take a build path for the address of the worker', async () => {
    vi.stubGlobal('Worker', StubWorker)
    vi.stubGlobal('location', new URL('https://app.example/models/1'))
    const { ready } = startParserWorker(undefined)
    created[0]!.worker.dispatchEvent(new Event('error'))
    await expect(ready).rejects.toThrow('cannot load the parser worker that the bundler emitted. Serve')
    startParserWorker('/worker.js').terminate()
    expect(created[1]!.url).toBe('https://app.example/worker.js')
  })

  it('refuses a worker of another version and one that never reports', async () => {
    vi.stubGlobal('Worker', StubWorker)
    vi.useFakeTimers()
    const stale = startParserWorker(base + '/old.js')
    created[0]!.worker.dispatchEvent(new MessageEvent('message', { data: { type: 'ready', version: '0.0.1' } }))
    await expect(stale.ready).rejects.toThrow(/old\.js is version 0\.0\.1, but the package is/)
    const silent = startParserWorker(base + '/other.js')
    vi.advanceTimersByTime(60_000)
    await expect(silent.ready).rejects.toThrow(/other\.js did not start within 60 seconds/)
  })
})
