import { useEffect, useState } from 'react'
import { ENGINES } from '../bench/engines'
import {
  ENGINE_IDS,
  PHASES,
  type EngineId,
  type WorkerPhase,
} from '../bench/protocol'
import { MATRIX_ROWS, POSITIONS, SCHEDULE } from '../bench/stats'
import * as fmt from '../lib/format'

export interface MatrixProgress<P extends string = WorkerPhase> {
  cursor: number
  phase: P | null
  phaseStartedAt: number | null
  warmed: Record<EngineId, boolean>
  errors: Partial<Record<EngineId, string>>
  cellMs: (engine: EngineId, roundIndex: number) => number | undefined
}

interface Props<P extends string = WorkerPhase> {
  progress: MatrixProgress<P>
  running: boolean
  phases?: readonly P[]
  phaseLabels?: Record<P, string>
}

const DEFAULT_PHASE_LABEL: Record<WorkerPhase, string> = {
  init: 'init',
  parse: 'parse',
  extract: 'extract',
  point: 'point lookups',
  typeQuery: 'type queries',
  editPrepare: 'prep edit',
  editRename: 'rename',
  editPset: 'add pset',
  save: 'save step',
  verify: 'verify (untimed)',
}

/**
 * A grid of every scheduled run. Each column is a fixed engine, so an engine's
 * progress reads top-to-bottom in one place. One cell is live at a time: as the
 * cursor follows the run order it jumps column to column, and each cell's
 * position badge shows where in the order that engine ran — the badges permute
 * across rows, which is the Latin-square counterbalancing.
 */
export function RunMatrix<P extends string = WorkerPhase>({
  progress,
  running,
  phases = PHASES as readonly P[],
  phaseLabels = DEFAULT_PHASE_LABEL as Record<P, string>,
}: Props<P>) {
  // Re-render frequently while a phase is active so the live elapsed ticks.
  const [now, setNow] = useState(() => performance.now())
  useEffect(() => {
    if (progress.phaseStartedAt == null) return
    const id = window.setInterval(() => setNow(performance.now()), 60)
    return () => window.clearInterval(id)
  }, [progress.phaseStartedAt])

  return (
    <section className="fade-up panel relative p-4 shadow-[5px_5px_0_0_var(--color-ink)] sm:p-5">
      <header className="mb-4 flex flex-wrap items-end justify-between gap-3">
        <div>
          <h2 className="section-label">Run matrix</h2>
          <p className="section-copy">
            One engine runs at a time. Columns are fixed per engine; each cell's
            position badge shows where it ran that round — the badges permute
            down the rows, a Latin square.
          </p>
        </div>
        <Spotlight progress={progress} running={running} />
      </header>

      <div className="overflow-x-auto">
        <div
          className="grid min-w-[32rem] gap-2"
          style={{
            gridTemplateColumns: `4rem repeat(${POSITIONS}, minmax(0, 1fr))`,
          }}
        >
          <div />
          {ENGINE_IDS.map((engine) => {
            const meta = ENGINES[engine]
            return (
              <div
                key={engine}
                className="flex items-center justify-center gap-2 pb-1"
              >
                <span className={`size-2.5 ${meta.bar}`} aria-hidden />
                <span className="font-mono text-[11px] font-bold tracking-[0.18em] text-mute uppercase">
                  {meta.label}
                </span>
              </div>
            )
          })}

          {MATRIX_ROWS.map((row) => (
            <MatrixRow
              key={row.round}
              row={row}
              progress={progress}
              phases={phases}
              phaseLabels={phaseLabels}
              now={now}
            />
          ))}
        </div>
      </div>

      <Legend />
    </section>
  )
}

function MatrixRow<P extends string>({
  row,
  progress,
  phases,
  phaseLabels,
  now,
}: {
  row: (typeof MATRIX_ROWS)[number]
  progress: MatrixProgress<P>
  phases: readonly P[]
  phaseLabels: Record<P, string>
  now: number
}) {
  const isWarmup = row.kind === 'warmup'
  return (
    <>
      <div className="flex items-center font-mono text-[11px] font-bold tracking-wide text-mute uppercase">
        {isWarmup ? 'warm' : `r${row.round}`}
      </div>
      {ENGINE_IDS.map((engine) => (
        <Cell
          key={engine}
          engine={engine}
          row={row.round}
          warmup={isWarmup}
          order={row.order}
          progress={progress}
          phases={phases}
          phaseLabels={phaseLabels}
          now={now}
        />
      ))}
    </>
  )
}

function Cell<P extends string>({
  engine,
  row,
  warmup,
  order,
  progress,
  phases,
  phaseLabels,
  now,
}: {
  engine: EngineId
  row: number
  warmup: boolean
  order: readonly EngineId[]
  progress: MatrixProgress<P>
  phases: readonly P[]
  phaseLabels: Record<P, string>
  now: number
}) {
  const meta = ENGINES[engine]
  const position = order.indexOf(engine)
  const stepIndex = row * POSITIONS + position
  const isActive = progress.cursor === stepIndex
  const measuredTotal = warmup
    ? undefined
    : progress.cellMs(engine, row - 1)
  const isDone = warmup ? progress.warmed[engine] : measuredTotal !== undefined
  const errorMessage = progress.errors[engine]
  const isFailed = errorMessage !== undefined && !isDone
  const posLabel = `pos ${position + 1}`

  if (isActive) {
    const isVerifying = progress.phase === 'verify'
    const phaseIndex = isVerifying
      ? phases.length
      : progress.phase
        ? phases.indexOf(progress.phase)
        : -1
    const elapsed =
      !isVerifying && progress.phaseStartedAt != null
        ? Math.max(0, now - progress.phaseStartedAt)
        : null
    return (
      <div
        className={`relative border-2 border-ink px-2.5 py-2 shadow-[4px_4px_0_0_var(--color-ink)] ${meta.bar} ${meta.tintText}`}
      >
        <div className="flex items-center justify-between font-mono text-[10px] font-bold tracking-wide uppercase opacity-80">
          <span>{posLabel}</span>
          <span>{warmup ? 'warm' : `run ${row}/3`}</span>
        </div>
        <div className="mt-2 flex items-center gap-1">
          {phases.map((phase, index) => (
            <span
              key={phase}
              className={`h-1.5 flex-1 bg-current ${
                index <= phaseIndex ? 'opacity-100' : 'opacity-25'
              }`}
            />
          ))}
        </div>
        <div className="mt-1.5 flex items-baseline justify-between">
          <span className="font-mono text-[9px] tracking-wide uppercase opacity-70">
            {progress.phase ? phaseLabels[progress.phase] : 'starting'}
          </span>
          <span className="font-mono text-sm font-bold tabular-nums">
            {isVerifying ? 'untimed' : elapsed != null ? fmt.ms(elapsed) : '—'}
          </span>
        </div>
        <span
          className="pulse-soft absolute -right-1 -top-1 size-2 bg-current"
          aria-hidden
        />
      </div>
    )
  }

  if (isFailed) {
    return (
      <div className="border-2 border-dashed border-ink/35 bg-paper px-2.5 py-2">
        <div className="flex items-center justify-between font-mono text-[10px] tracking-wide text-mute uppercase">
          <span>{posLabel}</span>
          <span>skip</span>
        </div>
        <div
          className="mt-2 text-center font-mono text-sm text-mute"
          title={errorMessage}
        >
          ✕
        </div>
      </div>
    )
  }

  if (isDone) {
    if (warmup) {
      return (
        <div className="border-2 border-ink/20 bg-paper px-2.5 py-2 opacity-80">
          <div className="flex items-center justify-between font-mono text-[10px] tracking-wide text-mute uppercase">
            <span>{posLabel}</span>
            <span>warm</span>
          </div>
          <div className="mt-2 text-center font-mono text-sm text-mute">✓</div>
        </div>
      )
    }
    return (
      <div className="fade-up border-2 border-ink/25 bg-paper px-2.5 py-2">
        <div className="flex items-center justify-between font-mono text-[10px] tracking-wide text-mute uppercase">
          <span>{posLabel}</span>
          <span>r{row}</span>
        </div>
        <div className="mt-1 text-center font-mono text-base font-bold tabular-nums text-ink">
          {measuredTotal !== undefined ? fmt.ms(measuredTotal) : '—'}
        </div>
        <div className={`mt-1.5 h-1 w-full ${meta.bar} opacity-70`} />
      </div>
    )
  }

  return (
    <div className="border-2 border-dashed border-ink/20 bg-transparent px-2.5 py-2 opacity-55">
      <div className="flex items-center justify-between font-mono text-[10px] tracking-wide text-mute uppercase">
        <span>{posLabel}</span>
        <span>—</span>
      </div>
      <div className="mt-2 text-center font-mono text-xs text-mute/60">
        {warmup ? 'warm' : `r${row}`}
      </div>
    </div>
  )
}

function Spotlight<P extends string>({
  progress,
  running,
}: {
  progress: MatrixProgress<P>
  running: boolean
}) {
  if (progress.cursor < 0) return null
  if (progress.cursor >= SCHEDULE.length) {
    return (
      <span className="border-2 border-ink/30 px-2 py-0.5 font-mono text-[11px] text-mute">
        complete
      </span>
    )
  }
  if (!running) {
    return (
      <span className="border-2 border-ink/40 px-2 py-0.5 font-mono text-[11px] text-mute">
        stopped
      </span>
    )
  }
  const step = SCHEDULE[progress.cursor]
  const meta = ENGINES[step.engine]
  const label = step.stage === 'warmup' ? 'warming' : `round ${step.row}`
  return (
    <span
      className={`inline-flex items-center gap-1.5 border-2 px-2 py-0.5 font-mono text-[11px] font-bold ${meta.accent}`}
    >
      <span className="spin-slow size-2 border border-current/40 border-t-current" />
      {meta.label} · {label} · pos {step.position + 1}
    </span>
  )
}

function Legend() {
  return (
    <p className="mt-3 font-mono text-[11px] leading-relaxed text-mute">
      Read a column top-to-bottom to follow one engine. The position badges
      reshuffle each round because the run order rotates — every engine runs
      first, second and third exactly once.
    </p>
  )
}
