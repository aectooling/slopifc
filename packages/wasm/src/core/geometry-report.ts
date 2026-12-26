export type GeometryOrigin = 'model' | 'engine' | 'tolerance' | 'unknown'

/** One cause per product. IDs name the first affected occurrence; IFC IDs are decimal strings. */
export interface GeometryDiagnosticRecord {
  readonly product_id: string
  readonly item_id: string
  readonly source_id: string
  readonly sub_id: string
  readonly reason: string
  readonly detail: string
  readonly origin: GeometryOrigin
  readonly occurrences: number
  /** Largest curve chord deviation allowed when adaptive Boolean coarsening recovered from a resource limit, in metres. */
  readonly chord_error_metres?: number
}

/** Owned, bounded v2 coverage. Product counters remain exact when records are truncated. */
export interface GeometryReport {
  readonly version: 2
  readonly mode: 'best_effort' | 'strict'
  readonly failure: string | null
  readonly failure_product_id: string
  readonly failure_item_id: string
  /** Distinct (product_id, reason, detail) keys, including records beyond capacity. */
  readonly observed_count: number
  readonly stored_count: number
  readonly truncated: boolean
  readonly counts: {
    readonly attempted_products: number
    readonly exported_products: number
    readonly skipped_products: number
    readonly products: Readonly<Record<'complete' | 'partial' | 'empty' | 'unsupported' | 'failed', number>>
    /** Distinct products affected by each reason, independent of item reuse. */
    readonly reasons: Readonly<Record<string, number>>
    /** A product may have causes of several origins. Excludes absent_representation (no fault). */
    readonly origins: Readonly<Record<GeometryOrigin, number>>
    readonly fallback_products: number
    readonly occurrences: {
      readonly attempted_items: number
      readonly emitted_items: number
      readonly empty_items: number
      readonly unsupported_items: number
      readonly failed_items: number
      readonly partial_items: number
      /** Item events whose bounded sparse causes lost at least one detail. */
      readonly detail_overflow?: number
      readonly fallback_events: number
      readonly reasons: Readonly<Record<string, number>>
    }
  }
  readonly records: readonly GeometryDiagnosticRecord[]
}
