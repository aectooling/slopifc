/**
 * M7 C4a: run a v1 Compare for the viewer and shape its rows.
 *
 * Three routes, one report type (`IfcCompareReport`):
 * - two files: `runtime.compare`, a dedicated owner; the workspace is untouched;
 * - a workspace model against a file: `session.compare` on that model's
 *   session, the file streamed into the same owner;
 * - two revisions of one workspace model: `session.compare` with the SDK's
 *   view selectors (`original`, `current`, `saved`, a retained `{ revision }`
 *   or a named `{ point }`).
 * A second, different workspace model is compared through its opened source
 * (`receiptSource`), streamed as a file into the first model's owner.
 *
 * First page: `runComparison` runs the complete comparison, then the caller
 * reads page one. PR B adds `compare({ head: true })`; adopting it is one
 * extra `runComparison(..., { head: true })` before the complete run.
 */
import { ifcClassName } from '@aectooling/slopifc-wasm'
import type { IfcCompareMode, IfcCompareReport, IfcCompareCategory, IfcCompareEndpoint, IfcCompareProductStatus, IfcCompareSection, IfcPointList, IfcViewSelector } from '@aectooling/slopifc-wasm'
import type { LoadedIfc, ViewerInstance, ViewerModel } from '../types'

export type CompareSide =
  | { readonly kind: 'file'; readonly file: File }
  /** `at` is the SDK selector the session resolves when the run starts. */
  | { readonly kind: 'model'; readonly modelId: string; readonly at: IfcViewSelector }

export type CompareLocator = { readonly id: string; readonly type: string; readonly guid: string | null }
export type CompareValue = { readonly kind: string; readonly type: string | null; readonly step: string; readonly value: string | null; readonly length: number; readonly truncated: boolean; readonly unit?: string }
export type CompareProductRow = {
  readonly key: number
  readonly method: string
  readonly status: IfcCompareProductStatus
  readonly from: CompareLocator | null
  readonly to: CompareLocator | null
  readonly categories: readonly string[]
  readonly unresolved?: readonly string[]
  readonly type_changed: boolean
  readonly coverage: string
  readonly entries: number
}
export type CompareEntryRow = {
  readonly index: number
  readonly category: IfcCompareSection
  readonly kind: string
  readonly method: string
  readonly key: string
  readonly from: CompareLocator | null
  readonly to: CompareLocator | null
  readonly attribute?: { readonly index: number; readonly name: string }
  readonly field?: { readonly key: string; readonly kind: string; readonly set: string; readonly source?: { readonly from: string | null; readonly to: string | null } }
  readonly role?: string
  readonly before: CompareValue | null
  readonly after: CompareValue | null
  readonly reason?: string
  readonly detail?: string
  readonly locators?: readonly (CompareLocator & { readonly side: 'from' | 'to'; readonly name?: string })[]
  readonly count?: number
  readonly products: readonly number[]
}
export type CompareSummary = {
  readonly status: 'complete' | 'partial' | 'schema_mismatch'
  readonly mode: IfcCompareMode
  readonly endpoints: { readonly from: { readonly schema: string; readonly name?: string; readonly source_digest?: string; readonly revision?: string }; readonly to: { readonly schema: string; readonly name?: string; readonly source_digest?: string; readonly revision?: string } }
  readonly frame: 'compatible' | 'incompatible'
  readonly units: readonly { readonly unit_type: string; readonly reason: string; readonly from?: string; readonly to?: string }[]
  readonly counts: {
    readonly roots: { readonly from: number; readonly to: number }
    readonly paired: number
    readonly duplicate_groups: number
    readonly invalid: { readonly from: number; readonly to: number }
    readonly unmatched: { readonly from: number; readonly to: number }
    readonly products: Record<IfcCompareProductStatus, number>
    readonly entries: Record<IfcCompareSection, number>
    readonly issues_dropped: number
  }
  readonly coverage: Partial<Record<IfcCompareCategory, { readonly state: string; readonly reason: string | null; readonly unresolved: number }>>
}

export type CompareRunOptions = { readonly mode: IfcCompareMode; readonly provenance: boolean; readonly signal: AbortSignal }
export type CompareRuntime = { compare: (request: import('@aectooling/slopifc-wasm').IfcFileCompareRequest) => Promise<IfcCompareReport> }

/** A stable key for a selector (select values, equality). */
export function selectorKey(at: IfcViewSelector): string {
  if (typeof at === 'string') return at
  return 'point' in at ? `point:${at.point}` : `revision:${at.revision.revision}:${at.revision.storage}`
}

export function selectorLabel(at: IfcViewSelector): string {
  if (at === 'original') return 'As opened'
  if (at === 'current') return 'Now'
  if (at === 'saved') return 'Last save'
  return 'point' in at ? `Kept “${at.point}”` : `Revision ${at.revision.revision}`
}

/**
 * The revisions a workspace model offers: opened file and current edits, then
 * last saved once a save happened and its point is retained, then the named
 * and revision points (`session.getPoints()`).
 */
export function pointChoices(list: IfcPointList | undefined): IfcViewSelector[] {
  const choices: IfcViewSelector[] = ['original', 'current']
  for (const point of list?.points ?? []) {
    if (point.kind === 'saved' && point.retained && point.saveGeneration > 0n) choices.push('saved')
    if (point.kind === 'named') choices.push({ point: point.name })
    if (point.kind === 'revision') choices.push({ revision: point.stamp })
  }
  return choices
}

/** Readable endpoint name for the Before and After pickers. */
export function sideName(side: CompareSide, models: readonly ViewerModel[]): string {
  if (side.kind === 'file') return side.file.name
  const model = models.find(entry => entry.id === side.modelId)?.model
  return `${model?.name ?? 'Closed model'} · ${selectorLabel(side.at)}`
}

/** Why a pair cannot run, or undefined. */
export function sidesProblem(from: CompareSide | undefined, to: CompareSide | undefined, models: readonly ViewerModel[]): string | undefined {
  if (!from || !to) return 'Choose a Before and an After.'
  for (const side of [from, to]) if (side.kind === 'model' && !models.some(entry => entry.id === side.modelId)) return 'A chosen workspace model is no longer open.'
  if (from.kind === 'model' && to.kind === 'model') {
    if (from.modelId === to.modelId && selectorKey(from.at) === selectorKey(to.at)) return 'Before and After are the same revision.'
    if (from.modelId !== to.modelId) {
      const second = models.find(entry => entry.id === to.modelId)!.model
      if (to.at !== 'original') return 'A second workspace model compares as its opened file. Choose As opened for it.'
      if (!second.receiptSource) return `${second.name} has no opened file to compare (it was created in this tab).`
    }
  }
  return undefined
}

function endpoint(side: CompareSide, owner: string | undefined, models: readonly ViewerModel[]): IfcCompareEndpoint {
  if (side.kind === 'file') return { file: side.file, name: side.file.name }
  if (side.modelId === owner) return side.at
  const model = models.find(entry => entry.id === side.modelId)!.model
  return { file: model.receiptSource!, name: model.name }
}

/** The workspace model whose owner runs the comparison, if any: From when it is a model, else To. */
export function ownerOf(from: CompareSide, to: CompareSide): string | undefined {
  return from.kind === 'model' ? from.modelId : to.kind === 'model' ? to.modelId : undefined
}

/** Run one complete comparison and return its report (the caller releases it). */
export async function runComparison(from: CompareSide, to: CompareSide, models: readonly ViewerModel[], runtime: () => Promise<CompareRuntime>, options: CompareRunOptions): Promise<IfcCompareReport> {
  const categories: IfcCompareCategory[] | undefined = options.provenance && options.mode === 'semantic' ? ['attributes', 'relationships', 'properties', 'representation', 'placement', 'provenance'] : undefined
  const common = { mode: options.mode, signal: options.signal, ...(categories ? { categories } : {}) }
  const owner = ownerOf(from, to)
  if (owner === undefined) {
    const files = [from, to] as { kind: 'file'; file: File }[]
    return (await runtime()).compare({ ...common, from: { file: files[0]!.file, name: files[0]!.file.name }, to: { file: files[1]!.file, name: files[1]!.file.name } })
  }
  const session = models.find(entry => entry.id === owner)!.model.session
  return session.compare({ ...common, from: endpoint(from, owner, models), to: endpoint(to, owner, models) })
}

export function parseSummary(report: IfcCompareReport): CompareSummary {
  return report.summary as unknown as CompareSummary
}

// ---------------------------------------------------------------------------
// Rows

export const STATUS_LABELS: Record<IfcCompareProductStatus, string> = { added: 'Added', removed: 'Removed', changed: 'Changed', unresolved: 'Unresolved' }
export const SECTION_LABELS: Record<IfcCompareSection, string> = { entity: 'Entities', relationship: 'Relationships', property: 'Properties', representation: 'Representation', placement: 'Placement', provenance: 'Provenance', unresolved: 'Unresolved' }

export function className(type: string | undefined): string {
  return type ? ifcClassName(type) : 'Record'
}

export function kindLabel(kind: string): string {
  const text = kind.replaceAll('_', ' ')
  return text.charAt(0).toUpperCase() + text.slice(1)
}

/** The field an entry changes: attribute, property/quantity key or role. */
export function fieldLabel(entry: CompareEntryRow): string {
  if (entry.field) return entry.field.key
  if (entry.attribute) return entry.attribute.name
  if (entry.role) return entry.role
  return kindLabel(entry.kind)
}

/**
 * One pass over STEP tokens. Quoted strings and references stay verbatim; a
 * real becomes its shortest round-trip form (`4.` → 4, `1.E-05` → 0.00001,
 * every significant digit kept); `.T.`/`.F.`/`.U.` become true/false/unknown
 * and other enumerations lose their dots. Anything else is left as written.
 */
const STEP_TOKEN = /'(?:[^']|'')*'|#\d+|-?\d+\.\d*(?:E[+-]?\d+)?|\.[A-Z_][A-Z0-9_]*\./gi
const LOGICALS: Record<string, string> = { '.T.': 'true', '.F.': 'false', '.U.': 'unknown' }

export function formatStep(step: string): string {
  if (step === '$') return '(unset)'
  if (step === '*') return '(derived)'
  return step.replace(STEP_TOKEN, token => {
    if (token.startsWith("'") || token.startsWith('#')) return token
    if (token.startsWith('.')) return LOGICALS[token.toUpperCase()] ?? token.slice(1, -1)
    const number = Number(token.replace(/\.(?=E|$)/i, ''))
    return Number.isFinite(number) ? String(number) : token
  })
}

/**
 * Readable value, from the report's decoded value whenever it has one. Decoded
 * text (a string, a quoted typed payload or its preview) is shown verbatim;
 * an enumeration loses its dots (logicals read true/false/unknown); a number
 * is formatted. Only without a decoded value (lists, references) is the STEP
 * text formatted by token.
 */
export function valueText(value: CompareValue | null): string {
  if (!value) return '—'
  const decoded = value.value
  if (decoded === null) return formatStep(value.step)
  if (decoded === '') return '(empty)'
  if (value.kind === 'string' || value.step.includes("'")) return decoded
  if (value.step.includes(`.${decoded}.`)) return LOGICALS[`.${decoded.toUpperCase()}.`] ?? decoded
  // Only a value that is wholly a number is reformatted; any other text is shown as decoded.
  return NUMBER.test(decoded) ? formatStep(decoded) : decoded
}

const NUMBER = /^[-+]?(?:\d+\.?\d*|\.\d+)(?:E[-+]?\d+)?$/i

/** `LENGTHUNIT` → length unit. */
export function unitText(unit: string | undefined): string | undefined {
  return unit?.replace(/UNIT$/i, '').toLowerCase().replaceAll('_', ' ').concat(' unit')
}

/** Inherited/direct provenance of a property field on one side. */
export function fieldSource(entry: CompareEntryRow, side: 'from' | 'to'): string | undefined {
  return entry.field?.source?.[side] ?? undefined
}

/** Side-local identity: `#id`, with the GlobalId when the row carries one. */
export function locatorText(locator: CompareLocator | null): string {
  return locator ? `#${locator.id}` : '—'
}

// ---------------------------------------------------------------------------
// Live-scene targets

type ModelIndex = { byGuid: Map<string, number>; names: Map<number, string> }
const indexes = new WeakMap<LoadedIfc, ModelIndex>()
const meshSets = new WeakMap<readonly ViewerInstance[], Set<number>>()

/** Products with a mesh now. A geometry refresh replaces `model.instances`, so this follows it. */
export function meshIDs(model: LoadedIfc): ReadonlySet<number> {
  let ids = meshSets.get(model.instances)
  if (!ids) meshSets.set(model.instances, ids = new Set(model.instances.map(item => item.expressID)))
  return ids
}

/** GlobalId and Name lookups over the model's revision-zero metadata, built once. */
export function modelIndex(model: LoadedIfc): ModelIndex {
  let index = indexes.get(model)
  if (index) return index
  index = { byGuid: new Map(), names: new Map() }
  const table = model.snapshot.metadata
  const guids = table?.column('GlobalId'), names = table?.column('Name')
  if (table) for (let row = 0; row < table.count; row++) {
    const id = Number(table.expressIDs[row])
    const guid = guids?.kind === 'utf8' ? guids.get(row) : undefined
    const name = names?.kind === 'utf8' ? names.get(row) : undefined
    if (guid) index.byGuid.set(guid, id)
    if (name) index.names.set(id, name)
  }
  indexes.set(model, index)
  return index
}

const liveGuidMaps = new WeakMap<ReadonlyMap<number, Readonly<Record<string, string>>>, Map<string, number>>()

/** GlobalIds of products created or edited in this session. A refresh replaces `liveIdentity`, so this follows it. */
function liveGuids(model: LoadedIfc): ReadonlyMap<string, number> {
  const live = model.liveIdentity
  if (!live) return new Map()
  let byGuid = liveGuidMaps.get(live)
  if (!byGuid) {
    byGuid = new Map()
    for (const [id, identity] of live) if (identity.GlobalId) byGuid.set(identity.GlobalId, id)
    liveGuidMaps.set(live, byGuid)
  }
  return byGuid
}

export type SceneTarget = { readonly modelId: string; readonly expressID: number; readonly inScene: boolean }

/**
 * Where a product shows in the live scene. A side that is a workspace model
 * maps by its side-local ID; a file side maps by GlobalId onto an open
 * workspace model that has it, one drawing it first. Added and changed products show in After, removed in
 * Before (viewer.md, Compare UX); a missing side falls back to the other.
 */
export function sceneTarget(row: Pick<CompareProductRow, 'status' | 'from' | 'to'>, from: CompareSide, to: CompareSide, models: readonly ViewerModel[]): SceneTarget | undefined {
  const order: ('from' | 'to')[] = row.status === 'removed' ? ['from', 'to'] : ['to', 'from']
  for (const which of order) {
    const locator = row[which], side = which === 'from' ? from : to
    if (!locator) continue
    // A second workspace model compares as its opened source, which keeps its Express IDs.
    if (side.kind === 'model') {
      const entry = models.find(model => model.id === side.modelId)
      if (!entry) continue
      const expressID = Number(locator.id)
      return { modelId: entry.id, expressID, inScene: meshIDs(entry.model).has(expressID) }
    }
    if (!locator.guid) continue
    // Several open copies can share a GlobalId: prefer one that draws the product.
    let found: SceneTarget | undefined
    for (const entry of models) {
      const expressID = liveGuids(entry.model).get(locator.guid) ?? modelIndex(entry.model).byGuid.get(locator.guid)
      if (expressID === undefined) continue
      const target = { modelId: entry.id, expressID, inScene: meshIDs(entry.model).has(expressID) }
      if (target.inScene) return target
      found ??= target
    }
    if (found) return found
  }
  return undefined
}

export function productName(target: SceneTarget | undefined, models: readonly ViewerModel[]): string | undefined {
  if (!target) return undefined
  const model = models.find(entry => entry.id === target.modelId)?.model
  if (!model) return undefined
  return model.liveIdentity?.get(target.expressID)?.Name ?? modelIndex(model).names.get(target.expressID)
}

// ---------------------------------------------------------------------------
/** Outlined products drawn at most, across every model; the fill still tones the rest. */
export const COMPARE_EDGE_CAP = 2_000

/** Allocate changed-product outlines in report order across the whole workspace. */
export function outlineBudget(highlight: ReadonlyMap<string, ReadonlyMap<number, IfcCompareProductStatus>>, cap = COMPARE_EDGE_CAP): Map<string, Set<number>> {
  const outlined = new Map<string, Set<number>>()
  let left = cap
  for (const [modelId, statuses] of highlight) {
    const ids = new Set<number>()
    for (const expressID of statuses.keys()) {
      if (left === 0) break
      ids.add(expressID)
      left--
    }
    if (ids.size) outlined.set(modelId, ids)
  }
  return outlined
}

// ---------------------------------------------------------------------------
// Export

/** Lossless JSON Lines: the full summary (stamps, coverage) then every product and entry page. */
export async function exportLines(report: IfcCompareReport, signal?: AbortSignal): Promise<string[]> {
  const lines = [report.summaryJson]
  for (const kind of ['products', 'entries'] as const) {
    for await (const page of report.pages(kind, { rows: 500, ...(signal ? { signal } : {}) })) lines.push(page.json)
  }
  return lines
}
