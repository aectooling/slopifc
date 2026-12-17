import {byogEditor, type IfcByogEditor} from './byog-editor.js'
import { requireEditTarget, requireEditableType, attributeDescriptor, targetContext, validateAttributeInput, validateEditInput, editSchema, isSchemaSubtype } from './edit-validation.js'
import { checkExpectedRevision, copyMutationOptions, createNamedEditor, type IfcMutationOptions, type IfcNamedEditor } from './named-editor.js'
import type { IfcEntityStore } from './entities.types.js'
import { copyArray, copyBytes, copyEditValue, copyText, editEntityId, encodeEditValue, validateEditString, type EditValue } from '../abi/edit-values.js'
import type { IfcAttributeEdit, IfcDeleteTarget } from '../snapshot/editing.types.js'
import { builderAbortReason, type WasmRawApi } from '../abi/raw-api.js'
import { attributeBatchFailure, editErrorContext, IfcAbiError, IfcClosedModelError, IfcEnvironmentError, IfcError, IfcInvalidArgumentError, IfcInvalidStateError, IfcOutOfMemoryError, IfcStaleRevisionError, namedEditError, type IfcEditErrorDetails } from '../errors.js'
import { abortReason, copyPrepareDeleteIndexOptions, DELETE_INDEX_CHUNK_ROWS, isPromiseLike, notifyObserver, type IfcDeleteIndexBudget, type IfcDeleteIndexInfo, type IfcPrepareDeleteIndexOptions } from './delete-index.js'
import { copyPlacedProduct, encodeBootstrap, encodeHeaderStamp, encodePlacedProduct, encodeStoreys, type IfcAddStoreysOptions, type IfcBootstrapOptions, type IfcBootstrapResult, type IfcDeletePlanRow, type IfcHeaderStamp, type IfcPlacedProduct, type IfcProductDeletePlan, type IfcStorey } from './authoring.js'
import type { IfcTriangleMeshColumns, IfcTriangleMeshOptions, IfcTriangleMeshResult } from './triangle-meshes.js'
import { copyMappedItemColumns, copyProductColumns, copySweptSolidColumns, encodeProductNames, productEntropyBytes, type IfcBuilderOptions, type IfcMappedItemColumns, type IfcMappedItemResult, type IfcProductColumns, type IfcProductResult, type IfcSweptSolidColumns, type IfcSweptSolidResult } from './builders.js'
import { brepEncoding, copyAnalyticBrepColumns, type IfcAnalyticBrepColumns, type IfcAnalyticBrepOptions, type IfcAnalyticBrepResult } from './builders.js'
export type { EditValue } from '../abi/edit-values.js'
/** @deprecated Use only-this or shared. Retained for existing viewer clients. */
export type IfcLegacyPropertyScope = 'products' | 'shared-definition'
export type IfcPropertyScope = 'only-this' | 'shared' | IfcLegacyPropertyScope
export type IfcOwnerHistory = bigint | number | { user: bigint | number; application: bigint | number; timestamp: bigint }
export type IfcSingleValueProperty = { name: string; value: EditValue }
export type IfcAddPropertySet = IfcMutationOptions & {
  products: readonly (bigint | number)[]
  name: string
  properties: readonly IfcSingleValueProperty[]
  ownerHistory?: IfcOwnerHistory
  /** Two independent 128-bit values (set and relationship). Default: crypto.getRandomValues. */
  randomBytes?: Uint8Array
}
export type IfcPropertyEdit = IfcMutationOptions & {
  products: readonly (bigint | number)[]
  propertySet: bigint | number
  property: bigint | number
  /** Add this missing single-value property to propertySet atomically. Internal named create path. */
  createName?: string
  value: EditValue
  /** Explicitly opt in to changing the existing IFC wrapper type; must match value.name. */
  valueType?: string
  /** Product scope refuses unnamed inherited sets (UnnamedInheritedPropertySet). Shared-definition stays allowed. */
  scope?: IfcPropertyScope
  /** Fallback when a source set has no OwnerHistory (required for IFC2X3 splits). */
  ownerHistory?: IfcOwnerHistory
}
export type IfcRelationshipMembershipEdit = { relationship: bigint | number; add?: readonly (bigint | number)[]; remove?: readonly (bigint | number)[] }
export type IfcReferenceIndexInfo = import('../abi/raw-api.types.js').RawEditIndexInfo
export type IfcDeleteOptions = IfcMutationOptions & {
  /** Observe the automatic delete-index build that this delete starts, until it
   * is ready or pauses. A build already running keeps its own observer. Read
   * once, before the delete. */
  onIndexProgress?: (info: IfcDeleteIndexInfo) => void
}
import { bimEditor, type IfcBimEditor } from './bim-authoring.js'
export interface IfcPropertyEditor extends IfcNamedEditor, IfcBimEditor, IfcByogEditor {
  /** Create a project, units, contexts and an optional spatial tree in one transaction. */
  bootstrap(options: IfcBootstrapOptions): IfcBootstrapResult
  /** Append storeys to an existing IfcBuilding and return their Express IDs in input order. */
  addStoreys(building: bigint | number, storeys: readonly IfcStorey[], options?: IfcAddStoreysOptions): BigUint64Array
  /** Stage geometry, occurrence and containment in a single transaction. */
  createPlacedProduct(product: IfcPlacedProduct, options?: IfcMutationOptions): bigint
  /** Preview an atomic, schema-aware deletion without publishing it. */
  previewProductDelete(ids: readonly (number | bigint)[], options?: IfcMutationOptions): IfcProductDeletePlan
  /** Remove the selected products and safely unlink their dependencies. */
  removeProducts(ids: readonly (number | bigint)[], options?: IfcMutationOptions): bigint
  /** Append a batch of geometry representation items in one undoable transaction. */
  addTriangleMeshes(columns: IfcTriangleMeshColumns, options?: IfcTriangleMeshOptions): IfcTriangleMeshResult
  /** Append extruded or revolved parametric-profile solids, one per row, in one undoable transaction. */
  addSweptSolids(columns: IfcSweptSolidColumns, options?: IfcBuilderOptions): IfcSweptSolidResult
  /** Append placed element occurrences with Body representations and spatial containment in one undoable transaction. */
  addProducts(columns: IfcProductColumns, options?: IfcBuilderOptions): IfcProductResult
  /** Append one representation map and one mapped item per transform in one undoable transaction. */
  addMappedItems(columns: IfcMappedItemColumns, options?: IfcBuilderOptions): IfcMappedItemResult
  addAnalyticBreps(columns: IfcAnalyticBrepColumns, options?: IfcAnalyticBrepOptions): IfcAnalyticBrepResult
  /** Update the FILE_NAME timestamp, authors and originating system in one transaction. */
  stampHeader(stamp: IfcHeaderStamp, options?: IfcMutationOptions): void
  /** Resolve an existing OwnerHistory ID or create/reuse one for the given user and application. */
  ensureOwnerHistory(request: IfcOwnerHistory, options?: IfcMutationOptions): bigint
  /** Net record, attribute and header differences from the original or last acknowledged save. */
  diff(baseline?: import('./edit-diff.js').IfcDiffBaseline): import('./edit-diff.js').IfcEditDiff
  /** Current reverse references, maintained by commit/undo/redo. property -> sets;
   * set -> owning relationship/type-object IDs (not products); type -> products;
   * product -> property-relationship IDs; assigned-type -> type-object IDs. ID 0 primes it. */
  referenceOwners(id: number | bigint, kind: 'property' | 'set' | 'type' | 'product' | 'assigned-type'): bigint[]
  /** Current visible-user count without materializing IDs in JavaScript. */
  visiblePropertyUserCount(set: number | bigint, property: number | bigint): number
  visiblePropertyUsers(set: number | bigint, property: number | bigint): bigint[]
  /** Atomically replace indexed attributes without geometry preparation; returns a bigint revision. Wrapper conversions use setPropertyValue with valueType. */
  commit(edits: readonly IfcAttributeEdit[], options?: IfcMutationOptions): bigint
  /** Delete one or more live entities in one undo step. Throws an IfcError with code `entity_referenced` if any surviving entity references a target. Returns the new revision. */
  deleteEntities(target: IfcDeleteTarget, options?: IfcDeleteOptions): bigint
  /** Build the complete base index used for delete checks, in chunks. A throw from
   * `onProgress`, or a promise returned from it, cancels a build that is not yet ready. */
  prepareDeleteIndex(options?: IfcPrepareDeleteIndexOptions): IfcDeleteIndexInfo
  /** Run one bounded chunk of an explicit build, for hosts that schedule their own work. */
  advanceDeleteIndex(budget?: IfcDeleteIndexBudget): IfcDeleteIndexInfo
  /** Discard a build in progress. A ready index is kept. */
  cancelDeleteIndex(): IfcDeleteIndexInfo
  /** Return the delete index's pages. Automatic builds stay off until the next explicit prepare. */
  releaseDeleteIndex(): IfcDeleteIndexInfo
  getDeleteIndexInfo(): IfcDeleteIndexInfo
  /** Optional eager build; helpers prepare lazily. Zero means no retained-byte cap. */
  prepareReferenceIndex(capBytes?: bigint): void
  /** Return index pages to the edit pool and use exact scans until prepared again. */
  releaseReferenceIndex(): void
  /** Inspect retained reference-index pages and scan counters. */
  getReferenceIndexInfo(): IfcReferenceIndexInfo
  /** Encode 128 random bits as an IFC GlobalId; defaults to crypto.getRandomValues. */
  generateGlobalId(randomBytes?: Uint8Array): string
  /** Add/remove occurrence membership in one atomic transaction. */
  updateRelationshipMembers(requests: readonly IfcRelationshipMembershipEdit[], options?: IfcMutationOptions): void
  /** Each call is one transaction and one undo entry. Returns the resulting set ID. */
  addPropertySet(request: IfcAddPropertySet): bigint
  /** Remove an occurrence set added since the saved baseline, including its private
   * single-value properties and added relationships. Refuses existing/shared records.
   * One atomic, undoable transaction; later unrelated edits are preserved. */
  removeAddedPropertySet(set: bigint | number, options?: IfcMutationOptions): bigint
  /** Edit one scalar, defaulting to isolation of the selected products. Preserves its wrapper type. */
  setPropertyValue(request: IfcPropertyEdit, randomBytes?: Uint8Array, options?: IfcMutationOptions): bigint
  /** One transaction; relationship membership rewrites coalesce. Returns the last resulting set. */
  setPropertyValues(requests: readonly IfcPropertyEdit[], randomBytes?: Uint8Array, options?: IfcMutationOptions): bigint
  /** Undo one transaction; returns the new monotonic bigint revision. */
  undo(options?: IfcMutationOptions): bigint
  /** Redo one transaction; returns the new monotonic bigint revision. */
  redo(options?: IfcMutationOptions): bigint
  /** Estimate whether history can be reclaimed without changing content. */
  canClearHistory(): import('../snapshot/editing.types.js').IfcClearHistoryPreflight
  /** Reclaims history, preserving content revision and unsaved state. */
  clearHistory(options?: IfcMutationOptions): bigint
  /** Read the current monotonic bigint revision. */
  getRevision(): bigint
  /** Copy bytes and retain a revision token. Persist bytes before markSaved; always releaseSave.
   * The token names an issuer the SDK draws for this save; callers cannot choose it. */
  saveBuffered(options?: IfcMutationOptions): import('../abi/raw-api.types.js').RawEditBufferedSave
  /** Acknowledge successful persistence. Rejects tokens from another revision,
   * and any token this editor did not issue (another session's, or a bare id). */
  markSaved(token: number, options?: IfcMutationOptions): void
  /** Release save storage without acknowledging persistence. True if released;
   * false if no longer active or issued by another session. A bare id is refused. */
  releaseSave(token: number): boolean
  /**
   * M5 pull save: pin the current revision and deliver its bytes in chunks of
   * at most `chunkSize`. Persist each chunk from nextSaveChunk, then
   * acceptSaveChunk; accepting the final chunk acknowledges the save (as
   * markSaved does), so hold it until the destination has closed. A newer
   * revision makes the save fail instead. cancelSave abandons delivery without
   * acknowledging; always releaseSave the token.
   * The token names an issuer the SDK draws for this pull (callers cannot
   * choose it), so another model's or session's token is never taken for
   * this pull: saveState answers `foreign`, the other calls refuse it.
   */
  beginSave(chunkSize: number, options?: IfcMutationOptions): IfcPullSave
  /** The next chunk, or undefined once every byte was delivered and accepted. */
  nextSaveChunk(token: number): Uint8Array | undefined
  /** Accept the pending chunk. True when it was the final one and the revision is now saved. */
  acceptSaveChunk(token: number): boolean
  /** Abandon delivery without acknowledging; the token still needs releaseSave. */
  cancelSave(token: number): void
  /** Where this pull save is, read without changing it; see IfcPullSaveState.
   * A released or superseded token reads as `released` (the raw ABI returns
   * invalid_argument for it); another issuer's token as `foreign`. */
  saveState(token: number): IfcPullSaveState
  /** Owned bytes; saving does not clear history. */
  save(options?: IfcMutationOptions): Uint8Array
}
/**
 * A pull save's state (`saveState`). `pending`: a chunk awaits acceptance (a
 * held final acceptance has not landed). `complete`: the final acceptance
 * landed and the revision was saved. `failed`: a newer revision or storage
 * change refused the pull; it can never complete. `cancelled` / `disposed`:
 * abandoned or closed. `released`: the token was released or superseded by a
 * newer beginSave; the SDK maps the raw ABI's invalid_argument for such a
 * token to `released`. `foreign`: the token was issued by another session or
 * owner, whose token number can equal this pull's; it says nothing about
 * this pull. Unlike nextSaveChunk, whose refusals share one error code,
 * this tells a pending acceptance from a failed one.
 */
export type IfcPullSaveState = 'ready' | 'pending' | 'complete' | 'cancelled' | 'disposed' | 'failed' | 'released' | 'foreign'
const PULL_SAVE_STATES: readonly (IfcPullSaveState | undefined)[] = [undefined, 'ready', 'pending', 'complete', 'cancelled', 'disposed', 'failed', 'foreign']
/** Save tokens (pull and buffered) are `owner * 2^32 + id`: the native id is
 * per WASM instance, so two sessions can both issue id 1; the issuer tells
 * them apart. The SDK never accepts a bare id. */
const PULL_ID_SPAN = 2 ** 32
const PULL_OWNER_LIMIT = 2 ** 21
// One counter per JavaScript realm, shared by every copy of the SDK loaded in
// it (two installed versions, or two bundles): it lives on globalThis under a
// registered symbol, not in this module. A worker is its own realm, so the
// worker runs each save under the owner its caller drew (withCallerSaveOwner).
const SAVE_OWNER_KEY = Symbol.for('slopifc.saveOwner.v1')
const saveOwners = ((globalThis as Record<symbol, { next: number } | undefined>)[SAVE_OWNER_KEY] ??= { next: 1 })
/** Set only inside withCallerSaveOwner, for the one save it runs. */
let callerOwner: number | undefined
/**
 * Internal to the SDK (the package exports map does not expose this module):
 * run one saveBuffered or beginSave under an owner drawn in the calling
 * realm. The worker uses it for the owner its session sent; no public option
 * lets a caller choose an owner, so two models never share one.
 */
export function withCallerSaveOwner<T>(owner: number, run: () => T): T {
  if (!Number.isInteger(owner) || owner < 1 || owner >= PULL_OWNER_LIMIT) throw new IfcInvalidArgumentError('A save needs the owner its caller drew.')
  const previous = callerOwner
  callerOwner = owner
  try { return run() } finally { callerOwner = previous }
}
/** A new save issuer (pull or buffered), unique in this JavaScript realm,
 * across every SDK copy loaded in it. Sessions draw one per save on the
 * calling side, so worker and local tokens never collide. */
export function allocatePullOwner(): number {
  if (!Number.isSafeInteger(saveOwners.next) || saveOwners.next < 1 || saveOwners.next >= PULL_OWNER_LIMIT) throw new IfcInvalidStateError('Too many saves in this page. Reload it to save again.')
  return saveOwners.next++
}
/** A pinned pull save (`beginSave`). */
export interface IfcPullSave {
  /** Opaque: names this pull and the session that began it. */
  token: number
  /** Every byte the save delivers, fixed when it began. */
  byteLength: number
  /** The pinned content revision. */
  contentRevision: bigint
}

/** A builder's signal: refuse an aborted one before staging. */
function builderSignal(options?: { readonly signal?: AbortSignal }): AbortSignal | undefined {
  const signal = options?.signal
  if (signal === undefined) return undefined
  if (signal.aborted) throw builderAbortReason(signal)
  return signal
}

function randomPool(length: number, supplied?: Uint8Array): Extract<EditValue, { kind: 'binary' }> {
  const bytes = supplied === undefined ? new Uint8Array(length) : copyBytes(supplied, 'randomBytes')
  if (supplied === undefined && length > 0) {
    const crypto = globalThis.crypto
    if (typeof crypto?.getRandomValues !== 'function') {
      throw Object.assign(new IfcEnvironmentError('Host crypto.getRandomValues is unavailable. Supply randomBytes explicitly.'), {
        code: 'missing_entropy' as const, requiredRandomBytes: length,
      })
    }
    for (let offset = 0; offset < bytes.length; offset += 65536) crypto.getRandomValues(bytes.subarray(offset, offset + 65536))
  }
  return { kind: 'binary', bytes, bitLength: BigInt(bytes.length * 8) }
}
function entropy(length: number, input?: Uint8Array, exact = true) {
  // Copy once from internal slots before reading the length (subclasses can't fake it).
  const supplied = input === undefined ? undefined : copyBytes(input, 'randomBytes')
  if (supplied !== undefined) {
    if (exact && supplied.length < length) namedEditError('insufficient_entropy', `Need at least ${length} random bytes`,
      { requiredRandomBytes: length }, 'Supply the requested number of random bytes or omit randomBytes for automatic entropy.')
    if (exact ? supplied.length !== length : supplied.length % 16 !== 0) throw new IfcInvalidArgumentError(`expected ${length} random bytes`)
  }
  return randomPool(length, supplied)
}
const list = (values: readonly EditValue[]): EditValue => ({ kind: 'list', values })
const ref = (expressID: bigint | number): EditValue => ({ kind: 'ref', expressID: editEntityId(expressID) })
const products = (ids: readonly (bigint | number)[]) => list(ids.map(ref))
function history(owner: IfcOwnerHistory | undefined): EditValue {
  try {
    if (owner === undefined) return { kind: 'omitted' }
    if (typeof owner !== 'object') return ref(owner)
    try { encodeEditValue({ kind: 'integer', value: owner.timestamp }) }
    catch (error) { return editErrorContext(error, { attributeName: 'OwnerHistory.timestamp', expectedType: 'INTEGER' }) }
    return list([ref(owner.user), ref(owner.application), { kind: 'integer', value: owner.timestamp }])
  } catch (error) { return editErrorContext(error, { attributeName: 'OwnerHistory' }) }
}
function copyOwnerHistory(owner?: IfcOwnerHistory): IfcOwnerHistory | undefined {
  if (typeof owner !== 'object' || owner === null) return owner
  return { user: owner.user, application: owner.application, timestamp: owner.timestamp }
}

export function copyPropertyEdits(requests: readonly IfcPropertyEdit[]): IfcPropertyEdit[] {
  const batch = copyArray(requests, request => ({ request, options: copyMutationOptions(request) }))
  return batch.map(({ request, options }) => {
    const { propertySet, property, products, value, createName, valueType, scope, ownerHistory } = request
    return {
      ...options, propertySet, property, products: copyArray(products), value: copyEditValue(value),
      ...(createName === undefined ? {} : { createName }),
      ...(valueType === undefined ? {} : { valueType }),
      ...(scope === undefined ? {} : { scope }),
      ...(ownerHistory === undefined ? {} : { ownerHistory: copyOwnerHistory(ownerHistory)! }),
    }
  })
}

export function copyAddPropertySet(request: IfcAddPropertySet): IfcAddPropertySet {
  const options = copyMutationOptions(request)
  const { products, name, properties, ownerHistory, randomBytes } = request
  return {
    ...options, products: copyArray(products), name: copyText(name) as string,
    properties: copyArray(properties, property => ({ name: copyText(property.name) as string, value: copyEditValue(property.value) })),
    ...(ownerHistory === undefined ? {} : { ownerHistory: copyOwnerHistory(ownerHistory)! }),
    ...(randomBytes === undefined ? {} : { randomBytes: copyBytes(randomBytes, 'randomBytes') }),
  }
}

/** Stateless adapter: revision/history/ownership live in Zig. */
export function createPropertyEditor(raw: () => WasmRawApi, handle: number, assertEditable: () => void, changed: (relocated?: boolean, operation?: 'propertyValues' | 'undo' | 'redo' | 'clearHistory') => void = () => {}, context?: () => { entities: IfcEntityStore; schema: string }): IfcPropertyEditor {
  let publishing = false
  // Automatic delete-index preparation runs one chunk per timer tick. An
  // explicit build owns the core builder; automatic steps then do nothing.
  let automaticTimer = false
  // The observer of the delete that started the current run of ticks. A run
  // ends when the build is ready or a tick stops; the next one starts fresh.
  let automaticObserver: ((info: IfcDeleteIndexInfo) => void) | undefined
  const endAutomatic = () => { automaticObserver = undefined }
  const advanceAutomatic = () => {
    automaticTimer = false
    let info: IfcDeleteIndexInfo
    try {
      assertEditable()
      info = raw().editDeleteIndex(handle, 3, {}, DELETE_INDEX_CHUNK_ROWS)
    } catch (error) {
      // The core defers a refused automatic build itself. Any other failure
      // is transient (an open geometry iterator) or final (a closed model).
      // Neither switches preparation off; the next delete scan re-arms it.
      if (error instanceof IfcOutOfMemoryError) {
        try { notifyObserver(automaticObserver, raw().editDeleteIndex(handle, 0)) } catch { /* Model closed. */ }
      }
      endAutomatic()
      return
    }
    // Not due, or an explicit build owns the builder.
    if (!info.automatic) return endAutomatic()
    notifyObserver(automaticObserver, info)
    if (info.phase === 'ready') return endAutomatic()
    automaticTimer = true
    setTimeout(advanceAutomatic, 0)
  }
  const scheduleDeleteIndex = (observer: IfcDeleteOptions['onIndexProgress']) => {
    try {
      if (automaticTimer) return
      const active = raw()
      if (!active.editDeleteIndexSupported() || !active.editDeleteIndex(handle, 0).automaticDue) return
      automaticObserver = observer
      automaticTimer = true
      setTimeout(advanceAutomatic, 0)
    } catch { /* An optional cache never changes a delete result. */ }
  }
  const cancelDeleteIndex = () => {
    try { assertEditable(); raw().editDeleteIndex(handle, 2) } catch { /* The callback may have closed the model. */ }
  }
  const assertIdle = () => {
    if (publishing) throw new IfcInvalidStateError('another edit mutation is in progress')
  }
  const check = (options: IfcMutationOptions) => {
    if (options.expectedRevision !== undefined) checkExpectedRevision(raw().editRevision(handle), options)
  }
  const publish = <T>(options: IfcMutationOptions, operation: () => T): T => {
    assertIdle()
    assertEditable()
    publishing = true
    try { check(options); return operation() }
    finally { publishing = false }
  }
  const productTypeValidity = new Map<number, boolean>()
  const checkProducts = (ids: readonly (number | bigint)[], requestIndex?: number) => {
    const info = context?.()
    if (!info) {
      for (let productIndex = 0; productIndex < ids.length; productIndex += 1) {
        try { editEntityId(ids[productIndex]!) }
        catch (error) { editErrorContext(error, { requestIndex, productIndex }) }
      }
      return
    }
    const active = raw()
    const table = editSchema(info.schema)
    for (let productIndex = 0; productIndex < ids.length; productIndex += 1) {
      const rawId = ids[productIndex]!
      try {
        const id = editEntityId(rawId)
        const row = active.entityIndexForExpressID(handle, id)
        if (row === undefined) {
          requireEditTarget(info, rawId, 'IFCPRODUCT')
          continue
        }
        const typeID = active.entityTypeID(handle, row)
        let valid = productTypeValidity.get(typeID)
        if (valid === undefined) {
          const actualUpper = active.typeName(handle, typeID).toUpperCase()
          valid = (!table || Boolean(table.entities[actualUpper])) && isSchemaSubtype(table, actualUpper, 'IFCPRODUCT')
          productTypeValidity.set(typeID, valid)
        }
        if (!valid) requireEditTarget(info, rawId, 'IFCPRODUCT')
      } catch (error) {
        editErrorContext(error, { requestIndex, productIndex })
      }
    }
  }
  const pulls = new Map<number, { byteLength: number; delivered: number }>()
  /** Owners this editor issued tokens under (saveBuffered and beginSave). A
   * token naming any other owner is foreign here, whatever its native id. */
  const issued = new Set<number>()
  /** The live buffered save's token: replaced by the next saveBuffered or
   * save(), cleared by its release. markSaved accepts only this token. */
  let currentBuffered: number | undefined
  /** Only an owner-encoded token from saveBuffered() or beginSave(): never a bare id. */
  const saveToken = (token: number, from = 'saveBuffered() or beginSave()') => {
    if (!Number.isSafeInteger(token) || token < PULL_ID_SPAN || token % PULL_ID_SPAN === 0) throw new IfcInvalidArgumentError(`Save token must be a token returned by ${from}, not a bare native id.`)
    return token
  }
  const pullToken = (token: number) => saveToken(token, 'beginSave()')
  const pullParts = (token: number) => ({ id: token % PULL_ID_SPAN, owner: BigInt(Math.floor(token / PULL_ID_SPAN)) })
  const foreign = (token: number) => !issued.has(Math.floor(token / PULL_ID_SPAN))
  const foreignError = (token: number, action: string) => new IfcInvalidStateError(`Cannot ${action} save token ${token}: another session or owner issued it. Recovery: use the token from this session's saveBuffered() or beginSave().`)
  /** The core's state for this token and issuer; `released` for an inactive token. */
  const pullState = (token: number): IfcPullSaveState => {
    if (foreign(token)) return 'foreign'
    const { id, owner } = pullParts(token)
    let code: number
    try { code = raw().editSaveState(handle, id, owner) }
    catch (error) { if (invalidSaveToken(error)) return 'released'; throw error }
    const state = PULL_SAVE_STATES[code]
    if (state === undefined) throw new IfcInvalidStateError(`Unknown pull save state ${code}.`)
    return state
  }
  /** The core refused this token for its issuer: name a foreign one as such. */
  const ownedPullFailure = (error: unknown, token: number, action: string): never => {
    if (invalidSaveToken(error) && pullState(token) === 'foreign') throw foreignError(token, action)
    return pullFailure(error, token, action)
  }
  /** Refuse another owner's token before the core sees it; the core checks too. */
  const ownToken = (token: number, action: string) => {
    if (foreign(token)) throw foreignError(token, action)
    return pullParts(token)
  }
  /** The SDK's owner for a new save: the caller realm's (worker), else a new one here. */
  const drawOwner = () => {
    const issuer = callerOwner ?? allocatePullOwner()
    callerOwner = undefined
    issued.add(issuer)
    return issuer
  }
  const invalidSaveToken = (error: unknown) => error instanceof IfcError && /InvalidSaveToken|invalid buffered save token|invalid save token/i.test(error.message)
  const saveTokenFailure = (error: unknown, token: number, action: string): never => {
    if (error instanceof IfcError && error.code === 'stale_revision') throw new IfcStaleRevisionError(`Cannot ${action} save token ${token}: it belongs to an older content revision or storage generation. Recovery: To save again, call saveBuffered(), persist the current bytes, then markSaved(newToken); release the token in finally.`)
    if (invalidSaveToken(error)) throw new IfcInvalidStateError(`Cannot ${action} save token ${token}: it has already been released or superseded by another buffered save. Recovery: Discard this token. Serialize saveBuffered(), persist bytes, markSaved(token), then releaseSave(token) once in finally.`)
    throw error
  }
  /** A pull pinned to an older revision or storage is stale; other refusals keep saveTokenFailure's mapping. */
  const pullFailure = (error: unknown, token: number, action: string): never => {
    if (error instanceof IfcError && /RevisionChanged|StorageChanged/.test(error.message)) throw new IfcStaleRevisionError(`Cannot ${action} pull save ${token}: the model changed after it began. Recovery: release this token, then beginSave() again for the current revision.`)
    return saveTokenFailure(error, token, action)
  }
  const propertyFailure = (error: unknown, requests: readonly IfcPropertyEdit[]): never => {
    // Only the native failing request index can attribute an atomic batch error.
    const index = error instanceof IfcError ? error.requestIndex : undefined
    const request = index !== undefined && Number.isSafeInteger(index) && index >= 0 ? requests[index] : undefined
    const readName = (id: bigint | number, attribute: number, type: string) => {
      try {
        const row = raw().entityIndexForExpressID(handle, editEntityId(id))
        return row === undefined || raw().typeName(handle, raw().entityTypeID(handle, row)).toUpperCase() !== type ? undefined : raw().entityValue(handle, row, [attribute]).text || undefined
      } catch { return undefined }
    }
    return editErrorContext(error, request === undefined ? {} : {
      propertyId: request.createName === undefined ? editEntityId(request.property) : undefined, propertySetId: editEntityId(request.propertySet),
      propertyName: request.createName ?? readName(request.property, 0, 'IFCPROPERTYSINGLEVALUE'), setName: readName(request.propertySet, 2, 'IFCPROPERTYSET'),
    })
  }
  const setValues = (input: readonly IfcPropertyEdit[], supplied?: Uint8Array, options?: IfcMutationOptions, routes?: import('../abi/raw-api.types.js').RawEditPropertyRoute[]) => {
    assertIdle()
    const settings = copyMutationOptions(options)
    const requests = copyPropertyEdits(input)
    const randomBytes = supplied === undefined ? undefined : copyBytes(supplied, 'randomBytes')
    assertEditable(); check(settings); requests.forEach(check)
    if (requests.length === 0) throw new IfcInvalidArgumentError('at least one property edit is required')
    let pool = entropy(64 * requests.reduce((count, request) => count + request.products.length, 0), randomBytes, false)
    const edits =
      list(requests.map((request, requestIndex) => {
        try {
          checkProducts(request.products, requestIndex)
          if (request.scope !== undefined && !['only-this', 'shared', 'products', 'shared-definition'].includes(request.scope)) throw new IfcInvalidArgumentError('invalid property edit scope')
          const info = context?.()
          requireEditTarget(info, request.propertySet, 'IFCPROPERTYSET')
          if (request.createName === undefined) requireEditTarget(info, request.property, 'IFCPROPERTYSINGLEVALUE')
          const propertyEntity = request.createName ? undefined : info?.entities.get(request.property)
          const singleValue = propertyEntity?.getTypeName().toUpperCase() === 'IFCPROPERTYSINGLEVALUE' ? propertyEntity : undefined
          const setEntity = info?.entities.get(request.propertySet)
          const propertySet = setEntity?.getTypeName().toUpperCase() === 'IFCPROPERTYSET' ? setEntity : undefined
          const nominal = singleValue?.get('NominalValue')
          const expectedType = request.valueType ?? (nominal?.kind === 'typed' ? nominal.typeName : request.value.kind === 'typed' ? request.value.name : undefined)
          validateEditInput(request.value, info, {
            ...targetContext(info, request.products[0]), requestIndex, productIndex: 0,
            propertyId: request.createName ? undefined : editEntityId(request.property), propertySetId: editEntityId(request.propertySet),
            propertyName: request.createName ?? singleValue?.getString('Name'), setName: propertySet?.getString('Name'),
          }, expectedType ? { typeName: expectedType, kind: editSchema(info?.schema ?? 'IFC4')?.wrappers[expectedType.toUpperCase()] ?? expectedType } : undefined)
          return list([products(request.products), ref(request.propertySet), request.createName === undefined ? ref(request.property) : { kind: 'string', value: request.createName }, request.value, { kind: 'integer', value: (request.scope === 'shared-definition' || request.scope === 'shared') ? 1n : 0n }, history(request.ownerHistory), request.valueType === undefined ? { kind: 'omitted' } : { kind: 'string', value: request.valueType }])
        } catch (error) {
          try { editErrorContext(error, { ...(error instanceof IfcError && error.entityId !== undefined ? {} : targetContext(context?.(), request.products[0])), requestIndex }) }
          catch (enriched) { return propertyFailure(enriched, requests) }
        }
      }))
    // The core may need more rooted records than product cardinality predicts.
    // Only internally generated pools replenish; explicit pools fail exactly.
    while (true) {
      try {
        const encoded = encodeEditValue(list([pool, edits]))
        return publish(settings, () => {
          requests.forEach(check)
          const result = routes === undefined ? raw().editProperties(handle, 1, encoded) : raw().editPropertyValues(handle, encoded, routes)
          changed(false, 'propertyValues')
          return result
        })
      } catch (error) {
        const needed = error instanceof IfcError && error.code === 'insufficient_entropy' ? error.requiredRandomBytes : undefined
        if (randomBytes !== undefined || needed === undefined) return propertyFailure(error, requests)
        pool = entropy(Math.max(needed, pool.bytes.length * 2))
      }
    }
  }
  const editor: Omit<IfcPropertyEditor, keyof IfcNamedEditor> = {
    ...byogEditor((asset,meta,rows,mode,flags,options) => publish(copyMutationOptions(options), () => {
      const result = raw().editByog(handle,asset,meta,rows,mode,flags,options?.signal)
      changed()
      return result
    }), randomPool),
    ...bimEditor((command, payload, options) => publish(copyMutationOptions(options), () => {
      const fields = raw().editBim(handle, command, payload())
      if (command) changed()
      return { fields, revision: raw().editRevision(handle) }
    }), (n, bytes) => randomPool(n, bytes).bytes),
    previewProductDelete(ids, options) {
      const targets = copyArray(ids, editEntityId)
      return publish(copyMutationOptions(options), () => {
        const active = raw()
        const [removed, updated, retained, relationships] = active.editRemoveProducts(handle, targets, true)
        const binding = context?.(), schema = editSchema(binding?.schema ?? '')
        const row = (id: bigint): IfcDeletePlanRow => {
          const entity = binding?.entities.get(id)
          const type = entity?.getTypeName() ?? 'IFC record'
          let parent = type.toUpperCase(), relationship = false, named = false
          while (parent) {
            const definition = schema?.entities[parent]
            named ||= !!definition?.[1].Name
            relationship ||= parent === 'IFCRELATIONSHIP'
            parent = definition?.[0] ?? ''
          }
          const name = named ? entity?.getString('Name') : undefined
          return { id, type, relationship, ...(name ? { name } : {}) }
        }
        const describe = (group: NonNullable<typeof removed>) => ({ count: group.count, rows: group.ids.map(row) })
        return { revision: active.editRevision(handle), products: targets.map(row), removed: describe(removed!), removedRelationships: describe(relationships!), updated: describe(updated!), retained: describe(retained!) }
      })
    },
    removeProducts(ids, options) {
      const targets = copyArray(ids, editEntityId)
      return publish(copyMutationOptions(options), () => {
        raw().editRemoveProducts(handle, targets, false)
        changed()
        return raw().editRevision(handle)
      })
    },
    createPlacedProduct(input, options) {
      const product = copyPlacedProduct(input)
      return publish(copyMutationOptions(options), () => {
        const binding = context?.()
        requireEditTarget(binding, product.storey, 'IFCBUILDINGSTOREY', 'reference')
        const entities = binding!.entities
        const storey = entities.get(product.storey)!
        const bodies = [...entities.byType('IFCGEOMETRICREPRESENTATIONSUBCONTEXT')].filter(entity =>
          entity.getString('ContextIdentifier') === 'Body' && entity.getRef('ParentContext')?.getNumber('CoordinateSpaceDimension') === 3)
        const body = bodies.find(entity => entity.getString('TargetView') === 'MODEL_VIEW') ?? bodies[0]
        if (!body) throw new IfcInvalidArgumentError('This model has no 3D Body representation context.')
        const owner = storey.getRef('OwnerHistory')?.getExpressID()
        const id = raw().editCreateProduct(handle, encodePlacedProduct(product, body.getExpressID(), owner, randomPool(32).bytes))
        changed()
        return id
      })
    },
    bootstrap(options) {
      assertIdle()
      const settings = copyMutationOptions(options)
      const random = randomPool(options.spatial === undefined ? 16 : 112, options.randomBytes)
      const encoded = encodeBootstrap(options, random)
      return publish(settings, () => {
        const result = raw().editBootstrap(handle, encoded)
        changed()
        return result
      })
    },
    addStoreys(building, storeys, options) {
      assertIdle()
      const settings = copyMutationOptions(options)
      if (storeys.length === 0) throw new IfcInvalidArgumentError('Supply at least one storey.')
      const count = storeys.length
      const encoded = encodeStoreys(building, storeys, options?.ownerHistory, randomPool(16 * (count + 1), options?.randomBytes))
      return publish(settings, () => {
        const ids = raw().editStoreys(handle, encoded, count)
        changed()
        return ids
      })
    },
    addTriangleMeshes(columns, options) {
      assertIdle()
      const settings = copyMutationOptions(options)
      const measureTimings = options?.measureTimings
      const signal = builderSignal(options)
      return publish(settings, () => {
        const result = raw().editTriangleMeshes(handle, columns, measureTimings, signal)
        changed()
        return result
      })
    },
    addSweptSolids(columns, options) {
      assertIdle()
      const settings = copyMutationOptions(options)
      const measureTimings = options?.measureTimings === true
      const copy = copySweptSolidColumns(columns)
      const signal = builderSignal(options)
      return publish(settings, () => {
        const result = raw().editSweptSolids(handle, copy, measureTimings, signal)
        changed()
        return result
      })
    },
    addProducts(columns, options) {
      assertIdle()
      const settings = copyMutationOptions(options)
      const measureTimings = options?.measureTimings === true
      const copy = copyProductColumns(columns)
      const needed = productEntropyBytes(copy)
      // The core ignores extra whole blocks, so upload only what the batch uses.
      const randomBytes = copy.randomBytes === undefined ? randomPool(needed).bytes
        : copy.randomBytes.length > needed ? copy.randomBytes.subarray(0, needed) : copy.randomBytes
      const names = encodeProductNames(copy.names)
      const signal = builderSignal(options)
      return publish(settings, () => {
        const result = raw().editProducts(handle, { ...copy, randomBytes }, names, measureTimings, signal)
        changed()
        return result
      })
    },
    addAnalyticBreps(columns, options) {
      assertIdle()
      const settings = copyMutationOptions(options)
      const encoding = brepEncoding(options?.encoding)
      const measureTimings = options?.measureTimings === true
      const copy = copyAnalyticBrepColumns(columns)
      const signal = builderSignal(options)
      return publish(settings, () => {
        const result = raw().editAnalyticBreps(handle, copy, encoding, measureTimings, signal)
        changed()
        return result
      })
    },
    addMappedItems(columns, options) {
      assertIdle()
      const settings = copyMutationOptions(options)
      const measureTimings = options?.measureTimings === true
      const copy = copyMappedItemColumns(columns)
      const signal = builderSignal(options)
      return publish(settings, () => {
        const result = raw().editMappedItems(handle, copy, measureTimings, signal)
        changed()
        return result
      })
    },
    stampHeader(stamp, options) {
      assertIdle()
      const settings = copyMutationOptions(options)
      const encoded = encodeHeaderStamp(stamp)
      publish(settings, () => { raw().editStampHeader(handle, encoded); changed() })
    },
    ensureOwnerHistory(request, options) {
      assertIdle()
      const settings = copyMutationOptions(options)
      const encoded = history(request)
      return publish(settings, () => {
        const result = raw().editEnsureOwnerHistory(handle, encoded)
        changed()
        return result
      })
    },
    diff(baseline = 'saved') { assertEditable(); return raw().editDiff(handle, baseline) },
    referenceOwners(id, kind) { assertEditable(); return raw().editReferences(handle, id, ['property', 'set', 'type', 'product', 'assigned-type'].indexOf(kind)) },
    visiblePropertyUserCount(set, property) { assertEditable(); requireEditTarget(context?.(), set, 'IFCPROPERTYSET'); requireEditTarget(context?.(), property, 'IFCPROPERTYSINGLEVALUE'); return raw().editVisibleUserCount(handle, set, property) },
    visiblePropertyUsers(set, property) { assertEditable(); requireEditTarget(context?.(), set, 'IFCPROPERTYSET'); requireEditTarget(context?.(), property, 'IFCPROPERTYSINGLEVALUE'); return raw().editVisibleUsers(handle, set, property) },
    commit(input, options) {
      assertIdle()
      const settings = copyMutationOptions(options)
      if (!Array.isArray(input)) throw new IfcInvalidArgumentError('commit requires an array of indexed edits. For a named attribute, use setAttribute(id, name, value).')
      const edits = copyArray(input, edit => ({
        expressID: edit.expressID, attribute: edit.attribute, value: copyEditValue(edit.value),
      }))
      assertEditable(); check(settings)
      const staged = edits.map((edit, requestIndex) => {
        try {
          if (typeof edit.attribute === 'string') throw new IfcInvalidArgumentError('Attribute is a name. Use setAttribute(id, name, value) instead of commit({attribute: name}).')
          return { ...edit, expressID: editEntityId(edit.expressID), value: validateAttributeInput(edit.value, context?.(), edit.expressID, edit.attribute, requestIndex) }
        } catch (error) {
          const details: IfcEditErrorDetails = { requestIndex }
          try {
            details.entityId = editEntityId(edit.expressID)
            details.entityType = context?.().entities.get(details.entityId)?.getTypeName()
            if (typeof edit.attribute === 'number') {
              details.attributeIndex = edit.attribute
              details.attributeName = attributeDescriptor(context?.(), details.entityId, edit.attribute)?.name
            }
          } catch { /* Preserve the original failure when the target itself is invalid. */ }
          return editErrorContext(error, details)
        }
      })
      return publish(settings, () => {
        const active = raw()
        const before = active.editRevision(handle)
        active.editBegin(handle)
        let revision: bigint
        try {
          for (const [requestIndex, edit] of staged.entries()) {
            try { active.editSetTyped(handle, edit.expressID, edit.attribute, edit.value) }
            catch (error) { editErrorContext(error, { requestIndex }) }
          }
          revision = active.editCommit(handle)
        } catch (error) {
          try { active.editAbort(handle) } catch { /* Preserve the failing edit. */ }
          attributeBatchFailure(error, edits)
        }
        if (revision !== before) changed()
        return revision
      })
    },
    deleteEntities(target, options) {
      assertIdle()
      const settings = copyMutationOptions(options)
      // Caller-owned options are read here, never after the commit.
      const observer = options?.onIndexProgress
      if (observer !== undefined && typeof observer !== 'function') throw new IfcInvalidArgumentError('onIndexProgress must be a function')
      const ids = new Set<bigint>()
      const inputs = Array.isArray(target) ? copyArray(target) : [target]
      for (const [requestIndex, id] of inputs.entries()) {
        try { ids.add(editEntityId(id)) }
        catch (error) { editErrorContext(error, { requestIndex }) }
      }
      if (ids.size === 0) throw new IfcInvalidArgumentError('Supply at least one entity ID to delete.')
      try {
        return publish(settings, () => {
          const active = raw()
          active.editBegin(handle, { guardedDelete: true })
          let revision: bigint
          try {
            for (const id of ids) {
              try { active.editDelete(handle, id) }
              catch (error) { editErrorContext(error, { entityId: id }) }
            }
            revision = active.editCommit(handle)
          } catch (error) {
            try { active.editAbort(handle) } catch { /* Preserve the failing edit. */ }
            throw error
          }
          changed()
          return revision
        })
      } finally {
        // Refusals scan too. Scheduling only inspects and sets a timer.
        scheduleDeleteIndex(observer)
      }
    },
    prepareDeleteIndex(options) {
      const { budget, onProgress, signal } = copyPrepareDeleteIndexOptions(options)
      assertEditable()
      let started = false
      for (;;) {
        if (signal?.aborted) {
          if (started) cancelDeleteIndex()
          throw abortReason(signal)
        }
        assertEditable()
        const info = raw().editDeleteIndex(handle, 1, budget, DELETE_INDEX_CHUNK_ROWS)
        started = true
        let result: unknown
        try { result = onProgress?.(info) }
        catch (error) {
          if (info.phase !== 'ready') cancelDeleteIndex()
          throw error
        }
        if (isPromiseLike(result)) {
          // A synchronous build cannot wait for the callback, so it treats a
          // promise as a failed callback. Its own rejection is not reported.
          result.then(undefined, () => {})
          if (info.phase !== 'ready') cancelDeleteIndex()
          throw new IfcInvalidArgumentError('model.edit.prepareDeleteIndex cannot wait for an asynchronous onProgress. Return nothing from it, or call session.prepareDeleteIndex, which waits.')
        }
        if (info.phase === 'ready') return info
      }
    },
    advanceDeleteIndex(budget) {
      const { budget: limits } = copyPrepareDeleteIndexOptions(budget)
      assertEditable()
      return raw().editDeleteIndex(handle, 1, limits, DELETE_INDEX_CHUNK_ROWS)
    },
    cancelDeleteIndex() { assertEditable(); return raw().editDeleteIndex(handle, 2) },
    releaseDeleteIndex() { assertEditable(); return raw().editDeleteIndex(handle, 4) },
    getDeleteIndexInfo() { assertEditable(); return raw().editDeleteIndex(handle, 0) },
    prepareReferenceIndex(capBytes) { assertEditable(); raw().editPrepare(handle, capBytes) },
    releaseReferenceIndex() { assertEditable(); raw().editIndexRelease(handle) },
    getReferenceIndexInfo() { assertEditable(); return raw().editIndexInfo(handle) },
    generateGlobalId(randomBytes) { assertEditable(); return raw().editGlobalId(entropy(16, randomBytes).bytes) },
    updateRelationshipMembers(input, options) {
      assertIdle()
      const settings = copyMutationOptions(options)
      const requests = copyArray(input, ({ relationship, add, remove }) => ({
        relationship, add: copyArray(add ?? []), remove: copyArray(remove ?? []),
      }))
      assertEditable(); check(settings)
      if (requests.length === 0) throw new IfcInvalidArgumentError('at least one membership edit is required')
      const encoded = encodeEditValue(list([entropy(0), list(requests.map((request, requestIndex) => {
        try { requireEditTarget(context?.(), request.relationship, 'IFCRELDEFINESBYPROPERTIES'); checkProducts(request.add ?? [], requestIndex); checkProducts(request.remove ?? [], requestIndex); return list([ref(request.relationship), products(request.add ?? []), products(request.remove ?? [])]) }
        catch (error) { return editErrorContext(error, { ...targetContext(context?.(), request.relationship), requestIndex }) }
      }))]))
      publish(settings, () => { raw().editProperties(handle, 2, encoded); changed() })
    },
    removeAddedPropertySet(set, options) {
      assertIdle()
      const settings = copyMutationOptions(options)
      const id = editEntityId(set)
      return publish(settings, () => {
        const active = raw()
        const binding = context?.()
        const entities = binding?.entities
        const entity = entities?.get(id)
        if (binding && entity) requireEditableType(editSchema(binding.schema), entity.getTypeName(), id)
        if (entity?.getTypeName().toUpperCase() !== 'IFCPROPERTYSET') throw new IfcInvalidArgumentError('Select an added occurrence property set.')
        const added = new Set(active.editDiff(handle, 'saved').records.filter(record => record.kind === 'added').map(record => record.expressID))
        const properties = entity.get(4)
        if (properties.kind !== 'list' || properties.values.some(value => value.kind !== 'ref')) throw new IfcInvalidArgumentError('The added set has unsupported properties.')
        const propertyIDs = properties.values.map(value => (value as { kind: 'ref'; expressID: bigint }).expressID)
        const owners = active.editReferences(handle, id, 1)
        const removals = [id, ...owners, ...propertyIDs]
        if (new Set(removals).size !== removals.length || removals.some(record => !added.has(record))) throw new IfcInvalidArgumentError('This set contains existing records. Use Undo to revert the structural edit.')
        for (const owner of owners) {
          const relationship = entities?.get(owner), definition = relationship?.get(5)
          if (relationship?.getTypeName().toUpperCase() !== 'IFCRELDEFINESBYPROPERTIES' || definition?.kind !== 'ref' || definition.expressID !== id) throw new IfcInvalidArgumentError('This set has other owners. Use Undo to revert the structural edit.')
        }
        for (const property of propertyIDs) {
          if (entities?.get(property)?.getTypeName().toUpperCase() !== 'IFCPROPERTYSINGLEVALUE' || active.editReferences(handle, property, 0).some(owner => owner !== id)) throw new IfcInvalidArgumentError('A property is shared with another set. Use Undo to revert the structural edit.')
        }
        active.editBegin(handle, { guardedDelete: true })
        let revision: bigint
        try {
          for (const record of removals) active.editDelete(handle, record)
          revision = active.editCommit(handle)
        } catch (error) { try { active.editAbort(handle) } catch { /* Already aborted. */ }; throw error }
        changed(); return revision
      })
    },
    addPropertySet(input) {
      assertIdle()
      const request = copyAddPropertySet(input)
      assertEditable(); check(request)
      try {
        const encoded = encodeEditValue(list([entropy(32, request.randomBytes), products(request.products), { kind: 'string', value: request.name }, list(request.properties.map((property, requestIndex) => {
          const info = context?.(), typeName = property.value.kind === 'typed' ? property.value.name : undefined
          try { validateEditString(property.name) }
          catch (error) { return editErrorContext(error, { ...targetContext(info, request.products[0]), requestIndex, propertyName: property.name, setName: request.name }) }
          validateEditInput(property.value, info, { ...targetContext(info, request.products[0]), requestIndex, productIndex: 0, setName: request.name, propertyName: property.name }, typeName ? { typeName, kind: editSchema(info?.schema ?? 'IFC4')?.wrappers[typeName.toUpperCase()] ?? typeName } : undefined)
          return list([{ kind: 'string', value: property.name }, property.value])
        })), history(request.ownerHistory)]))
        return publish(request, () => {
          const result = raw().editProperties(handle, 0, encoded)
          changed()
          return result
        })
      } catch (error) {
        // Native validates the products. Only a validation failure pays for
        // per-product lookups that name productIndex; never mask a trap, OOM,
        // or closed-model error with a secondary lookup failure.
        if (
          !(error instanceof IfcAbiError) &&
          !(error instanceof IfcClosedModelError) &&
          !(error instanceof IfcOutOfMemoryError)
        ) {
          try {
            checkProducts(request.products)
          } catch (productError) {
            if (
              !(productError instanceof IfcAbiError) &&
              !(productError instanceof IfcClosedModelError)
            ) {
              return editErrorContext(productError, { setName: request.name })
            }
          }
        }
        const info = context?.()
        const property = error instanceof IfcError && error.requestIndex !== undefined ? request.properties[error.requestIndex] : undefined
        if (error instanceof IfcError && property && error.entityId === 0n) {
          // Native #0 denotes a property that was never published; identify its product.
          delete error.entityId; delete error.entityType; delete error.propertyId
        }
        return editErrorContext(error, { ...targetContext(info, request.products[0]), setName: request.name,
          propertyName: property?.name, expectedType: property?.value.kind === 'typed' ? property.value.name : undefined })
      }
    },
    setPropertyValue(request, randomBytes, options) { return setValues([request], randomBytes, options) },
    setPropertyValues: setValues,
    undo(options) { assertIdle(); return publish(copyMutationOptions(options), () => { const revision = raw().editUndo(handle); changed(false, 'undo'); return revision }) },
    redo(options) { assertIdle(); return publish(copyMutationOptions(options), () => { const revision = raw().editRedo(handle); changed(false, 'redo'); return revision }) },
    canClearHistory() { assertEditable(); return raw().editClearHistoryPreflight(handle) },
    clearHistory(options) { assertIdle(); return publish(copyMutationOptions(options), () => { const revision = raw().editClearHistory(handle); changed(true, 'clearHistory'); return revision }) },
    getRevision() { assertEditable(); return raw().editRevision(handle) },
    saveBuffered(options) {
      assertIdle()
      const settings = copyMutationOptions(options), issuer = drawOwner()
      return publish(settings, () => {
        // The native save replaces any earlier buffered save before the bytes are
        // copied out, so forget the old token first: a failed copy must not leave
        // a superseded token looking current to markSaved.
        currentBuffered = undefined
        const saved = raw().editSaveBufferedOwned(handle, BigInt(issuer))
        currentBuffered = issuer * PULL_ID_SPAN + saved.token
        return { bytes: saved.bytes, token: currentBuffered }
      })
    },
    markSaved(token, options) {
      assertIdle()
      const settings = copyMutationOptions(options)
      // The whole token first, then the revision (round 16): its shape, its
      // owner, and that it is the live, current buffered save. A token that is
      // not valid gets the same error whatever expectedRevision says.
      const copiedToken = saveToken(Number(token), 'saveBuffered()'), { id, owner } = ownToken(copiedToken, 'mark saved with')
      if (copiedToken !== currentBuffered) throw new IfcInvalidStateError(`Cannot mark saved with save token ${copiedToken}: it has already been released or superseded by another save, or it is not a saveBuffered() token. Recovery: Discard this token. Serialize saveBuffered(), persist bytes, markSaved(token), then releaseSave(token) once in finally.`)
      publish(settings, () => {
        try { raw().editMarkSavedOwned(handle, id, owner) }
        catch (error) { saveTokenFailure(error, copiedToken, 'mark saved with') }
      })
    },
    releaseSave(token) {
      assertEditable()
      const copied = saveToken(token)
      // Another owner's token releases nothing; the core checks the issuer too,
      // for buffered saves and pulls alike.
      if (foreign(copied)) return false
      const { id, owner } = pullParts(copied)
      try { raw().editSaveReleaseOwned(handle, id, owner) }
      catch (error) { if (invalidSaveToken(error)) return false; throw error }
      pulls.delete(copied)
      if (copied === currentBuffered) currentBuffered = undefined
      return true
    },
    beginSave(chunkSize, options) {
      assertIdle()
      if (!Number.isInteger(chunkSize) || chunkSize < 1 || chunkSize > 0xffffffff) throw new IfcInvalidArgumentError('Save chunk size must be a positive u32 integer.')
      const issuer = drawOwner()
      return publish(copyMutationOptions(options), () => {
        const active = raw(), contentRevision = active.editRevision(handle), id = active.editSaveBeginOwned(handle, chunkSize, BigInt(issuer))
        try {
          const byteLength = active.editSaveLength(handle, id, BigInt(issuer)), token = issuer * PULL_ID_SPAN + id
          // One pull per model: a new begin supersedes the previous token.
          pulls.clear(); pulls.set(token, { byteLength, delivered: 0 })
          return { token, byteLength, contentRevision }
        } catch (error) { active.editSaveReleaseOwned(handle, id, BigInt(issuer)); throw error }
      })
    },
    nextSaveChunk(token) {
      assertEditable()
      const copied = pullToken(token), { id, owner } = ownToken(copied, 'read a chunk of')
      let chunk: Uint8Array | undefined
      try { chunk = raw().editSaveChunkOwned(handle, id, owner) }
      catch (error) { return ownedPullFailure(error, copied, 'read a chunk of') }
      const progress = pulls.get(copied)
      if (progress && chunk) progress.delivered += chunk.byteLength
      return chunk
    },
    acceptSaveChunk(token) {
      assertIdle()
      const copied = pullToken(token), { id, owner } = ownToken(copied, 'accept a chunk of')
      try { raw().editSaveAcceptOwned(handle, id, owner) }
      catch (error) { return ownedPullFailure(error, copied, 'accept a chunk of') }
      const progress = pulls.get(copied)
      return progress !== undefined && progress.delivered === progress.byteLength
    },
    saveState(token) {
      assertEditable()
      return pullState(pullToken(token))
    },
    cancelSave(token) {
      assertEditable()
      const copied = pullToken(token), { id, owner } = ownToken(copied, 'cancel')
      try { raw().editSaveCancelOwned(handle, id, owner) }
      catch (error) { ownedPullFailure(error, copied, 'cancel') }
    },
    save(options) {
      assertIdle()
      return publish(copyMutationOptions(options), () => {
        const active = raw()
        if (pulls.size === 0) {
          const out = active.editSavePullFast(handle)
          // Supersede any live buffered save only after the new pull save succeeds.
          if (currentBuffered !== undefined) {
            const { id, owner } = pullParts(currentBuffered)
            currentBuffered = undefined
            try { active.editSaveReleaseOwned(handle, id, owner) } catch { /* Already released. */ }
          }
          return out
        }
        const saved = active.editSaveBuffered(handle)
        // This replaces the live buffered save in the core: its token is gone.
        currentBuffered = undefined
        try { active.editMarkSaved(handle, saved.token); return saved.bytes }
        finally { active.editSaveRelease(handle, saved.token) }
      })
    },
  }
  const api = Object.assign(editor, createNamedEditor(editor, () => {
    if (!context) throw new IfcInvalidArgumentError('Named editing needs a model context. Use runtime.open().edit.')
    return context()
  }, (requests, randomBytes, options, routes) => setValues(requests, randomBytes, options, routes)))
  // One error boundary covers host validation as well as native failures.
  // Keep the actual error/context intact; only append missing recovery advice.
  return Object.fromEntries(Object.entries(api).map(([name, method]) => [name, (...args: unknown[]) => {
    try { return Reflect.apply(method, api, args) }
    catch (error) { return editErrorContext(error, {}) }
  }])) as unknown as IfcPropertyEditor
}
