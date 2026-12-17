import { ENGINES } from '../bench/engines'
import { ENGINE_IDS, type BenchSummary } from '../bench/protocol'
import * as fmt from '../lib/format'

interface Props {
  results: BenchSummary[]
}

export function QueryLeaderboard({ results }: Props) {
  return (
    <section className="fade-up panel p-4 shadow-[5px_5px_0_0_var(--color-ink)] sm:p-5">
      <header className="mb-4">
        <h2 className="section-label">Query throughput</h2>
        <p className="section-copy">
          Warmed repetitions of one deterministic cycle, measured for at least
          250 ms per worker. Higher is better; these rates are not included in
          the startup total.
        </p>
      </header>
      <div className="grid gap-5 lg:grid-cols-2">
        <Metric
          title="Selection + lightweight details"
          description="Valid Express-ID lookup, then class, GlobalId and Name."
          results={results}
          value={(result) => result.queryRates.pointLookups.median}
          suffix="lookups/s"
        />
        <Metric
          title="Exact-class filters"
          description="Common and seeded long-tail product classes; every returned ID is consumed."
          results={results}
          value={(result) => result.queryRates.typeMatches.median}
          suffix="matches/s"
        />
      </div>
    </section>
  )
}

function Metric({
  title,
  description,
  results,
  value,
  suffix,
}: {
  title: string
  description: string
  results: BenchSummary[]
  value: (result: BenchSummary) => number
  suffix: string
}) {
  const maximum = results.reduce(
    (current, result) => Math.max(current, value(result)),
    0,
  )

  return (
    <div className="border-2 border-line-soft bg-paper p-4">
      <h3 className="text-sm font-bold text-ink">{title}</h3>
      <p className="mt-1 text-xs leading-relaxed text-mute">{description}</p>
      <div className="mt-4 space-y-3">
        {ENGINE_IDS.map((engine) => {
          const result = results.find((candidate) => candidate.engine === engine)
          const rate = result === undefined ? 0 : value(result)
          return (
            <div
              key={engine}
              className="grid grid-cols-[5rem_1fr_auto] items-center gap-3"
            >
              <span className="font-mono text-[11px] font-bold text-mute">
                {ENGINES[engine].label}
              </span>
              <div className="h-3 overflow-hidden border border-ink/15 bg-surface">
                <div
                  className={`h-full ${ENGINES[engine].bar} transition-[width] duration-500`}
                  style={{
                    width: `${maximum > 0 ? (rate / maximum) * 100 : 0}%`,
                  }}
                />
              </div>
              <div className="min-w-32 text-right font-mono">
                <div className="text-xs font-bold tabular-nums text-ink">
                  {result === undefined
                    ? '—'
                    : `${fmt.count(Math.round(rate))} ${suffix}`}
                </div>
              </div>
            </div>
          )
        })}
      </div>
    </div>
  )
}
