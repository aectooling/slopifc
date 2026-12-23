import type { WasmRawApi } from '../abi/raw-api.js'
import { withCleanup } from '../cleanup.js'
import { IfcError } from '../errors.js'
import { createOwnedBatchRenderData } from '../tables/render-data.js'
import type { GeometryReport } from './geometry-report.js'
import type { IfcGeometryBatchIterator, IfcGeometryBatchMemory } from './geometry-batches.types.js'

/** The caller has already begun the native iterator. */
export function createGeometryBatchIterator(
  initialRaw: WasmRawApi,
  initialMemory: WebAssembly.Memory,
  handle: number,
  onClose: () => void,
): IfcGeometryBatchIterator {
  let raw: WasmRawApi | undefined = initialRaw
  let memory: WebAssembly.Memory | undefined = initialMemory
  let notifyClosed: (() => void) | undefined = onClose
  let report: GeometryReport | undefined
  let stats: IfcGeometryBatchMemory | undefined
  const iterator: IfcGeometryBatchIterator = {
    getReport() {
      if (raw) report = raw.batchReport(handle) as GeometryReport
      return report
    },
    getMemoryStats() {
      if (raw) stats = raw.batchMemory(handle)
      return stats
    },
    cancel() { raw?.cancelBatches(handle) },
    close() {
      if (!raw) return
      const active = raw
      let failure: unknown
      try { report = active.batchReport(handle) as GeometryReport } catch (error) { failure = error }
      try { stats = active.batchMemory(handle) } catch (error) { failure ??= error }
      try { active.closeBatchIterator(handle) }
      finally {
        raw = undefined
        memory = undefined
        const notify = notifyClosed
        notifyClosed = undefined
        notify?.()
      }
      if (failure !== undefined) throw failure
    },
    next() {
      if (!raw || !memory) return { done: true, value: undefined }
      try {
        const batch = raw.nextBatch(handle)
        if (batch === 0) {
          iterator.close()
          return { done: true, value: undefined }
        }
        const activeRaw = raw
        const activeMemory = memory
        const value = withCleanup(
          () => createOwnedBatchRenderData(activeRaw, activeMemory, batch),
          () => activeRaw.closeBatch(batch),
        )
        return { done: false, value }
      } catch (error) {
        // Preserve the primary error even if snapshotting or cleanup also fails.
        try { iterator.close() } catch { /* native close still ran */ }
        if (error instanceof IfcError && report !== undefined) error.report = report
        throw error
      }
    },
    return() { iterator.close(); return { done: true, value: undefined } },
    [Symbol.iterator]() { return iterator },
    [Symbol.dispose]() { iterator.close() },
  }
  return iterator
}
