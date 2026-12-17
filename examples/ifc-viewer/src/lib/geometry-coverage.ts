import {
  IfcAbiVersionError,
  IfcError,
  IfcGeometryError,
  IfcIntegerRangeError,
  IfcOutOfMemoryError,
  IfcParseError,
  type GeometryReport,
} from '@aectooling/slopifc-wasm'
import { visibleIssues, type GeometryIssue } from './geometry-guidance'

/** Detail records retained per load. Counters stay exact beyond this bound. */
export const GEOMETRY_DIAGNOSTIC_CAPACITY = 20_000

type GeometryRecord = GeometryReport['records'][number]
type GeometryLocation = Pick<GeometryRecord, 'product_id' | 'item_id'>
type ProductOutcome = keyof GeometryReport['counts']['products']

/** Coverage of one successfully loaded model, derived once from its report. */
export type GeometryCoverage = {
  /** Preparation policy that produced the displayed geometry. */
  readonly policy: GeometryReport['mode']
  readonly products: Readonly<Record<ProductOutcome, number>> & {
    readonly attempted: number
    readonly exported: number
  }
  readonly fallbackCount: number
  readonly detailOverflow: number
  /** Non-zero reason counters, most frequent first. */
  readonly reasons: readonly (readonly [reason: string, count: number])[]
  /** Retained detail records except ordinary absent representations. */
  readonly issues: readonly GeometryIssue[]
  readonly observedRecords: number
  readonly storedRecords: number
  /** The engine observed more records than it retained; counts stay exact. */
  readonly truncated: boolean
  /** Original report, serialized only when the user downloads it. */
  readonly report: GeometryReport
}

export const REASON_LABELS: Record<string, string> = {
  absent_representation: 'no representation',
  unsupported_item: 'unsupported representation item',
  invalid_geometry: 'invalid geometry',
  missing_reference: 'missing reference',
  invalid_representation: 'invalid representation',
  mapping_cycle: 'mapped representation cycle',
  mapping_depth: 'mapped representation too deep',
  unsupported_placement: 'unsupported placement',
  invalid_placement: 'invalid placement',
  placement_cycle: 'placement cycle',
  extrusion_direction_fallback: 'extrusion direction fallback',
  representation_fallback: 'alternate representation used',
  bare_solid_fallback: 'bare solid fallback',
  profile_void_fallback: 'profile void not cut',
  face_void_fallback: 'face void not cut',
  opening_fallback: 'opening not cut',
  unsupported_boolean: 'unsupported Boolean operation',
  invalid_boolean: 'invalid Boolean operand',
  boolean_cycle: 'Boolean cycle',
  boolean_depth: 'Boolean nesting too deep',
  boolean_failed: 'Boolean operation failed',
  dropped_topology: 'dropped faces or loops',
  dropped_profile: 'dropped profile',
  out_of_memory: 'out of memory',
  resource_limit: 'resource limit',
  cancelled: 'cancelled',
}

export function reasonLabel(reason: string): string {
  return REASON_LABELS[reason] ?? reason.replaceAll('_', ' ')
}

/**
 * Summarize a successful snapshot's report. Returns undefined when every
 * prepared product is complete and no fallback was used; empty products alone
 * are ordinary IFC content and do not make a model incomplete.
 */
export function geometryCoverage(report: GeometryReport | undefined): GeometryCoverage | undefined {
  if (report === undefined) return undefined
  const counts = report.counts
  const { complete, partial, empty, unsupported, failed } = counts.products
  const fallbackCount = counts.fallback_products
  if (partial + unsupported + failed + fallbackCount === 0) return undefined
  return {
    policy: report.mode,
    products: {
      attempted: counts.attempted_products,
      exported: counts.exported_products,
      complete,
      partial,
      empty,
      unsupported,
      failed,
    },
    fallbackCount,
    detailOverflow: counts.occurrences.detail_overflow ?? 0,
    reasons: Object.entries(counts.reasons)
      .filter(([reason, count]) => reason !== 'absent_representation' && count > 0)
      .sort(([leftReason, left], [rightReason, right]) => right - left || leftReason.localeCompare(rightReason)),
    issues: visibleIssues(report.records),
    observedRecords: report.observed_count,
    storedRecords: report.stored_count,
    truncated: report.truncated || report.stored_count < report.observed_count,
    report,
  }
}

/** One-line product summary, e.g. `690 complete · 67 partial · 1 failed`. */
export function toleranceOnlyProducts(coverage: GeometryCoverage): number {
  // Incomplete detail capture cannot establish that tolerance is the ONLY cause.
  if (coverage.truncated || coverage.detailOverflow) return 0
  const products = new Map<string, boolean>()
  for (const issue of coverage.issues) {
    if (issue.product_id === '0') continue
    products.set(issue.product_id, (products.get(issue.product_id) ?? true) && issue.origin === 'tolerance')
  }
  return Math.min(coverage.products.partial, [...products.values()].filter(Boolean).length)
}

export function coverageSummary(coverage: GeometryCoverage): string {
  const { products } = coverage
  const cleanUp = toleranceOnlyProducts(coverage)
  const parts = [`${products.complete.toLocaleString()} complete`]
  if (products.partial > cleanUp) parts.push(`${(products.partial - cleanUp).toLocaleString()} partial`)
  if (products.failed) parts.push(`${products.failed.toLocaleString()} failed`)
  if (products.unsupported) parts.push(`${products.unsupported.toLocaleString()} unsupported`)
  if (coverage.fallbackCount) parts.push(`${coverage.fallbackCount.toLocaleString()} fallback${coverage.fallbackCount === 1 ? '' : 's'}`)
  if (cleanUp) parts.push(`${cleanUp.toLocaleString()} with tiny triangles under 0.1 mm not drawn`)
  return parts.join(' · ')
}

export function coverageDownload(name: string, coverage: GeometryCoverage): Blob {
  return new Blob([JSON.stringify({
    file: name,
    policy: coverage.policy,
    products: coverage.products,
    fallbackCount: coverage.fallbackCount,
    truncated: coverage.truncated,
    report: coverage.report,
  }, null, 2)], { type: 'application/json' })
}

/**
 * The engine names the product and item of a fatal error in the message
 * (`… at IFC #12 (item #34)`), and keeps them even when detail records were
 * dropped. That is the only trustworthy location: report records also hold
 * non-fatal failures of excluded products with the same reason (for example
 * a per-product `resource_limit` before a whole-model size limit), so the
 * last matching record can belong to an unrelated product.
 */
const FAILURE_LOCATION = /\s*at IFC #(\d+) \(item #(\d+)\)/

function messageAttribution(message: string): GeometryLocation | undefined {
  const match = FAILURE_LOCATION.exec(message)
  if (match === null || match[1] === '0') return undefined
  return { product_id: match[1]!, item_id: match[2]! }
}

/** `Product #12, item #34`, `Item #34` (no product) or `Model`. */
export function recordLocation(record: GeometryLocation): string {
  if (record.product_id !== '0') {
    return record.item_id === '0'
      ? `Product #${record.product_id}`
      : `Product #${record.product_id}, item #${record.item_id}`
  }
  return record.item_id === '0' ? 'Model' : `Item #${record.item_id}`
}

function where(record: GeometryLocation | undefined): string {
  if (record === undefined) return ''
  const location = recordLocation(record)
  return location === 'Model' ? '' : ` at ${location.charAt(0).toLowerCase()}${location.slice(1)}`
}

/**
 * Human-readable failure for the error alert. Geometry failures carry their
 * report across the worker boundary, so name the fatal category and the
 * product/item that triggered it instead of the raw ABI status string.
 */
export function describeLoadFailure(reason: unknown): string {
  if (!(reason instanceof Error)) return String(reason)
  const report = reason instanceof IfcError ? reason.report : undefined
  if (report?.failure != null) {
    const failure = report.failure
    const record = messageAttribution(reason.message)
    const prepared = report.counts.exported_products
    const progress = prepared > 0
      ? ` ${prepared.toLocaleString()} of ${report.counts.attempted_products.toLocaleString()} products had been prepared when it stopped.`
      : ''
    if (failure === 'out_of_memory') {
      return `Out of memory while preparing geometry${where(record)}; the model is too large for this browser tab and was not displayed.${progress}`
    }
    if (failure === 'resource_limit') {
      return `Geometry preparation hit a size limit${where(record)}: a product or the whole model needs more render data than the viewer can hold, so the model was not displayed.${progress}`
    }
    return `Geometry preparation stopped${where(record)}: ${reasonLabel(failure)}. This output cannot be rendered safely, so the model was not displayed.${progress}`
  }
  const detail = plainMessage(reason.message)
  if (reason instanceof IfcGeometryError) {
    const cause = detail.replace(/^geometry preparation failed:?\s*/i, '').replace(FAILURE_LOCATION, '').trim()
    return `Geometry preparation failed${where(messageAttribution(reason.message))}${cause === '' ? '' : `: ${cause === 'IncompleteGeometry' ? 'incomplete geometry' : cause}`}.`
  }
  if (reason instanceof IfcOutOfMemoryError) return `Out of memory while opening the model: ${detail}`
  if (reason instanceof IfcIntegerRangeError) return `The model exceeds a size limit: ${detail}`
  if (reason instanceof IfcParseError) return `The file could not be read as IFC: ${detail}`
  if (reason instanceof IfcAbiVersionError) return `Viewer and WASM module versions do not match: ${detail}`
  return reason.message
}

/** Drop the `source.ifc: ERR_CODE: ` prefix; the alert already names the file. */
function plainMessage(message: string): string {
  return message.replace(/^(?:[^:\n]*: )?ERR_[A-Z_]+: /, '')
}
