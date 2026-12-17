import { ENGINES } from '../bench/engines'
import {
  PHASES,
  type EngineId,
  type TimingStats,
  type WorkerPhase,
  type WriteTimings,
} from '../bench/protocol'
import type { EngineState } from '../hooks/useBenchmark'
import * as fmt from '../lib/format'

const PHASE_LABEL: Record<WorkerPhase, string> = {
  init: 'init',
  parse: 'parse',
  extract: 'extract',
  point: 'point lookups',
  typeQuery: 'type queries',
  editPrepare: 'prep edit',
  editRename: 'rename',
  editPset: 'add pset',
  save: 'save step',
  verify: 'verify',
}

const STARTUP_KEYS = ['init', 'parse', 'extract'] as const
const WRITE_KEYS: readonly (keyof Pick<
  WriteTimings,
  'editPrepare' | 'editRename' | 'editPset' | 'save'
>)[] = ['editPrepare', 'editRename', 'editPset', 'save']

const STARTUP_TINT = ['opacity-30', 'opacity-60', 'opacity-100']
const WRITE_TINT = ['opacity-20', 'opacity-40', 'opacity-70', 'opacity-100']

const ENGINE_EDGE: Record<EngineId, string> = {
  slopifc: 'bg-ink',
  'ifc-lite': 'bg-ink/55',
  'web-ifc': 'bg-ink/25',
}

interface Props {
  engine: EngineId
  state: EngineState
  /** Longest startup total across engines that finished, for a shared bar scale. */
  scaleMs: number
  /** Fastest comparable startup total, or null while comparison is withheld. */
  bestMs: number | null
  /** Longest editWorkflowTotal across engines whose write succeeded, for a shared bar scale. */
  writeScaleMs: number
  /** Fastest comparable already-open edit+save total, or null while comparison is withheld. */
  bestWriteMs: number | null
}

export function EngineCard({
  engine,
  state,
  scaleMs,
  bestMs,
  writeScaleMs,
  bestWriteMs,
}: Props) {
  const meta = ENGINES[engine]

  return (
    <article className="panel relative flex h-full flex-col gap-4 px-5 py-4 shadow-[5px_5px_0_0_var(--color-ink)]">
      <div
        className={`absolute inset-y-0 left-0 w-1 ${ENGINE_EDGE[engine]}`}
        aria-hidden
      />

      <header className="relative flex items-start justify-between gap-3">
        <div className="min-w-0">
          <div className="flex items-center gap-2">
            <h3 className="text-lg font-bold tracking-tight text-bright">
              {meta.label}
            </h3>
          </div>
          <a
            href={meta.href}
            target="_blank"
            rel="noreferrer"
            className="mt-1 inline-block font-mono text-[11px] text-mute underline-offset-2 transition-colors hover:text-ink hover:underline"
          >
            {meta.pkg}
          </a>
        </div>
        <StatusChip state={state} accent={meta.accent} />
      </header>

      <p className="min-h-[3.75rem] text-xs leading-relaxed text-mute">
        {meta.blurb}
      </p>

      {state.status === 'done' ? (
        <Result
          meta={meta}
          state={state}
          scaleMs={scaleMs}
          bestMs={bestMs}
          writeScaleMs={writeScaleMs}
          bestWriteMs={bestWriteMs}
        />
      ) : state.status === 'error' ? (
        <p className="border-2 border-ink bg-ink p-3 font-mono text-xs break-words text-surface">
          {state.message}
        </p>
      ) : (
        <Placeholder state={state} accent={ENGINE_EDGE[engine]} />
      )}
    </article>
  )
}

function StatusChip({ state, accent }: { state: EngineState; accent: string }) {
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
        {progress} · {PHASE_LABEL[state.phase]}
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

function Placeholder({
  state,
  accent,
}: {
  state: EngineState
  accent: string
}) {
  const isVerifying = state.status === 'running' && state.phase === 'verify'
  const phaseIndex =
    state.status === 'running'
      ? isVerifying
        ? PHASES.length
        : PHASES.indexOf(state.phase as (typeof PHASES)[number])
      : -1

  return (
    <div className="flex min-h-40 flex-col justify-center gap-4 border-2 border-line-soft bg-paper px-4 py-5">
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
            {PHASES.map((phase, index) => {
              const done = index < phaseIndex
              const active = index === phaseIndex
              return (
                <li
                  key={phase}
                  className={`flex items-center justify-between font-mono text-[11px] ${
                    active
                      ? 'text-bright'
                      : done
                        ? 'text-mute'
                        : 'text-mute/40'
                  }`}
                >
                  <span>
                    {String(index + 1).padStart(2, '0')} {PHASE_LABEL[phase]}
                  </span>
                  <span>{active ? '…' : done ? 'done' : '—'}</span>
                </li>
              )
            })}
          </ol>
          <div className="h-1 overflow-hidden bg-line-soft">
            <div
              className={`h-full ${accent} transition-all duration-500`}
              style={{
                width: `${Math.min(100, ((phaseIndex + 1) / PHASES.length) * 100)}%`,
              }}
            />
          </div>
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
        <div className="space-y-3">
          <p className="text-xs text-mute/70">Awaiting run</p>
          <div className="space-y-1.5 opacity-50">
            {PHASES.map((phase) => (
              <div
                key={phase}
                className="flex items-center justify-between font-mono text-[11px] text-mute/50"
              >
                <span>{PHASE_LABEL[phase]}</span>
                <span className="h-px w-10 bg-ink/30" />
              </div>
            ))}
          </div>
        </div>
      )}
    </div>
  )
}

function Result({
  meta,
  state,
  scaleMs,
  bestMs,
  writeScaleMs,
  bestWriteMs,
}: {
  meta: (typeof ENGINES)[EngineId]
  state: Extract<EngineState, { status: 'done' }>
  scaleMs: number
  bestMs: number | null
  writeScaleMs: number
  bestWriteMs: number | null
}) {
  const {
    timings,
    totals,
    queryRates,
    write,
    byteLength,
    schema,
    notes,
    sampleCount,
  } = state.result
  const totalMs = timings.total.median
  const isBest = bestMs !== null && totalMs <= bestMs + 1e-9
  const writeTotalMs = write.ok ? write.timings.writeTotal.median : null
  const isBestWrite =
    bestWriteMs !== null &&
    writeTotalMs !== null &&
    writeTotalMs <= bestWriteMs + 1e-9

  return (
    <div className="fade-up flex flex-col gap-4">
      <div className="flex items-baseline gap-3">
        <span className="font-mono text-3xl font-bold tracking-tight text-bright">
          {fmt.ms(totalMs)}
        </span>
        {bestMs === null ? null : isBest ? (
          <span
            className={`border-2 px-1.5 py-0.5 text-[11px] font-bold uppercase ${meta.accent}`}
          >
            best startup
          </span>
        ) : (
          <span className="font-mono text-xs text-mute">
            {fmt.speedup(totalMs, bestMs)} slower
          </span>
        )}
      </div>

      <p
        className="font-mono text-[11px] text-mute"
        title={`total samples: ${timings.total.samples.map(fmt.ms).join(', ')}`}
      >
        n={sampleCount} · IQR {fmt.ms(timings.total.q1)}–{fmt.ms(timings.total.q3)}
        {' · '}range {fmt.ms(timings.total.min)}–{fmt.ms(timings.total.max)}
      </p>

      <div>
        <div className="flex h-2.5 w-full overflow-hidden bg-line-soft">
          {STARTUP_KEYS.map((phase, index) => (
            <div
              key={phase}
              className={`bar-in ${meta.bar} ${STARTUP_TINT[index]}`}
              style={{
                width: `${scaleMs > 0 ? (timings[phase].median / scaleMs) * 100 : 0}%`,
                animationDelay: `${index * 70}ms`,
              }}
              title={`${phase} median: ${fmt.ms(timings[phase].median)}`}
            />
          ))}
        </div>
        <dl className="mt-2.5 grid grid-cols-3 gap-2 font-mono text-[11px]">
          {STARTUP_KEYS.map((phase, index) => (
            <div key={phase}>
              <dt className={`text-mute ${STARTUP_TINT[index]}`}>
                {PHASE_LABEL[phase]}
              </dt>
              <dd className="text-soft">{fmt.ms(timings[phase].median)}</dd>
            </div>
          ))}
        </dl>
      </div>

      <div className="border-t-2 border-ink pt-3">
        <div className="flex items-baseline justify-between gap-2">
          <h4 className="font-mono text-[11px] font-bold tracking-wide text-ink uppercase">
            edit &amp; save
          </h4>
          {!write.ok ? (
            <span className="border border-ink bg-ink px-1.5 py-0.5 font-mono text-[10px] font-bold uppercase text-surface">
              write failed
            </span>
          ) : bestWriteMs === null || writeTotalMs === null ? null : isBestWrite ? (
            <span
              className={`border px-1.5 py-0.5 font-mono text-[10px] font-bold uppercase ${meta.accent}`}
            >
              fastest write
            </span>
          ) : (
            <span className="font-mono text-[10px] text-mute">
              {fmt.speedup(writeTotalMs, bestWriteMs)} slower
            </span>
          )}
        </div>

        {write.ok ? (
          <>
            <div className="mt-1.5 flex items-baseline justify-between gap-2 font-mono">
              <span
                className="text-lg font-bold text-bright"
                title={`already-open edit+save samples: ${write.timings.writeTotal.samples.map(fmt.ms).join(', ')}`}
              >
                {fmt.ms(write.timings.writeTotal.median)}
              </span>
              <span className="text-[11px] text-mute">
                {fmt.mbPerSec(write.rates.writeBytesPerSec.median)} ·{' '}
                {fmt.bytes(write.totals.savedByteLength)}
              </span>
            </div>
            <p className="mt-0.5 font-mono text-[10px] text-mute">
              with setup ({PHASE_LABEL.editPrepare}{' '}
              {fmt.ms(write.timings.editPrepare.median)}):{' '}
              <span className="font-bold text-soft">
                {fmt.ms(write.timings.editWorkflowTotal.median)}
              </span>
            </p>
            <div className="mt-2 flex h-2 w-full overflow-hidden bg-line-soft">
              {WRITE_KEYS.map((phase, index) => (
                <div
                  key={phase}
                  className={`bar-in ${meta.bar} ${WRITE_TINT[index]}`}
                  style={{
                    width: `${writeScaleMs > 0 ? (write.timings[phase].median / writeScaleMs) * 100 : 0}%`,
                    animationDelay: `${index * 70}ms`,
                  }}
                  title={`${PHASE_LABEL[phase]} median: ${fmt.ms(write.timings[phase].median)}`}
                />
              ))}
            </div>
            <dl className="mt-2 grid grid-cols-4 gap-2 font-mono text-[11px]">
              {WRITE_KEYS.map((phase, index) => (
                <div key={phase}>
                  <dt className={`text-mute ${WRITE_TINT[index]}`}>
                    {PHASE_LABEL[phase]}
                  </dt>
                  <dd className="text-soft">
                    {fmt.ms(write.timings[phase].median)}
                  </dd>
                </div>
              ))}
            </dl>
          </>
        ) : (
          <p className="mt-2 border-2 border-ink bg-ink p-2.5 font-mono text-[11px] break-words text-surface">
            {write.message}
          </p>
        )}
      </div>

      <div className="border-t-2 border-ink pt-3">
        <h4 className="font-mono text-[11px] font-bold tracking-wide text-ink uppercase">
          steady-state query throughput
        </h4>
        <dl className="mt-2 grid grid-cols-2 gap-3 font-mono text-[11px]">
          <RateStat label="point lookups" stats={queryRates.pointLookups} />
          <RateStat label="type matches" stats={queryRates.typeMatches} />
        </dl>
        <p className="mt-2 font-mono text-[10px] text-mute">
          sample windows · point {fmt.ms(timings.point.median)} · type{' '}
          {fmt.ms(timings.typeQuery.median)}
        </p>
      </div>

      <dl className="grid grid-cols-2 gap-x-4 gap-y-2 border-t-2 border-ink pt-3 font-mono text-xs">
        <Stat
          label="startup throughput"
          value={fmt.throughput(byteLength, totalMs)}
        />
        <Stat
          label="save throughput"
          value={
            write.ok ? fmt.mbPerSec(write.rates.saveBytesPerSec.median) : '—'
          }
        />
        <Stat label="schema" value={schema || '—'} />
        <Stat label="entities" value={fmt.count(totals.entities)} />
        <Stat label="products" value={fmt.count(totals.products)} />
        <Stat
          label="renamed"
          value={write.ok ? fmt.count(write.totals.renamedProducts) : '—'}
        />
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

function RateStat({ label, stats }: { label: string; stats: TimingStats }) {
  return (
    <div
      title={`samples: ${stats.samples
        .map((value) => `${fmt.count(Math.round(value))}/s`)
        .join(', ')}`}
    >
      <dt className="text-mute">{label}</dt>
      <dd className="mt-0.5 text-sm font-bold text-soft">
        {fmt.count(Math.round(stats.median))}/s
      </dd>
    </div>
  )
}

function Stat({ label, value }: { label: string; value: string }) {
  return (
    <div className="flex items-baseline justify-between gap-2">
      <dt className="text-mute">{label}</dt>
      <dd className="text-soft">{value}</dd>
    </div>
  )
}
