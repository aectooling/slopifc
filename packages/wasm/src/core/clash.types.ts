import type { IfcPoint3 } from './coordinates.js'
import type { IfcRenderData } from '../tables/render-data.types.js'

export interface IfcClashMetadata {
  guid?: string
  ifc_class?: string
  name?: string
  storey?: string
  storey_guid?: string
  elevation_m?: number | null
  physical?: boolean
}
export interface IfcClashModel {
  modelId: number
  renderData: IfcRenderData
  digest?: string
  /** Parallel to renderData.entities.expressIDs. */
  metadata?: readonly IfcClashMetadata[]
  exclusions?: readonly { a: number | bigint; b: number | bigint; flags: number }[]
}
/** One model's contribution to Set A or Set B. */
export interface IfcClashSetEntry {
  /** IfcClashModel.modelId; 0 (the session's own model) when omitted. */
  modelId?: number
  /** Omitted: every element of the model. Unknown ids match nothing. */
  expressIDs?: ArrayLike<number | bigint>
}
export interface IfcClashOptions {
  mode?: 'hard' | 'clearance' | 'both'
  hardToleranceM?: number
  clearanceM?: number
  checkContainment?: boolean
  /**
   * A pair is tested when one element is in Set A and the other in Set B.
   * An omitted side means every element; `[]` selects nothing. Set both to
   * the same list to check within one set. Row `a`/`b` order stays canonical.
   */
  setA?: readonly IfcClashSetEntry[]
  setB?: readonly IfcClashSetEntry[]
  exclusionFlags?: number
  /** Maximum work units per run. Defaults to 50,000,000. */
  workBudget?: number
  /** Budget for clash detection and live geometry preparation. Defaults to 128 MiB. */
  memoryLimitBytes?: number
  maxFindings?: number
  strictComplete?: boolean
  signal?: AbortSignal
  cancelAtWork?: number
}
export interface IfcClashElement extends Required<Pick<IfcClashMetadata, 'guid' | 'ifc_class' | 'name' | 'storey'>> {
  storey_guid?: string
  elevation_m?: number | null
  model_id: number
  /** Decimal text above the largest exactly representable JavaScript integer. */
  express_id: number | string
}
export interface IfcClashFinding {
  clash_id: string
  kind: 'hard' | 'clearance'
  a: IfcClashElement
  b: IfcClashElement
  clash_aabb: readonly [IfcPoint3, IfcPoint3]
  contact_point: IfcPoint3
  containment: boolean
  penetration_depth_m: number
  clearance_distance_m: number
  witness_a: IfcPoint3
  witness_b: IfcPoint3
}
export interface IfcClashCounts {
  hard: number
  clearance: number
  total: number
}
export interface IfcClashReportSummaryAndRows {
  summary: {
    version: 1
    hard: number
    clearance: number
    partial: boolean
    ingest_ns?: number
    detect_ns?: number
    model_digests?: readonly { model_id: number; digest: string }[]
    peak_bytes: number
    linear_memory_bytes?: number
    by_storey: (IfcClashCounts & { storey_name: string; storey_guid: string; elevation_m: number | null })[]
    by_discipline: (IfcClashCounts & { pair: string })[]
    by_element: (IfcClashElement & { clash_count: number; max_penetration_m: number })[]
  }
  rows: IfcClashFinding[]
}
