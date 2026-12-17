import { ifcClassName } from '@aectooling/slopifc-wasm'
import type { IdsFailure, IdsReportV1 } from '@aectooling/slopifc-wasm/ids'
import { create } from 'zustand'
import { elementName, roomMap } from '../lib/element-index'
import { reasonLabel } from '../lib/geometry-coverage'
import { groupIssues, issueElements, issueIdentity, ORIGIN_LABELS, rememberIssueAnchors, type IssueElement, type IssueGroup, type IssueGrouping } from '../lib/geometry-issues'
import { failureReason, groupFailures } from '../lib/ids-to-bcf'
import { clashNotice } from './clash-text'
import { editStore, type EditDocument } from '../stores/edit-store'
import { lensResult, useIdsStore } from '../stores/ids-store'
import { useClashStore } from '../stores/clash-store'
import { openInspector, selectQuietly, uiStore, type LiveNotice } from '../stores/ui-store'
import { viewerStore } from '../stores/viewer-store'
import type { ViewerModel } from '../types'

/**
 * Results that are one element each: IDS failures and geometry issues
 * (spec 3.8). They share one focus, one step order and the stepper with
 * clash, which keeps its own pair focus in clash-store.
 */
export type ResultSource = 'ids' | 'geometry'
export type ElementResult = {
  key: string; source: ResultSource; modelId: string; expressID: number; category?: string
  label: string; reason: string; notice: string
  /** The IDS specification's name, for the notice once the report is stale or resolved. */
  spec?: string
}
/** A result in a check's order: enough to find and count it; `build` names it, for the one result shown. */
export type ResultRef = { key: string; modelId: string; expressID: number; build: () => ElementResult }

/** Which geometry issues the list shows: those to check (any origin but clean-up), all, or one origin. */
export type IssueFilter = 'check' | 'all' | IssueElement['origin']

type ResultState = {
  focus: ElementResult | null
  /** Geometry coverage's grouping and filter: they decide its order, so N reads them here. */
  grouping: IssueGrouping
  filter: IssueFilter
}

export const useResultStore = create<ResultState>(() => ({ focus: null, grouping: 'type', filter: 'check' }))

const kind = (entityType: string) => entityType ? ifcClassName(entityType) : 'Element'

/** Recomputes only when one of `deps` changes identity. */
function memo<T>(make: () => T) {
  let last: readonly unknown[] | undefined, value: T
  return (next: readonly unknown[]) => {
    if (!last || last.length !== next.length || last.some((dep, i) => dep !== next[i])) { last = next; value = make() }
    return value
  }
}

/** A failing element of one specification: all its failed facets. */
export type IdsElement = { expressID: number; entityType: string; failures: IdsFailure[] }

const idsCache = new WeakMap<IdsReportV1, IdsElement[][]>()
/** The IDS failures by specification, then by element (spec 3.8: one result per failing element), in the report's order. */
export function idsElements(report: IdsReportV1): IdsElement[][] {
  let groups = idsCache.get(report)
  if (!groups) {
    groups = groupFailures(report).map(failures => {
      const byElement = new Map<number, IdsElement>()
      for (const failure of failures) {
        const expressID = Number(failure.expressId)
        const element = byElement.get(expressID) ?? byElement.set(expressID, { expressID, entityType: failure.entityType, failures: [] }).get(expressID)!
        element.failures.push(failure)
      }
      return [...byElement.values()]
    })
    idsCache.set(report, groups)
  }
  return groups
}

export const idsKey = (spec: number, expressID: number) => `ids:${spec}:${expressID}`
export const geometryKey = (modelId: string, id: string | number) => `geometry:${modelId}:${id}`

/** An element's name as the tree shows it, live edits included. */
export function nameOf(modelId: string, id: number) {
  const model = viewerStore.getState().models.find(entry => entry.id === modelId)?.model
  return model ? elementName(model, editStore.getState().documents[modelId], id, roomMap(model)) : `Element #${id}`
}

/** A result's element as the list and the stepper name it: `#1719 IfcWall · P250 Concrete parapet`, live edits included. */
export const labelOf = (modelId: string, expressID: number, category?: string) => `#${expressID} ${kind(category ?? '')} · ${nameOf(modelId, expressID)}`

/** A failing element as a result: its reasons joined, and the inspector's notice. */
export function idsResult(report: IdsReportV1, modelId: string, spec: number, element: IdsElement): ElementResult {
  const reason = element.failures.map(failureReason).join('; ')
  const name = report.specifications[spec]?.name ?? 'specification'
  return {
    key: idsKey(spec, element.expressID), source: 'ids', modelId, expressID: element.expressID, category: element.entityType,
    label: labelOf(modelId, element.expressID, element.entityType), reason, spec: name,
    notice: `Fails "${name}". ${reason[0]!.toUpperCase()}${reason.slice(1)}.`,
  }
}

const idsOrder = memo(() => {
  const { result, modelId } = useIdsStore.getState()
  if (!result || !modelId) return []
  return idsElements(result.report).flatMap((elements, spec) => elements.map((element): ResultRef => ({
    key: idsKey(spec, element.expressID), modelId, expressID: element.expressID, build: () => idsResult(result.report, modelId, spec, element),
  })))
})

/** The IDS failures N steps through: only a current report's (rule A), and none while a run is out. */
function idsRefs(): ResultRef[] {
  const ids = useIdsStore.getState(), result = lensResult(ids)
  if (!result || ids.busy || !ids.modelId) return []
  return idsOrder([result, ids.modelId])
}

/** Elements of a model with geometry issues, less those deleted since load (an edit's commit, or the ledger after a save). */
const elementCache = new WeakMap<object, { key: string; elements: IssueElement[] }>()
export function liveIssueElements(entry: ViewerModel, doc: EditDocument | undefined) {
  const coverage = entry.model.coverage
  if (!coverage) return []
  const ledger = doc?.originalLedger, revision = doc?.revision ?? entry.model.revision ?? 0
  const deleted = new Set(Array.from(entry.model.unavailableIDs ?? [], String))
  if (ledger?.revision === revision) for (const record of ledger.records) if (record.kind === 'removed') deleted.add(String(record.expressID))
  const key = [...deleted].join(',')
  const cached = elementCache.get(coverage)
  if (cached?.key === key) return cached.elements
  const issues = deleted.size ? coverage.issues.filter(issue => !deleted.has(issue.product_id)) : coverage.issues
  const elements = issueElements(entry.model, issues)
  elementCache.set(coverage, { key, elements })
  return elements
}

export function filterIssues(elements: readonly IssueElement[], filter: IssueFilter) {
  if (filter === 'all') return [...elements]
  if (filter === 'check') return elements.filter(element => element.issues.some(issue => issue.origin !== 'tolerance'))
  return elements.filter(element => element.issues.some(issue => issue.origin === filter))
}

/** The geometry result an issue element is: its key, its reasons and the inspector's notice. */
export function geometryResult(modelId: string, element: IssueElement): ElementResult {
  const reasons = [...new Set(element.issues.map(issue => reasonLabel(issue.reason)))].join('; ')
  const shown = element.hasMesh === false ? 'Not shown in 3D' : 'Partly shown in 3D'
  return {
    key: geometryKey(modelId, element.id), source: 'geometry', modelId, expressID: Number(element.id), category: element.class,
    label: labelOf(modelId, Number(element.id), element.class), reason: reasons,
    notice: `${shown}: ${reasons}. ${ORIGIN_LABELS[element.origin]}.`,
  }
}

/** A group shows its first 50 elements, or as many as reach the focused one: a focus always has its row. */
export const GROUP_ROWS = 50
export function shownElements(modelId: string, elements: readonly IssueElement[], focusKey?: string) {
  const at = focusKey ? elements.findIndex(element => geometryKey(modelId, element.id) === focusKey) : -1
  return elements.slice(0, Math.max(GROUP_ROWS, at + 1))
}

/** Each visible model's issue groups under the list's grouping and filter. */
export function geometryGroups(models: readonly ViewerModel[], documents: Readonly<Record<string, EditDocument | undefined>>, grouping: IssueGrouping, filter: IssueFilter) {
  return models.flatMap(entry => entry.visible && entry.model.coverage
    ? [{ entry, groups: groupIssues(filterIssues(liveIssueElements(entry, documents[entry.id]), filter), grouping) as IssueGroup[] }] : [])
}

/**
 * What the geometry list and its order are read from: models, visibility,
 * edits and the list's grouping and filter. A selection is not among them,
 * so selecting does not regroup, rename or restart identity lookups.
 */
export function geometryDeps(models: readonly ViewerModel[], documents: Readonly<Record<string, EditDocument | undefined>>, grouping: IssueGrouping, filter: IssueFilter) {
  return [grouping, filter, ...models.flatMap(entry => [entry.id, entry.model, entry.visible, documents[entry.id]])]
}
const geometrySets = memo(() => {
  const { grouping, filter } = useResultStore.getState()
  return geometryGroups(viewerStore.getState().models, editStore.getState().documents, grouping, filter)
})
/** The geometry list as it is now: recomputed only when its inputs change (see `geometryDeps`). */
export function liveGeometrySets() {
  const { grouping, filter } = useResultStore.getState()
  return geometrySets(geometryDeps(viewerStore.getState().models, editStore.getState().documents, grouping, filter))
}
const geometryOrder = memo(() => liveGeometrySets().flatMap(({ entry, groups }) => groups.flatMap(group => group.elements.map((element): ResultRef => ({
  key: geometryKey(entry.id, element.id), modelId: entry.id, expressID: Number(element.id), build: () => geometryResult(entry.id, element),
})))))

/** The results N and Shift+N step through for a check, in the list's order: keys only, named on demand. */
export function resultOrder(source: ResultSource): ResultRef[] {
  return source === 'ids' ? idsRefs() : geometryOrder([liveGeometrySets()])
}

/** Whether the check has live results to step through. */
export function hasResults(source: ResultSource) {
  return resultOrder(source).length > 0
}

/**
 * Whether a result may be focused (spec 3.8): its check is open and it is
 * among that check's current, live results. A stale or running IDS report
 * has none, nor has a hidden model or a filtered-out issue. Every way to a
 * focus comes through here: a row, ↑ ↓, N, the stepper and the palette.
 */
export function focusable(result: Pick<ElementResult, 'key' | 'source'>) {
  return uiStore.getState().checkRoute === result.source && resultOrder(result.source).some(ref => ref.key === result.key)
}

/**
 * The latest focus request. Every change of focus, whichever way (a request,
 * Esc, Back, leaving the check, a closed model, a new run), moves it on, so
 * a meshless lookup still out for an older focus never reveals.
 */
let focusRequest = 0
useResultStore.subscribe((state, previous) => { if (state.focus?.key !== previous.focus?.key) focusRequest++ })

/**
 * Focuses a result (spec 3.8, 6.7): selects its element and frames it,
 * without opening Properties unless `open`. A step keeps Ghost others: the
 * stepper's toggle holds across results, though a new selection would end it
 * under any lens but Clash. With `open`, Properties shows the result's reason.
 * Refuses, and returns false, unless the result is focusable.
 */
export function focusResult(result: ElementResult, open = false) {
  if (!focusable(result)) return false
  const ghost = viewerStore.getState().ghost
  useResultStore.setState({ focus: result })
  const request = ++focusRequest
  const reveal = () => {
    // A meshless issue reveals once its lookup returns: only if this is still the latest focus
    // request (a later one decides quiet or open), and the result is still live.
    if (request !== focusRequest || !focusable(result)) return
    const viewer = viewerStore.getState()
    const target = { modelId: result.modelId, expressID: result.expressID }
    if (open) viewer.revealIssue(target, result.category)
    else selectQuietly(() => viewer.revealIssue(target, result.category))
    if (ghost && !viewerStore.getState().ghost) viewerStore.getState().setGhost(true)
    if (!open) return
    const { text, tone } = noticeFor(result)
    uiStore.setState({ resultNotice: { ...target, text, tone } })
    openInspector()
  }
  // A meshless issue frames on its anchor, which its identity carries.
  const model = viewerStore.getState().models.find(entry => entry.id === result.modelId)?.model
  if (result.source !== 'geometry' || !model || model.instances.some(item => item.expressID === result.expressID)) reveal()
  else void issueIdentity(model, String(result.expressID))
    .then(identity => rememberIssueAnchors(model, new Map([[identity.id, identity]])), () => undefined)
    .then(reveal)
  return true
}

/** Steps to the next (1) or previous (-1) result of the check, wrapping; with none focused, the first or last. */
export function stepResult(source: ResultSource, delta: 1 | -1) {
  const order = resultOrder(source)
  if (!order.length) return
  const at = order.findIndex(item => item.key === useResultStore.getState().focus?.key)
  focusResult(order[at < 0 ? (delta > 0 ? 0 : order.length - 1) : (at + delta + order.length) % order.length]!.build())
}

export function clearResultFocus() {
  if (useResultStore.getState().focus) useResultStore.setState({ focus: null })
}

/**
 * A focused result as it reads now, for the inspector and the stepper alike
 * (spec 3.5, 3.8). An IDS failure while its report is current and it still
 * fails, with the red bar. Dashed, with no failure claim, while an edit or a
 * run makes the report unknown. Once a current report no longer lists it:
 * "Resolved" only where the report is complete and has the element
 * applicable and passing; otherwise a neutral word, never a pass. A geometry
 * issue is a note, never a failure.
 */
export function noticeFor(result: ElementResult): LiveNotice {
  if (result.source === 'geometry') return { text: result.notice, tone: 'note', short: result.reason }
  const ids = useIdsStore.getState(), report = ids.result?.report
  if (ids.busy || !report) return { text: `Checking "${result.spec}" again…`, tone: 'stale', short: 'checking again' }
  if (ids.stale) return { text: `Stale · edited since revision ${report.stamp.revision}. Re-run IDS to check "${result.spec}" again.`, tone: 'stale', short: 'stale' }
  const now = idsRefs().find(ref => ref.key === result.key)?.build()
  if (now) return { text: now.notice, tone: 'fail', short: now.reason }
  const spec = Number(result.key.split(':')[1])
  const applicable = report.truncated || report.stop ? undefined : ids.result?.applicableBySpec?.[spec]
  if (!applicable) return { text: `Not in this report: "${result.spec}" has no result for this element.`, tone: 'note', short: 'not in this report' }
  if (!applicable.has(result.expressID)) return { text: `No longer applies: "${result.spec}" does not check this element now.`, tone: 'note', short: 'no longer applies' }
  return { text: `Resolved · passes "${result.spec}" now.`, tone: 'note', short: 'resolved' }
}

/** The notice for whatever is focused, a clash or one element: one rule for the inspector and the stepper. */
export function focusNotice(): LiveNotice | undefined {
  const clash = useClashStore.getState()
  if (clash.focus) {
    // The row as it is now, as the stepper reads it: a re-check may have resolved it.
    const notice = uiStore.getState().resultNotice, entry = clash.statuses[clash.testId]?.entries.get(clash.focus.entry.key) ?? clash.focus.entry
    const shown = notice && !(entry.models[0] === notice.modelId && Number(entry.finding.a.express_id) === notice.expressID) ? 'b' : 'a'
    return clashNotice(entry, shown, clash.live)
  }
  const focus = useResultStore.getState().focus
  return focus ? noticeFor(focus) : undefined
}

/**
 * One rule for a focus and its notice, after any change to the reports, the
 * clash run, the edits or the models. A focus goes with its model and its IDS
 * check (closed, failed, cancelled or another file), and stays through a stale
 * report or a re-run. Its label follows edits. The notice, while it shows,
 * follows `focusNotice`.
 */
function follow() {
  const focus = useResultStore.getState().focus
  if (focus) {
    const ids = useIdsStore.getState()
    if (!viewerStore.getState().models.some(entry => entry.id === focus.modelId)
      || (focus.source === 'ids' && (ids.modelId !== focus.modelId || (!ids.result && !ids.busy)))) { clearResultFocus(); return }
    const label = labelOf(focus.modelId, focus.expressID, focus.category)
    if (label !== focus.label) useResultStore.setState({ focus: { ...focus, label } })
  }
  const notice = uiStore.getState().resultNotice, next = notice && focusNotice()
  if (notice && next && (next.text !== notice.text || next.tone !== notice.tone)) uiStore.setState({ resultNotice: { ...notice, text: next.text, tone: next.tone } })
}
useIdsStore.subscribe((ids, previous) => {
  // Another IDS file is another check: its keys name other specifications.
  if (ids.source !== previous.source && previous.source && useResultStore.getState().focus?.source === 'ids') clearResultFocus()
  follow()
})
editStore.subscribe(follow)
useClashStore.subscribe(follow)
viewerStore.subscribe((view, previous) => { if (view.models !== previous.models) follow() })
