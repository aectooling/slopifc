import type { IdsReportV1 } from '@aectooling/slopifc-wasm/ids'
import type { ClashStatuses, ClashTest } from './clash-viewer'
import { toleranceOnlyProducts, type GeometryCoverage } from './geometry-coverage'

/**
 * One row of the Check tab's list (spec 3.4, 6.6): its glyph, title, one
 * line of detail and its open count. `stale` draws the dashed frame: a stale or partial result.
 */
export type CheckGlyph = 'fail' | 'pass' | 'stale' | 'out'
export type CheckHealth = { title: string; detail: string; count: number; glyph: CheckGlyph; stale: boolean }

/** Where a clash test stands: never run, running, current, or outdated since its last run. */
export type ClashTestState = 'not-run' | 'running' | 'failed' | 'current' | 'stale'

type ClashRunFacts = { current: boolean; revisions: Readonly<Record<string, number>>; report?: { summary: { partial: boolean } } }
type ClashFacts = {
  testId: string
  phase: string
  checking?: boolean
  message?: string
  stale: boolean
  statuses: Readonly<Record<string, ClashStatuses>>
  runs: Readonly<Record<string, ClashRunFacts>>
  errors?: Readonly<Record<string, string>>
}

/**
 * A run is current only at the revisions it read: an edit it never saw makes
 * it stale even if nothing marked it so (a re-check cut short by a switch).
 */
export function runCurrent<T extends ClashRunFacts>(run: T | undefined, revision: (modelId: string) => number): run is T {
  return !!run?.current && Object.entries(run.revisions).every(([id, seen]) => revision(id) === seen)
}

export function clashTestState(state: ClashFacts, testId: string, revision: (modelId: string) => number): ClashTestState {
  const run = state.runs[testId], held = (state.statuses[testId]?.entries.size ?? 0) > 0
  if (testId === state.testId) {
    if (state.phase === 'running' || state.checking) return 'running'
    if (state.phase === 'failed') return 'failed'
    if (state.stale) return 'stale'
  } else if (state.errors?.[testId]) return 'failed'
  if (!run) return held ? 'stale' : 'not-run'
  return runCurrent(run, revision) ? 'current' : 'stale'
}

/** Why an outdated run is stale: the first of its models edited since, by the revision the run saw. */
export function staleReason(run: ClashRunFacts | undefined, revision: (modelId: string) => number) {
  const edited = run && Object.entries(run.revisions).find(([id, seen]) => revision(id) !== seen)
  return edited ? `edited since revision ${edited[1]}` : 'run again to review'
}

const mm = (value: string) => `${Number(value).toLocaleString()} mm`

/** The test's rule in a few words: `hard 1 mm`, `clearance 25 mm`, or both. */
export function clashRule(test: Pick<ClashTest, 'mode' | 'toleranceMm' | 'clearanceMm'>) {
  if (test.mode === 'hard') return `hard ${mm(test.toleranceMm)}`
  if (test.mode === 'clearance') return `clearance ${mm(test.clearanceMm)}`
  return `hard ${mm(test.toleranceMm)} · clearance ${mm(test.clearanceMm)}`
}

export function clashHealth(test: ClashTest, state: ClashFacts, runnable: boolean, revision: (modelId: string) => number): CheckHealth {
  const title = `Clash · ${test.name}`
  if (!runnable) return { title, detail: 'Needs another model', count: 0, glyph: 'out', stale: false }
  const at = clashTestState(state, test.id, revision)
  let open = 0, fresh = 0
  for (const entry of state.statuses[test.id]?.entries.values() ?? []) {
    if (entry.status !== 'resolved') open++
    if (entry.status === 'new') fresh++
  }
  if (at === 'not-run') return { title, detail: 'Not run', count: 0, glyph: 'out', stale: false }
  if (at === 'running') return { title, detail: 'Running…', count: open, glyph: 'out', stale: false }
  if (at === 'failed') return { title, detail: `ERROR · ${state.errors?.[test.id] || state.message || 'the run failed'}`, count: open, glyph: 'fail', stale: false }
  if (at === 'stale') return { title, detail: `STALE · ${staleReason(state.runs[test.id], revision)}`, count: open, glyph: 'stale', stale: true }
  const within = test.a.model === test.b.model
  const rule = within && test.quickCheck ? 're-checks after edits' : clashRule(test)
  const found = open ? fresh ? `${fresh} new` : `${open} open` : 'none found'
  // A partial run stopped at its budget: it can miss clashes, so it never reads as a pass.
  if (state.runs[test.id]?.report?.summary.partial) return { title, detail: `PARTIAL · ${found}`, count: open, glyph: open ? 'fail' : 'out', stale: true }
  return { title, detail: `${rule} · ${open ? found : 'PASS'}`, count: open, glyph: open ? 'fail' : 'pass', stale: false }
}

type IdsFacts = { source?: { name: string }; result?: { report: IdsReportV1 }; stale: boolean; busy: string; error: string }

export function idsHealth(ids: IdsFacts): CheckHealth {
  const title = ids.source ? `IDS · ${ids.source.name}` : 'IDS'
  const report = ids.result?.report
  const count = report ? failingElements(report) : 0
  if (!ids.source) return { title, detail: 'No IDS file', count: 0, glyph: 'out', stale: false }
  if (ids.busy) return { title, detail: ids.busy, count, glyph: 'out', stale: false }
  if (ids.error) return { title, detail: `ERROR · ${ids.error}`, count, glyph: 'fail', stale: false }
  if (!report) return { title, detail: 'Not run', count: 0, glyph: 'out', stale: false }
  if (ids.stale) return { title, detail: `STALE · edited since revision ${report.stamp.revision}`, count, glyph: 'stale', stale: true }
  const { word, detail } = idsVerdict(report)
  if (report.verdict === 'pass') return { title, detail: `${word} · ${detail}`, count: 0, glyph: 'pass', stale: false }
  return { title, detail: `${word} · ${detail}`, count, glyph: report.verdict === 'fail' ? 'fail' : 'out', stale: false }
}

/**
 * Distinct failing elements: one that fails two specifications counts once.
 * A truncated report lists only some failures; no specification fails more
 * elements than there are, so its largest count is the floor.
 */
export function failingElements(report: Pick<IdsReportV1, 'failures' | 'specifications'>) {
  const listed = new Set(report.failures.map(failure => failure.expressId)).size
  return Math.max(listed, ...report.specifications.map(spec => spec.failedCount))
}

/** The report's verdict in words: `FAIL` and `2 of 5 specifications`. */
export function idsVerdict(report: Pick<IdsReportV1, 'verdict' | 'specifications'>) {
  const specs = report.specifications.length, failed = report.specifications.filter(spec => spec.status === 'fail').length
  const of = `${specs} specification${specs === 1 ? '' : 's'}`
  return { word: report.verdict.toUpperCase(), detail: report.verdict === 'fail' ? `${failed} of ${of}` : of }
}

/** Products to check (partial beyond sub-0.1 mm clean-up, failed, unsupported) and those not shown in 3D at all. */
export function geometryHealth(coverages: readonly GeometryCoverage[]): CheckHealth {
  const title = 'Geometry coverage'
  let toCheck = 0, notShown = 0
  for (const coverage of coverages) {
    const { partial, failed, unsupported } = coverage.products
    notShown += failed + unsupported
    toCheck += partial - toleranceOnlyProducts(coverage) + failed + unsupported
  }
  if (!coverages.length) return { title, detail: 'All products shown in 3D', count: 0, glyph: 'pass', stale: false }
  return { title, detail: `${toCheck.toLocaleString()} to check · ${notShown.toLocaleString()} not shown in 3D`, count: toCheck, glyph: 'out', stale: false }
}

type CoverageModel = { id: string; visible: boolean; model: { coverage?: GeometryCoverage } }

/**
 * The status block's coverage notice (spec 6.5): once per set of shown models
 * with coverage, until that set is reviewed or dismissed. `dismissed` holds
 * every set seen, so removing a model never brings back a set already seen.
 */
export function coverageNotice(models: readonly CoverageModel[], dismissed: ReadonlySet<string>) {
  const shown = models.filter(entry => entry.visible && entry.model.coverage !== undefined)
  const key = shown.map(entry => entry.id).join('\n')
  const count = geometryHealth(shown.map(entry => entry.model.coverage!)).count
  return count > 0 && !dismissed.has(key) ? { key, count } : undefined
}

export function topicsHealth(topics: readonly { topicStatus?: string }[], fileName?: string): CheckHealth {
  const title = fileName ? `Topics · ${fileName}` : 'Topics'
  const open = topics.filter(topic => !/^closed$/i.test(topic.topicStatus ?? '')).length
  if (!topics.length) return { title, detail: 'No topics', count: 0, glyph: 'out', stale: false }
  return { title, detail: `${topics.length} topic${topics.length === 1 ? '' : 's'} · ${open} open`, count: open, glyph: 'out', stale: false }
}
