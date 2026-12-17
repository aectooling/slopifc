import type { RenderOptions } from './prepare-options.types.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import type { GeometryReport } from './geometry-report.js'
import type { RawBatchMemory } from '../abi/raw-api.types.js'

export interface IfcGeometryBatchOptions extends Omit<RenderOptions, 'diagnostics' | 'diagnosticCapacity'> {
  /** Counters only; defaults to best_effort. */
  diagnostics?: 'best_effort' | 'strict'
  targetBytes?: number
  outputLimitBytes?: number
  scratchLimitBytes?: number
  contextLimitBytes?: number
  cacheLimitBytes?: number
}

/** Native producer counters. Excludes JS copies and the retained parser projection. */
export type IfcGeometryBatchMemory = Readonly<RawBatchMemory>

/** Each result owns its JavaScript arrays and survives iterator/model closure. */
export interface IfcGeometryBatchIterator extends IterableIterator<IfcRenderData>, Disposable {
  /** Copies current counters; returns the last snapshot after close. */
  getReport(): GeometryReport | undefined
  getMemoryStats(): IfcGeometryBatchMemory | undefined
  /** Observed on the next pull; cannot interrupt a synchronous pull. Closed: no-op. */
  cancel(): void
  /** Idempotent. Snapshots counters and releases the native iterator. */
  close(): void
  /** Closed or exhausted iterators return done on every subsequent pull. */
  next(): IteratorResult<IfcRenderData>
  return(): IteratorResult<IfcRenderData>
}
