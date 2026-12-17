import type { IfcMutationOptions } from './named-editor.js'

export interface IfcTriangleMeshOptions extends IfcMutationOptions {
  /** Collect host and WASM wall-clock timings. Defaults to false. */
  readonly measureTimings?: boolean
  /**
   * Checked before the batch starts and polled between chunks while it is
   * staged. A cancelled batch publishes nothing and throws the signal's
   * reason. Once the batch commits, a later abort has no effect. Session
   * builders check it once, when called.
   */
  readonly signal?: AbortSignal
}

/** Packed, row-major XYZ positions and zero-based, mesh-local triangle indices. */
export interface IfcTriangleMeshColumns {
  readonly positions: Float32Array | Float64Array
  readonly indices: Uint32Array
  /** One (first vertex, first triangle) pair per mesh. The first pair is (0, 0). */
  readonly offsets: Uint32Array
  /** One 0 (open) or 1 (closed) per mesh. */
  readonly closed: Uint8Array
}

export interface IfcCreatedIdRange {
  readonly firstID: bigint
  readonly recordCount: number
}

export interface IfcTriangleMeshMetrics {
  /** Upper bound on the batch's STEP bytes, including record separators. */
  readonly upperBoundBytes: number
  readonly bodyBytes: number
  readonly growCount: number
  readonly committedBytes: number
  /** Committed pages available in the shared page pool at commit. */
  readonly committedSlackBytes: number
  /** Subset of bookkeeping and commit wall time. */
  readonly growMs: number
  readonly checksMs: number
  readonly formattingMs: number
  readonly assemblyMs: number
  readonly bookkeepingMs: number
  readonly commitMs: number
  readonly hostUploadMs: number
  readonly hostDeliveryMs: number
}

export interface IfcTriangleMeshResult extends IfcCreatedIdRange {
  /** One geometry representation item ID per input mesh, in input order. */
  readonly meshIDs: BigUint64Array
  readonly revision: bigint
  readonly metrics: IfcTriangleMeshMetrics
}
