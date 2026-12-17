import { IfcError } from '../errors.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import type { GeometryReport } from '../core/geometry-report.js'
import type { IfcGeometryBatchMemory } from '../core/geometry-batches.types.js'
import type { IfcAsyncGeometryBatchIterator } from './session.types.js'

export interface BatchSnapshot {
  report: GeometryReport | undefined
  memory: IfcGeometryBatchMemory | undefined
}

/** Internal control used when the session owns teardown instead of the stream. */
export interface AsyncBatchControl extends IfcAsyncGeometryBatchIterator {
  invalidate(error: unknown): void
  refresh(): void
}

export function createAsyncBatches(
  pull: () => Promise<IteratorResult<IfcRenderData>>,
  finish: () => Promise<void>,
  cancel: () => Promise<void>,
  snapshot: () => BatchSnapshot,
  release: () => void,
  assertUsable: () => void,
): AsyncBatchControl {
  let backend: {
    pull: typeof pull
    finish: typeof finish
    cancel: typeof cancel
    snapshot: typeof snapshot
    release: typeof release
    assertUsable: typeof assertUsable
  } | undefined = { pull, finish, cancel, snapshot, release, assertUsable }
  let observed: BatchSnapshot = { report: undefined, memory: undefined }
  let tail: Promise<unknown> = Promise.resolve()
  let closing = false
  let invalidated: { error: unknown } | undefined
  let cleanup: Promise<void> | undefined
  let closeRequest: Promise<void> | undefined
  const assertNotInvalidated = () => { if (invalidated) throw invalidated.error }

  const queue = <T>(operation: () => Promise<T>): Promise<T> => {
    const result = tail.then(operation)
    tail = result.catch(() => {})
    return result
  }
  const releaseBackend = () => {
    const active = backend
    backend = undefined
    active?.release()
  }
  const finishOnce = (): Promise<void> => {
    closing = true
    return cleanup ??= (async () => {
      const active = backend
      if (!active) return
      let failed = false
      try { await active.finish() }
      catch (error) { failed = true; throw error }
      finally {
        try { if (backend === active) observed = active.snapshot() }
        catch (error) { if (!failed) throw error }
        finally { releaseBackend() }
      }
    })()
  }
  const fail = async (error: unknown): Promise<never> => {
    try { await finishOnce() } catch { /* Preserve the pull/cancel error. */ }
    if (error instanceof IfcError && error.report !== undefined) observed = { ...observed, report: error.report }
    throw error
  }

  const iterator: AsyncBatchControl = {
    [Symbol.asyncIterator]() { return iterator },
    getReport() { return structuredClone(observed.report) },
    getMemoryStats() { return structuredClone(observed.memory) },
    refresh() { if (backend) observed = backend.snapshot() },
    next() {
      return queue(async () => {
        assertNotInvalidated()
        if (closing || !backend) return { done: true, value: undefined }
        const active = backend
        try {
          active.assertUsable()
          const result = await active.pull()
          assertNotInvalidated()
          observed = active.snapshot()
          if (result.done) await finishOnce()
          return result
        } catch (error) { return fail(error) }
      })
    },
    close() {
      closing = true
      return closeRequest ??= queue(finishOnce)
    },
    cancel() {
      return queue(async () => {
        if (closing || !backend) return
        const active = backend
        try {
          active.assertUsable()
          await active.cancel()
          assertNotInvalidated()
          observed = active.snapshot()
        } catch (error) { return fail(error) }
      })
    },
    async return() { await iterator.close(); return { done: true, value: undefined } },
    async [Symbol.asyncDispose]() { await iterator.close() },
    invalidate(error) {
      invalidated = { error }
      closing = true
      // Session teardown releases the native model/worker; don't send another close.
      releaseBackend()
    },
  }
  return iterator
}
