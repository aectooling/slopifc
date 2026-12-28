import type { RenderOptions } from './prepare-options.types.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import type { RawBatchMemory, RawLiveStats } from '../abi/raw-api.types.js'

/**
 * Geometry of the current edited revision (M4-B), selected or full, without a
 * save/reopen. `expressIDs`/`entityTypes` select products; omit both for the
 * full scene. Output equals a save/reopen of the same revision.
 */
export interface IfcEditedGeometryOptions extends Omit<RenderOptions, 'diagnostics' | 'diagnosticCapacity'> {
  /** Refuse unless the model is still at this content revision. */
  expectedRevision?: bigint
  /**
   * Cap on every byte the WASM preparation requests, result included; for
   * `iterEditedGeometry`, on every byte the iteration holds requested at
   * once (projection, context, scratch and the batch being built). The role
   * index and role delta are owner state charged to the edit memory limit
   * instead, reported as `indexBytes` and `deltaBytes`. A request over the
   * cap is refused with code `resource_limit`, deterministically, and earlier
   * results stay valid. Omit for no cap.
   */
  maxRequestBytes?: number | bigint
}

/** A one-shot preparation can share a displayed scene's origin, in engineering metres. */
export interface IfcGeometryPrepareOptions extends IfcEditedGeometryOptions {
  /** Accepts renderData.modelOrigin directly. Requires coordinateToOrigin. */
  modelOrigin?: ArrayLike<number>
}

/** Historical selection uses express IDs in the pinned revision. */
export interface IfcViewGeometryOptions extends Omit<IfcGeometryPrepareOptions, 'entityTypes' | 'expectedRevision'> {
  expressIDs: readonly (bigint | number)[]
}

export interface IfcEditedGeometryBatchOptions extends IfcEditedGeometryOptions {
  diagnostics?: 'best_effort' | 'strict'
  targetBytes?: number
  outputLimitBytes?: number
  scratchLimitBytes?: number
  /**
   * Preparation context, the live projection and its window included (see
   * `projectionBytes`). A projection over it refuses with `resource_limit`.
   */
  contextLimitBytes?: number
  cacheLimitBytes?: number
}

/**
 * Mapped-mesh cache admission of a preparation. Normals use the legacy cached
 * mode, so two scenes have bit-identical mapped normals only when their
 * `preflightEnabled` agree. Patch a displayed scene only while
 * `geometryAdmissionCompatible` holds; otherwise refresh it in full.
 */
export interface IfcGeometryAdmission {
  readonly revision: bigint
  readonly normalMode: 'legacy_cached' | 'unknown'
  readonly preflightEnabled: boolean
  readonly mappedItems: number
  readonly representationMaps: number
}

/**
 * Native counters of an edited-geometry operation. Excludes JS copies.
 * `peakBytes` is the requested peak, refused or not; an iterator reports its
 * own record (`getStats`), which later prepares and commits never change.
 */
export type IfcEditedGeometryStats = Readonly<Omit<RawLiveStats, 'status'>>

export interface IfcEditedGeometry {
  /** Owned arrays; valid after the model or session closes. */
  readonly renderData: IfcRenderData
  /** Content revision the geometry was prepared from. */
  readonly revision: bigint
  /** 'selected' when either product IDs or representation constraints were supplied. */
  readonly scope: 'full' | 'selected'
  readonly admission: IfcGeometryAdmission
  readonly stats: IfcEditedGeometryStats
}

/** Each result owns its JavaScript arrays and survives iterator/model closure. */
export interface IfcEditedGeometryIterator extends IterableIterator<IfcRenderData>, Disposable {
  /** Content revision pinned for the iterator's lifetime. */
  readonly revision: bigint
  /** This iterator's own statistics, kept after close. */
  getStats(): IfcEditedGeometryStats | undefined
  getMemoryStats(): Readonly<RawBatchMemory> | undefined
  /** Idempotent; releases the pinned revision. */
  close(): void
  next(): IteratorResult<IfcRenderData>
  return(): IteratorResult<IfcRenderData>
}
