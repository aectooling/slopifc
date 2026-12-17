import { useMemo } from 'react'
import type { ComparisonStatus } from '../bench/comparison'
import { ENGINES } from '../bench/engines'
import { ENGINE_IDS, type BenchSuccess, type EngineId, type TimingStats } from '../bench/protocol'
import { BALANCED_ORDERS, summarize } from '../bench/stats'
import type { LiveProgress } from '../hooks/useBenchmark'
import * as fmt from '../lib/format'

interface Props {
  progress: LiveProgress
  running: boolean
  byteLength: number
  startupComparison: ComparisonStatus
}

const MEASURED_ROUNDS = BALANCED_ORDERS.length

/**
 * Median startup-workflow time per engine, updating as each sample lands. The
 * leader can flip between rounds — that flip is the fun — and the IQR band
 * shows the estimate narrowing as n grows.
 */
export function Leaderboard({ progress, running, byteLength, startupComparison }: Props) {
  const rows = useMemo(
    () =>
      ENGINE_IDS.map((engine) => {
        const totals = progress.samples[engine]
          .map((r) => r.timings.total)
          .filter((total) => Number.isFinite(total) && total >= 0)
        return {
          engine,
          stats: totals.length > 0 ? summarize(totals) : null,
          n: totals.length,
        }
      }),
    [progress.samples],
  )

  const scored = rows.filter((row) => row.stats !== null)
  const maxMedian = scored.reduce(
    (max, row) => Math.max(max, row.stats?.median ?? 0),
    0,
  )
  const bestMedian = scored.reduce(
    (min, row) => Math.min(min, row.stats?.median ?? Number.POSITIVE_INFINITY),
    Number.POSITIVE_INFINITY,
  )
  const leader = running || startupComparison === 'matched'
    ? rows.find(
      (row) => row.stats !== null && row.stats.median <= bestMedian + 1e-9,
    )?.engine
    : undefined

  const complete = rows.every((row) => row.n === MEASURED_ROUNDS)
  const positionEffect = useMemo(
    () =>
      complete && (running || startupComparison === 'matched')
        ? computePositionEffect(progress.samples)
        : null,
    [progress.samples, complete, running, startupComparison],
  )

  if (scored.length === 0) {
    return (
      <section className="fade-up panel-quiet p-4 sm:p-5">
        <h2 className="section-label">Leaderboard</h2>
        <p className="section-copy">
          {running
            ? 'Median startup workflow. Waiting for the first measured round…'
            : `Startup comparison withheld. ${withheldReason(startupComparison)}`}
        </p>
        <div className="mt-3 h-2 skeleton" />
      </section>
    )
  }

  return (
    <section className="fade-up panel relative p-4 shadow-[5px_5px_0_0_var(--color-ink)] sm:p-5">
      <header className="mb-4 flex flex-wrap items-end justify-between gap-3">
        <div>
          <h2 className="section-label">Leaderboard</h2>
          <p className="section-copy">
            Median startup workflow, converging as samples land.{' '}
            {running ? (
              <span className="text-ink">Live.</span>
            ) : startupComparison === 'matched' ? (
              <span className="text-ink">Final.</span>
            ) : (
              <span className="text-ink">Comparison withheld.</span>
            )}
          </p>
          {!running && startupComparison !== 'matched' && (
            <p className="section-copy mt-1">{withheldReason(startupComparison)}</p>
          )}
        </div>
        {leader !== undefined && (
          <span
            className={`border-2 px-2 py-0.5 font-mono text-[11px] font-bold uppercase ${ENGINES[leader].accent}`}
          >
            {running ? 'tentative leader ' : 'fastest '}
            {ENGINES[leader].label}
          </span>
        )}
      </header>

      <div className="space-y-2.5">
        {rows.map((row) => {
          const meta = ENGINES[row.engine]
          const median = row.stats?.median
          const width =
            median != null && maxMedian > 0 ? (median / maxMedian) * 100 : 0
          const isLeader = row.engine === leader
          return (
            <div
              key={row.engine}
              className="grid grid-cols-[5.5rem_1fr_auto] items-center gap-3"
            >
              <span
                className={`font-mono text-xs font-bold ${isLeader ? 'text-ink' : 'text-mute'}`}
              >
                {meta.label}
              </span>
              <div className="relative h-6 border-2 border-ink/15 bg-paper">
                <div
                  className={`h-full ${meta.bar} transition-[width] duration-500 ease-out`}
                  style={{ width: `${width}%` }}
                />
                {row.stats !== null && row.n >= 2 && (
                  <IqrMarker stats={row.stats} maxMedian={maxMedian} />
                )}
              </div>
              <div className="text-right">
                <span className="font-mono text-sm font-bold tabular-nums text-ink">
                  {median != null ? fmt.ms(median) : '—'}
                </span>
                <span className="ml-1.5 font-mono text-[10px] text-mute">
                  n={row.n}
                </span>
                <div className="font-mono text-[10px] text-mute">
                  {median != null ? fmt.throughput(byteLength, median) : '—'}
                </div>
              </div>
            </div>
          )
        })}
      </div>

      {positionEffect !== null && (
        <p className="mt-4 border-t-2 border-ink pt-3 font-mono text-[11px] leading-relaxed text-mute">
          position effect — pos 1 avg {fmt.ms(positionEffect.avg[0])}, pos 2{' '}
          {fmt.ms(positionEffect.avg[1])}, pos 3 {fmt.ms(positionEffect.avg[2])}.{' '}
          {positionEffect.note}
        </p>
      )}
    </section>
  )
}

function withheldReason(status: ComparisonStatus): string {
  switch (status) {
    case 'failed':
      return 'At least one engine failed during this workload.'
    case 'inconsistent':
      return 'The measured samples or summaries are inconsistent.'
    case 'mismatch':
      return 'Product records or product counts differ across engines.'
    case 'incomplete':
      return 'All engines must complete the warm-up and every measured run without errors.'
    case 'matched':
      return ''
  }
}

function IqrMarker({
  stats,
  maxMedian,
}: {
  stats: TimingStats
  maxMedian: number
}) {
  if (maxMedian <= 0) return null
  const left = (stats.q1 / maxMedian) * 100
  const right = (stats.q3 / maxMedian) * 100
  return (
    <span
      className="absolute top-1/2 h-4 -translate-y-1/2 border-x-2 border-ink"
      style={{ left: `${left}%`, width: `${Math.max(0, right - left)}%` }}
      title={`IQR ${fmt.ms(stats.q1)}–${fmt.ms(stats.q3)}`}
    />
  )
}

interface PositionEffect {
  avg: [number, number, number]
  note: string
}

/**
 * Aggregate every measured total by the position its engine ran in. The Latin
 * square means each position sees all three engines exactly once, so the
 * per-position averages balance engine identity while describing run-order
 * effects.
 */
function computePositionEffect(
  samples: Record<EngineId, BenchSuccess[]>,
): PositionEffect {
  const byPosition: number[][] = [[], [], []]
  BALANCED_ORDERS.forEach((order, round) => {
    order.forEach((engine, position) => {
      const total = samples[engine][round]?.timings.total
      if (total !== undefined) byPosition[position].push(total)
    })
  })
  const avg = byPosition.map(
    (arr) => arr.reduce((a, b) => a + b, 0) / Math.max(1, arr.length),
  ) as [number, number, number]
  const minAvg = Math.min(...avg)
  const maxAvg = Math.max(...avg)
  const note =
    maxAvg > 0 && minAvg < maxAvg
      ? `Position-to-position spread is ${(((maxAvg - minAvg) / maxAvg) * 100).toFixed(0)}%; lower is faster.`
      : 'No measurable position effect.'
  return { avg, note }
}
