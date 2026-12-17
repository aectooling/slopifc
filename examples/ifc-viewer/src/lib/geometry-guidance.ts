import { GEOMETRY_ADVICE, GEOMETRY_VOCABULARY } from './geometry-vocabulary'
import type { GeometryDiagnosticRecord, GeometryOrigin } from '@aectooling/slopifc-wasm'
export type IssueOrigin = GeometryOrigin
export type GeometryIssue = GeometryDiagnosticRecord

export function normalizeOrigin(origin: string): IssueOrigin {
  return origin === 'model' || origin === 'engine' || origin === 'tolerance' ? origin : 'unknown'
}

/** WASM v2 already aggregates each product/cause; ordinary absent geometry is not a fault. */
export function visibleIssues(records: readonly GeometryDiagnosticRecord[]): GeometryIssue[] {
  return records.filter(record => record.reason !== 'absent_representation')
    .map(record => ({ ...record, origin: normalizeOrigin(record.origin) }))
}

export function issuesByElement(records: readonly GeometryIssue[]): Map<string, GeometryIssue[]> {
  const products = new Map<string, GeometryIssue[]>()
  for (const record of records) {
    const group = products.get(record.product_id)
    if (group) group.push(record)
    else products.set(record.product_id, [record])
  }
  return products
}

const hostText = (value: string) => value.replaceAll('{host}', 'viewer').replaceAll('{view}', 'the 3D view')
export const REASON_GUIDANCE: Readonly<Record<string, string>> = Object.fromEntries(
  Object.entries(GEOMETRY_ADVICE.reasons).map(([key, value]) => [key, hostText(value)]),
)

export function geometryGuidance(reason: string, detail = 'unspecified', incomingOrigin?: string) {
  const origin = normalizeOrigin(incomingOrigin ?? 'unknown')
  const specific = GEOMETRY_VOCABULARY[reason + ':' + detail]
  const reasonHappened: Readonly<Record<string, string>> = GEOMETRY_ADVICE.reasonHappened
  const happened = hostText(specific?.happened ?? (detail === 'unspecified'
    ? reasonHappened[reason] ?? reason.replaceAll('_', ' ')
    : (reasonHappened[reason] ?? reason) + ' (' + detail.replaceAll('_', ' ') + ')'))
  const check = specific?.specialCheck ?? (origin === 'model'
    ? specific?.check ?? REASON_GUIDANCE[reason] ?? GEOMETRY_ADVICE.checks.model
    : GEOMETRY_ADVICE.checks[origin])
  return { happened, check: hostText(check) }
}
