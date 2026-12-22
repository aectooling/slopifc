import type { IfcMetadataColumn } from '../tables/metadata-table.types.js'
import type { PrepareOptions } from '../core/prepare-options.types.js'
import type { IfcMaterialTable, IfcRenderData } from '../tables/render-data.types.js'
import type {
  IfcGridSnapshot,
  IfcLevelSnapshot,
} from './grid-axes.js'
import type { ProductStructureWire } from './product-structure-wire.js'
import type { IfcElementDataSnapshot } from './element-data.js'

export type PrepareSnapshotPhase =
  | 'initializing'
  | 'opening'
  | 'structure'
  | 'preparing'
  | 'copying'
  | 'transferring'

/** A real phase boundary reported by local and worker snapshot preparation. */
export interface PrepareSnapshotProgress {
  readonly phase: PrepareSnapshotPhase
  /** Milliseconds since snapshot preparation began in the active thread. */
  readonly elapsedMs: number
  /** Available after the IFC record index has been built. */
  readonly schema?: string
  /** Available after the IFC record index has been built. */
  readonly entityCount?: number
  /** Available after the IFC record index has been built. */
  readonly sourceByteLength?: number
}

export interface IfcSemanticWarningSummary {
  /** Required relationship subject aggregates represented as `$` and skipped in tolerant mode. */
  readonly skippedOmittedSubjectCount: number
}

export interface PrepareSnapshotOptions extends PrepareOptions {
  /** Opt in to worker input ownership transfer (default false). Full ArrayBuffers
   * and full Uint8Arrays detach on successful posting, including all aliases.
   * Slices copy only visible bytes into a transferred buffer; originals remain
   * attached. Shared buffers are rejected. Blob/File and local paths are unchanged.
   * Removes the input structured-clone copy, not native parser/WASM copies.
   */
  transferInput?: boolean

  /** Extract IfcGridAxis curves into owned, transferable polylines. */
  includeGridAxes?: boolean
  /** Extract absolute IFC-world IfcBuildingStorey elevations in metres. */
  includeLevels?: boolean
  /** Extract storey membership and IFC types. Use 'inherited' to also follow
   * spatial containment on aggregate ancestors, including curtain-wall bays. */
  includeProductStructure?: boolean | 'inherited'
  /** Extract product property sets, quantities and semantic material assignments. */
  includeElementData?: boolean
  /**
   * When true (default in browsers that expose `Worker`), run open/prepare in a
   * dedicated parser worker and terminate it after transfer. Set false to force
   * the local in-process path (used by Node tests).
   */
  worker?: boolean
  /**
   * Where the parser worker is, when the bundler does not emit it or it is
   * hosted elsewhere. A URL on another origin needs CORS headers and, under a
   * content security policy, the sources listed in the README. A relative
   * string is resolved against this package's module, so prefer an absolute URL.
   */
  workerUrl?: URL | string
  /**
   * Called at snapshot phase boundaries. This is not per-entity progress.
   * Throwing rejects preparation and releases the model or worker.
   */
  onProgress?: (progress: PrepareSnapshotProgress) => void
}

/** Plain transferable payload used across the parser worker boundary. */
export interface SnapshotWire {
  readonly report?: import('../core/geometry-report.js').GeometryReport
  readonly schema: string
  readonly entityCount: number
  readonly sourceByteLength: number
  readonly typeNames: readonly (readonly [number, string])[]
  readonly semanticWarnings?: IfcSemanticWarningSummary
  readonly grids?: readonly IfcGridSnapshot[]
  readonly levels?: readonly IfcLevelSnapshot[]
  readonly productStructure?: ProductStructureWire
  readonly elementData?: readonly IfcElementDataSnapshot[]
  /** Render tables without methods — safe for structured clone / transfer. */
  readonly renderData?: Omit<IfcRenderData, 'materials'> & {
    readonly materials: Omit<IfcMaterialTable, 'name'>
  }
  readonly metadata?: {
    readonly count: number
    readonly entityIndices: Uint32Array
    readonly expressIDs: BigUint64Array
    readonly typeIDs: Uint16Array
    readonly columnNames: readonly string[]
    readonly columns: readonly {
      readonly name: string
      readonly kind: IfcMetadataColumn['kind']
      readonly present: Uint8Array
      readonly values?: Float64Array | BigInt64Array | BigUint64Array
      readonly entityIndices?: Uint32Array
      readonly data?: Uint8Array
      readonly offsets?: Uint32Array
    }[]
  }
}
