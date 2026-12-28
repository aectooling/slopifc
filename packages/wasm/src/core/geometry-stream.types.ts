import type { IfcRenderData } from '../tables/render-data.types.js'
import type { IfcEditedGeometryBatchOptions } from './edited-geometry.types.js'

/**
 * Edited full geometry as a stream of product windows (M6). Each window
 * projects only the rows its products' render closure needs, so a full
 * scene of an edited revision fits the 128 MiB Full geometry gate. Options
 * are those of `iterEditedGeometry` for the full scene, plus the window cut
 * and an optional fixed frame.
 */
export interface IfcEditedGeometryStreamOptions extends Omit<IfcEditedGeometryBatchOptions, keyof import('./prepare-options.types.js').RepresentationOptions | 'expressIDs' | 'entityTypes' | 'includeSubtypes'> {
  /** Window cut: record bytes of a window's render closure. Default 2 MiB. */
  windowBytes?: number
  /**
   * Render every batch in this frame (a displayed scene's
   * `IfcGeometryRefreshScene.frame`). Omitted, the first batch captures one
   * and later batches use it (`getFrame`).
   */
  frame?: { readonly reference: ArrayLike<number>; readonly origin: ArrayLike<number> }
}

/** Bounds reference (source length units) and rebase origin (metres) of every batch. */
export interface IfcGeometryStreamFrame {
  readonly reference: readonly [number, number, number]
  readonly origin: readonly [number, number, number]
}

/** A stream's record, read after each pull and kept after close. */
export interface IfcEditedGeometryStreamSummary {
  readonly revision: bigint
  /** `base`: base store and shared ID table; `window`: plus the full topology window; `walk`: per-window topology walk. */
  readonly mode: 'base' | 'window' | 'walk'
  readonly topology: 'hook' | 'window'
  /** Every window is prepared. */
  readonly finished: boolean
  readonly products: number
  readonly windows: number
  readonly batches: number
  readonly renderedProducts: number
  /** Products excluded for a resource limit: a full refresh stream with any does not publish. */
  readonly resourceExclusions: number
  readonly facesAreLeaves: boolean
  readonly closureRows: number
  readonly projectedRows: number
  /** Requested bytes: all the stream held at once (unreleased batches included). */
  readonly peakBytes: number
  readonly tableBytes: number
  readonly fullWindowBytes: number
  readonly deltaBytes: number
  readonly maxWindowBytes: number
  readonly cache: {
    readonly preflightEnabled: boolean
    /** The repeated-product scan over every product enabled the cache. */
    readonly preEnabled: boolean
    readonly enabled: boolean
    readonly bailedOut: boolean
    readonly hits: number
    readonly misses: number
    readonly evictions: number
  }
  /** Undefined until the first batch fixes the frame. */
  readonly frame: IfcGeometryStreamFrame | undefined
}

/** One pull: owned arrays of a batch, a window without instances, or the end. */
export type IfcEditedGeometryStreamStep =
  | { readonly kind: 'batch'; readonly renderData: IfcRenderData }
  | { readonly kind: 'pending' }
  | { readonly kind: 'done' }

/**
 * A pulled stream. Each pull prepares at most one window, so a host can
 * cancel between windows; `next()` skips windows without instances. Each
 * batch owns its arrays and survives the stream, model and session.
 */
export interface IfcEditedGeometryStream extends IterableIterator<IfcRenderData>, Disposable {
  /** Content revision pinned for the stream's lifetime. */
  readonly revision: bigint
  pull(): IfcEditedGeometryStreamStep
  getSummary(): IfcEditedGeometryStreamSummary | undefined
  getFrame(): IfcGeometryStreamFrame | undefined
  /** Idempotent; releases the stream's pin and native state. */
  close(): void
  next(): IteratorResult<IfcRenderData>
  return(): IteratorResult<IfcRenderData>
}

/** The worker session's stream: one request per pull. */
export interface IfcAsyncEditedGeometryStream extends AsyncIterableIterator<IfcRenderData>, AsyncDisposable {
  readonly revision: bigint
  pull(): Promise<IfcEditedGeometryStreamStep>
  /** The last summary the session observed. */
  getSummary(): IfcEditedGeometryStreamSummary | undefined
  getFrame(): IfcGeometryStreamFrame | undefined
  /**
   * Stop after the window in flight: its batch is released, not returned,
   * and later pulls report the end. Idempotent.
   */
  cancel(): Promise<void>
  close(): Promise<void>
  return(): Promise<IteratorResult<IfcRenderData>>
}
