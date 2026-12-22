import { sceneTheme as theme } from './scene-theme'
import { Box3, Matrix4, Vector3 } from 'three'
import { instanceIsVisible, type ViewportInstanceVisibility } from './instance-visibility'
import type { LoadedIfc, ViewerInstance } from '../types'
import { rootTransformFromRenderData } from './batched-mesh-groups'
import { issuesByElement, type GeometryIssue, type IssueOrigin } from './geometry-guidance'

// Urgency runs from ink to the quietest neutral.
export const ORIGIN_COLORS: Record<IssueOrigin, string> = {
  model: theme.ink,
  unknown: theme.midGrey,
  engine: theme.geometryIssues.engine,
  tolerance: theme.geometryIssues.tolerance,
}
export const ORIGIN_LABELS: Record<IssueOrigin, string> = { model: 'Your model', unknown: 'Unclear', engine: 'Viewer limitation', tolerance: 'Clean-up' }
export const ISSUE_CONTEXT = theme.geometryIssues.context

/**
 * The Geometry lens's fills. Recomputed only on issue changes, never in the render loop.
 * Failures (issues in the model) stay as grey as their context, in the quiet style
 * (spec 5.1): their outline carries the colour (`issueFailures`). The rest take the ramp.
 */
export function issueAppearance(model: LoadedIfc | null): Map<number, string> {
  const colors = new Map<number, string>(model?.instances.map(item => [item.expressID, ISSUE_CONTEXT] as const))
  for (const [id, issues] of issuesByElement(model?.coverage?.issues ?? [])) {
    const origin = elementOrigin(issues)
    colors.set(Number(id), origin === 'model' ? theme.context : ORIGIN_COLORS[origin])
  }
  return colors
}

const failureCache = new WeakMap<object, ReadonlySet<number>>()
/** Elements whose issues are in the model: the Geometry lens outlines them in fail red. */
export function issueFailures(model: LoadedIfc | null): ReadonlySet<number> {
  const coverage = model?.coverage
  if (!coverage) return new Set()
  let failures = failureCache.get(coverage)
  if (!failures) {
    failures = new Set([...issuesByElement(coverage.issues)].flatMap(([id, issues]) => elementOrigin(issues) === 'model' ? [Number(id)] : []))
    failureCache.set(coverage, failures)
  }
  return failures
}
export type IssueElement = { id: string; issues: GeometryIssue[]; origin: IssueOrigin; type: string; storey: string; class: string; hasMesh?: boolean }
export type IssueIdentity = { id: string; globalId: string; tag: string; class: string; name: string; type: string; storey: string; anchor?: readonly [number, number, number]; anchorNote?: string }
export type IssueGrouping = 'type' | 'storey' | 'class'
export type IssueGroup = { key: string; label: string; elements: IssueElement[] }

export function elementOrigin(issues: readonly GeometryIssue[]): IssueOrigin {
  return (['model', 'unknown', 'engine', 'tolerance'] as const).find(origin => issues.some(issue => issue.origin === origin)) ?? 'unknown'
}

/** Only called when the notice opens. Reuses already-owned structural data. */
export function issueElements(model: LoadedIfc, records: readonly GeometryIssue[] = model.coverage?.issues ?? []): IssueElement[] {
  if (records.length === 0) return []
  const structure = new Map(model.snapshot?.productStructure?.map(row => [String(row.expressID), row]))
  const resolved = identityStructure(model)
  return [...issuesByElement(records)].map(([id, issues]) => {
    const row = structure.get(id)
    return { id, issues, hasMesh: hasIssueMesh(model, Number(id)), origin: elementOrigin(issues), type: row?.typeName ?? '', storey: resolved.levels.get(issueLevel(model, Number(id)) ?? -1) ?? 'Unassigned storey', class: resolved.classes.get(Number(id)) ?? 'IFC element' }
  })
}

/** Group each supplied element once; origin sections may share an element. */
export function groupIssues(elements: readonly IssueElement[], grouping: IssueGrouping): IssueGroup[] {
  const groups = new Map<string, IssueGroup>()
  for (const element of elements) {
    const source = element.issues.find(issue => issue.source_id !== '0')?.source_id
    const label = grouping === 'storey' ? element.storey : grouping === 'class' ? element.class
      : element.type || (source ? `Shared geometry #${source}` : 'Unassigned type')
    const key = `${grouping}:${label}`
    const group = groups.get(key)
    if (group) group.elements.push(element)
    else groups.set(key, { key, label, elements: [element] })
  }
  return [...groups.values()].sort((a, b) => b.elements.length - a.elements.length || a.label.localeCompare(b.label))
}

const identityCaches = new WeakMap<LoadedIfc, Map<string, Promise<IssueIdentity>>>()
const meshIds = new WeakMap<LoadedIfc, ReadonlySet<number>>()
const identityQueues = new WeakMap<LoadedIfc, { active: number; waiting: (() => void)[] }>()
const structuralCaches = new WeakMap<LoadedIfc, { types: Map<number, string>; assignedLevels: Map<number, number | null>; inferredLevels: Map<number, number | null>; levels: Map<number, string>; classes: Map<number, string>; metadataRows: Map<number, number> }>()
export function clearIssueIdentityCache(model: LoadedIfc) {
  identityCaches.delete(model)
  structuralCaches.delete(model)
  meshIds.delete(model)
}
function identityStructure(model: LoadedIfc) {
  let cached = structuralCaches.get(model)
  if (!cached) {
    const productStructure = model.liveStructure?.productStructure ?? model.snapshot?.productStructure
    cached = {
      types: new Map(productStructure?.map(row => [row.expressID, row.typeName ?? ''])),
      assignedLevels: new Map(productStructure?.map(row => [row.expressID, row.levelExpressID])),
      inferredLevels: new Map(model.instances?.map(row => [row.expressID, row.levelExpressID])),
      levels: new Map(model.levels.map(row => [row.expressID, row.name])),
      classes: new Map(model.instances?.map(row => [row.expressID, row.category])),
      metadataRows: new Map(),
    }
    const metadata = model.snapshot?.metadata
    if (metadata) for (let row = 0; row < metadata.count; row++) {
      const id = Number(metadata.expressIDs[row])
      cached.classes.set(id, model.snapshot.typeNames.get(metadata.typeIDs[row]!) ?? 'IFC element')
      cached.metadataRows.set(id, row)
    }
    structuralCaches.set(model, cached)
  }
  return cached
}

export function issueLevel(model: LoadedIfc, expressID: number): number | null {
  const structure = identityStructure(model)
  const assigned = structure.assignedLevels.get(expressID)
  return assigned != null && structure.levels.has(assigned) ? assigned : structure.inferredLevels.get(expressID) ?? null
}

function identityTask<T>(model: LoadedIfc, task: () => Promise<T>): Promise<T> {
  let queue = identityQueues.get(model)
  if (!queue) { queue = { active: 0, waiting: [] }; identityQueues.set(model, queue) }
  const pool = queue
  return new Promise<T>((resolve, reject) => {
    const start = () => {
      pool.active++
      void task().then(resolve, reject).finally(() => { pool.active--; pool.waiting.shift()?.() })
    }
    if (pool.active < 4) start()
    else pool.waiting.push(start)
  })
}

export function hasIssueMesh(model: LoadedIfc, id: number): boolean {
  let rendered = meshIds.get(model)
  if (!rendered) { rendered = new Set(model.instances?.map(item => item.expressID)); meshIds.set(model, rendered) }
  return rendered.has(id)
}

/** Only inspected pages retain markers; never allocate markers for every product at load. */
export function rememberIssueAnchors(model: LoadedIfc, identities: ReadonlyMap<string, IssueIdentity>) {
  let rendered = meshIds.get(model)
  if (!rendered) { rendered = new Set(model.instances.map(item => item.expressID)); meshIds.set(model, rendered) }
  model.issueAnchors ??= new Map()
  for (const [id, identity] of identities) {
    if (!identity.anchor || rendered.has(Number(id))) continue
    // Excluded products may have no metadata row. Keep their lazily resolved
    // class so marker filters use the same category that revealIssue exposes.
    identityStructure(model).classes.set(Number(id), identity.class)
    model.issueAnchors.set(Number(id), identity.anchor)
    if (model.issueAnchors.size > 256) model.issueAnchors.delete(model.issueAnchors.keys().next().value!)
  }
}
/** Shared bounded cache: page changes, Properties and export reuse session data. */
export function issueIdentity(model: LoadedIfc, id: string): Promise<IssueIdentity> {
  const revision = model.revision ?? 0
  let cache = identityCaches.get(model)
  if (!cache) { cache = new Map(); identityCaches.set(model, cache) }
  const existing = cache.get(id)
  if (existing) return existing
  const pending = identityTask(model, async (): Promise<IssueIdentity> => {
    const expressID = Number(id)
    if (!Number.isSafeInteger(expressID)) throw new Error('Element ID exceeds the viewer selection range; use the JSON report.')
    const lightweight = typeof model.session.getElementIdentity === 'function'
    const sections = lightweight ? [] : await model.properties(expressID)
    const structure = lightweight ? identityStructure(model) : undefined
    const row = structure?.metadataRows.get(expressID)
    // Rendered products already have identity and bounds in the owned snapshot.
    // Only meshless products need a worker request for an approximate anchor.
    const fromMetadata = revision === 0 && row !== undefined && hasIssueMesh(model, expressID)
    const data = fromMetadata ? undefined : lightweight ? await model.session.getElementIdentity(expressID) : await model.session.getElementData(expressID)
    const values = lightweight ? new Map(Object.entries(data?.identity ?? {})) : new Map(sections.flatMap(section => section.rows.map(row => [row.name, row.value] as const)))
    if (fromMetadata) {
      for (const name of ['GlobalId', 'Tag', 'Name', 'ObjectType']) {
        const column = model.snapshot.metadata?.column(name)
        if (column?.kind === 'utf8') values.set(name, column.get(row) ?? '')
      }
      values.set('IFC class', structure!.classes.get(expressID) ?? 'IFC element')
    }
    const levelId = issueLevel(model, expressID)
    const result: IssueIdentity = { id, globalId: values.get('GlobalId') ?? '', tag: values.get('Tag') ?? '', class: values.get('IFC class') ?? 'IFC element', name: values.get('Name') || `Element #${id}`, type: structure?.types.get(expressID) || values.get('Assigned type') || values.get('ObjectType') || '', storey: structure?.levels.get(levelId ?? -1) ?? values.get('Assigned storey') ?? values.get('Inferred level') ?? 'Unassigned storey' }
    const renderData = model.sceneRenderData ?? model.snapshot?.renderData
    if (data?.renderAnchor && renderData) {
      const root = new Matrix4().makeTranslation(...(model.workspaceOffset ?? [0, 0, 0])).multiply(rootTransformFromRenderData(renderData))
      result.anchor = new Vector3(...data.renderAnchor).applyMatrix4(root).toArray()
      if (!hasIssueMesh(model, expressID)) result.anchorNote = 'Approximate anchor: placement origin (or supplied IFC bounding-box centre). Marker and BCF camera may be away from the visible geometry.'
    } else if (!fromMetadata) {
      const level = model.levels.find(level => level.name === result.storey)
      if (level?.elevation != null) {
        result.anchor = [(model.bounds.minX + model.bounds.maxX) / 2, level.elevation, (model.bounds.minZ + model.bounds.maxZ) / 2]
        result.anchorNote = 'Placement unavailable: marker and camera use the containing storey centre.'
      } else result.anchorNote = 'Placement and containing storey unavailable; the camera keeps its current view.'
    }
    if ((model.revision ?? 0) !== revision) throw new Error('Stale issue identity revision')
    return result
  })
  cache.set(id, pending)
  if (cache.size > 2048) cache.delete(cache.keys().next().value!)
  void pending.catch(() => { if (cache?.get(id) === pending) cache.delete(id) })
  return pending
}

/** Four requests maximum; export yields between batches and never fans out 20k calls. */
export async function resolveIssueIdentities(model: LoadedIfc, elements: readonly Pick<IssueElement, 'id'>[], signal?: AbortSignal, onBatch?: (identities: ReadonlyMap<string, IssueIdentity>) => void): Promise<Map<string, IssueIdentity>> {
  const identities = new Map<string, IssueIdentity>()
  for (let start = 0; start < elements.length;) {
    signal?.throwIfAborted()
    const batchSize = start === 0 ? 4 : 64
    const batch = await Promise.all(elements.slice(start, start + batchSize).map(async element => [element.id, await issueIdentity(model, element.id)] as const))
    for (const [id, identity] of batch) identities.set(id, identity)
    if (!signal?.aborted) onBatch?.(identities)
    start += batchSize
    if (start < elements.length) await new Promise(resolve => setTimeout(resolve, 0))
  }
  return identities
}

/** A meshless placement marker follows the same product filters as mesh instances. */
export function issueMarkerInstance(model: LoadedIfc, id: number, anchor: readonly [number, number, number], category?: string): ViewerInstance {
  const resolvedCategory = category ?? identityStructure(model).classes.get(id) ?? 'IFC element'
  return { key: `issue:${id}`, expressID: id, entityIndex: -1, category: resolvedCategory.toUpperCase(), levelExpressID: issueLevel(model, id), geometryIndex: -1, instanceIndex: -1, minElevation: anchor[1] - 0.4, maxElevation: anchor[1] + 0.4, minX: anchor[0] - 0.4, maxX: anchor[0] + 0.4, minZ: anchor[2] - 0.4, maxZ: anchor[2] + 0.4, opacity: 1 }
}


/** Include visible inspected markers in the cached near/far range, not the frame loop. */
export function extendIssueMarkerBounds(box: Box3, model: LoadedIfc, ids: Iterable<number>, view: ViewportInstanceVisibility, offsets?: ReadonlyMap<number, number>): void {
  for (const id of ids) {
    const anchor = model.issueAnchors?.get(id)
    if (!anchor || hasIssueMesh(model, id)) continue
    const marker = issueMarkerInstance(model, id, anchor)
    if (!instanceIsVisible(marker, view)) continue
    const offset = offsets?.get(id) ?? 0
    box.expandByPoint(new Vector3(marker.minX, marker.minElevation + offset, marker.minZ))
    box.expandByPoint(new Vector3(marker.maxX, marker.maxElevation + offset, marker.maxZ))
  }
}
