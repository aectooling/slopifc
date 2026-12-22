import { sceneTheme as theme } from './scene-theme'
import { engineeringToViewer, type IfcClashElement, type IfcClashFinding, type IfcClashModel, type IfcClashOptions, type IfcClashReportSummaryAndRows, type IfcClashSetEntry } from '@aectooling/slopifc-wasm'
import { Box3, Vector3 } from 'three'
import type { ViewerInstance, ViewerModel, ViewerWorldOffset } from '../types'
import { editStore } from '../stores/edit-store'
import { cropBoundsFromBox } from './viewer-spatial'
import type { ClashWorkerRequest, ClashWorkerResult } from './clash.worker'

export const CLASH_COLORS = [theme.fail, theme.failTint] as const
export type ClashGroup = 'all' | 'storey' | 'discipline' | 'class' | 'element'

/** A group-by label only; sets are chosen with class, storey and selection filters. */
export function discipline(ifcClass: string) {
  if (/^IFC(PIPE|DUCT|FLOW|CABLE|PUMP|VALVE|AIR|DISTRIBUTION)/i.test(ifcClass)) return 'MEP'
  if (/^IFC(BEAM|COLUMN|SLAB|FOOTING|PILE|MEMBER|PLATE)/i.test(ifcClass)) return 'STR'
  return ifcClass ? 'ARC' : 'GEN'
}

export type ClashFilter =
  | { by: 'class'; names: string[] } // exact IFC class, OR within
  | { by: 'storey'; ids: number[] } // storey express ids
  | { by: 'selection'; ids: number[] } // express ids captured when added
/** A workspace model plus filters, which AND together. */
export interface ClashSetSpec { model: string; filters: ClashFilter[] }
export interface ClashTest {
  id: string
  name: string
  a: ClashSetSpec
  b: ClashSetSpec | { model: 'others'; filters: ClashFilter[] }
  mode: NonNullable<IfcClashOptions['mode']>
  toleranceMm: string
  clearanceMm: string
  exclusionFlags: number
  quickCheck: boolean
}

let testCount = 0
export function defaultClashTest(models: ViewerModel[], activeId: string | null): ClashTest {
  const model = activeId ?? models[0]?.id ?? ''
  testCount++
  return { id: 'clash-test-' + testCount, name: 'Test ' + testCount, a: { model, filters: [] },
    b: { model: models.length > 1 ? 'others' : model, filters: [] },
    mode: 'both', toleranceMm: '1', clearanceMm: '25', exclusionFlags: 0x17, quickCheck: true }
}

export function clashOptions(test: Pick<ClashTest, 'mode' | 'toleranceMm' | 'clearanceMm' | 'exclusionFlags'>): IfcClashOptions {
  const hardToleranceM = Number(test.toleranceMm) / 1000
  const clearanceM = test.mode === 'hard' ? 0 : Number(test.clearanceMm) / 1000
  if (!test.toleranceMm.trim() || !Number.isFinite(hardToleranceM) || hardToleranceM < 0) throw new Error('Enter a non-negative hard tolerance.')
  if (test.mode !== 'hard' && (!Number.isFinite(clearanceM) || clearanceM <= 0)) throw new Error('Enter a positive clearance.')
  return { mode: test.mode, hardToleranceM, clearanceM, exclusionFlags: test.exclusionFlags }
}

/** One model's set entry: the whole model without filters, otherwise the products that pass every filter. */
export function compile(spec: { filters: readonly ClashFilter[] }, entry: Pick<ViewerModel, 'model'>, modelId = 0): IfcClashSetEntry {
  if (!spec.filters.length) return { modelId }
  const tests = spec.filters.map(filter => {
    const allowed = new Set<unknown>(filter.by === 'class' ? filter.names : filter.ids)
    const field: keyof ViewerInstance = filter.by === 'class' ? 'category' : filter.by === 'storey' ? 'levelExpressID' : 'expressID'
    return (item: ViewerInstance) => allowed.has(item[field])
  })
  const ids = new Set<number>()
  for (const item of entry.model.instances) if (tests.every(test => test(item))) ids.add(item.expressID)
  // A plain array keeps express ids above 2^32 exact.
  return { modelId, expressIDs: [...ids] }
}

/** The quick check's limits; a refusal or a partial result skips the check. */
export const QUICK_CHECK_LIMITS = { workBudget: 10_000_000, maxFindings: 100, memoryLimitBytes: 64 * 1024 * 1024, strictComplete: false }

/**
 * Sets for a scoped re-check of the changed products C in a same-model test, with T = A∪B:
 * A is C∩T, and B adds the elements of T whose bounds lie within clearance + 0.5 m of a
 * changed element, so every tested pair touches C. Undefined when C∩T is empty.
 */
export function quickCheckSets(test: ClashTest, entry: Pick<ViewerModel, 'model'>, changed: ReadonlySet<number>) {
  const ids = (spec: { filters: readonly ClashFilter[] }) => {
    const { expressIDs } = compile(spec, entry)
    return expressIDs && new Set(Array.from(expressIDs, Number))
  }
  const a = ids(test.a), b = ids(test.b)
  const inT = (id: number) => !a || !b || a.has(id) || b.has(id)
  const scope = [...changed].filter(inT)
  if (!scope.length) return undefined
  const m = (test.mode === 'hard' ? 0 : Number(test.clearanceMm) / 1000) + 0.5
  const boxes = entry.model.instances.filter(item => changed.has(item.expressID))
  const near = new Set(scope)
  for (const item of entry.model.instances) {
    if (near.has(item.expressID) || !inT(item.expressID)) continue
    if (boxes.some(box => item.minX <= box.maxX + m && item.maxX >= box.minX - m && item.minZ <= box.maxZ + m && item.maxZ >= box.minZ - m
      && item.minElevation <= box.maxElevation + m && item.maxElevation >= box.minElevation - m)) near.add(item.expressID)
  }
  return { setA: [{ expressIDs: scope }], setB: [{ expressIDs: [...near] }] }
}

function members(set: readonly IfcClashSetEntry[]) {
  const byModel = new Map<number, Set<number> | null>()
  for (const { modelId = 0, expressIDs } of set) {
    const ids = byModel.get(modelId)
    if (ids === null) continue
    byModel.set(modelId, expressIDs ? new Set([...(ids ?? []), ...Array.from(expressIDs, Number)]) : null)
  }
  return (e: IfcClashElement) => {
    const ids = byModel.get(e.model_id)
    return ids === null || !!ids?.has(Number(e.express_id))
  }
}

/**
 * The test's own A/B membership. `orient` returns the row with its Set A end
 * first, keeping canonical order when both orientations fit, or undefined when
 * the test does not pair the row's ends.
 */
export function clashSides(setA: readonly IfcClashSetEntry[], setB: readonly IfcClashSetEntry[]) {
  const inA = members(setA), inB = members(setB)
  return {
    orient(row: IfcClashFinding): IfcClashFinding | undefined {
      if (inA(row.a) && inB(row.b)) return row
      if (inA(row.b) && inB(row.a)) return { ...row, a: row.b, b: row.a, witness_a: row.witness_b, witness_b: row.witness_a }
    },
  }
}

export type ClashStatus = 'new' | 'active' | 'resolved'
export const STATUS_LABEL: Record<ClashStatus, string> = { new: 'New', active: 'Active', resolved: 'Resolved' }
export const markerLabel = (marker: number) => String(marker).padStart(2, '0')
/** One element pair and clash kind within a test, oriented with the workspace model of each end. */
export interface ClashEntry {
  key: string
  status: ClashStatus
  finding: IfcClashFinding
  models: readonly [string, string]
  marker: number
}
export interface ClashStatuses { entries: ReadonlyMap<string, ClashEntry>; next: number }
export const NO_STATUSES: ClashStatuses = { entries: new Map(), next: 1 }
/** `changed` (PR 4) is the set C of products each scoped run checked, by workspace model. */
export type ClashRun = { kind: 'full' } | { kind: 'partial' } | { kind: 'scoped'; changed: ReadonlyMap<string, ReadonlySet<number>> }

/** Applies one run's findings. A budget refusal has no findings and counts as partial. */
export function reduceStatuses(previous: ClashStatuses, found: readonly Pick<ClashEntry, 'finding' | 'models'>[], run: ClashRun): ClashStatuses {
  const entries = new Map(previous.entries), seen = new Set<string>()
  let next = previous.next
  for (const { finding, models } of found) {
    // The interchange UUID sorts the GUIDs, so A#1/B#2 and A#2/B#1 can
    // share it. Canonicalize whole endpoints, keeping large IDs exact.
    const a = [models[0], String(finding.a.express_id)] as const
    const b = [models[1], String(finding.b.express_id)] as const
    const swap = a[0] > b[0] || (a[0] === b[0] && a[1] > b[1])
    const key = JSON.stringify(swap ? [finding.kind, b, a] : [finding.kind, a, b])
    if (seen.has(key)) continue
    seen.add(key)
    const old = entries.get(key)
    const status = !old || old.status === 'resolved' ? 'new' : run.kind === 'full' ? 'active' : old.status
    entries.set(key, { key, status, finding, models, marker: old?.marker ?? next++ })
  }
  if (run.kind !== 'partial') for (const [key, old] of entries) {
    if (seen.has(key) || old.status === 'resolved') continue
    if (run.kind === 'scoped' && ![old.finding.a, old.finding.b].some((e, i) => run.changed.get(old.models[i])?.has(Number(e.express_id)))) continue
    entries.set(key, { ...old, status: 'resolved' })
  }
  return { entries, next }
}

/** Export JSON: the open rows with marker and status, under a summary counted from them. */
export function clashJson(summary: IfcClashReportSummaryAndRows['summary'], entries: readonly ClashEntry[]) {
  const rows = entries.filter(entry => entry.status !== 'resolved').map(({ marker, status, finding }) => ({ marker, status, ...finding }))
  const count = (kind: IfcClashFinding['kind']) => rows.filter(row => row.kind === kind).length
  return { summary: { version: summary.version, partial: summary.partial, hard: count('hard'), clearance: count('clearance') }, rows }
}

export function federatedModel(entry: ViewerModel, modelId: number, digest: string) {
  const { id, model } = entry
  const renderData = model.sceneRenderData ?? model.snapshot.renderData
  const staleScene = Boolean(editStore.getState().documents[id]?.geometryStale)
    || (model.sceneStatus != null && model.sceneStatus.kind !== 'current')
  if (!renderData || staleScene) {
    throw new Error('Refresh the 3D scene for ' + model.name + ' before running a federated check.')
  }
  if ((renderData.instances?.count ?? 0) > 0 && ((renderData.vertexChunks?.length ?? 0) === 0 || (renderData.indexChunks?.length ?? 0) === 0)) {
    throw new Error('Federated clash checks are unavailable for large streamed model ' + model.name + '.')
  }
  const table = model.snapshot.metadata
  const guids = table?.column('GlobalId'), names = table?.column('Name')
  const rows = new Map<number, number>()
  table?.expressIDs.forEach((expressId, row) => rows.set(Number(expressId), row))
  const levels = new Map(model.levels.map(level => [level.expressID, level]))
  const byLevel = new Map<number, number | null>()
  for (const item of model.instances) byLevel.set(item.expressID, item.levelExpressID)
  const guidAt = (expressId: number) => model.liveIdentity?.get(expressId)?.GlobalId ?? (guids?.kind === 'utf8' && rows.has(expressId) ? guids.get(rows.get(expressId)!) : undefined)
  const metadata: IfcClashModel['metadata'] = Array.from(renderData.entities.expressIDs, (value, index) => {
    const expressId = Number(value), row = rows.get(expressId), levelId = byLevel.get(expressId)
    const level = levelId == null ? undefined : levels.get(levelId)
    const typeId = renderData.entities.typeIDs[index]
    const ifcClass = model.liveStructure?.typeNames.get(typeId) ?? model.snapshot.typeNames.get(typeId) ?? ''
    const elevation = level?.elevation == null ? null : level.elevation - (model.workspaceOffset?.[1] ?? 0)
    return { guid: guidAt(expressId), ifc_class: ifcClass,
      name: model.liveIdentity?.get(expressId)?.Name ?? (names?.kind === 'utf8' && row !== undefined ? names.get(row) : undefined),
      storey: level?.name, storey_guid: level && guidAt(level.expressID),
      elevation_m: elevation != null && Number.isFinite(elevation) ? elevation : null }
  })
  // The material name accessor cannot cross a worker boundary. Keep the viewer's buffers attached.
  const { count, rgba, nameData, nameOffsets } = renderData.materials
  return { modelId, digest, metadata,
    renderData: { ...renderData, materials: { count, rgba, nameData, nameOffsets } } }
}

function runWorker(request: ClashWorkerRequest, signal: AbortSignal): Promise<IfcClashReportSummaryAndRows> {
  signal.throwIfAborted()
  return new Promise((resolve, reject) => {
    const worker = new Worker(new URL('./clash.worker.ts', import.meta.url), { type: 'module' })
    const release = () => { signal.removeEventListener('abort', abort); worker.terminate() }
    const abort = () => { release(); reject(signal.reason) }
    signal.addEventListener('abort', abort, { once: true })
    worker.onmessage = ({ data }: MessageEvent<ClashWorkerResult>) => {
      release()
      if ('error' in data) reject(new Error(data.error))
      else resolve(data.report)
    }
    worker.onerror = event => { release(); reject(new Error(event.message || 'Clash worker failed.')) }
    worker.onmessageerror = () => { release(); reject(new Error('Clash worker returned an unreadable message.')) }
    try { worker.postMessage(request) } catch (error) { release(); reject(error) }
  })
}

/** Same model: the session path, with relationship exclusions. Disjoint models: the worker path. */
export async function detectWorkspaceClashes(models: ViewerModel[], test: ClashTest, signal: AbortSignal) {
  const options = clashOptions(test)
  const first = models.find(entry => entry.id === test.a.model)
  if (!first) throw new Error('Choose a loaded model for Set A.')
  if (test.b.model === test.a.model) {
    const setA = [compile(test.a, first)], setB = [compile(test.b, first)]
    const report = await first.model.session.detectClashes({ ...options, setA, setB, signal })
    return { report, modelIds: [first.id], sides: clashSides(setA, setB) }
  }
  const rest = models.filter(entry => entry !== first && (test.b.model === 'others' || entry.id === test.b.model))
  if (!rest.length) throw new Error('Choose a different loaded model for Set B.')
  const inputs = [first, ...rest]
  const descriptors = await Promise.all(inputs.map(async (entry, index) => {
    const digest = await entry.model.session.getSourceDigest()
    signal.throwIfAborted()
    return federatedModel(entry, index, digest)
  }))
  const wasmUrl = new URL(import.meta.env.BASE_URL + 'slopifc.wasm', window.location.href).href
  const setA = [compile(test.a, first, 0)]
  const setB = rest.map((entry, index) => compile(test.b, entry, index + 1))
  const report = await runWorker({ models: descriptors, options: { ...options, setA, setB }, wasmUrl }, signal)
  return { report, modelIds: inputs.map(entry => entry.id), sides: clashSides(setA, setB) }
}

export function elementLabel(element: IfcClashElement) {
  return (element.name || element.ifc_class || 'Element') + ' #' + element.express_id
}

export function groupRows(entries: readonly ClashEntry[], group: ClashGroup, kind: string, modelLabel: (id: string) => string = id => id) {
  const groups = new Map<string, ClashEntry[]>()
  for (const entry of entries) {
    const row = entry.finding
    if (kind !== 'all' && kind !== row.kind) continue
    const pair = [row.a, row.b]
    let keys: string[]
    switch (group) {
      case 'storey': keys = pair.map(e => e.storey || 'Unassigned storey'); break
      case 'discipline': keys = [pair.map(e => discipline(e.ifc_class)).sort().join(' × ')]; break
      case 'class': keys = [pair.map(e => e.ifc_class || 'Unknown class').sort().join(' × ')]; break
      case 'element': keys = pair.map((e, i) => elementLabel(e) + ' · ' + modelLabel(entry.models[i])); break
      default: keys = ['All clashes']
    }
    for (const key of new Set(keys)) {
      const bucket = groups.get(key)
      if (bucket) bucket.push(entry)
      else groups.set(key, [entry])
    }
  }
  return groups
}

export function clashParticipants(entries: Iterable<ClashEntry>) {
  const result = new Map<string, Set<number>>()
  for (const { finding, models } of entries) {
    for (const [side, element] of [finding.a, finding.b].entries()) {
      const id = Number(element.express_id)
      if (!Number.isSafeInteger(id)) continue
      const ids = result.get(models[side]) ?? new Set<number>()
      ids.add(id)
      result.set(models[side], ids)
    }
  }
  return result
}

export function clashPoint(point: IfcClashFinding['contact_point'], offset: ViewerWorldOffset) {
  return new Vector3(...engineeringToViewer(point, offset))
}

export function clashFocus(entry: ClashEntry, offset: ViewerWorldOffset) {
  const row = entry.finding
  const point = (p: typeof row.contact_point) => clashPoint(p, offset)
  const box = new Box3().setFromPoints(row.clash_aabb.map(point))
  const colors = new Map<string, Map<number, string>>()
  for (const [side, element] of [row.a, row.b].entries()) {
    const modelId = entry.models[side]
    const id = Number(element.express_id)
    if (!modelId || !Number.isSafeInteger(id)) throw new Error('This product cannot be located in the workspace.')
    const map = colors.get(modelId) ?? new Map<number, string>()
    map.set(id, CLASH_COLORS[side])
    colors.set(modelId, map)
  }
  // At least 4 m around the contact, so the corner, both elements and some floor read.
  const frame = box.clone().expandByScalar(Math.max(2, box.getSize(new Vector3()).length() * 0.75))
  return { entry, box, frame, crop: cropBoundsFromBox(frame), colors, witness: row.kind === 'clearance' ? [point(row.witness_a), point(row.witness_b)] : undefined }
}

/**
 * One topic GUID per status key, whatever else is exported. The test's first key
 * for a clash_id (lowest marker) keeps clash_id; a repeat across models sharing
 * GUIDs gets a name-based UUID of its full key.
 */
async function topicGuid(entry: ClashEntry, all: readonly ClashEntry[]) {
  if (!all.some(other => other.finding.clash_id === entry.finding.clash_id && other.marker < entry.marker)) return entry.finding.clash_id
  const hash = new Uint8Array(await crypto.subtle.digest('SHA-1', new TextEncoder().encode('slopifc-clash-topic:' + entry.key)))
  hash[6] = (hash[6] & 0x0f) | 0x50
  hash[8] = (hash[8] & 0x3f) | 0x80
  const hex = Array.from(hash.subarray(0, 16), byte => byte.toString(16).padStart(2, '0')).join('')
  return [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20), hex.slice(20)].join('-')
}

/** New and Active export as Open, Resolved as Closed; labels carry the exact status and Index the marker. */
export async function clashArchive(summary: IfcClashReportSummaryAndRows['summary'], entries: readonly ClashEntry[], isolated: boolean, all: readonly ClashEntry[] = entries) {
  const { exportClashesToBcf } = await import('@aectooling/slopifc-wasm/bcf')
  // The exporter takes clash_id as the topic GUID and passes each row object back to `topic`.
  const byRow = new Map(await Promise.all(entries.map(async entry => [{ ...entry.finding, clash_id: await topicGuid(entry, all) }, entry] as const)))
  return exportClashesToBcf({ summary, rows: [...byRow.keys()] }, {
    projectName: 'IFC clash review', isolateInViewpoint: isolated, compression: 'store',
    topic: row => {
      const entry = byRow.get(row)!
      return { topicStatus: entry.status === 'resolved' ? 'Closed' : 'Open', labels: [STATUS_LABEL[entry.status]], index: entry.marker }
    },
  })
}
