import { useMemo } from 'react'
import {
  AUTHOR_PHASES,
  type AuthorPhase,
  type AuthorSuccess,
  type AuthorSummary,
  type AuthorWorkerPhase,
} from '../bench/author'
import type { ComparisonStatus } from '../bench/comparison'
import { ENGINES } from '../bench/engines'
import {
  ENGINE_IDS,
  type EngineId,
  type TimingStats,
} from '../bench/protocol'
import { BALANCED_ORDERS, summarize } from '../bench/stats'
import type {
  AuthorEngineState,
  AuthorLiveProgress,
} from '../hooks/useAuthorBenchmark'
import * as fmt from '../lib/format'

const AUTHOR_PHASE_LABEL: Record<AuthorWorkerPhase, string> = {
  init: 'init',
  author: 'author',
  save: 'save step',
  verify: 'verify',
}

const WRITE_SUBPHASES: readonly AuthorPhase[] = ['author', 'save']
const SUBPHASE_TINT = ['opacity-45', 'opacity-100']

const ENGINE_EDGE: Record<EngineId, string> = {
  slopifc: 'bg-ink',
  'ifc-lite': 'bg-ink/55',
  'web-ifc': 'bg-ink/25',
}

export function AuthorLeaderboard({
  progress,
  running,
  comparison,
}: {
  progress: AuthorLiveProgress
  running: boolean
  comparison: ComparisonStatus
}) {
  const rows = useMemo(
    () =>
      ENGINE_IDS.map((engine) => {
        const samples = progress.samples[engine]
        const totals = samples
          .map((sample) => sample.timings.writeTotal)
          .filter((value) => Number.isFinite(value) && value >= 0)
        const last = samples[samples.length - 1]
        return {
          engine,
          stats: totals.length > 0 ? summarize(totals) : null,
          n: totals.length,
          savedBytes: last?.totals.savedByteLength ?? 0,
          products: last?.totals.products ?? 0,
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
  const leader =
    running || comparison === 'matched'
      ? rows.find(
          (row) => row.stats !== null && row.stats.median <= bestMedian + 1e-9,
        )?.engine
      : undefined

  const complete = rows.every((row) => row.n === BALANCED_ORDERS.length)
  const positionEffect = useMemo(
    () =>
      complete && (running || comparison === 'matched')
        ? computeAuthorPositionEffect(progress.samples)
        : null,
    [progress.samples, complete, running, comparison],
  )

  if (scored.length === 0) {
    return (
      <section className="fade-up panel-quiet p-4 sm:p-5">
        <h2 className="section-label">Author &amp; write leaderboard</h2>
        <p className="section-copy">
          {running
            ? 'Median author + save workflow. Waiting for the first measured round…'
            : `Comparison withheld. ${withheldReason(comparison)}`}
        </p>
        <div className="mt-3 h-2 skeleton" />
      </section>
    )
  }

  return (
    <section className="fade-up panel relative p-4 shadow-[5px_5px_0_0_var(--color-ink)] sm:p-5">
      <header className="mb-4 flex flex-wrap items-end justify-between gap-3">
        <div>
          <h2 className="section-label">Author &amp; write leaderboard</h2>
          <p className="section-copy">
            Median author + STEP save time (excluding one-time WASM init).{' '}
            {running ? (
              <span className="text-ink">Live.</span>
            ) : comparison === 'matched' ? (
              <span className="text-ink">Final.</span>
            ) : (
              <span className="text-ink">Comparison withheld.</span>
            )}
          </p>
          {!running && comparison !== 'matched' && (
            <p className="section-copy mt-1">{withheldReason(comparison)}</p>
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
              <div className="min-w-36 text-right">
                <span className="font-mono text-sm font-bold tabular-nums text-ink">
                  {median != null ? fmt.ms(median) : '—'}
                </span>
                <span className="ml-1.5 font-mono text-[10px] text-mute">
                  n={row.n}
                </span>
                <div className="font-mono text-[10px] text-mute">
                  {median != null && row.savedBytes > 0
                    ? `${fmt.throughput(row.savedBytes, median)} · ${fmt.bytes(row.savedBytes)}`
                    : '—'}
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

export function AuthorEngineCard({
  engine,
  state,
  scaleMs,
  bestMs,
}: {
  engine: EngineId
  state: AuthorEngineState
  scaleMs: number
  bestMs: number | null
}) {
  const meta = ENGINES[engine]

  return (
    <article className="panel relative flex h-full flex-col gap-4 px-5 py-4 shadow-[5px_5px_0_0_var(--color-ink)]">
      <div
        className={`absolute inset-y-0 left-0 w-1 ${ENGINE_EDGE[engine]}`}
        aria-hidden
      />

      <header className="relative flex items-start justify-between gap-3">
        <div className="min-w-0">
          <h3 className="text-lg font-bold tracking-tight text-bright">
            {meta.label}
          </h3>
          <a
            href={meta.href}
            target="_blank"
            rel="noreferrer"
            className="mt-1 inline-block font-mono text-[11px] text-mute underline-offset-2 transition-colors hover:text-ink hover:underline"
          >
            {meta.pkg}
          </a>
        </div>
        <AuthorStatusChip state={state} accent={meta.accent} />
      </header>

      <p className="min-h-[3.25rem] text-xs leading-relaxed text-mute">
        {meta.blurb}
      </p>

      {state.status === 'done' ? (
        <AuthorCardResult
          meta={meta}
          result={state.result}
          scaleMs={scaleMs}
          bestMs={bestMs}
        />
      ) : state.status === 'error' ? (
        <p className="border-2 border-ink bg-ink p-3 font-mono text-xs break-words text-surface">
          {state.message}
        </p>
      ) : (
        <AuthorPlaceholder state={state} accent={ENGINE_EDGE[engine]} />
      )}
    </article>
  )
}

function AuthorStatusChip({
  state,
  accent,
}: {
  state: AuthorEngineState
  accent: string
}) {
  if (state.status === 'running') {
    const progress =
      state.stage === 'warmup'
        ? 'warm-up'
        : `run ${state.runNumber}/${state.total}`
    return (
      <span
        className={`inline-flex items-center gap-1.5 border-2 px-2 py-0.5 font-mono text-[11px] ${accent}`}
      >
        <span
          className="size-2.5 border border-current/40 border-t-current spin-slow"
          aria-hidden
        />
        {progress} · {AUTHOR_PHASE_LABEL[state.phase]}
      </span>
    )
  }
  if (state.status === 'queued') {
    return (
      <span className="border-2 border-ink px-2 py-0.5 font-mono text-[11px] text-mute">
        {state.stage === 'warmup'
          ? 'warm-up queued'
          : `${state.completed}/${state.total} runs`}
      </span>
    )
  }
  if (state.status === 'error') {
    return (
      <span className="border-2 border-ink bg-ink px-2 py-0.5 font-mono text-[11px] text-surface">
        failed
      </span>
    )
  }
  if (state.status === 'done') {
    return (
      <span className="border-2 border-ink/30 px-2 py-0.5 font-mono text-[11px] text-mute">
        v{state.result.engineVersion}
      </span>
    )
  }
  return (
    <span className="border-2 border-line-soft px-2 py-0.5 font-mono text-[11px] text-mute/60">
      idle
    </span>
  )
}

function AuthorPlaceholder({
  state,
  accent,
}: {
  state: AuthorEngineState
  accent: string
}) {
  const isVerifying = state.status === 'running' && state.phase === 'verify'
  const phaseIndex =
    state.status === 'running'
      ? isVerifying
        ? AUTHOR_PHASES.length
        : AUTHOR_PHASES.indexOf(state.phase as AuthorPhase)
      : -1
  return (
    <div className="flex min-h-36 flex-col justify-center gap-3 border-2 border-line-soft bg-paper px-4 py-4">
      {state.status === 'running' ? (
        <>
          <div className="flex items-center gap-2 text-xs text-soft">
            <span className={`size-1.5 ${accent} pulse-soft`} />
            {isVerifying
              ? 'Verifying saved STEP output (untimed)…'
              : state.stage === 'warmup'
                ? 'Unmeasured warm-up…'
                : `Measured run ${state.runNumber}/${state.total}…`}
          </div>
          <ol className="space-y-1.5">
            {AUTHOR_PHASES.map((phase, index) => {
              const done = index < phaseIndex
              const active = index === phaseIndex
              return (
                <li
                  key={phase}
                  className={`flex items-center justify-between font-mono text-[11px] ${
                    active ? 'text-bright' : done ? 'text-mute' : 'text-mute/40'
                  }`}
                >
                  <span>
                    {String(index + 1).padStart(2, '0')} {AUTHOR_PHASE_LABEL[phase]}
                  </span>
                  <span>{active ? '…' : done ? 'done' : '—'}</span>
                </li>
              )
            })}
          </ol>
        </>
      ) : state.status === 'queued' ? (
        <div className="space-y-3">
          <p className="text-xs text-mute">
            {state.stage === 'warmup'
              ? 'Waiting to warm up'
              : `${state.completed}/${state.total} measured runs complete`}
          </p>
          <div className="h-1.5 skeleton" />
          <div className="h-1.5 w-2/3 skeleton" />
        </div>
      ) : (
        <div className="space-y-2.5">
          <p className="text-xs text-mute/70">Awaiting run</p>
          <div className="space-y-1.5 opacity-50">
            {AUTHOR_PHASES.map((phase) => (
              <div
                key={phase}
                className="flex items-center justify-between font-mono text-[11px] text-mute/50"
              >
                <span>{AUTHOR_PHASE_LABEL[phase]}</span>
                <span className="h-px w-10 bg-ink/30" />
              </div>
            ))}
          </div>
        </div>
      )}
    </div>
  )
}

function AuthorCardResult({
  meta,
  result,
  scaleMs,
  bestMs,
}: {
  meta: (typeof ENGINES)[EngineId]
  result: AuthorSummary
  scaleMs: number
  bestMs: number | null
}) {
  const { timings, totals, productsPerSec, bytesPerSec, notes, sampleCount, kind } =
    result
  const writeMs = timings.writeTotal.median
  const isBest = bestMs !== null && writeMs <= bestMs + 1e-9

  return (
    <div className="fade-up flex flex-col gap-4">
      <div className="flex items-baseline gap-3">
        <span className="font-mono text-3xl font-bold tracking-tight text-bright">
          {fmt.ms(writeMs)}
        </span>
        {bestMs === null ? null : isBest ? (
          <span
            className={`border-2 px-1.5 py-0.5 text-[11px] font-bold uppercase ${meta.accent}`}
          >
            fastest
          </span>
        ) : (
          <span className="font-mono text-xs text-mute">
            {fmt.speedup(writeMs, bestMs)} slower
          </span>
        )}
      </div>

      <p
        className="font-mono text-[11px] text-mute"
        title={`author+save samples: ${timings.writeTotal.samples.map(fmt.ms).join(', ')}`}
      >
        n={sampleCount} · IQR {fmt.ms(timings.writeTotal.q1)}–
        {fmt.ms(timings.writeTotal.q3)} · init {fmt.ms(timings.init.median)}
      </p>

      <div>
        <div className="flex h-2.5 w-full overflow-hidden bg-line-soft">
          {WRITE_SUBPHASES.map((phase, index) => (
            <div
              key={phase}
              className={`bar-in ${meta.bar} ${SUBPHASE_TINT[index]}`}
              style={{
                width: `${scaleMs > 0 ? (timings[phase].median / scaleMs) * 100 : 0}%`,
                animationDelay: `${index * 70}ms`,
              }}
              title={`${AUTHOR_PHASE_LABEL[phase]} median: ${fmt.ms(timings[phase].median)}`}
            />
          ))}
        </div>
        <dl className="mt-2.5 grid grid-cols-3 gap-2 font-mono text-[11px]">
          {AUTHOR_PHASES.map((phase) => (
            <div key={phase}>
              <dt className="text-mute">{AUTHOR_PHASE_LABEL[phase]}</dt>
              <dd className="text-soft">{fmt.ms(timings[phase].median)}</dd>
            </div>
          ))}
        </dl>
      </div>

      <dl className="grid grid-cols-2 gap-x-4 gap-y-2 border-t-2 border-ink pt-3 font-mono text-xs">
        <div className="flex items-baseline justify-between gap-2">
          <dt className="text-mute">write speed</dt>
          <dd className="text-soft">{fmt.mbPerSec(bytesPerSec.median)}</dd>
        </div>
        <div className="flex items-baseline justify-between gap-2">
          <dt className="text-mute">rate</dt>
          <dd className="text-soft">
            {fmt.count(Math.round(productsPerSec.median))}/s
          </dd>
        </div>
        <div className="flex items-baseline justify-between gap-2">
          <dt className="text-mute">saved size</dt>
          <dd className="text-soft">{fmt.bytes(totals.savedByteLength)}</dd>
        </div>
        <div className="flex items-baseline justify-between gap-2">
          <dt className="text-mute">entities</dt>
          <dd className="text-soft">{fmt.count(totals.entities)}</dd>
        </div>
        <div className="flex items-baseline justify-between gap-2">
          <dt className="text-mute">products</dt>
          <dd className="text-soft">{fmt.count(totals.products)}</dd>
        </div>
        <div className="flex items-baseline justify-between gap-2">
          <dt className="text-mute">
            {kind === 'mesh' ? 'triangles' : 'solids'}
          </dt>
          <dd className="text-soft">{fmt.count(totals.geometryItems)}</dd>
        </div>
      </dl>

      {notes.length > 0 && (
        <ul className="space-y-1 border-t-2 border-ink pt-3 text-[11px] leading-relaxed text-mute">
          {notes.map((note) => (
            <li key={note}>— {note}</li>
          ))}
        </ul>
      )}
    </div>
  )
}

export function AuthorAgreementPanel({
  results,
  comparison,
}: {
  results: AuthorSummary[]
  comparison: ComparisonStatus
}) {
  const complete = results.length === ENGINE_IDS.length
  const agreed = comparison === 'matched'
  const kind = results[0]?.kind ?? 'extrusion'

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
                  : comparison === 'inconsistent'
                    ? 'Authored runs inconsistent'
                    : 'Authored outputs disagree'}
            </h3>
            <p
              className={`mt-1 max-w-xl text-sm leading-relaxed ${
                agreed ? 'text-mute' : 'text-surface/70'
              }`}
            >
              {agreed
                ? 'Every saved IFC4 STEP file verified valid derived "*" slots, spatial hierarchy, storey containment, placements, and exact extrusion or closed-mesh geometry.'
                : withheldReason(comparison)}
            </p>
          </div>
        </div>
        <span
          className={`border-2 px-2 py-1 font-mono text-[11px] font-bold uppercase ${
            agreed ? 'border-ink text-ink' : 'border-surface text-surface'
          }`}
        >
          {comparison}
        </span>
      </div>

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
              <th className="text-right">
                {kind === 'mesh' ? 'triangles' : 'solids'}
              </th>
              <th className="text-right">saved size</th>
              <th className="text-right">author digest</th>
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
                  {fmt.count(result.totals.geometryItems)}
                </td>
                <td className={`text-right ${agreed ? 'text-mute' : 'text-surface/70'}`}>
                  {fmt.bytes(result.totals.savedByteLength)}
                </td>
                <td
                  className={`text-right font-bold ${
                    agreed ? 'text-ink' : 'text-surface'
                  }`}
                >
                  {result.authorDigest.slice(0, 16)}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
  )
}

function withheldReason(status: ComparisonStatus): string {
  switch (status) {
    case 'failed':
      return 'At least one engine failed during authoring or round-trip verification.'
    case 'inconsistent':
      return 'The measured samples or summaries are inconsistent.'
    case 'mismatch':
      return 'Re-parsed authored products or geometry differ across engines.'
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

function computeAuthorPositionEffect(
  samples: Record<EngineId, AuthorSuccess[]>,
): { avg: [number, number, number]; note: string } {
  const byPosition: number[][] = [[], [], []]
  BALANCED_ORDERS.forEach((order, round) => {
    order.forEach((engine, position) => {
      const total = samples[engine][round]?.timings.writeTotal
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
