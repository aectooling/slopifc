import { useState } from 'react'
import { ENGINES } from '../bench/engines'
import type { BenchSummary, EngineId } from '../bench/protocol'

interface Props {
  results: BenchSummary[]
}

const TAB_ACTIVE: Record<EngineId, string> = {
  slopifc: 'bg-ink text-surface',
  'ifc-lite': 'bg-ink/55 text-surface',
  'web-ifc': 'bg-ink/25 text-ink',
}

/**
 * Actual parsed rows. Switching engines should change nothing but the tab
 * highlight — that is the point.
 */
export function SampleTable({ results }: Props) {
  const [active, setActive] = useState<EngineId | null>(null)
  const shown =
    results.find((result) => result.engine === active) ?? results[0]
  if (shown === undefined) return null

  return (
    <section className="panel fade-up px-5 py-4 sm:px-6">
      <div className="flex flex-wrap items-end justify-between gap-3">
        <div>
          <h3 className="section-label">Parsed products</h3>
          <p className="section-copy">
            The first {shown.samples.length} products each engine walked, in its
            own iteration order.
          </p>
        </div>
        <div className="flex gap-0 border-2 border-ink bg-paper">
          {results.map((result) => {
            const selected = result.engine === shown.engine
            return (
              <button
                key={result.engine}
                type="button"
                onClick={() => setActive(result.engine)}
                className={`px-3 py-1.5 font-mono text-xs transition-colors ${
                  selected
                    ? TAB_ACTIVE[result.engine]
                    : 'text-mute hover:text-ink'
                }`}
              >
                {ENGINES[result.engine].label}
              </button>
            )
          })}
        </div>
      </div>

      <div className="mt-5 overflow-x-auto border-2 border-line-soft bg-paper px-4 py-3">
        <table className="data-table">
          <thead>
            <tr>
              <th>#</th>
              <th>class</th>
              <th>GlobalId</th>
              <th>Name</th>
            </tr>
          </thead>
          <tbody>
            {shown.samples.map((row) => (
              <tr key={`${row.expressId}-${row.globalId}`}>
                <td className="pr-4 text-mute/60">{row.expressId}</td>
                <td className="pr-4 text-soft">{row.type}</td>
                <td className="pr-4 text-mute">{row.globalId}</td>
                <td className="text-bright">{row.name || '—'}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
  )
}
