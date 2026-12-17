import type { ComparisonStatus, FileComparisons } from '../bench/comparison'
import { ENGINES } from '../bench/engines'
import { ENGINE_IDS, type BenchSummary } from '../bench/protocol'
import * as fmt from '../lib/format'

interface Props {
  results: BenchSummary[]
  comparisons: FileComparisons
}

function statusLabel(status: ComparisonStatus): string {
  switch (status) {
    case 'matched':
      return 'matched'
    case 'mismatch':
      return 'mismatch'
    case 'failed':
      return 'failed'
    case 'inconsistent':
      return 'inconsistent'
    case 'incomplete':
      return 'incomplete'
  }
}

/**
 * The proof half of the demo: uses the exact same `comparisons` assessment
 * that gates the leaderboards so agreement badges and rankings never diverge.
 */
export function AgreementPanel({ results, comparisons }: Props) {
  const agreed =
    comparisons.startup === 'matched' &&
    comparisons.query === 'matched' &&
    comparisons.write === 'matched'
  const complete = results.length === ENGINE_IDS.length

  const issues: string[] = []
  if (comparisons.startup !== 'matched') {
    issues.push(`startup (${statusLabel(comparisons.startup)})`)
  }
  if (comparisons.query !== 'matched') {
    issues.push(`query (${statusLabel(comparisons.query)})`)
  }
  if (comparisons.write !== 'matched') {
    issues.push(`write (${statusLabel(comparisons.write)})`)
  }

  const badgeText = agreed
    ? 'matched'
    : !complete
      ? 'incomplete'
      : comparisons.startup === 'failed' ||
          comparisons.query === 'failed' ||
          comparisons.write === 'failed'
        ? 'partial'
        : comparisons.startup === 'inconsistent' ||
            comparisons.query === 'inconsistent' ||
            comparisons.write === 'inconsistent'
          ? 'inconsistent'
          : 'mismatch'

  const writeFailures = results.filter((result) => !result.write.ok)

  return (
    <section
      className={`fade-up border-2 px-5 py-4 sm:px-6 ${
        agreed ? 'border-ink bg-surface' : 'border-ink bg-ink text-surface'
      }`}
    >
      <div className="flex flex-wrap items-start justify-between gap-4">
        <div className="flex items-start gap-3">
          <span
            className={`mt-0.5 flex size-8 shrink-0 items-center justify-center border-2 font-mono text-sm font-bold ${
              agreed
                ? 'border-ink bg-ink text-surface'
                : 'border-surface bg-surface text-ink'
            }`}
            aria-hidden
          >
            {agreed ? '✓' : '!'}
          </span>
          <div>
            <h3 className="text-base font-bold tracking-tight">
              {!complete
                ? `Only ${results.length} of ${ENGINE_IDS.length} engines completed`
                : agreed
                  ? `All ${results.length} engines agree`
                  : 'Comparisons partially withheld'}
            </h3>
            <p
              className={`mt-1 max-w-2xl text-sm leading-relaxed ${
                agreed ? 'text-mute' : 'text-surface/70'
              }`}
            >
              {!complete
                ? 'All three engines must complete before comparisons are finalized.'
                : agreed
                  ? 'Matching product records, query outputs, and verified post-edit fields (schema, entity count, product GlobalId/Name/Description, and authored property-set identity, OwnerHistory, typed values and targets).'
                  : `Withheld for ${issues.join(', ')}. Independent workloads that matched remain ranked above.`}
            </p>
          </div>
        </div>
        <span
          className={`border-2 px-2 py-1 font-mono text-[11px] font-bold uppercase ${
            agreed ? 'border-ink text-ink' : 'border-surface text-surface'
          }`}
        >
          {badgeText}
        </span>
      </div>

      {writeFailures.length > 0 && (
        <ul className="mt-4 space-y-1.5 border-2 border-surface/30 bg-ink px-4 py-3 font-mono text-xs text-surface">
          {writeFailures.map((result) => (
            <li key={result.engine}>
              <span className="font-bold">{ENGINES[result.engine].label} write:</span>{' '}
              {!result.write.ok ? result.write.message : ''}
            </li>
          ))}
        </ul>
      )}

      <div
        className={`mt-5 overflow-x-auto border-2 px-4 py-3 ${
          agreed ? 'border-line-soft bg-paper' : 'border-surface/30 bg-ink'
        }`}
      >
        <table className="data-table">
          <thead>
            <tr>
              <th>engine</th>
              <th className="text-right">entities</th>
              <th className="text-right">products</th>
              <th className="text-right">saved size</th>
              <th className="text-right">record digest</th>
              <th className="text-right">query digest</th>
              <th className="text-right">edit digest</th>
            </tr>
          </thead>
          <tbody>
            {results.map((result) => (
              <tr key={result.engine}>
                <td className={agreed ? 'text-soft' : 'text-surface'}>
                  {ENGINES[result.engine].label}
                </td>
                <td className={`text-right ${agreed ? 'text-mute' : 'text-surface/70'}`}>
                  {fmt.count(result.totals.entities)}
                </td>
                <td className={`text-right ${agreed ? 'text-mute' : 'text-surface/70'}`}>
                  {fmt.count(result.totals.products)}
                </td>
                <td className={`text-right ${agreed ? 'text-mute' : 'text-surface/70'}`}>
                  {result.write.ok ? fmt.bytes(result.write.totals.savedByteLength) : '—'}
                </td>
                <td
                  className={`text-right font-bold ${
                    agreed ? 'text-ink' : 'text-surface'
                  }`}
                >
                  {result.recordDigest.slice(0, 14)}
                </td>
                <td
                  className={`text-right font-bold ${
                    agreed ? 'text-ink' : 'text-surface'
                  }`}
                >
                  {result.queryDigest.slice(0, 14)}
                </td>
                <td
                  className={`text-right font-bold ${
                    agreed ? 'text-ink' : 'text-surface'
                  }`}
                  title={result.write.ok ? result.write.editDigest : result.write.message}
                >
                  {result.write.ok ? result.write.editDigest.slice(0, 14) : 'failed'}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>

      <p
        className={`mt-3 text-[11px] leading-relaxed ${
          agreed ? 'text-mute' : 'text-surface/60'
        }`}
      >
        Verified edit scope: output schema preservation, exact total entity
        count delta (+7 when attaching the property set), every product&apos;s
        (Express ID, GlobalId, class, Name, Description), and the newly authored
        property set&apos;s collision-free GlobalIds, OwnerHistory, typed values
        and target IDs. Untouched non-product attributes and raw decimal
        precision beyond IEEE-754 double on rewritten lines are not exhaustively
        hashed.
      </p>
    </section>
  )
}
