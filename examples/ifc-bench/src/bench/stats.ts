import {
  ENGINE_IDS,
  type BenchSuccess,
  type BenchSummary,
  type EngineId,
  type Timings,
  type TimingStats,
  type TimingSummary,
  type WriteOutcome,
  type WriteSummaryOutcome,
  type WriteTimings,
  type WriteTimingSummary,
} from './protocol'

/** Cyclic Latin square: each engine occupies every position exactly once. */
export const BALANCED_ORDERS: readonly (readonly EngineId[])[] = [
  ['slopifc', 'ifc-lite', 'web-ifc'],
  ['ifc-lite', 'web-ifc', 'slopifc'],
  ['web-ifc', 'slopifc', 'ifc-lite'],
]

export const MEASURED_RUNS = BALANCED_ORDERS.length

function quantile(sorted: number[], fraction: number): number {
  if (sorted.length === 1) return sorted[0]
  const position = (sorted.length - 1) * fraction
  const lower = Math.floor(position)
  const upper = Math.ceil(position)
  if (lower === upper) return sorted[lower]
  return sorted[lower] + (sorted[upper] - sorted[lower]) * (position - lower)
}

export function summarize(values: number[]): TimingStats {
  const samples = [...values]
  const sorted = [...values].sort((a, b) => a - b)
  return {
    samples,
    median: quantile(sorted, 0.5),
    q1: quantile(sorted, 0.25),
    q3: quantile(sorted, 0.75),
    min: sorted[0],
    max: sorted[sorted.length - 1],
  }
}

const READ_TIMING_KEYS: readonly (keyof Timings)[] = [
  'init',
  'parse',
  'extract',
  'point',
  'typeQuery',
  'total',
]

const WRITE_TIMING_KEYS: readonly (keyof WriteTimings)[] = [
  'editPrepare',
  'editRename',
  'editPset',
  'save',
  'writeTotal',
  'editWorkflowTotal',
]

type ReadProof = Pick<
  BenchSuccess,
  'recordDigest' | 'queryDigest' | 'totals' | 'schema'
>

/** Read/query fields that must stay stable across one engine's measured runs. */
export function sameReadProof(left: ReadProof, right: ReadProof): boolean {
  return (
    left.recordDigest === right.recordDigest &&
    left.queryDigest === right.queryDigest &&
    left.totals.entities === right.totals.entities &&
    left.totals.products === right.totals.products &&
    left.totals.namedProducts === right.totals.namedProducts &&
    left.schema === right.schema
  )
}

type WriteSuccess = Extract<WriteOutcome, { ok: true }>

/** Write fields that must stay stable across one engine's measured runs. */
export function sameWriteProof(
  left: Pick<WriteSuccess, 'editDigest' | 'totals'>,
  right: Pick<WriteSuccess, 'editDigest' | 'totals'>,
): boolean {
  return (
    left.editDigest === right.editDigest &&
    left.totals.renamedProducts === right.totals.renamedProducts &&
    left.totals.psetTargets === right.totals.psetTargets &&
    left.totals.psetProperties === right.totals.psetProperties
  )
}

const rate = (count: number, ms: number) => (ms > 0 ? count / (ms / 1000) : 0)

function aggregateWrites(runs: BenchSuccess[]): WriteSummaryOutcome {
  const failure = runs.find((run) => !run.write.ok)
  if (failure !== undefined && !failure.write.ok) {
    return { ok: false, message: failure.write.message }
  }
  const okWrites = runs.map((run) => run.write as WriteSuccess)
  const first = okWrites[0]
  if (first === undefined) {
    return { ok: false, message: 'no measured write runs completed' }
  }
  if (okWrites.some((entry) => !sameWriteProof(first, entry))) {
    return {
      ok: false,
      message: 'written output changed between measured runs',
    }
  }
  const timings = Object.fromEntries(
    WRITE_TIMING_KEYS.map((key) => [
      key,
      summarize(okWrites.map((entry) => entry.timings[key])),
    ]),
  ) as WriteTimingSummary

  const rates = {
    writeBytesPerSec: summarize(
      okWrites.map((entry) =>
        rate(entry.totals.savedByteLength, entry.timings.writeTotal),
      ),
    ),
    workflowBytesPerSec: summarize(
      okWrites.map((entry) =>
        rate(entry.totals.savedByteLength, entry.timings.editWorkflowTotal),
      ),
    ),
    saveBytesPerSec: summarize(
      okWrites.map((entry) =>
        rate(entry.totals.savedByteLength, entry.timings.save),
      ),
    ),
  }

  return {
    ok: true,
    timings,
    totals: first.totals,
    rates,
    editDigest: first.editDigest,
  }
}

export function aggregateRuns(runs: BenchSuccess[]): BenchSummary {
  const first = runs[0]
  if (first === undefined) throw new Error('no measured runs completed')
  if (runs.some((run) => !sameReadProof(first, run))) {
    throw new Error('parsed output changed between measured runs')
  }

  const timings = Object.fromEntries(
    READ_TIMING_KEYS.map((key) => [
      key,
      summarize(runs.map((run) => run.timings[key])),
    ]),
  ) as TimingSummary

  const queryRates = {
    pointLookups: summarize(
      runs.map((run) => rate(run.queryTotals.pointLookups, run.timings.point)),
    ),
    typeMatches: summarize(
      runs.map((run) => rate(run.queryTotals.typeMatches, run.timings.typeQuery)),
    ),
  }

  return {
    ...first,
    timings,
    queryRates,
    write: aggregateWrites(runs),
    sampleCount: runs.length,
  }
}

export type ScheduleStage = 'warmup' | 'measure'

export interface ScheduleStep {
  /** 0 for the warm-up row, otherwise the 1-based measured round. */
  row: number
  /** 0, 1 or 2. */
  position: number
  engine: EngineId
  stage: ScheduleStage
}

export interface MatrixRow {
  kind: 'warmup' | 'round'
  /** 0 for the warm-up row, otherwise the 1-based round number. */
  round: number
  order: EngineId[]
}

export const WARMUP_ROW = 0
export const POSITIONS = ENGINE_IDS.length

/**
 * The flat, ordered execution plan: every warm-up run, then every measured
 * round. Row-major with three columns, so the flat index of a cell is
 * `row * POSITIONS + position`.
 */
export const SCHEDULE: readonly ScheduleStep[] = (() => {
  const steps: ScheduleStep[] = []
  ENGINE_IDS.forEach((engine, position) => {
    steps.push({ row: WARMUP_ROW, position, engine, stage: 'warmup' })
  })
  BALANCED_ORDERS.forEach((order, round) => {
    order.forEach((engine, position) => {
      steps.push({ row: round + 1, position, engine, stage: 'measure' })
    })
  })
  return steps
})()

export const MATRIX_ROWS: readonly MatrixRow[] = [
  { kind: 'warmup', round: 0, order: [...ENGINE_IDS] },
  ...BALANCED_ORDERS.map((order, index) => ({
    kind: 'round' as const,
    round: index + 1,
    order: [...order],
  })),
]
