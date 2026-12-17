import { ENGINE_IDS, type BenchSuccess, type BenchSummary, type EngineId } from './protocol'
import {
  MEASURED_RUNS,
  sameReadProof,
  sameWriteProof,
  SCHEDULE,
  summarize,
} from './stats'

export type ComparisonStatus =
  | 'incomplete'
  | 'failed'
  | 'inconsistent'
  | 'mismatch'
  | 'matched'

interface ComparisonProgress {
  cursor: number
  samples: Record<EngineId, readonly BenchSuccess[]>
  warmed: Record<EngineId, boolean>
  errors: Partial<Record<EngineId, string>>
}

export interface FileComparisons {
  startup: ComparisonStatus
  query: ComparisonStatus
  write: ComparisonStatus
}

/**
 * A startup comparison needs a complete, internally consistent set of runs
 * and matching product output. Query and write/edit results each have their
 * own failure, consistency and cross-engine digest gating so a write failure
 * or write disagreement never suppresses valid startup or query results.
 */
export function assessComparisons(
  progress: ComparisonProgress,
  results: readonly BenchSummary[],
): FileComparisons {
  const incomplete: FileComparisons = {
    startup: 'incomplete',
    query: 'incomplete',
    write: 'incomplete',
  }
  if (
    progress.cursor !== SCHEDULE.length ||
    results.length !== ENGINE_IDS.length ||
    ENGINE_IDS.some(
      (engine) =>
        progress.errors[engine] !== undefined ||
        !progress.warmed[engine] ||
        progress.samples[engine].length !== MEASURED_RUNS,
    )
  ) {
    return incomplete
  }

  const byEngine = ENGINE_IDS.map((engine) => ({
    engine,
    runs: progress.samples[engine],
    summaries: results.filter((result) => result.engine === engine),
  }))
  if (byEngine.some(({ summaries }) => summaries.length !== 1)) return incomplete

  // Check read/query internal consistency independently of write outcomes.
  if (
    byEngine.some(({ engine, runs, summaries }) => {
      const summary = summaries[0]
      const totals = runs.map((run) => run.timings.total)
      return (
        summary.sampleCount !== MEASURED_RUNS ||
        summary.timings.total.samples.length !== MEASURED_RUNS ||
        runs.some((run, index) => {
          const { init, parse, extract, point, typeQuery, total } = run.timings
          return (
            run.engine !== engine ||
            run.engineVersion !== summary.engineVersion ||
            run.byteLength !== summary.byteLength ||
            !sameReadProof(summary, run) ||
            [init, parse, extract, point, typeQuery, total].some(
              (time) => !Number.isFinite(time) || time < 0,
            ) ||
            total !== init + parse + extract ||
            summary.timings.total.samples[index] !== total
          )
        }) ||
        summary.timings.total.median !== summarize(totals).median
      )
    })
  ) {
    return {
      startup: 'inconsistent',
      query: 'inconsistent',
      write: 'inconsistent',
    }
  }

  const summaries = byEngine.map(({ summaries }) => summaries[0])
  if (new Set(summaries.map((result) => result.byteLength)).size !== 1) {
    return {
      startup: 'inconsistent',
      query: 'inconsistent',
      write: 'inconsistent',
    }
  }
  const recordsMatch =
    new Set(summaries.map((result) => result.recordDigest)).size === 1
  const productsMatch =
    new Set(summaries.map((result) => result.totals.products)).size === 1
  if (!recordsMatch || !productsMatch) {
    return { startup: 'mismatch', query: 'mismatch', write: 'mismatch' }
  }

  const queryMatched =
    new Set(summaries.map((result) => result.queryDigest)).size === 1

  // Assess write independently so a write failure or unstable editDigest does
  // not invalidate startup or query rankings.
  let writeStatus: ComparisonStatus
  const anyWriteFailed = byEngine.some(
    ({ runs, summaries: [summary] }) =>
      !summary.write.ok || runs.some((run) => !run.write.ok),
  )
  if (anyWriteFailed) {
    const anyRunFailed = byEngine.some(({ runs }) =>
      runs.some((run) => !run.write.ok),
    )
    writeStatus = anyRunFailed ? 'failed' : 'inconsistent'
  } else {
    const writeInconsistent = byEngine.some(({ runs, summaries: [summary] }) => {
      if (!summary.write.ok) return true
      const writeSummary = summary.write
      const writeTotals = runs.map((run) =>
        run.write.ok ? run.write.timings.writeTotal : -1,
      )
      return (
        writeSummary.timings.writeTotal.samples.length !== MEASURED_RUNS ||
        runs.some((run, index) => {
          if (!run.write.ok) return true
          const {
            editPrepare,
            editRename,
            editPset,
            save,
            writeTotal,
            editWorkflowTotal,
          } = run.write.timings
          return (
            !sameWriteProof(writeSummary, run.write) ||
            [
              editPrepare,
              editRename,
              editPset,
              save,
              writeTotal,
              editWorkflowTotal,
            ].some((time) => !Number.isFinite(time) || time < 0) ||
            writeTotal !== editRename + editPset + save ||
            editWorkflowTotal !== editPrepare + writeTotal ||
            writeSummary.timings.writeTotal.samples[index] !== writeTotal
          )
        }) ||
        writeSummary.timings.writeTotal.median !== summarize(writeTotals).median
      )
    })
    if (writeInconsistent) {
      writeStatus = 'inconsistent'
    } else {
      const okWrites = summaries.map((summary) => {
        if (!summary.write.ok) {
          throw new Error('unreachable: checked ok writes above')
        }
        return summary.write
      })
      const writeMatched =
        new Set(okWrites.map((write) => write.editDigest)).size === 1 &&
        new Set(okWrites.map((write) => write.totals.renamedProducts)).size === 1 &&
        new Set(okWrites.map((write) => write.totals.psetTargets)).size === 1
      writeStatus = writeMatched ? 'matched' : 'mismatch'
    }
  }

  return {
    startup: 'matched',
    query: queryMatched ? 'matched' : 'mismatch',
    write: writeStatus,
  }
}
