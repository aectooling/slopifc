import { flushEditDrafts } from '../lib/edit-drafts'
import { getFieldDrafts } from '../lib/edit-draft-state'
import { describeEditError } from '../lib/edit-errors'
import { announceImplicitEdit } from '../lib/edit-feedback'
import { IfcOutOfMemoryError, IfcStaleRevisionError, type IfcHeaderStamp, type IfcAddPropertySet, type IfcAttributeEdit, type IfcEditInspection, type IfcMutationResult, type IfcPlacedProduct, type IfcProductDeletePlan, type IfcPropertyEdit } from '@aectooling/slopifc-wasm'
import { roomLabel } from '../lib/room-data'
import { createViewerSceneRefresh } from '../lib/viewer-scene-refresh'
import { displayEditKey, editValueKey } from '../lib/edit-values'
import { ABSENT_FIELD, effectiveValue, historyLabel, inspectionDescriptors, valueFromKey, type LedgerEntry, type LedgerField, type LedgerRow } from '../lib/change-ledger'
import { clearIssueIdentityCache } from '../lib/geometry-issues'
import { useStore } from 'zustand'
import { createStore, type StoreApi } from 'zustand/vanilla'
import { viewerStore, type ViewerStore } from './viewer-store'
import type { LoadedIfc } from '../types'
import type { IfcBimResult, IfcSingleId, IfcGridIds, IfcDoorIds, IfcCurtainWallIds, IfcGableRoofIds, IfcWallJoinIds, IfcWallInput, IfcWallUpdate, IfcHostedWindowInput, IfcHostedWindowUpdate, IfcEditLedger, IfcGeometryOccurrence, IfcReplaceGeometryRequest } from '@aectooling/slopifc-wasm'

export type EditDocument = {
  model: LoadedIfc
  /** Opened by an edit intent. A document opened only to read (Compare, IDS)
   * is not an editing target until the first intent on that model. */
  intent: boolean
  revision: number
  history: number[]
  cursor: number
  savedHistory: number[]
  changed: Record<string, string>
  savedValues: Record<string, string>
  originalValues: Record<string, string>
  values: Record<string, string>
  valueVersions: Record<string, number>
  scopes: Record<string, string>
  descriptors: Record<string, LedgerField>
  ledgerMs: number
  ledger?: IfcEditLedger
  originalLedger?: IfcEditLedger
  diffPending?: boolean
  diffMs?: number
  diffRoundtripMs?: number
  /** When the saved point last moved (an acknowledged export). */
  savedAt?: { time: string }
  bulkGroups?: import('../lib/change-ledger').BulkLedgerGroup[]
  fieldHistory: { before: Record<string, string>; after: Record<string, string>; beforeScopes: Record<string, string>; afterScopes: Record<string, string>; inspectionProduct?: number; revision: number; label?: string; geometryChanged?: boolean; availability?: ProductAvailability; steps?: number }[]
  inspection?: { expressID: number; revision: number; promise: Promise<IfcEditInspection> }
  geometryStale: boolean
}
export type EditOperation = { id: string; model: LoadedIfc; revision: number; token: number }
type BimResult = IfcBimResult | IfcSingleId | IfcGridIds | IfcDoorIds | IfcCurtainWallIds | IfcGableRoofIds | IfcWallJoinIds
/** Several session commands recorded as one viewer undo step. `steps` counts
 * the commands that committed; undo and redo replay that many session steps.
 * `revision` is the last acknowledged revision, the fallback if the change
 * summary cannot be read. */
export type AuthoredSteps = { result: BimResult; steps: number; revision: bigint }
/** A multi-step undo or redo that failed partway. `replayed` session steps
 * remain applied in the requested direction after compensation. */
type PartialReplay = { replayed: number; failure: unknown }
type Replayed = Pick<IfcMutationResult, 'change'> & { partial?: PartialReplay }
type Author = (label: string, origin: EditOperation, mutate: () => Promise<BimResult | AuthoredSteps>, created?: { category: string; storeyId: number }) => Promise<boolean>

function authoredIds(result: BimResult): number[] {
  if ('slab1Id' in result) return [result.roofId, result.slab1Id, result.slab2Id].map(Number)
  if ('curtainWallId' in result) return [result.curtainWallId, ...result.memberIds, ...result.plateIds].map(Number)
  if ('doorId' in result) return [Number(result.doorId), Number(result.openingId)]
  if ('gridId' in result) return [Number(result.gridId)]
  if ('id' in result) return [Number(result.id)]
  if (!('wallId' in result)) return []
  return result.windowId && result.openingId ? [Number(result.windowId), Number(result.openingId)] : [Number(result.wallId)]
}
type ProductAvailability = { ids: number[]; available: boolean; authored?: { category: string; storeyId: number } }
export const MAX_BULK_SELECTION = 500

type EditStore = {
  documents: Record<string, EditDocument>
  editingId: string | null
  busy: string
  error: string
  displayError: string
  canClear: boolean
  oom: boolean
  committing: boolean
  discard: { names: string; resolve: (approved: boolean) => void } | null
  resolveDiscard: (approved: boolean) => void
  captureOperation: (retryableDraft?: boolean) => EditOperation | null
  cancelOperation: (operation: EditOperation) => void
  waitForIdle: () => Promise<void>
  /**
   * Open the model's edit document on the first edit intent; there is no edit
   * mode. The document lasts until the model closes, and `editingId` follows
   * the active model once an intent opened its document. `intent: false`
   * (Compare, IDS) opens it to read only: no warmup, no editing target.
   */
  enter: (id: string, intent?: boolean) => Promise<void>
  inspect: (id: string, expressID: number) => Promise<IfcEditInspection>
  inspectSelection: (id: string, ids: readonly number[], signal?: AbortSignal) => Promise<IfcEditInspection[]>
  bulkAttribute: (ids: readonly number[], name: 'Name' | 'Description' | 'ObjectType' | 'Tag', value: import('@aectooling/slopifc-wasm').EditValue, fields: Record<string, string>, operation: EditOperation) => Promise<boolean>
  bulkProperty: (ids: readonly number[], setName: string, name: string, value: import('@aectooling/slopifc-wasm').EditValue, all: boolean, fields: Record<string, string>, operation: EditOperation) => Promise<boolean>
  prepareProperties: (id: string) => Promise<void>
  remember: (id: string, fields: Record<string, string>, scopes?: Record<string, string>, descriptors?: Record<string, LedgerField>) => void
  dismissError: () => void
  dismissDisplayError: () => void
  commit: (edits: IfcAttributeEdit[], fields: Record<string, string>, operation?: EditOperation) => Promise<boolean>
  property: (edits: IfcPropertyEdit[], fields: Record<string, string>, operation?: EditOperation, source?: 'occurrence' | 'type') => Promise<boolean>
  removeAddedSet: (set: number, fields: Record<string, string>, product: number) => Promise<boolean>
  addSet: (request: IfcAddPropertySet) => Promise<boolean>
  previewDelete: (id: string, products: readonly number[]) => Promise<IfcProductDeletePlan>
  deleteProducts: (id: string, plan: IfcProductDeletePlan) => Promise<boolean>
  author: Author
  createWall: (input: IfcWallInput, origin: EditOperation) => Promise<boolean>
  placeHostedWindow: (input: IfcHostedWindowInput, storeyId: number, origin: EditOperation) => Promise<boolean>
  updateWall: (input: IfcWallUpdate, origin: EditOperation) => Promise<boolean>
  updateHostedWindow: (input: IfcHostedWindowUpdate, origin: EditOperation) => Promise<boolean>
  createProduct: (id: string, product: IfcPlacedProduct) => Promise<boolean>
  importGeometry: (id: string, revision: number, request: IfcGeometryOccurrence | IfcReplaceGeometryRequest) => Promise<boolean>
  refreshScene: (id: string) => Promise<void>
  undo: () => Promise<boolean>
  redo: () => Promise<boolean>
  clearHistory: () => Promise<boolean>
  refreshLedger: (id: string) => Promise<void>
  /** M7 C2: apply the FILE_NAME stamp as its own labelled undo entry. */
  stampHeader: (id: string, stamp: IfcHeaderStamp, expectedRevision: number) => Promise<number>
  /** M7 C2: move the saved point after an acknowledged export of `revision`. */
  markExportSaved: (model: LoadedIfc, revision: number) => Promise<void>
}
export const HEADER_STAMP_LABEL = 'File header (FILE_NAME)'
/** Unsaved differences from the saved point: changed records, plus one for a
 * changed file header (a FILE_NAME stamp changes no record). */
export function unsavedChanges(doc?: EditDocument): number {
  return (doc?.ledger?.records.length ?? 0) + (doc?.ledger?.headerChanged ? 1 : 0)
}
const records = (count: number) => `${count} unsaved record${count === 1 ? '' : 's'}`
/** "2 unsaved records", "Unsaved file header", or both. */
export function unsavedLabel(doc?: EditDocument): string {
  const count = doc?.ledger?.records.length ?? 0
  return !doc?.ledger?.headerChanged ? records(count) : count ? `${records(count)} + file header` : 'Unsaved file header'
}
function bulkRefusal(error: unknown, ids: readonly number[], fieldLabel?: string): Error {
  const detail = error as { entityId?: number | bigint; productIndex?: number }
  if (error instanceof IfcOutOfMemoryError) return error
  const id = detail?.entityId ?? (detail?.productIndex === undefined ? undefined : ids[detail.productIndex])
  return new Error(`No elements changed. ${id === undefined ? '' : `Element #${id} refused the edit: `}${describeEditError(error, fieldLabel)}`)
}

export const editFieldKey = (id: number, field: string) => `${id}:${field}`
/** Unsaved work in a document: changed records, an unread diff, or a draft
 * typed but not applied (kept per model, mounted or not). */
export const hasUnsavedWork = (doc: EditDocument) => unsavedChanges(doc) > 0 || !!doc.diffPending || getFieldDrafts(doc.model).size > 0

function identityUpdates(expressID: number, fields: Record<string, string>) {
  const updates: Record<string, string> = {}
  for (const [key, encoded] of Object.entries(fields)) {
    if (!key.startsWith(`${expressID}:`) || !/^\d+:(Name|Description|Object type|Tag)$/.test(key)) continue
    try {
      const value = valueFromKey(encoded)
      if (value.kind !== 'omitted' && value.kind !== 'string') return undefined
      updates[key.slice(key.indexOf(':') + 1).replace('Object type', 'ObjectType')] = 'value' in value ? value.value : ''
    } catch { return undefined } // Unknown/custom callers still use the authoritative read.
  }
  return Object.keys(updates).length ? updates : undefined
}

export function inspectionFields(expressID: number, data: IfcEditInspection) {
  const fields: Record<string, string> = {}, scopes: Record<string, string> = {}
  for (const field of data.identity) fields[editFieldKey(expressID, field.name)] = editValueKey(field.omitted ? { kind: 'omitted' } : { kind: 'string', value: field.value })
  for (const property of data.properties) {
    const field = editFieldKey(expressID, `${property.setName}:${property.name}`)
    // A property record can be cloned inside the same set. The logical field
    // remains shared by that set's users, independent of the scalar's record ID.
    const scope = `set:${property.set}:${property.name}`
    fields[field] = fields[scope] = editValueKey(property.value)
    scopes[field] = scope
  }
  return { fields, scopes, descriptors: inspectionDescriptors(expressID, data) }
}

export function createEditStore(workspace: StoreApi<ViewerStore>) {
  let sequence = 0, nextToken = 0, busyToken = 0
  let activeWork: Promise<boolean> | undefined
  const tokens = new Map<number, boolean>()
  const inspections = new WeakMap<LoadedIfc, { revision: number; requests: Map<number, Promise<IfcEditInspection>> }>()
  const selections = new WeakMap<LoadedIfc, { revision: number; ids: readonly number[]; promise: Promise<IfcEditInspection[]> }>()
  const warmups = new WeakMap<LoadedIfc, Promise<void>>()
  const warming = new WeakSet<LoadedIfc>()
  const warmDeadlines = new WeakMap<LoadedIfc, number>()
  const scenes = new WeakMap<LoadedIfc, NonNullable<ReturnType<typeof createViewerSceneRefresh>>>()
  // A transport may reject stale replies before callers can inspect revision.
  // Retry all failed/stale speculative feedback after the write acknowledgement.
  const feedback = async <T extends { revision: number }>(request: Promise<T>, read: () => Promise<T>, revision: number): Promise<T> => {
    let result: T | undefined
    try { result = await request } catch { /* Re-read at the acknowledged revision. */ }
    if (result?.revision !== revision) result = await read()
    if (result.revision !== revision) throw new Error('Displayed values changed while refreshing. Try again.')
    return result
  }
  const readLedgers = async (doc: EditDocument) => {
    const session = doc.model.session
    if (doc.ledger?.baselineRevision !== 0 && session.getEditLedgers) {
      const { saved, original } = await session.getEditLedgers()
      return { saved, original, revision: saved.revision === original.revision ? saved.revision : -1 }
    }
    const saved = await session.getEditLedger('saved')
    const original = saved.baselineRevision === 0
      ? { ...saved, baseline: 'original' as const }
      : await session.getEditLedger('original')
    return { saved, original, revision: saved.revision === original.revision ? saved.revision : -1 }
  }
  /** The editing target: the active model, once an edit intent opened its document. */
  const target = (documents: Record<string, EditDocument>) => {
    const active = workspace.getState().activeModelId
    return { documents, editingId: active && documents[active]?.intent ? active : null }
  }
  const store = createStore<EditStore>()((set, get) => {
    const rememberSelection = (modelId: string, data: IfcEditInspection[], ids: readonly number[], targets: Record<string, string>) => {
      const keys = new Set(Object.keys(targets))
      if (!keys.size) return
      const fields: Record<string, string> = {}, scopes: Record<string, string> = {}, descriptors: Record<string, LedgerField> = {}
      data.forEach((inspection, index) => {
        const id = ids[index]
        const selected = inspectionFields(id, { ...inspection, identity: inspection.identity.filter(field => field.name === 'Name' || keys.has(`${id}:${field.name}`)), properties: inspection.properties.filter(property => keys.has(`${id}:${property.setName}:${property.name}`) || keys.has(`set:${property.set}:${property.name}`)) })
        Object.assign(fields, selected.fields); Object.assign(scopes, selected.scopes); Object.assign(descriptors, selected.descriptors)
      })
      get().remember(modelId, fields, scopes, descriptors)
    }
    const live = (id: string, model: LoadedIfc) => workspace.getState().models.some(entry => entry.id === id && entry.model === model)
    const fail = async (error: unknown, doc?: EditDocument) => {
      const oom = error instanceof IfcOutOfMemoryError
      let fits = false
      if (oom && doc) { try { fits = (await doc.model.session.canClearHistory()).fits } catch { /* No safe recovery offer. */ } }
      set({ error: oom ? `Out of memory. The edit was not completed.${fits ? ' Clear undo history to free space, then try your edit again.' : ' This model is too large to continue editing in the browser.'}` : describeEditError(error), oom, canClear: fits })
    }
    const displayFailure = (error: unknown) => set({ displayError: `${error instanceof IfcOutOfMemoryError ? 'There was not enough memory to refresh the displayed values.' : 'Some displayed values could not be refreshed.'} The change was applied. Select the element again or use Try again. Undo and Export IFC are still available.` })
    const refresh = (id: string, doc: EditDocument, result: Pick<IfcMutationResult, 'change'>, identityChanged: boolean, fields: Record<string, string>) => {
      const model = doc.model
      // Scalar/set edits change metadata, not rendered objects or product names.
      // The edit revision updates the panels directly; avoid invalidating the
      // entire WebGL workspace and rebuilding material programs for these.
      if (!identityChanged) return
      const ids = new Set((result.change.touchedIDs ?? []).map(Number).filter(Number.isSafeInteger))
      // Fetch changed identities only; rich element data stays lazy. Unchanged
      // live names remain exact without re-querying every storey or room.
      const byProduct = new Map<number, Record<string, string>>()
      for (const [key, value] of Object.entries(fields)) { const id = Number(key.slice(0, key.indexOf(':'))); const entries = byProduct.get(id) ?? {}; entries[key] = value; byProduct.set(id, entries) }
      const rooms = new Set(model.rooms?.map(room => room.expressID))
      const known = [...ids].map(expressID => ({ expressID, updates:
        rooms.has(expressID) && model.liveIdentity?.get(expressID)?.LongName === undefined
          ? undefined : identityUpdates(expressID, byProduct.get(expressID) ?? {}) }))
      const publish = (identities: { expressID: number; identity?: Readonly<Record<string, string>> }[]) => {
        if (!live(id, model) || model.revision !== result.change.revision) return
        model.liveIdentity ??= new Map()
        for (const { expressID, identity } of identities) if (identity) model.liveIdentity.set(expressID, identity)
        let datumChanged = false
        const currentDatums = !model.sceneStatus || model.sceneStatus.kind === 'current' ? [...model.levels, ...model.grids] : []
        for (const item of currentDatums) {
          if (!ids.has(item.expressID)) continue
          const name = model.liveIdentity.get(item.expressID)?.Name
          if (name === undefined || item.name === (name || `#${item.expressID}`)) continue
          item.name = name || `#${item.expressID}`
          datumChanged = true
        }
        if (datumChanged) model.datumRevision = (model.datumRevision ?? 0) + 1
        if (model.rooms && identities.some(row => rooms.has(row.expressID))) {
          model.rooms = model.rooms.map(room => {
            const identity = ids.has(room.expressID) && model.liveIdentity?.get(room.expressID)
            return identity ? { ...room, name: roomLabel(room.expressID, identity.Name, identity.LongName) } : room
          }).sort((a, b) => a.name.localeCompare(b.name, undefined, { numeric: true }))
        }
        model.clearPropertyCache?.()
        workspace.setState(state => ({ models: state.models.map(entry => entry.id === id ? { ...entry } : entry) }))
      }
      // A confirmed identity transaction contains the exact scalar strings.
      // Keep publication synchronous so ledger, labels and idle batch together.
      if (known.every(item => item.updates)) { publish(known.map(({ expressID, updates }) => ({ expressID, identity: { ...model.liveIdentity?.get(expressID), ...updates } }))); return }
      return Promise.all(known.map(async ({ expressID, updates }) => updates
        ? { expressID, identity: { ...model.liveIdentity?.get(expressID), ...updates } }
        : { expressID, identity: (await model.session.getElementIdentity(expressID, { includeDescription: true }))?.identity })).then(publish)
    }
    const captureOperation = (retryableDraft = false): EditOperation | null => {
      const id = get().editingId, doc = id ? get().documents[id] : undefined
      if (!id || !doc) return null
      const token = ++nextToken; tokens.set(token, retryableDraft)
      return { id, model: doc.model, revision: doc.revision, token }
    }
    const valid = (operation: EditOperation) => tokens.has(operation.token) && get().editingId === operation.id && get().documents[operation.id]?.model === operation.model && get().documents[operation.id]?.revision === operation.revision && live(operation.id, operation.model)
    const run = (label: string, operation: (doc: EditDocument) => Promise<Replayed>, kind: 'edit' | 'undo' | 'redo' | 'clear', fields: Record<string, string> = {}, origin?: EditOperation, waitsForIndex = false, inspectProduct?: number, newProperties = false, bindingChange?: { set: number; source?: 'occurrence' | 'type'; sharedDefinition: boolean }, addedSet?: IfcAddPropertySet, bulkScope: LedgerRow['scope'] = 'only this', structural?: { label: string; availability?: () => ProductAvailability | undefined; after?: () => void; steps?: () => number }): Promise<boolean> => {
      const bound = origin ?? captureOperation()
      if (!bound || !valid(bound) || get().busy) return Promise.resolve(false)
      const { id, token } = bound, doc = get().documents[id]
      const oldEntityCount = doc.model.stats?.entityCount
      busyToken = token
      const warmup = waitsForIndex && warming.has(doc.model) ? warmups.get(doc.model) : undefined
      // Own the document and the busy state before the first await.
      announceImplicitEdit('')
      set({ busy: label, committing: !warmup, error: '', canClear: false, oom: false })
      activeWork = (async () => {
        let retryableFailure = false, published = false
        let preparing: ReturnType<typeof setTimeout> | undefined
        let resolveInspection: ((data: IfcEditInspection) => void) | undefined
        let finishSelection: ((ledger: IfcEditLedger) => Promise<void>) | undefined
        let rejectSelection: ((error: unknown) => void) | undefined
        let rejectInspection: ((error: unknown) => void) | undefined
        try {
          if (warmup) {
            preparing = setTimeout(() => {
              if (busyToken === token && warming.has(doc.model)) set({ busy: 'Preparing property index (first edit)…' })
            }, 300)
            await warmup.catch(() => { /* The mutation can build the index itself. */ })
            clearTimeout(preparing)
            if (!valid(bound)) return false
            set({ busy: label, committing: true })
          }
          if (!valid(bound)) return false
          // Clear-history has its own async memory preflight before dispatch.
          const mutation = kind === 'clear' ? Promise.resolve(await operation(doc)) : operation(doc)
          // The session queue preserves dispatch order. Pipeline read-only
          // feedback behind the mutation instead of paying another main/worker
          // round trip after its acknowledgement and React publication.
          const feedbackStarted = performance.now()
          const ledgerRequest = readLedgers(doc)
          const inspectionRequest = inspectProduct === undefined ? undefined : doc.model.session.inspectEdit(inspectProduct)
          void ledgerRequest.catch(() => {})
          void inspectionRequest?.catch(() => {})
          const result = await mutation
          clearTimeout(preparing)
          if (!live(id, doc.model)) return false
          if (kind === 'edit' && result.change.revision === doc.revision) return true
          // Publish the returned mutation BEFORE any fallible follow-up read.
          // The panel shares this deferred inspection instead of racing a second
          // request against the store's metadata refresh.
          const inspection = inspectProduct === undefined ? undefined : { expressID: inspectProduct, revision: result.change.revision, promise: new Promise<IfcEditInspection>((resolve, reject) => { resolveInspection = resolve; rejectInspection = reject }) }
          void inspection?.promise.catch(() => {}) // Also safe without a mounted panel.
          const current = get().documents[id]
          const ledgerStarted = performance.now()
          const stepEntries: LedgerEntry[] = []
          if (kind === 'edit') for (const key of Object.keys(fields).filter(key => !key.startsWith('set:'))) {
            const split = key.indexOf(':'), name = key.slice(split + 1)
            const expressID = Number(key.slice(0, split))
            const elementName = current.descriptors[`${expressID}:Name`]?.elementName ?? doc.model.liveIdentity?.get(expressID)?.Name ?? 'Element'
            const descriptor = current.descriptors[key] ?? { expressID, elementName, field: name.includes(':') ? name.slice(name.lastIndexOf(':') + 1) : name, ...(name.includes(':') ? { setName: name.slice(0, name.lastIndexOf(':')) } : {}) }
            const sharedKey = bindingChange?.sharedDefinition ? Object.keys(fields).find(key => key.startsWith('set:')) : undefined
            const target = sharedKey ?? key
            const typeOverride = bindingChange?.source === 'type'
            const row: LedgerRow = { ...descriptor, key: target, fieldKey: key, scope: newProperties || fields[target] === ABSENT_FIELD ? 'added set' : sharedKey ? 'all' : typeOverride ? 'type override' : 'only this', count: sharedKey ? descriptor.sharedCount ?? 1 : 1 }
            stepEntries.push({ ...row, before: newProperties ? ABSENT_FIELD : effectiveValue(current, target) ?? current.savedValues[target] ?? ABSENT_FIELD, after: fields[target] })
          }
          let history = doc.history, cursor = doc.cursor, savedHistory = doc.savedHistory, fieldHistory = doc.fieldHistory
          // A history step that stopped partway matches the session by splitting:
          // the earlier commands (which own any authored products) stay first.
          const partial = kind === 'undo' || kind === 'redo' ? result.partial : undefined
          const moved = partial?.replayed !== 0
          if (partial && moved) {
            const at = kind === 'undo' ? cursor - 1 : cursor, entry = fieldHistory[at], total = entry?.steps ?? 1
            const earlier = kind === 'undo' ? total - partial.replayed : partial.replayed
            if (entry && earlier > 0 && earlier < total) {
              const sized = (n: number) => n > 1 ? { steps: n } : { steps: undefined }
              fieldHistory = [...fieldHistory.slice(0, at), { ...entry, ...sized(earlier) }, { ...entry, ...sized(total - earlier), availability: undefined }, ...fieldHistory.slice(at + 1)]
              history = [...history.slice(0, at + 1), ++sequence, ...history.slice(at + 1)]
              if (kind === 'undo') cursor++
            }
          }
          const availability = structural?.availability?.()
          const steps = structural?.steps?.() ?? 1
          let values = { ...current.values }
          let scopes = { ...current.scopes }
          if (kind === 'edit') {
            history = [...history.slice(0, cursor), ++sequence]
            const before = Object.fromEntries(Object.keys(fields).map(key => [key, newProperties ? ABSENT_FIELD : effectiveValue(current, key) ?? current.savedValues[key] ?? '']))
            const beforeScopes = Object.fromEntries(Object.entries(scopes).filter(([key]) => inspectProduct !== undefined ? key.startsWith(`${inspectProduct}:`) : key in fields))
            // Only-this may split an occurrence set or override a type value.
            // Detach the affected aliases immediately: if the follow-up read
            // fails, a later shared edit must not overwrite their save baseline.
            const afterScopes = { ...beforeScopes }
            if (bindingChange && !bindingChange.sharedDefinition) for (const [key, scope] of Object.entries(beforeScopes)) {
              if (bindingChange.source === 'type' ? key in fields : scope.startsWith(`set:${bindingChange.set}:`)) delete afterScopes[key]
            }
            for (const key of Object.keys(beforeScopes)) delete scopes[key]
            scopes = { ...scopes, ...afterScopes }
            fieldHistory = [...fieldHistory.slice(0, cursor), { before, after: fields, beforeScopes, afterScopes, inspectionProduct: inspectProduct, revision: result.change.revision, label: structural?.label ?? historyLabel(stepEntries), geometryChanged: !!structural, availability, ...(steps > 1 ? { steps } : {}) }]
            values = { ...values, ...fields }; cursor++
          }
          const restored = !moved ? undefined : kind === 'undo' ? fieldHistory[cursor - 1] : kind === 'redo' ? fieldHistory[cursor] : undefined
          if (restored) {
            for (const key of new Set([...Object.keys(restored.beforeScopes), ...Object.keys(restored.afterScopes)])) delete scopes[key]
            scopes = { ...scopes, ...(kind === 'undo' ? restored.beforeScopes : restored.afterScopes) }
          }
          if (kind === 'undo' && moved) { values = { ...values, ...restored?.before }; cursor-- }
          if (kind === 'redo' && moved) { values = { ...values, ...restored?.after }; cursor++ }
          if (kind === 'clear') {
            const dirtyCount = unsavedChanges(doc)
            history = []; cursor = 0; fieldHistory = []; savedHistory = Array.from({ length: dirtyCount }, () => -++sequence)
          }
          const updatedKeys = !moved ? [] : kind === 'undo' ? Object.keys(doc.fieldHistory[doc.cursor - 1]?.before ?? {}) : kind === 'redo' ? Object.keys(doc.fieldHistory[doc.cursor]?.after ?? {}) : Object.keys(fields)
          const valueVersions = { ...current.valueVersions, ...Object.fromEntries(updatedKeys.map(key => [key, result.change.revision])) }
          const savedValues = { ...current.savedValues, ...Object.fromEntries(Object.keys(fields).filter(key => !(key in current.savedValues)).map(key => [key, newProperties ? ABSENT_FIELD : effectiveValue(current, key) ?? ''])) }
          const originalValues = { ...current.originalValues, ...Object.fromEntries(Object.keys(fields).filter(key => !(key in current.originalValues)).map(key => [key, savedValues[key]])) }
          const ledgerMs = performance.now() - ledgerStarted
          let bulkGroups = current.bulkGroups ?? []
          if (kind === 'edit') {
            const fieldsByName = new Map<string, { ids: Set<number>; field: string; setName?: string }>()
            for (const key of Object.keys(fields)) if (!key.startsWith('set:')) {
              const parts = key.split(':'), id = Number(parts.shift()), field = parts.pop()!, setName = parts.length ? parts.join(':') : undefined, logical = `${setName ?? ''}:${field}`
              const group = fieldsByName.get(logical) ?? { ids: new Set<number>(), field, setName }; group.ids.add(id); fieldsByName.set(logical, group)
            }
            if (addedSet && addedSet.products.length > 1) { fieldsByName.clear(); fieldsByName.set('__addSet__', { ids: new Set(addedSet.products.map(Number)), field: '__addSet__', setName: addedSet.name }) }
            bulkGroups = [...bulkGroups, ...[...fieldsByName.values()].filter(group => group.ids.size > 1).map(group => ({ key: `bulk:${sequence}:${group.setName ?? ''}:${group.field}`, ids: [...group.ids], field: group.field, setName: group.setName, scope: bulkScope }))]
          }
          const sceneChanged = !!(structural || partial || restored?.geometryChanged || restored?.availability || result.change.geometryChanged)
          const next = { ...current, bulkGroups, originalValues, ledgerMs, diffPending: true, inspection, scopes, savedValues, valueVersions, revision: result.change.revision, history, cursor, savedHistory, fieldHistory, values, changed: { ...current.changed, ...fields }, geometryStale: doc.geometryStale || sceneChanged }
          const identityFields = kind === 'undo' ? restored?.before : kind === 'redo' ? restored?.after : fields
          const identityOnly = updatedKeys.length > 0 && updatedKeys.every(key => /^\d+:(Name|Description|Object type|Tag)$/.test(key))
          if (!inspection && identityOnly && current.inspection) {
            const cached = current.inspection
            const revision = result.change.revision
            const patched = cached.promise.then(data => ({ ...data, revision, identity: data.identity.map(field => {
              const key = editFieldKey(cached.expressID, field.name), value = identityFields?.[key]
              return value === undefined ? field : { ...field, omitted: value === '$', value: displayEditKey(value, value === '$' ? '' : value) }
            }) }))
            // A selection made during the write can carry a pending read tagged
            // with the old revision. Recover at the acknowledged revision.
            const promise = feedback(patched, () => doc.model.session.inspectEdit(cached.expressID), revision)
            next.inspection = { ...cached, revision, promise }
            void next.inspection.promise.catch(() => {})
          }
          const selected = selections.get(doc.model)
          if (selected?.revision === doc.revision) {
            const promise = new Promise<IfcEditInspection[]>((resolve, reject) => {
              rejectSelection = reject
              finishSelection = async ledger => {
                try {
                  const previous = await selected.promise.catch(() => undefined)
                  const structureChanged = result.change.entityCount !== undefined && oldEntityCount !== undefined && result.change.entityCount !== oldEntityCount
                  if (!previous || (structureChanged && !addedSet)) {
                    const fresh = await doc.model.session.inspectEdits(selected.ids)
                    if (fresh.some(data => data.revision !== result.change.revision)) throw new Error('Selected values changed. Try again.')
                    rememberSelection(id, fresh, selected.ids, identityFields ?? {})
                    resolve(fresh)
                    return
                  }
                  const decoded = new Map<string, import('@aectooling/slopifc-wasm').EditValue>()
                  const decode = (value: string) => { if (!decoded.has(value)) decoded.set(value, valueFromKey(value)); return decoded.get(value)! }
                  const patches = identityFields ?? {}
                  const addedProducts = new Set(addedSet?.products.map(Number))
                  const addedRows = addedSet ? ledger.rows.filter(row => row.kind === 'value' && row.setName === addedSet.name) : []
                  const patched = previous.map((data, index) => {
                    const product = selected.ids[index]
                    let properties = data.properties.map(property => {
                      const value = patches[`${product}:${property.setName}:${property.name}`] ?? patches[`set:${property.set}:${property.name}`]
                      return value === undefined ? property : { ...property, value: decode(value), template: property.template ?? (property.value.kind === 'omitted' ? undefined : property.value) }
                    })
                    if (addedSet && addedProducts.has(product)) {
                      const rows = addedRows.filter(row => row.productIDs.includes(product) && row.set !== undefined && row.property !== undefined)
                      const merged = new Map(properties.map(property => [`${property.set}:${property.property}`, property]))
                      for (const row of rows) merged.set(`${row.set}:${row.property}`, { set: row.set!, property: row.property!, setName: addedSet.name, name: row.field, source: 'occurrence', value: decode(row.after), template: decode(row.after), sharedTargets: [{ set: row.set!, products: row.productIDs }], sharedCount: row.count, visibleCount: row.count })
                      properties = [...merged.values()]
                    }
                    return { ...data, revision: result.change.revision, properties, occurrenceSetNames: addedSet && addedProducts.has(product) ? [...new Set([...data.occurrenceSetNames, addedSet.name])] : data.occurrenceSetNames, identity: data.identity.map(field => {
                      const value = patches[`${product}:${field.name}`]
                      return value === undefined ? field : { ...field, omitted: value === '$', value: displayEditKey(value, '') }
                    }) }
                  })
                  rememberSelection(id, patched, selected.ids, patches)
                  resolve(patched)
                } catch (error) { reject(error) }
              }
            })
            const entry = { ...selected, revision: result.change.revision, promise }
            selections.set(doc.model, entry)
            void promise.catch(() => { if (selections.get(doc.model) === entry) selections.delete(doc.model) })
          }
          // Panels can resolve inspection while the ledger worker query is in
          // flight. Publish the model revision with the document revision so
          // that a valid response is never discarded as stale.
          doc.model.revision = result.change.revision
          if (!sceneChanged && doc.model.sceneStatus?.kind === 'current') doc.model.sceneStatus = { kind: 'current', revision: BigInt(result.change.revision) }
          if (result.change.entityCount !== undefined) doc.model.stats = { ...doc.model.stats, entityCount: result.change.entityCount }
          set(state => ({ documents: { ...state.documents, [id]: next } }))
          published = true
          if (partial) set({ error: `${describeEditError(partial.failure)} ${partial.replayed ? `Part of the step was ${kind === 'undo' ? 'undone' : 'redone'}; the history now shows it as two steps.` : 'The step was rolled back.'}` })
          const targetAvailability = availability ?? restored?.availability
          if (targetAvailability?.ids.length) {
            const available = kind === 'undo' ? !targetAvailability.available : targetAvailability.available
            workspace.getState().publishAvailability(id, doc.model, targetAvailability.ids, available)
            if (available && targetAvailability.authored) {
              const { category } = targetAvailability.authored
              workspace.getState().revealAuthored(id, category === 'IFCCURTAINWALL' ? targetAvailability.ids : targetAvailability.ids[0])
            }
          }
          const scene = scenes.get(doc.model)
          // Refresh whenever 3D is behind, not only on a geometry change: a
          // commit made during a refresh moves the revision its candidate is
          // for, and its request cancels that stream so the queued run catches up.
          // The 3D refresh finishes on its own; the commit does not wait for it.
          if (next.geometryStale && scene) {
            scene.refresh(BigInt(result.change.revision)).then(() => {
              const currentDoc = get().documents[id]
              if (!live(id, doc.model) || currentDoc?.revision !== result.change.revision) return
              if (doc.model.sceneStatus?.kind === 'current') {
                set(state => ({ documents: { ...state.documents, [id]: { ...state.documents[id], geometryStale: false } } }))
                structural?.after?.()
              }
            }).catch(displayFailure)
          }
          // Still synchronous: subscribers see the new revision only after
          // these caches have been invalidated. A display failure cannot undo
          // the already-published mutation.
          try { doc.model.clearPropertyCache?.() } finally { clearIssueIdentityCache(doc.model) }
          const diffStarted = feedbackStarted
          // A custom/delayed transport can let a prefetched read overtake the
          // write. Never publish that older projection; retry after the ack.
          const { saved: ledger, original: originalLedger } = await feedback(ledgerRequest, () => readLedgers(doc), result.change.revision)
          if (!live(id, doc.model) || get().documents[id]?.revision !== ledger.revision) {
            // The mutation is published; only its follow-up reads are moot.
            // Settle every deferred so no panel or bulk edit waits forever.
            const superseded = new Error('Editable values changed while refreshing. Select the element again.')
            rejectSelection?.(superseded)
            rejectInspection?.(superseded)
            return true
          }
          const priorRecords = new Map((doc.ledger?.records ?? []).map(record => [Number(record.expressID), record.after]))
          const changedRecords = new Set(ledger.records.filter(record => priorRecords.get(Number(record.expressID)) !== record.after).map(record => Number(record.expressID)))
          const structuralIDs = [...new Set(ledger.rows.filter(row => row.kind === 'structure').flatMap(row => row.recordIDs).filter(id => changedRecords.has(id)))]
          const previousGroups = new Set(current.bulkGroups?.map(group => group.key))
          const coveredGroups = bulkGroups.map(group => previousGroups.has(group.key) ? group : { ...group, structureRecordIDs: structuralIDs })
          set(state => ({ documents: { ...state.documents, [id]: { ...state.documents[id], bulkGroups: coveredGroups, ledger, originalLedger, diffPending: false, diffMs: (ledger.computeMs ?? 0) + (ledger.baselineRevision === 0 ? 0 : originalLedger.computeMs ?? 0), diffRoundtripMs: performance.now() - diffStarted } } }))
          if (finishSelection) await finishSelection(ledger)
          const refreshing = refresh(id, next, result, inspectProduct === undefined && updatedKeys.some(key => /^\d+:(Name|Description|Object type|Tag)$/.test(key)), identityOnly ? identityFields ?? {} : {})
          if (refreshing) await refreshing
          if (inspection) {
            const data = await feedback(inspectionRequest!, () => doc.model.session.inspectEdit(inspection.expressID), result.change.revision)
            if (data.revision !== result.change.revision) throw new Error('Editable values changed while refreshing. Select the element again.')
            if (live(id, doc.model) && get().documents[id]?.revision === data.revision) {
              const inspected = inspectionFields(inspection.expressID, data)
              get().remember(id, inspected.fields, inspected.scopes, inspected.descriptors)
            }
            resolveInspection!(data)
          }
          if (addedSet) announceImplicitEdit(`Added ${addedSet.name} to ${addedSet.products.length} ${addedSet.products.length === 1 ? 'element' : 'elements'}`)
          return !partial
        } catch (error) {
          rejectSelection?.(error)
          if (published) {
            rejectInspection?.(error)
            if (live(id, doc.model)) {
              set(state => ({ documents: { ...state.documents, [id]: { ...state.documents[id], inspection: undefined } } }))
              displayFailure(error)
            }
            return true // A display failure cannot reject an already committed edit.
          }
          // A dialog draft owns its token until success/cancellation. A failed
          // non-publishing attempt may be retried with corrected scope or after
          // history clear, but never against a different document/revision.
          retryableFailure = tokens.get(token) === true && valid(bound)
          if (live(id, doc.model) && tokens.has(token)) await fail(error, doc)
          return false
        }
        finally {
          clearTimeout(preparing)
          if (!retryableFailure || !valid(bound)) tokens.delete(token)
          if (busyToken === token) { busyToken = 0; set({ busy: '', committing: false }) }
        }
      })()
      return activeWork
    }
    // One viewer step can span several session commands (an authored wall and
    // its corner joins). Replay them back to back against each new revision.
    // If one fails partway, undo the completed calls in the other direction and
    // report the failure. Every session undo or redo moves the revision, so the
    // viewer always publishes the last acknowledged state, even when it has
    // rolled back completely.
    async function replay(doc: EditDocument, kind: 'undo' | 'redo', steps: number): Promise<Replayed> {
      const session = doc.model.session, back = kind === 'undo' ? 'redo' : 'undo'
      let result: Replayed = await session[kind]({ expectedRevision: doc.revision }), replayed = 1
      for (let step = 1; step < steps; step++) {
        try { result = await session[kind]({ expectedRevision: result.change.revision }); replayed++ }
        catch (failure) {
          try {
            while (replayed > 0) { result = await session[back]({ expectedRevision: result.change.revision }); replayed-- }
          } catch { /* Publish the steps that remain applied. */ }
          return { change: result.change, partial: { replayed, failure } }
        }
      }
      return result
    }
    function hasRawGeometryChunks(model: LoadedIfc): boolean {
      const data = model.sceneRenderData ?? model.snapshot?.renderData
      if (!data || data.instances.count === 0) return true
      return (data.vertexChunks?.length ?? 0) > 0 && (data.indexChunks?.length ?? 0) > 0
    }
    function author(label: string, origin: EditOperation, mutate: () => Promise<BimResult | AuthoredSteps>, created?: { category: string; storeyId: number }) {
      if (!hasRawGeometryChunks(origin.model)) {
        set({ error: '3D geometry editing is unavailable for large streamed models.' })
        return Promise.resolve(false)
      }
      let ids: number[] = [], steps = 1
      return run(label, async doc => {
        const outcome = await mutate()
        const result = 'steps' in outcome ? outcome.result : outcome
        steps = 'steps' in outcome ? outcome.steps : 1
        if (created) ids = authoredIds(result)
        // The command has already committed. A failed metadata read must not
        // leave the viewer on its previous revision or invite a duplicate write.
        const change = await doc.model.session.getChangeSummary().catch(() => ({
          revision: Number('steps' in outcome ? outcome.revision : result.revision), geometryChanged: true, semanticsChanged: true, touchedIDs: ids,
        }))
        return { change }
      }, 'edit', {}, origin, false, undefined, false, undefined, undefined, 'only this', {
        label, availability: () => created ? { ids, available: true, authored: created } : undefined, steps: () => steps,
      })
    }
    return {
      documents: {}, editingId: null, busy: '', error: '', displayError: '', canClear: false, oom: false, committing: false, discard: null,
      author, captureOperation,
      cancelOperation(operation) {
        if (busyToken === operation.token && get().committing) return
        tokens.delete(operation.token)
        if (busyToken === operation.token) { busyToken = 0; activeWork = undefined; set({ busy: '', committing: false }) }
      },
      async waitForIdle() { await activeWork },
      resolveDiscard(approved) { const request = get().discard; set({ discard: null }); request?.resolve(approved) },
      async enter(id, intent = true) {
        const model = workspace.getState().models.find(entry => entry.id === id)?.model
        if (!model) return
        const open = get().documents[id]
        if (open?.model === model) {
          if (intent && !open.intent) set(state => target({ ...state.documents, [id]: { ...open, intent } }))
          return
        }
        if (get().busy) {
          if (intent) announceImplicitEdit(`Wait for ${get().busy.replace(/…$/, '')} to finish, then try again`)
          return
        }
        set({ busy: 'Preparing…', error: '', oom: false, canClear: false })
        try {
          const editing = await model.session.enterEditing()
          if (!live(id, model)) return
          model.revision = editing.revision
          model.clearPropertyCache?.()
          if (model.sceneRenderData) {
            const scene = createViewerSceneRefresh(model, () => live(id, model), removed => workspace.getState().publishScene(id, model, removed))
            if (scene) scenes.set(model, scene)
          }
          // A fresh revision has no overlay. Publish immediately, without even
          // a worker round trip for the empty ledger.
          const ledger: IfcEditLedger | undefined = editing.revision === 0 ? { baseline: 'saved', revision: 0, baselineRevision: 0, records: [], rows: [], affectedIDs: [] } : undefined
          set(state => target({ ...state.documents, [id]: { model, intent, ledger, originalLedger: ledger && { ...ledger, baseline: 'original' }, revision: editing.revision, history: [], cursor: 0, savedHistory: [], changed: {}, savedValues: {}, originalValues: {}, values: {}, valueVersions: {}, scopes: {}, descriptors: {}, ledgerMs: 0, fieldHistory: [], geometryStale: false } }))
          const selection = workspace.getState().primarySelection
          if (intent && selection?.modelId === id) void get().inspect(id, selection.expressID).catch(() => {})
          // Compare and IDS need no property warmup; the first edit warms lazily.
          if (intent) {
            warmDeadlines.set(model, performance.now() + 1000)
            const warm = () => { if (live(id, model)) void get().prepareProperties(id).catch(() => { /* First property edit retries lazily. */ }) }
            // Bound idle starvation, and let pending selection inspections go first.
            if (typeof requestIdleCallback === 'function') requestIdleCallback(warm, { timeout: 1000 })
            else if (typeof window !== 'undefined') setTimeout(warm, 1000)
          }
          if (editing.revision !== 0) { set({ busy: '' }); await get().refreshLedger(id) }
        } catch (error) { if (live(id, model)) await fail(error) }
        finally { set({ busy: '' }) }
      },
      prepareProperties(id) {
        const doc = get().documents[id]
        if (!doc || !live(id, doc.model)) return Promise.resolve()
        let pending = warmups.get(doc.model)
        if (!pending) {
          pending = (async () => {
            // Give the first selection a chance to enqueue its inspection
            // before a long warmup occupies the serialized worker. The deadline
            // is shared with idle scheduling, so this cannot extend starvation.
            if (typeof window !== 'undefined' && workspace.getState().primarySelection?.modelId !== id) await new Promise<void>(resolve => {
              const finish = () => { clearTimeout(timer); unsubscribe(); resolve() }
              const unsubscribe = workspace.subscribe(state => { if (state.primarySelection?.modelId === id || !live(id, doc.model)) finish() })
              const timer = setTimeout(finish, Math.max(0, (warmDeadlines.get(doc.model) ?? performance.now()) - performance.now()))
            })
            const selection = workspace.getState().primarySelection
            if (selection?.modelId === id) await get().inspect(id, selection.expressID).catch(() => {})
            await Promise.allSettled([...inspections.get(doc.model)?.requests.values() ?? []])
            if (live(id, doc.model)) await doc.model.session.prepareEditReferences()
          })()
          warmups.set(doc.model, pending)
          warming.add(doc.model)
          void pending.then(
            () => warming.delete(doc.model),
            () => { warming.delete(doc.model); warmups.delete(doc.model) },
          )
        }
        return pending
      },
      inspect(id, expressID) {
        const doc = get().documents[id]
        if (!doc) return Promise.reject(new Error('Enter editing first.'))
        if (doc.inspection?.expressID === expressID && doc.inspection.revision === doc.revision) return doc.inspection.promise
        let cache = inspections.get(doc.model)
        if (cache?.revision !== doc.revision) { cache = { revision: doc.revision, requests: new Map() }; inspections.set(doc.model, cache) }
        let promise = cache.requests.get(expressID)
        if (!promise) {
          promise = doc.model.session.inspectEdit(expressID).then(data => {
            if (data.revision !== doc.revision) throw new Error('Editable values changed. Try again.')
            return data
          })
          cache.requests.set(expressID, promise)
          // Bounded per-revision prefetches; rejected reads can be retried.
          if (cache.requests.size > 32) cache.requests.delete(cache.requests.keys().next().value!)
          const requests = cache.requests
          void promise.catch(() => {
            if (requests.get(expressID) === promise) requests.delete(expressID)
            if (get().documents[id]?.inspection?.promise === promise) set(state => ({ documents: { ...state.documents, [id]: { ...state.documents[id], inspection: undefined } } }))
          })
        }
        const inspection = { expressID, revision: doc.revision, promise }
        const selection = workspace.getState().primarySelection
        if (selection?.modelId === id && selection.expressID === expressID) set(state => ({ documents: { ...state.documents, [id]: { ...state.documents[id], inspection } } }))
        return promise
      },
      async inspectSelection(id, ids, signal) {
        if (!ids.length || ids.length > MAX_BULK_SELECTION) throw new Error(`Select between 1 and ${MAX_BULK_SELECTION} elements from one model.`)
        if (signal?.aborted) throw new Error('Selection changed.')
        const doc = get().documents[id]
        if (!doc) throw new Error('Enter editing first.')
        const cached = selections.get(doc.model)
        if (cached?.revision === doc.revision && cached.ids.length === ids.length && cached.ids.every((id, index) => id === ids[index])) return cached.promise
        const request = doc.model.session.inspectEdits ? doc.model.session.inspectEdits(ids) : Promise.all(ids.map(expressID => get().inspect(id, expressID)))
        const promise = request.then(data => {
          if (data.some(item => item.revision !== doc.revision)) throw new Error('Selected values changed. Try again.')
          return data
        })
        const entry = { revision: doc.revision, ids: [...ids], promise }
        selections.set(doc.model, entry)
        void promise.catch(() => { if (selections.get(doc.model) === entry) selections.delete(doc.model) })
        return promise
      },
      bulkAttribute: async (ids, name, value, fields, origin) => {
        const selected = selections.get(origin.model)
        if (selected?.revision === origin.revision) {
          const inspected = await selected.promise.catch(() => undefined)
          if (!inspected || !valid(origin)) return false
          rememberSelection(origin.id, inspected, selected.ids, fields)
        }
        return run('Applying bulk edit...', async doc => {
        if (!ids.length || ids.length > MAX_BULK_SELECTION) throw new Error(`Select up to ${MAX_BULK_SELECTION} elements.`)
        {
          const mutation = doc.model.session.setAttributes([{ expressID: ids[0], products: ids, name, value }], { expectedRevision: origin.revision })
          const summary = doc.model.session.getChangeSummary(); void summary.catch(() => {})
          const result = await mutation.catch(error => { throw bulkRefusal(error, ids, name === 'ObjectType' ? 'Object type' : name) })
          const change = await feedback(summary, () => doc.model.session.getChangeSummary(), Number(result.revision)).catch(() => ({ revision: Number(result.revision), touchedIDs: result.products.flatMap(product => [product.expressID, ...('propertySet' in product && product.propertySet ? [product.propertySet] : []), ...('property' in product && product.property ? [product.property] : [])]), semanticsChanged: true, geometryChanged: false }))
          return { change }
        }
      }, 'edit', fields, origin)
      },
      async bulkProperty(ids, setName, name, value, all, fields, origin) {
        if (!ids.length || ids.length > MAX_BULK_SELECTION) return false
        let data: IfcEditInspection[]
        try { data = await get().inspectSelection(origin.id, ids) }
        catch (error) { await fail(bulkRefusal(error, ids)); return false }
        if (!valid(origin)) return false
        rememberSelection(origin.id, data, ids, fields)
        const edits = new Map<string, IfcPropertyEdit>()
        for (let index = 0; index < ids.length; index++) {
          const property = data[index].properties.find(item => item.setName === setName && item.name === name)
          if (!property) { await fail(new Error(`No elements changed. Element #${ids[index]} no longer has ${setName}.${name}.`)); return false }
          const key = `${property.set}:${property.property}`
          const existing = edits.get(key)
          if (existing) (existing.products as bigint[]).push(BigInt(ids[index]))
          else edits.set(key, { products: [BigInt(ids[index])], propertySet: BigInt(property.set), property: BigInt(property.property), value, valueType: value.kind === 'typed' ? value.name : property.template?.kind === 'typed' ? property.template.name : undefined, scope: all ? 'shared-definition' : 'products', ...(data[index].ownerHistory ? { ownerHistory: data[index].ownerHistory } : {}) })
        }
        return run('Applying bulk value…', doc => doc.model.session.setPropertyValues([...edits.values()], { expectedRevision: origin.revision }).catch(error => { throw bulkRefusal(error, ids, name) }), 'edit', fields, origin, true, undefined, false, undefined, undefined, all ? 'all' : 'only this')
      },
      remember(id, fields, scopes = {}, descriptors = {}) {
        const doc = get().documents[id]
        if (!doc) return
        const entries = Object.entries(fields)
        const changedFields = entries.filter(([key, value]) => doc.values[key] !== value || doc.valueVersions[key] === undefined || doc.scopes[key] !== scopes[key] && key in scopes)
        const changedScopes = Object.fromEntries(Object.entries(scopes).filter(([key, value]) => doc.scopes[key] !== value))
        const fresh = Object.fromEntries(Object.entries(fields).filter(([key]) => !(key in doc.savedValues)).map(([key, value]) => [key, doc.savedValues[scopes[key]] ?? value]))
        // Field markers are a presentation of the core diff too. Inspector
        // aliases are never allowed to invent a saved baseline after a split.
        const baseline = (ledger?: IfcEditLedger) => {
          const result: Record<string, string> = {}
          const products = new Set(Object.keys(fields).filter(key => !key.startsWith('set:')).map(key => Number(key.slice(0, key.indexOf(':')))))
          for (const row of ledger?.rows ?? []) if (row.kind === 'value') for (const id of row.productIDs) if (products.has(id)) result[`${id}:${row.setName ? `${row.setName}:` : ''}${row.field}`] = row.before
          return result
        }
        const savedCore = baseline(doc.ledger), originalCore = baseline(doc.originalLedger)
        if (doc.ledger && !doc.diffPending) for (const [key, value] of Object.entries(fields)) if (!key.startsWith('set:')) {
          const saved = savedCore[key] ?? value
          if (doc.savedValues[key] !== saved) fresh[key] = saved
          else delete fresh[key]
        }
        const valueVersions = changedFields.length ? { ...doc.valueVersions, ...Object.fromEntries(changedFields.map(([key]) => [key, doc.revision])) } : doc.valueVersions
        const values = changedFields.length ? { ...doc.values, ...Object.fromEntries(changedFields) } : doc.values, nextScopes = Object.keys(changedScopes).length ? { ...doc.scopes, ...changedScopes } : doc.scopes
        const originalPatches: Record<string, string> = {}
        for (const [key, value] of entries) {
          const original = key.startsWith('set:') ? doc.originalValues[key] ?? doc.originalValues[scopes[key]] ?? doc.savedValues[key] ?? value : originalCore[key] ?? value
          if (doc.originalValues[key] !== original) originalPatches[key] = original
        }
        const originalValues = Object.keys(originalPatches).length ? { ...doc.originalValues, ...originalPatches } : doc.originalValues
        const newDescriptors = Object.fromEntries(Object.entries(descriptors).filter(([key]) => !doc.descriptors[key]))

        const entry = doc.fieldHistory[doc.cursor - 1]
        const repairsEntry = entry?.revision === doc.revision && Object.entries(scopes).some(([key, value]) => (entry.inspectionProduct !== undefined ? key.startsWith(`${entry.inspectionProduct}:`) : key in entry.after) && entry.afterScopes[key] !== value)
        const fieldHistory = repairsEntry ? doc.fieldHistory.map((item, index) => index === doc.cursor - 1 ? { ...item, afterScopes: Object.fromEntries(Object.entries(nextScopes).filter(([key]) => entry.inspectionProduct !== undefined ? key.startsWith(`${entry.inspectionProduct}:`) : key in entry.after)) }  : item) : doc.fieldHistory
        if (get().displayError || repairsEntry || Object.keys(originalPatches).length || Object.keys(newDescriptors).length || Object.keys(fresh).length || changedFields.length > 0 || Object.keys(changedScopes).length) set(state => ({ displayError: '', documents: { ...state.documents, [id]: { ...doc, originalValues, descriptors: Object.keys(newDescriptors).length ? { ...doc.descriptors, ...newDescriptors } : doc.descriptors, fieldHistory, values, valueVersions, scopes: nextScopes, savedValues: Object.keys(fresh).length ? { ...doc.savedValues, ...fresh } : doc.savedValues } } }))
      },
      dismissError: () => set({ error: '', canClear: false, oom: false }),
      dismissDisplayError: () => set({ displayError: '' }),
      commit: (edits, fields, origin) => run('Applying edit…', doc => doc.model.session.commit(edits, { expectedRevision: doc.revision }), 'edit', fields, origin),
      async previewDelete(id, products) {
        const doc = get().documents[id]
        if (!doc || get().editingId !== id) throw new IfcStaleRevisionError('The selected model is no longer being edited.')
        if (!hasRawGeometryChunks(doc.model)) throw new Error('Deleting elements is unavailable for large streamed models.')
        await scenes.get(doc.model)?.indexReady
        if (!live(id, doc.model) || get().editingId !== id) throw new IfcStaleRevisionError('The selected model is no longer being edited.')
        const revision = await doc.model.session.getRevision()
        return doc.model.session.previewProductDelete(products, { expectedRevision: revision })
      },
      async deleteProducts(id, plan) {
        await get().waitForIdle()
        const doc = get().documents[id]
        if (!doc || get().editingId !== id) throw new IfcStaleRevisionError('The model changed. Review the updated deletion plan.')
        if (!hasRawGeometryChunks(doc.model)) throw new Error('Deleting elements is unavailable for large streamed models.')
        // Also check the owner directly in case an external session edit advanced it.
        if (await doc.model.session.getRevision() !== plan.revision) throw new IfcStaleRevisionError('The model changed. Review the updated deletion plan.')
        const products = plan.products.map(row => row.id)
        let stale: IfcStaleRevisionError | undefined
        const result = await run('Deleting products…', async doc => {
          try { await doc.model.session.removeProducts(products, { expectedRevision: plan.revision }) }
          catch (error) { if (error instanceof IfcStaleRevisionError) stale = error; throw error }
          return { change: await doc.model.session.getChangeSummary() }
        }, 'edit', {}, undefined, false, undefined, false, undefined, undefined, 'only this', {
          label: `Delete ${products.length} product${products.length === 1 ? '' : 's'}`,
          availability: () => ({ ids: [...new Set([...products, ...plan.removed.rows.map(row => row.id)])].map(Number).filter(Number.isSafeInteger), available: false }),
        })
        if (stale) { get().dismissError(); throw stale }
        return result
      },
      createWall: (input, op) => author('Draw wall', op, () => op.model.session.createWall(input, { expectedRevision: op.revision }), { category: 'IFCWALL', storeyId: Number(input.storeyId) }),
      placeHostedWindow: (input, storeyId, op) => author('Place window', op, () => op.model.session.placeHostedWindow(input, { expectedRevision: op.revision }), { category: 'IFCWINDOW', storeyId }),
      updateWall: (input, op) => author('Update wall', op, () => op.model.session.updateWall(input, { expectedRevision: op.revision })),
      updateHostedWindow: (input, op) => author('Update window', op, () => op.model.session.updateHostedWindow(input, { expectedRevision: op.revision })),
      async createProduct(id, product) {
        const model = get().documents[id]?.model
        if (!model || get().editingId !== id) return false
        if (!hasRawGeometryChunks(model)) {
          set({ error: '3D geometry editing is unavailable for large streamed models.' })
          return false
        }
        const first = model.instances.length === 0
        let created: bigint | undefined
        return run('Creating product…', async doc => {
          created = await model.session.createPlacedProduct(product, { expectedRevision: doc.revision })
          return { change: await model.session.getChangeSummary() }
        }, 'edit', {}, undefined, false, undefined, false, undefined, undefined, 'only this', {
          label: `Create ${product.name}`,
          availability: () => ({ ids: created === undefined ? [] : [Number(created)], available: true }),
          after: () => {
            if (created === undefined || !Number.isSafeInteger(Number(created))) return
            const target = { modelId: id, expressID: Number(created) }
            if (first) workspace.getState().selectAndFocus(target)
            else workspace.getState().select(target)
          },
        })
      },
      async importGeometry(id, revision, request) {
        const document = get().documents[id]
        if (get().editingId !== id || document?.revision !== revision) throw new IfcStaleRevisionError('Reopen the preview for the current revision.')
        if (!hasRawGeometryChunks(document.model)) throw new Error('Geometry import and replacement are unavailable for large streamed models.')
        const placing = 'storeyId' in request
        const first = document.model.instances.length === 0
        let ids: number[] = []
        return run(placing ? 'Importing geometry…' : 'Replacing geometry…', async doc => {
          // The preview retains its typed arrays until success, including after a refused write.
          const options = { expectedRevision: revision, transferBuffers: true }
          const result = placing
            ? await doc.model.session.placeGeometry(structuredClone(request), options)
            : await doc.model.session.replaceProductGeometry(structuredClone(request), options)
          ids = Array.from(result.productIds, Number)
          const change = await doc.model.session.getChangeSummary().catch(() => ({
            revision: Number(result.revision), geometryChanged: true, semanticsChanged: true, touchedIDs: ids,
          }))
          return { change }
        }, 'edit', {}, undefined, false, undefined, false, undefined, undefined, 'only this', {
          label: placing ? `Import ${request.name}` : 'Replace geometry',
          // Replacing a body leaves the target available on both undo and redo.
          availability: () => ({ ids: placing ? ids : [], available: true }),
          after: () => {
            if (!placing || !ids.length || get().editingId !== id || workspace.getState().activeModelId !== id) return
            const target = { modelId: id, expressID: ids[0] }
            if (first) workspace.getState().selectAndFocus(target)
            else workspace.getState().select(target)
          },
        })
      },
      async refreshScene(id) {
        const doc = get().documents[id]
        if (!doc || get().busy || doc.model.sceneStatus?.kind === 'updating') return
        await scenes.get(doc.model)?.refresh(BigInt(doc.revision))
        if (get().documents[id]?.revision === doc.revision && doc.model.sceneStatus?.kind === 'current') {
          set(state => ({ documents: { ...state.documents, [id]: { ...state.documents[id], geometryStale: false } } }))
        }
      },
      property: (edits, fields, origin, source) => run('Applying value…', doc => doc.model.session.setPropertyValues(edits, { expectedRevision: doc.revision }), 'edit', fields, origin, true, edits[0]?.products[0] === undefined ? undefined : Number(edits[0].products[0]), false, edits[0]?.propertySet === undefined ? undefined : { set: Number(edits[0].propertySet), source, sharedDefinition: edits[0].scope === 'shared-definition' }),
      removeAddedSet: (set, fields, product) => run('Reverting added property set…', doc => doc.model.session.removeAddedPropertySet(set, { expectedRevision: doc.revision }), 'edit', fields, undefined, false, product, false, { set, sharedDefinition: false }),
      addSet: request => run('Adding property set…', doc => doc.model.session.addPropertySet({ ...request, expectedRevision: doc.revision }).catch(error => {
        throw request.products.length > 1 ? bulkRefusal(error, request.products.map(Number)) : error
      }), 'edit', Object.fromEntries(request.products.flatMap(id => request.properties.map(property => [editFieldKey(Number(id), `${request.name}:${property.name}`), editValueKey(property.value)]))), undefined, true, request.products.length > 1 ? undefined : Number(request.products[0]), true, undefined, request),
      undo: () => run('Undoing…', doc => replay(doc, 'undo', doc.fieldHistory[doc.cursor - 1]?.steps ?? 1), 'undo'),
      redo: () => run('Redoing…', doc => replay(doc, 'redo', doc.fieldHistory[doc.cursor]?.steps ?? 1), 'redo'),
      clearHistory: () => run('Clearing undo history…', async doc => {
        if (!(await doc.model.session.canClearHistory()).fits) throw new Error('This model is too large to clear undo history in the browser.')
        return doc.model.session.clearHistory({ expectedRevision: doc.revision })
      }, 'clear'),
      async refreshLedger(id) {
        const doc = get().documents[id]
        if (!doc || get().busy) return
        set({ busy: 'Refreshing core changes…' })
        try {
          const { saved: ledger, original: originalLedger, revision } = await readLedgers(doc)
          if (!live(id, doc.model)) return
          if (revision !== get().documents[id]?.revision) throw new Error('The model changed while refreshing changes. Try again.')
          set(state => ({ documents: { ...state.documents, [id]: { ...state.documents[id], ledger, originalLedger, diffPending: false } } }))
        } catch (error) { await fail(error, doc) }
        finally { set({ busy: '' }) }
      },
      async stampHeader(id, stamp, expectedRevision) {
        // Pinned to the export's model and reviewed revision (B3): never the
        // editing id or current revision read at call time.
        const doc = get().documents[id]
        if (!doc || get().editingId !== id || !live(id, doc.model)) throw new Error('This model is no longer being edited.')
        if (doc.revision !== expectedRevision) throw new Error('The model changed after you reviewed it (stale revision).')
        const token = ++nextToken; tokens.set(token, false)
        const applied = await run('Stamping file header…', async current => {
          await current.model.session.stampHeader(stamp, { expectedRevision })
          return { change: await current.model.session.getChangeSummary() }
        }, 'edit', {}, { id, model: doc.model, revision: expectedRevision, token })
        const after = get().documents[id]
        if (!applied || !after || after.revision === expectedRevision) throw new Error(get().error || 'The file header could not be stamped.')
        // Label only the entry this stamp created, never an earlier edit's.
        if (after.cursor > 0 && after.fieldHistory[after.cursor - 1]?.revision === after.revision) {
          const fieldHistory = after.fieldHistory.map((entry, index) => index === after.cursor - 1 ? { ...entry, label: HEADER_STAMP_LABEL } : entry)
          set(state => ({ documents: { ...state.documents, [id]: { ...state.documents[id], fieldHistory } } }))
        }
        return after.revision
      },
      async markExportSaved(model, revision) {
        const id = Object.keys(get().documents).find(key => get().documents[key].model === model)
        const doc = id ? get().documents[id] : undefined
        if (!id || !doc || doc.revision !== revision || !live(id, model)) return
        const savedValues = { ...doc.savedValues, ...doc.values }
        for (const [key, scope] of Object.entries(doc.scopes)) if (scope in doc.values && (doc.valueVersions[scope] ?? -1) > (doc.valueVersions[key] ?? -1)) savedValues[key] = doc.values[scope]
        const savedHistory = doc.history.slice(0, doc.cursor)
        // The acknowledgement already moved the core's saved point; publish it
        // before the follow-up ledger read so the panel never shows it dirty.
        set(state => ({ documents: { ...state.documents, [id]: { ...state.documents[id], savedHistory, savedValues, savedAt: { time: new Date().toISOString() }, diffPending: true } } }))
        try {
          const ledger = await model.session.getEditLedger('saved')
          const originalLedger = ledger.baselineRevision === 0 ? { ...ledger, baseline: 'original' as const } : await model.session.getEditLedger('original')
          if (live(id, model) && get().documents[id]?.revision === ledger.revision) set(state => ({ documents: { ...state.documents, [id]: { ...state.documents[id], ledger, originalLedger, diffPending: false } } }))
        } catch { /* The ledger stays pending; Refresh reads it again. */ }
      },
    }
  })
  workspace.getState().setDiscardGuard(async ids => {
    if (!await flushEditDrafts()) return false
    await activeWork
    const current = store.getState()
    // Only unsaved work asks: an open document alone is not an edit (no edit mode).
    const affected = ids.filter(id => current.documents[id] && hasUnsavedWork(current.documents[id]))
    if (!affected.length) return true
    return new Promise<boolean>(resolve => store.setState({ discard: { names: affected.map(id => current.documents[id].model.name).join(', '), resolve } }))
  })
  workspace.subscribe(state => {
    const current = store.getState()
    const documents = Object.fromEntries(Object.entries(current.documents).filter(([id, doc]) => state.models.some(entry => entry.id === id && entry.model === doc.model)))
    const { editingId } = target(documents)
    if (Object.keys(documents).length !== Object.keys(current.documents).length || current.editingId !== editingId) store.setState({ documents, editingId })
    const selection = state.primarySelection
    if (selection && selection.modelId === store.getState().editingId && documents[selection.modelId] && !store.getState().committing) void store.getState().inspect(selection.modelId, selection.expressID).catch(() => {})
  })
  return store
}
export const editStore = createEditStore(viewerStore)

export const useEditStore = <T,>(selector: (state: EditStore) => T) => useStore(editStore, selector)
/** Unsaved records across the open models, shown or hidden, other than `except`. */
export const useUnsaved = (except: string | null = null) =>
  useEditStore(state => Object.entries(state.documents).reduce((sum, [id, doc]) => id === except ? sum : sum + unsavedChanges(doc), 0))
