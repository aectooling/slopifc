import { useMemo, useState } from 'react'
import { ENGINES } from '../bench/engines'
import type { BenchSummary, EngineId } from '../bench/protocol'
import { HISTOGRAM_ROWS } from '../bench/workload'
import * as fmt from '../lib/format'

interface Props {
  results: BenchSummary[]
}

const BAR: Record<EngineId, string> = {
  slopifc: 'bg-ink',
  'ifc-lite': 'bg-ink/55',
  'web-ifc': 'bg-ink/25',
}

/** Per-IFC-class counts, one column per engine, so a disagreement is visible. */
export function HistogramTable({ results }: Props) {
  const [expanded, setExpanded] = useState(false)

  const rows = useMemo(() => {
    const byType = new Map<string, Map<string, number>>()
    for (const result of results) {
      for (const { type, count } of result.histogram) {
        const row = byType.get(type) ?? new Map<string, number>()
        row.set(result.engine, count)
        byType.set(type, row)
      }
    }
    return [...byType]
      .map(([type, counts]) => ({
        type,
        counts,
        max: Math.max(...counts.values()),
        agreed: new Set(counts.values()).size === 1 && counts.size === results.length,
      }))
      .sort((a, b) => b.max - a.max || a.type.localeCompare(b.type))
  }, [results])

  if (rows.length === 0) return null
  const visible = expanded ? rows : rows.slice(0, HISTOGRAM_ROWS)
  const peak = rows[0]?.max ?? 1

  return (
    <section className="panel fade-up px-5 py-4 sm:px-6">
      <div className="flex flex-wrap items-end justify-between gap-3">
        <div>
          <h3 className="section-label">Products by IFC class</h3>
          <p className="section-copy">
            Every engine walked the same <code>IfcProduct</code> subtree. Cells
            turn bold where the counts disagree.
          </p>
        </div>
        <p className="font-mono text-[11px] text-mute">
          {rows.length} classes
        </p>
      </div>

      <div className="mt-5 overflow-x-auto">
        <table className="data-table w-auto min-w-full">
          <thead>
            <tr>
              <th className="pr-8">class</th>
              <th className="pr-6">share</th>
              {results.map((result) => (
                <th
                  key={result.engine}
                  className="pl-6 text-right whitespace-nowrap"
                >
                  <span className="inline-flex items-center gap-1.5">
                    <span
                      className={`size-1.5 ${BAR[result.engine]}`}
                      aria-hidden
                    />
                    {ENGINES[result.engine].label}
                  </span>
                </th>
              ))}
            </tr>
          </thead>
          <tbody>
            {visible.map((row) => (
              <tr key={row.type}>
                <td className="pr-8 whitespace-nowrap text-soft">{row.type}</td>
                <td className="pr-6">
                  <div
                    className="h-1.5 w-28 overflow-hidden bg-line-soft"
                    title={`${fmt.count(row.max)} products`}
                  >
                    <div
                      className="bar-in h-full bg-ink"
                      style={{ width: `${(row.max / peak) * 100}%` }}
                    />
                  </div>
                </td>
                {results.map((result) => {
                  const value = row.counts.get(result.engine)
                  return (
                    <td
                      key={result.engine}
                      className={`pl-6 text-right tabular-nums ${
                        row.agreed ? 'text-mute' : 'text-ink font-bold'
                      }`}
                    >
                      {value === undefined ? '—' : fmt.count(value)}
                    </td>
                  )
                })}
              </tr>
            ))}
          </tbody>
        </table>
      </div>

      {rows.length > HISTOGRAM_ROWS && (
        <button
          type="button"
          onClick={() => setExpanded((value) => !value)}
          className="mt-4 text-xs text-mute underline-offset-2 transition-colors hover:text-soft hover:underline"
        >
          {expanded
            ? 'Show fewer'
            : `Show all ${rows.length} classes (+${rows.length - HISTOGRAM_ROWS})`}
        </button>
      )}
    </section>
  )
}
