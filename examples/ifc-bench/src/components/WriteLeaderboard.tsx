import { ENGINES } from '../bench/engines'
import {
  ENGINE_IDS,
  type BenchSummary,
  type TimingStats,
  type WriteSummaryOutcome,
} from '../bench/protocol'
import * as fmt from '../lib/format'

interface Props {
  results: BenchSummary[]
}

type WriteOk = Extract<WriteSummaryOutcome, { ok: true }>

/**
 * Compares combined edit + STEP save speed across engines once all three
 * engines produce matching round-trip `editDigest` proofs.
 *
 * Displays both the already-open edit + save total (`editRename + editPset +
 * save`) and the editable-handle setup cost (`editPrepare` / full post-query
 * edit workflow) so asymmetric preparation costs remain visible.
 */
export function WriteLeaderboard({ results }: Props) {
  const ready = results
    .filter(
      (result): result is BenchSummary & { write: WriteOk } => result.write.ok,
    )
  const maxTotal = ready.reduce(
    (max, result) => Math.max(max, result.write.timings.writeTotal.median),
    0,
  )
  const bestTotal = ready.reduce(
    (min, result) => Math.min(min, result.write.timings.writeTotal.median),
    Number.POSITIVE_INFINITY,
  )
  const leader = ready.find(
    (result) => result.write.timings.writeTotal.median <= bestTotal + 1e-9,
  )?.engine

  const sampleTotals = ready[0]?.write.totals
  const renameLabel =
    sampleTotals !== undefined
      ? `${fmt.count(sampleTotals.renamedProducts)} products renamed`
      : 'Bulk Name attribute updates'
  const psetLabel =
    sampleTotals !== undefined && sampleTotals.psetTargets > 0
      ? `1 shared set (${sampleTotals.psetProperties} typed values) on ${fmt.count(sampleTotals.psetTargets)} products`
      : 'No products available for property set'

  return (
    <section className="fade-up panel p-4 shadow-[5px_5px_0_0_var(--color-ink)] sm:p-5">
      <header className="mb-4 flex flex-wrap items-end justify-between gap-3">
        <div>
          <h2 className="section-label">Edit &amp; write speed</h2>
          <p className="section-copy">
            Already-open bulk rename + shared property set + full STEP export.
            Editable-handle setup (`prep edit`) and full post-query workflow
            totals are shown alongside below; lower is faster.
          </p>
        </div>
        {leader !== undefined && (
          <span
            className={`border-2 px-2 py-0.5 font-mono text-[11px] font-bold uppercase ${ENGINES[leader].accent}`}
          >
            fastest write {ENGINES[leader].label}
          </span>
        )}
      </header>

      <div className="space-y-2.5">
        {ENGINE_IDS.map((engine) => {
          const result = ready.find((candidate) => candidate.engine === engine)
          const meta = ENGINES[engine]
          const stats = result?.write.timings.writeTotal
          const median = stats?.median
          const width =
            median != null && maxTotal > 0 ? (median / maxTotal) * 100 : 0
          const isLeader = engine === leader
          return (
            <div
              key={engine}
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
                {stats !== undefined && result !== undefined && result.sampleCount >= 2 && (
                  <IqrMarker stats={stats} maxMedian={maxTotal} />
                )}
              </div>
              <div className="min-w-40 text-right">
                <span className="font-mono text-sm font-bold tabular-nums text-ink">
                  {median != null ? fmt.ms(median) : '—'}
                </span>
                {median != null && !isLeader && Number.isFinite(bestTotal) && (
                  <span className="ml-1.5 font-mono text-[10px] text-mute">
                    {fmt.speedup(median, bestTotal)}
                  </span>
                )}
                <div className="font-mono text-[10px] text-mute">
                  {result !== undefined
                    ? `${fmt.mbPerSec(result.write.rates.writeBytesPerSec.median)} · ${fmt.bytes(result.write.totals.savedByteLength)}`
                    : '—'}
                </div>
                {result !== undefined && (
                  <div className="font-mono text-[10px] text-mute/80">
                    w/ setup {fmt.ms(result.write.timings.editWorkflowTotal.median)}
                  </div>
                )}
              </div>
            </div>
          )
        })}
      </div>

      <div className="mt-5 grid gap-4 md:grid-cols-2 xl:grid-cols-4">
        <PhaseBreakdown
          title="0. Edit setup"
          description="Prepare an editable handle from post-query state (reopen, StoreEditor scan, or ID/OwnerHistory lookup)."
          results={ready}
          value={(result) => result.write.timings.editPrepare.median}
          detail={(result) =>
            `total ${fmt.ms(result.write.timings.editWorkflowTotal.median)}`
          }
        />
        <PhaseBreakdown
          title="1. Bulk rename"
          description={renameLabel}
          results={ready}
          value={(result) => result.write.timings.editRename.median}
          detail={(result) =>
            result.write.timings.editRename.median > 0 &&
            result.write.totals.renamedProducts > 0
              ? `${fmt.count(Math.round(result.write.totals.renamedProducts / (result.write.timings.editRename.median / 1000)))}/s`
              : '—'
          }
        />
        <PhaseBreakdown
          title="2. Add property set"
          description={psetLabel}
          results={ready}
          value={(result) => result.write.timings.editPset.median}
          detail={(result) =>
            result.write.totals.psetTargets > 0
              ? `${fmt.count(result.write.totals.psetTargets)} links`
              : 'skipped'
          }
        />
        <PhaseBreakdown
          title="3. STEP save"
          description="Serialize full edited model to ISO-10303-21 bytes."
          results={ready}
          value={(result) => result.write.timings.save.median}
          detail={(result) =>
            fmt.mbPerSec(result.write.rates.saveBytesPerSec.median)
          }
        />
      </div>

      <p className="mt-4 border-t-2 border-ink pt-3 font-mono text-[11px] leading-relaxed text-mute">
        Phase splits are informative: ifc-lite queues mutations in a JS overlay
        and rewrites STEP lines during save, whereas slopifc and web-ifc apply
        edits immediately. Edit setup (`prep edit`) shows the path from a
        queried handle to an editable one (slopifc switches in place via
        enterEditing(); ifc-lite constructs StoreEditor across entity indexes).
      </p>
    </section>
  )
}

function PhaseBreakdown({
  title,
  description,
  results,
  value,
  detail,
}: {
  title: string
  description: string
  results: (BenchSummary & { write: WriteOk })[]
  value: (result: BenchSummary & { write: WriteOk }) => number
  detail: (result: BenchSummary & { write: WriteOk }) => string
}) {
  const maximum = results.reduce(
    (current, result) => Math.max(current, value(result)),
    0,
  )

  return (
    <div className="border-2 border-line-soft bg-paper p-4">
      <h3 className="text-sm font-bold text-ink">{title}</h3>
      <p className="mt-1 text-xs leading-relaxed text-mute">{description}</p>
      <div className="mt-4 space-y-2.5">
        {ENGINE_IDS.map((engine) => {
          const result = results.find((candidate) => candidate.engine === engine)
          const time = result === undefined ? 0 : value(result)
          return (
            <div
              key={engine}
              className="grid grid-cols-[4.5rem_1fr_auto] items-center gap-2.5"
            >
              <span className="font-mono text-[11px] font-bold text-mute">
                {ENGINES[engine].label}
              </span>
              <div className="h-2.5 overflow-hidden border border-ink/15 bg-surface">
                <div
                  className={`h-full ${ENGINES[engine].bar} transition-[width] duration-500`}
                  style={{
                    width: `${maximum > 0 ? (time / maximum) * 100 : 0}%`,
                  }}
                />
              </div>
              <div className="min-w-24 text-right font-mono">
                <div className="text-xs font-bold tabular-nums text-ink">
                  {result === undefined ? '—' : fmt.ms(time)}
                </div>
                <div className="text-[10px] text-mute">
                  {result === undefined ? '—' : detail(result)}
                </div>
              </div>
            </div>
          )
        })}
      </div>
    </div>
  )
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
