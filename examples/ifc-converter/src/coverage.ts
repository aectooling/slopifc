import type { GeometryReport, IfcConversionResult } from '@aectooling/slopifc-wasm'

export function coverageSummary(report: GeometryReport, failed = false) {
  const c = report.counts
  const p = c.products
  const origins = new Map<string, boolean>()
  for (const record of report.records) {
    if (record.product_id === '0' || record.reason === 'absent_representation') continue
    origins.set(record.product_id, (origins.get(record.product_id) ?? true) && record.origin === 'tolerance')
  }
  const cleanUp = report.truncated || c.occurrences.detail_overflow ? 0 : Math.min(p.partial, [...origins.values()].filter(Boolean).length)
  const progress = failed
    ? `Observed before the failure: ${c.attempted_products} products attempted; ${c.skipped_products} skipped. No output file was produced. These counts may cover only part of the model. `
    : `${c.exported_products} of ${c.attempted_products} products exported; ${c.skipped_products} skipped. `
  return progress +
    `Outcomes: ${p.complete} complete, ${p.partial - cleanUp} partial, ${p.empty} empty, ` +
    `${p.unsupported} unsupported, ${p.failed} failed.${cleanUp ? ` ${cleanUp} with tiny triangles under 0.1 mm not drawn.` : ''} ${c.occurrences.fallback_events} fallbacks.`
}

export function resultCoverage(result: IfcConversionResult) {
  if (result.report) return coverageSummary(result.report)
  const stats = result.stats
  return stats ? `${stats.exported} of ${stats.attempted} products exported; ${stats.skipped} skipped.` : 'Coverage unavailable.'
}
