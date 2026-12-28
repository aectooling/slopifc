import { bulkIds, BulkOp, columnInput } from './bulk.js'
import { IfcReadViewError, acquireSelectedView, readViewError, type ViewSelection } from './read-view.js'
import { withCleanup } from '../cleanup.js'
import { dispatchTransform, transformMethods } from './transform.js'
import type { EditSchema } from './edit-schema.js'
import { validateAttributeInput, type EditValidationContext } from './edit-validation.js'
import { editIdentityCache, queueEditIdentityInvalidation } from './edit-identity-cache.js'
import { copyEditValue, editEntityId } from '../abi/edit-values.js'
import { editProfilingEnabled, profileSync } from '../diagnostics/edit-profile.js'
import { createPropertyEditor } from './property-editor.js'
import type { IfcRoofAtInput, IfcRoofHit } from './roof-at.js'
import { findNamedProperty, findNamedProperties } from './property-lookup.js'
import { editingCall } from '../abi/editing.js'
import { ownProductAnchors } from '../snapshot/product-anchors.js'
import { ownSemanticIndex } from '../tables/owned-semantic-index.js'
import type { EnterEditingOptions, IfcRevisionChange } from '../snapshot/editing.types.js'
import { createEntityStore } from './entities.js'
import type { CurveQualityOptions } from './prepare-options.types.js'
import { createGeometryBatchIterator } from './geometry-batches.js'
import type { IfcGeometryBatchIterator, IfcGeometryBatchOptions } from './geometry-batches.types.js'
import { createEditedGeometryIterator, editedGeometryAdmission, lastEditedGeometryStats, prepareEditedGeometry, pinCurrent } from './edited-geometry.js'
import { checkGeometryOptions, copyEditedOptions, resolveBatchLimits, validateEditedOptions, assertPatchScene, copyRefreshOptions, copySceneOptions, nativePublishConsumed, copyStreamFrame, copyStreamOptions, resolveWindowBytes, refreshSource, refreshSources, rememberBatch } from './geometry-options.js'
import type { IfcGeometryPrepareOptions, IfcViewGeometryOptions, IfcEditedGeometryBatchOptions, IfcEditedGeometryIterator, IfcEditedGeometryOptions } from './edited-geometry.types.js'
import { captureRefreshInstances, openGeometryRefreshScene, refreshEditedGeometry, sceneOf } from './geometry-refresh.js'
import { createEditedGeometryStream } from './geometry-stream.js'
import type { IfcEditedGeometryStream, IfcEditedGeometryStreamOptions } from './geometry-stream.types.js'
import {
  IfcClosedModelError,
  IfcError,
  editErrorContext,
  attributeBatchFailure,
  IfcInvalidStateError,
  IfcInvalidArgumentError,
  IfcIntegerRangeError,
  IfcUnsupportedSchemaError,
  IfcAbiError,
  markWasmInstanceFault,
} from '../errors.js'
import { createMetadataTable } from '../tables/metadata-table.js'
import { SealedMemory } from '../abi/memory-views.js'
import { checkBatchOptions, checkOptionKeys, checkPrepareOptions, editedBatchKeys, editedPrepareKeys, editedStreamKeys, refreshKeys, refreshSceneKeys, viewGeometryKeys } from './option-keys.js'
import { resolvePrepareOptions, type resolveGeometrySelection } from './prepare-options.js'
import {
  PREPARE_FLAG_INCLUDE_SUBTYPES,
  PREPARE_FLAG_COORDINATE_TO_ORIGIN,
  PREPARE_FLAG_INCLUDE_BOUNDS,
  PREPARE_FLAG_INCLUDE_NORMALS,
  PREPARE_FLAG_CREASE_NORMALS,
  PREPARE_FLAG_METADATA,
  PREPARE_FLAG_RENDER,
  PREPARE_FLAG_SCOPE_ANALYTICAL,
  PREPARE_FLAG_SCOPE_BUILDING,
  PREPARE_FLAG_SCOPE_VOID,
  PREPARE_FLAG_SUBTRACT_OPENINGS,
  PREPARE_FLAG_SEMANTIC_INDEX,
  PREPARE_FLAG_SEMANTIC_TOLERANT,
  RENDER_DESCRIPTOR_SIZE,
  type WasmRawApi,
} from '../abi/raw-api.js'
import { createRenderData } from '../tables/render-data.js'
import { resolveConvertOptions } from './conversion.js'
import { toExpressID, toSafeNumber } from './values.js'
import type { IfcEntityStore } from './entities.types.js'
import type { IfcMetadataTable } from '../tables/metadata-table.types.js'
import type {
  IfcModel,
  IfcModelState,
  IfcPreparedModel,
} from './model.types.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import { createSemanticRelationIndex } from '../tables/semantic-relation-index.js'
import type { IfcSemanticRelationIndex } from '../tables/semantic-relation-index.types.js'
import { modelFaults, readViewAccess, modelReadViewAccess, modelEditingControl, editingControls } from './model-access.js'

export type {
  IfcModel,
  IfcModelState,
  IfcPreparedModel,
} from './model.types.js'

/** Guard an operation against the model state machine. */
export function assertState(
  state: IfcModelState,
  allowed: readonly IfcModelState[],
  operation: string,
) {
  if (state === 'closed') {
    throw new IfcClosedModelError(`${operation}: the model is closed`)
  }
  if (!allowed.includes(state)) {
    throw new IfcInvalidStateError(
      `${operation} is not allowed while the model is "${state}"; expected ${allowed
        .map((s) => `"${s}"`)
        .join(' or ')}`,
    )
  }
}

function prepareFlags(resolved: ReturnType<typeof resolvePrepareOptions>) {
  let flags = 0
  const render = resolved.render
  if (render !== undefined) {
    flags |= PREPARE_FLAG_RENDER
    if (render.scopes.includes('building')) flags |= PREPARE_FLAG_SCOPE_BUILDING
    if (render.scopes.includes('analytical')) {
      flags |= PREPARE_FLAG_SCOPE_ANALYTICAL
    }
    if (render.scopes.includes('void')) flags |= PREPARE_FLAG_SCOPE_VOID
    if (render.subtractOpenings) flags |= PREPARE_FLAG_SUBTRACT_OPENINGS
    if (render.coordinateToOrigin) flags |= PREPARE_FLAG_COORDINATE_TO_ORIGIN
    if (render.includeBounds) flags |= PREPARE_FLAG_INCLUDE_BOUNDS
    if (render.includeNormals) flags |= PREPARE_FLAG_INCLUDE_NORMALS
    if (render.includeNormals && render.creaseNormals) flags |= PREPARE_FLAG_CREASE_NORMALS
  }
  const metadata = resolved.metadata
  if (metadata !== undefined) {
    flags |= PREPARE_FLAG_METADATA
    if (metadata.includeSubtypes) flags |= PREPARE_FLAG_INCLUDE_SUBTYPES
  }
  if (resolved.semanticIndex) flags |= PREPARE_FLAG_SEMANTIC_INDEX
  if (resolved.semanticIndex === 'tolerant') {
    flags |= PREPARE_FLAG_SEMANTIC_TOLERANT
  }
  return flags
}

let nextModelID = 1

export function createIfcModel(
  initialRaw: WasmRawApi,
  initialMemory: WebAssembly.Memory,
  handle: number,
  info: {
    readonly schema: string
    readonly entityCount: number
    readonly sourceByteLength: number
    readonly sourceName: string
  },
  roofQuery?: typeof import('./roof-at.js').roofAt,
) {
  let state: IfcModelState = 'open'
  let raw: WasmRawApi | undefined = initialRaw
  let memory: WebAssembly.Memory | undefined = initialMemory
  let sealedMemory: SealedMemory | undefined
  let preparedControl: ReturnType<typeof createPreparedModel> | undefined
  let activeBatchIterator: IfcGeometryBatchIterator | undefined
  let activeEditedIterator: IfcEditedGeometryIterator | undefined
  let detachEditedIterator: (() => void) | undefined
  /** Open geometry streams: the scene-less one and full refresh patches'. */
  const activeStreams = new Map<IfcEditedGeometryStream, () => void>()
  let liveCount = info.entityCount
  let slotHighWater = info.entityCount
  let wrapperGeneration = 0
  let semanticTolerant = false
  let revision = 0
  let nativeRevision = 0
  let topologyGeneration = 0
  // Only trusted property helpers may establish this proof. A generic commit or
  // external revision clears it. Undo/redo of the same helper entry has the same
  // touched IDs and cannot change relation edges either.
  const valueOnlyEntries = new Set<string>()
  const summaryKey = (change: IfcRevisionChange) => (change.touchedIDs ?? []).map(String).sort().join(',')
  let indexGeneration = 0
  let memoryGeneration = 0
  let observedBuffer = initialMemory.buffer
  let anchors: ReturnType<typeof ownProductAnchors> | undefined
  let retainedProjection = false
  let ownedIndex: ReturnType<typeof ownSemanticIndex> | undefined
  const observeMemory = () => {
    const buffer = requireMemory().buffer
    if (buffer !== observedBuffer) { observedBuffer = buffer; memoryGeneration++ }
  }
  let configuredQuality: Required<CurveQualityOptions> | null | undefined
  const sceneQualities = new Map<number, { quality: Required<CurveQualityOptions> | null; explicit: boolean }>()
  // Worker layout IDs are already session-local. Within one JS realm
  // distinguish independent models even when both are at revision zero.
  const modelID = nextModelID++
  const refreshKey = (flags: number, quality: Required<CurveQualityOptions> | null) =>
    [modelID, flags, quality?.chordErrorMetres, quality?.maxAngleRadians, quality?.maxSegments].join('/')
  let snapshotKey: string | undefined
  let sealedDescriptor: Uint8Array | undefined
  let snapshotLayout: ReturnType<typeof captureRefreshInstances> | undefined
  let editedLayout: ReturnType<typeof captureRefreshInstances> | undefined
  let subtypeQueriesSupported: boolean | undefined
  const typeNames = new Map<number, string>()
  const typeIDsByName = new Map<string, number | undefined>()
  // Schema lookups are immutable across open/sealed states. Keep a bounded JS
  // cache so repeated named reads avoid encoding and crossing the WASM ABI.
  const attributeIndices = new Map<number, Map<string, number>>()
  let attributeCacheEntries = 0

  // Set when the instance traps. The instance is then abandoned: the model is
  // closed without calling back into WASM and later calls report the trap.
  let fault: IfcAbiError | undefined
  const faultError = (operation: string) => markWasmInstanceFault(new IfcAbiError(
    `${operation}: the model's WASM instance trapped and is no longer usable (${fault!.message})`,
    { cause: fault },
  ))
  const requireRaw = () => {
    if (fault !== undefined) throw faultError('model')
    if (raw === undefined) throw new IfcClosedModelError()
    return raw
  }
  /** Whether native still holds this full patch (a trapped or closed model holds none). */
  const fullPatchLive = (refresh: { token: number; owner: bigint }) => {
    try { requireRaw().refreshFullInfo(handle, refresh.token, refresh.owner); return true }
    catch { return false }
  }
  const requireMemory = () => {
    if (fault !== undefined) throw faultError('model')
    if (memory === undefined) throw new IfcClosedModelError()
    return memory
  }
  const assertModelState = (
    allowed: readonly IfcModelState[],
    operation: string,
  ) => {
    if (fault !== undefined) throw faultError(operation)
    assertState(state, allowed, operation)
  }
  const READABLE_STATES: readonly IfcModelState[] = ['open', 'sealed', 'editing']
  const assertReadable = (operation: string) => {
    if (fault !== undefined) throw faultError(operation)
    if (state === 'open' || state === 'sealed' || state === 'editing') return
    assertState(state, READABLE_STATES, operation)
  }
  const sameCurveQuality = (
    a: Required<CurveQualityOptions> | null,
    b: Required<CurveQualityOptions> | null,
  ) => a === null || b === null
    ? a === b
    : a.chordErrorMetres === b.chordErrorMetres &&
      a.maxAngleRadians === b.maxAngleRadians &&
      a.maxSegments === b.maxSegments
  const checkCurveQuality = (quality: Required<CurveQualityOptions> | null | undefined, explicit: boolean) => {
    if (quality === undefined || configuredQuality === undefined) return
    if (explicit && !sameCurveQuality(quality, configuredQuality)) {
      throw new IfcInvalidStateError('curveQuality is fixed for this model; open another model to change it')
    }
  }
  const configureCurveQuality = (quality: Required<CurveQualityOptions> | null | undefined, explicit: boolean) => {
    checkCurveQuality(quality, explicit)
    if (quality === undefined || configuredQuality !== undefined) return
    if (quality !== null) {
      requireRaw().configureCurveQuality(handle, quality.chordErrorMetres, quality.maxAngleRadians, quality.maxSegments)
      configuredQuality = { ...quality }
    } else {
      configuredQuality = null
    }
  }
  const effectiveLiveCurveQuality = (
    resolvedQuality: Required<CurveQualityOptions> | null,
    explicit: boolean,
  ): Required<CurveQualityOptions> | null => {
    if (explicit) return resolvedQuality
    if (configuredQuality !== undefined) return configuredQuality
    return resolvedQuality
  }
  const applyFixedLiveCurveQuality = (
    activeRaw: WasmRawApi,
    target: Required<CurveQualityOptions> | null,
    explicit: boolean,
  ) => {
    if (activeRaw.supportsLiveCurveQuality()) {
      activeRaw.configureLiveCurveQuality(handle, target)
      return
    }
    if (!explicit) return
    const matchesExisting =
      (configuredQuality !== undefined && state !== 'editing' && sameCurveQuality(target, configuredQuality)) ||
      (target === null && (configuredQuality === undefined || state === 'editing'))
    if (!matchesExisting) {
      throw new IfcAbiError('WASM module does not support curveQuality for edited geometry')
    }
  }
  const applyLiveCurveQuality = (
    activeRaw: WasmRawApi,
    resolvedQuality: Required<CurveQualityOptions> | null,
    explicit: boolean,
  ) => {
    applyFixedLiveCurveQuality(activeRaw, effectiveLiveCurveQuality(resolvedQuality, explicit), explicit)
  }
  const checkSubtypeQueriesSupported = (typeID?: number) => {
    if (subtypeQueriesSupported === true) return
    try {
      requireRaw().typeSelectionCount(handle, typeID ?? 0, true)
      subtypeQueriesSupported = true
    } catch (error) {
      if (error instanceof IfcInvalidArgumentError && /unsupported IFC schema/i.test(error.message)) {
        throw new IfcUnsupportedSchemaError(info.schema, error.message)
      }
      throw error
    }
  }
  const selectGeometryIDs = (options: ReturnType<typeof resolveGeometrySelection> | undefined) => {
    let selected = options?.expressIDs === undefined ? undefined : new Set(options.expressIDs)
    if (options?.entityTypes !== undefined) {
      const activeRaw = requireRaw()
      if (options.includeSubtypes) checkSubtypeQueriesSupported()
      const typed = new Set<bigint>()
      for (const name of options.entityTypes) {
        const typeID = activeRaw.typeIDForName(handle, name)
        if (typeID === undefined) continue
        for (const id of activeRaw.typeSelectionIDs(handle, typeID, options.includeSubtypes)) typed.add(id)
      }
      selected = selected === undefined ? typed : new Set([...selected].filter(id => typed.has(id)))
    }
    return selected === undefined ? undefined : [...selected]
  }

  /**
   * Validate edited-geometry options before any pin or native call. Reads
   * each caller property once, into `options` of the result.
   */
  const resolveEditedGeometry = (operation: string, caller: IfcEditedGeometryBatchOptions & IfcGeometryPrepareOptions) => {
    assertModelState(['open', 'sealed', 'editing'], operation)
    const options = copyEditedOptions(caller)
    const activeRaw = requireRaw()
    if (!activeRaw.liveGeometrySupported()) throw new IfcAbiError('WASM module does not support edited geometry')
    if (activeBatchIterator) throw new IfcInvalidStateError('close the geometry batch iterator before edited geometry')
    // `options` is the copy: caller arrays were copied once, by index.
    const { resolved, selector, cap } = validateEditedOptions(options as IfcEditedGeometryOptions)
    const explicitQuality = options.curveQuality !== undefined
    const curveQuality = effectiveLiveCurveQuality(resolved.render!.curveQuality, explicitQuality)
    const ids = selectGeometryIDs(resolved.render)
    return { options, selector, flags: prepareFlags(resolved) & ~PREPARE_FLAG_RENDER, ids, cap, expected: options.expectedRevision, curveQuality, explicitQuality }
  }

  let hasEdited = false
  // Borrowed row columns of the unedited base model. Re-borrowed after a
  // revision (native re-checks for an overlay) or after memory growth detached
  // them; never used once edited.
  let base: { generation: number; typeIDs: Uint16Array; expressIDs: Uint32Array | undefined } | undefined
  const baseView = () => {
    if (hasEdited || state === 'editing') {
      typeIndex = base = undefined
      return undefined
    }
    if (base?.generation !== wrapperGeneration || (base.typeIDs.byteLength === 0 && slotHighWater !== 0)) {
      const rows = requireRaw().baseRows(handle)
      base = rows && { generation: wrapperGeneration, ...rows }
    }
    return base
  }
  // Lazy JS-owned rows of the unedited base model, bucketed by type (CSR).
  // Built on the first row access; it never allocates in WASM, so sealed
  // views stay attached. Edits, enterEditing() and close() release it.
  let typeIndex: { generation: number; offsets: Uint32Array; rows: Uint32Array; present: number[] } | undefined
  const baseTypeIndex = () => {
    const typeIDs = baseView()?.typeIDs
    if (typeIDs === undefined) return undefined
    if (typeIndex?.generation === wrapperGeneration) return typeIndex
    const offsets = new Uint32Array(0x10001)
    for (let row = 0; row < typeIDs.length; row++) offsets[typeIDs[row]! + 1]!++
    const present: number[] = []
    for (let type = 0; type < 0x10000; type++) {
      if (offsets[type + 1] !== 0) present.push(type)
      offsets[type + 1]! += offsets[type]!
    }
    const next = offsets.slice(0, 0x10000)
    const rows = new Uint32Array(typeIDs.length)
    for (let row = 0; row < typeIDs.length; row++) rows[next[typeIDs[row]!]!++] = row
    typeIndex = { generation: wrapperGeneration, offsets, rows, present }
    return typeIndex
  }
  const refreshEditedInfo = (operation?: 'propertyValues' | 'undo' | 'redo' | 'clearHistory') => {
    const current = requireRaw().modelInfo(handle)
    liveCount = current.entityCount; slotHighWater = current.slotHighWater; hasEdited = true
    typeIndex = base = undefined
    if (state === 'editing') {
      const control = modelEditingControl(model)
      try { control.refresh(control.summary(), undefined, false, operation) }
      catch (error) { model.close(); throw error }
    } else {
      const currentRevision = toSafeNumber(requireRaw().editRevision(handle), 'model revision')
      if (currentRevision !== nativeRevision) { wrapperGeneration++; editIdentityCache.delete(model); editedLayout = undefined }
      nativeRevision = currentRevision
    }
  }
  let entities: IfcEntityStore
  let schemaTable: { value: EditSchema | undefined } | undefined
  const editContext: EditValidationContext = {
    get entities() { return entities },
    schema: info.schema,
    get table() { return (schemaTable ??= { value: requireRaw().editSchema(handle) }).value },
  }
  const modelTransform: import('./transform.js').IfcTransformMethods = transformMethods(async call => dispatchTransform(model, call))
  const model = {
    ...modelTransform,
    edit: Object.assign(createPropertyEditor(requireRaw, handle, () => {
      assertModelState(['open', 'editing'], 'model.edit')
      if (state === 'editing' && toSafeNumber(requireRaw().editRevision(handle), 'model revision') !== nativeRevision) {
        const control = modelEditingControl(model)
        control.refresh(control.summary())
      }
    }, (relocated, operation) => {
      typeIndex = base = undefined
      if (relocated) { valueOnlyEntries.clear(); wrapperGeneration++; observeMemory() }
      else refreshEditedInfo(operation)
    }, () => editContext), {
      roofAt(input: IfcRoofAtInput): (IfcRoofHit | null)[] {
        // Only direct models expose edit.roofAt. The runtime supplies it on both open and create.
        assertModelState(['open', 'editing'], 'model.edit.roofAt()')
        return roofQuery!(model, input)
      },
    }),
    getSchema() {
      assertReadable('model.getSchema()')
      return info.schema
    },
    getEntityCount() {
      assertReadable('model.getEntityCount()')
      return liveCount
    },
    getEntitySlotCount() {
      assertReadable('model.getEntitySlotCount()')
      return slotHighWater
    },
    getSourceByteLength() {
      assertReadable('model.getSourceByteLength()')
      return info.sourceByteLength
    },
    getMemoryStats() {
      assertReadable('model.getMemoryStats()')
      return requireRaw().memoryStats(handle)
    },
    getSourceDigest() {
      assertReadable('model.getSourceDigest()')
      return requireRaw().sourceDigest(handle)
    },
    getProductAnchor(expressID: bigint | number) {
      assertReadable('model.getProductAnchor()')
      if (state === 'editing' && !retainedProjection) return anchors?.read(toExpressID(expressID))
      try { return requireRaw().productAnchor(handle, toExpressID(expressID)) }
      catch (error) {
        // A retained base projection can be blocked once M1-5 installs an
        // overlay. Optional anchors must never block a valid identity query.
        if (state === 'editing' && error instanceof IfcInvalidStateError) return undefined
        throw error
      }
    },
    getReadGeneration() { return wrapperGeneration },
    isLiveAt(row: number) {
      assertReadable('entity slot liveness')
      return model.isLiveSlot(row)
    },
    getSlotHighWater() { return slotHighWater },
    getEntities() {
      return entities
    },
    getOpenDiagnostics() {
      assertReadable('getOpenDiagnostics()')
      return requireRaw().openDiagnostics(handle)
    },
    getOwnerHistory(id: number | bigint) {
      assertReadable('getOwnerHistory()')
      return entities.get(id)?.getRef('OwnerHistory')?.getExpressID()
    },
    readProperties(ids?: readonly (number | bigint)[], options?: { includeType?: boolean }) {
      const includeType = options?.includeType ?? true
      if (typeof includeType !== 'boolean') throw new IfcInvalidArgumentError('Expected a boolean includeType')
      const selection = ids === undefined ? { kind: 'omitted' as const } : bulkIds(ids)
      assertModelState(['open', 'editing'], 'readProperties()')
      return requireRaw().editBulk(handle, BulkOp.Properties, includeType, [selection], output => output.properties())
    },
    readColumns(ids: readonly (number | bigint)[], columns: readonly (string | number)[]) {
      const selection = bulkIds(ids), fields = columnInput(columns)
      assertModelState(['open', 'editing'], 'readColumns()')
      return requireRaw().editBulk(handle, BulkOp.Columns, false, [selection, fields], output =>
        output.columns(fields.values.length, selection.values.length))
    },
    findPropertiesByName(ids: readonly (number | bigint)[], setName: string, propertyName: string) {
      assertReadable('findPropertiesByName()')
      return findNamedProperties(entities, ids, setName, propertyName)
    },
    findPropertyByName(elementId: number | bigint, setName: string, propertyName: string) {
      assertReadable('findPropertyByName()')
      return findNamedProperty(entities, elementId, setName, propertyName)
    },
    getState() {
      return state
    },
    isPrepared() {
      return state === 'sealed'
    },
    isClosed() {
      return state === 'closed'
    },
    enterEditing(options: EnterEditingOptions = {}) {
      modelEditingControl(model).enter(options)
    },
    async getGeoreferencing() {
      assertModelState(['open'], 'getGeoreferencing()')
      return requireRaw().getGeoreferencing(handle)
    },
    async validate(options: Parameters<IfcModel['validate']>[0] = {}) {
      assertModelState(['open'], 'validate()')
      const maxDiagnostics = options.maxDiagnostics ?? 1000
      if (!Number.isInteger(maxDiagnostics) || maxDiagnostics < 0 || maxDiagnostics > 0xffffffff) {
        throw new IfcInvalidArgumentError('maxDiagnostics must be an unsigned 32-bit integer')
      }
      const workBudget = options.workBudget === undefined ? undefined : toExpressID(options.workBudget)
      return requireRaw().validate(handle, maxDiagnostics, workBudget)
    },
    async queryAnalytic(expressIDs: readonly (bigint | number)[], options: Parameters<IfcModel['queryAnalytic']>[1] = {}) {
      assertModelState(['open'], 'queryAnalytic()')
      if (!Array.isArray(expressIDs)) throw new IfcInvalidArgumentError('expressIDs must be an array')
      const names = ['axis', 'outline', 'prism', 'placement', 'box', 'grid_axis'] as const
      let mask = options.kinds === undefined ? 63 : 0
      if (options.kinds !== undefined) {
        if (!Array.isArray(options.kinds)) throw new IfcInvalidArgumentError('kinds must be an array')
        for (const kind of options.kinds) {
          const index = names.indexOf(kind)
          if (index < 0) throw new IfcInvalidArgumentError(`Unknown analytic kind: ${kind}`)
          mask |= 1 << index
        }
      }
      return requireRaw().queryAnalytic(handle, expressIDs.map(toExpressID), mask)
    },
    async querySemantics(expressIDs: readonly (bigint | number)[], options: Parameters<IfcModel['querySemantics']>[1] = {}) {
      assertModelState(['open'], 'querySemantics()')
      if (!Array.isArray(expressIDs)) throw new IfcInvalidArgumentError('expressIDs must be an array')
      const includeType = options.includeType === undefined ? true : options.includeType
      if (typeof includeType !== 'boolean') throw new IfcInvalidArgumentError('includeType must be boolean')
      return requireRaw().querySemantics(handle, expressIDs.map(toExpressID), includeType)
    },
    async convert(options: Parameters<IfcModel['convert']>[0]) {
      assertModelState(['open'], 'convert()')
      const resolved = resolveConvertOptions(options, info.sourceName)
      const converted = requireRaw().convert(handle, resolved, info.sourceName, selectGeometryIDs(resolved))
      const outputBlob = new Blob([...converted.mainChunks], {
        type: resolved.mediaType,
      })
      if (outputBlob.size !== converted.mainByteLength) {
        throw new IfcInvalidStateError(
          'converted Blob length does not match the WASM output',
        )
      }
      const sidecar =
        resolved.sidecarName === undefined
          ? undefined
          : (() => {
              const blob = new Blob([...converted.sidecarChunks], {
                type: resolved.sidecarMediaType ?? 'model/mtl',
              })
              if (blob.size !== converted.sidecarByteLength) {
                throw new IfcInvalidStateError(
                  'converted sidecar Blob length does not match the WASM output',
                )
              }
              return {
                name: resolved.sidecarName,
                blob,
                byteLength: converted.sidecarByteLength,
              }
            })()
      const hasStats = resolved.scopes.length !== 0
      return {
        output: {
          name: resolved.outputName,
          blob: outputBlob,
          byteLength: converted.mainByteLength,
        },
        ...(sidecar === undefined ? {} : { sidecar }),
        ...(converted.report === undefined ? {} : { report: converted.report }),
        ...(hasStats
          ? {
              stats: {
                attempted: converted.attempted,
                exported: converted.exported,
                skipped: converted.skipped,
              },
            }
          : {}),
        ...(converted.stepMode === 1
          ? { stepMode: 'faceted-brep' as const }
          : converted.stepMode === 2
            ? { stepMode: 'tessellated' as const }
            : {}),
      }
    },
    iterGeometry(options: IfcGeometryBatchOptions = {}) {
      assertModelState(['open'], 'iterGeometry()')
      if (activeBatchIterator) throw new IfcInvalidStateError('a geometry batch iterator is already active')
      const activeRaw = requireRaw()
      if (!activeRaw.supportsBatches()) throw new IfcAbiError('WASM module does not support geometry batches')
      if (options === null || typeof options !== 'object' || Array.isArray(options)) throw new IfcInvalidArgumentError('geometry batch options must be an object')
      checkGeometryOptions(options)
      const diagnostics = options.diagnostics ?? 'best_effort'
      if (!['best_effort', 'strict'].includes(diagnostics) || 'diagnosticCapacity' in options) throw new IfcInvalidArgumentError('geometry batches support best_effort/strict counters only')
      checkBatchOptions(options)
      const limits = resolveBatchLimits(options)
      const resolved = resolvePrepareOptions({ render: { ...options, diagnostics }, metadata: false })
      const explicitQuality = options.curveQuality !== undefined
      checkCurveQuality(resolved.render?.curveQuality, explicitQuality)
      const selected = selectGeometryIDs(resolved.render)
      configureCurveQuality(resolved.render?.curveQuality, explicitQuality)
      activeRaw.beginBatches(handle, prepareFlags(resolved) & ~PREPARE_FLAG_RENDER, selected, limits, resolved.render?.selector)
      try {
        activeBatchIterator = createGeometryBatchIterator(activeRaw, requireMemory(), handle, () => { activeBatchIterator = undefined })
        return activeBatchIterator
      } catch (error) {
        activeRaw.closeBatchIterator(handle)
        throw error
      }
    },
    prepareEditedGeometry(options: IfcGeometryPrepareOptions = {}) {
      checkOptionKeys(options, editedPrepareKeys, 'prepareEditedGeometry()')
      const request = resolveEditedGeometry('prepareEditedGeometry()', options)
      const activeRaw = requireRaw()
      applyLiveCurveQuality(activeRaw, request.curveQuality, request.explicitQuality)
      const result = prepareEditedGeometry(activeRaw, requireMemory(), handle, request.flags, request.ids, request.cap, request.expected, request.options.modelOrigin, undefined, request.selector)
      if (result.scope === 'selected' && request.options.modelOrigin) rememberBatch(result.renderData.modelOrigin)
      if (result.scope === 'full') editedLayout = captureRefreshInstances(activeRaw, result.renderData, result.revision, refreshKey(request.flags, request.curveQuality), state === 'sealed', request.options.modelOrigin !== undefined)
      return result
    },
    iterEditedGeometry(caller: IfcEditedGeometryBatchOptions = {}) {
      checkOptionKeys(caller, editedBatchKeys, 'iterEditedGeometry()')
      const request = resolveEditedGeometry('iterEditedGeometry()', caller)
      const options = request.options
      const diagnostics = options.diagnostics ?? 'best_effort'
      if (!['best_effort', 'strict'].includes(diagnostics)) throw new IfcInvalidArgumentError('edited geometry batches support best_effort/strict counters only')
      const limits = resolveBatchLimits({ ...options, diagnostics })
      if (activeEditedIterator) throw new IfcInvalidStateError('an edited geometry iterator is already active')
      const activeRaw = requireRaw()
      applyLiveCurveQuality(activeRaw, request.curveQuality, request.explicitQuality)
      const created = createEditedGeometryIterator(activeRaw, requireMemory(), handle, request.flags, request.ids, limits, request.cap, request.expected, () => {
        activeEditedIterator = undefined
        detachEditedIterator = undefined
      }, request.selector)
      activeEditedIterator = created.iterator
      detachEditedIterator = created.detach
      return created.iterator
    },
    streamEditedGeometry(caller?: IfcEditedGeometryStreamOptions) {
      // The session's validator: options read once, frame entries finite numbers.
      const copied = copyStreamOptions(caller)
      checkOptionKeys(copied, editedStreamKeys, 'streamEditedGeometry()')
      const frame = copied.frame === undefined ? undefined : copyStreamFrame(copied.frame)
      const { frame: _frame, windowBytes: callerWindow, ...rest } = copied
      const windowBytes = resolveWindowBytes(callerWindow)
      const request = resolveEditedGeometry('streamEditedGeometry()', rest)
      const options = request.options as IfcEditedGeometryBatchOptions
      const diagnostics = options.diagnostics ?? 'best_effort'
      if (!['best_effort', 'strict'].includes(diagnostics)) throw new IfcInvalidArgumentError('edited geometry streams support best_effort/strict counters only')
      const limits = resolveBatchLimits({ ...options, diagnostics })
      const activeRaw = requireRaw()
      applyLiveCurveQuality(activeRaw, request.curveQuality, request.explicitQuality)
      const pin = pinCurrent(activeRaw, handle, request.expected)
      try { activeRaw.liveBeginStream(handle, pin.id, request.flags, { ...limits, windowBytes, limitBytes: request.cap, ...(frame === undefined ? {} : { frame }) }, pin.owner) }
      catch (error) {
        try { activeRaw.livePinRelease(handle, pin.id, pin.owner) } catch { /* Preserve the primary error. */ }
        throw error
      }
      const created = createEditedGeometryStream(activeRaw, requireMemory(), pin.revision, {
        next: r => r.liveStreamNext(handle),
        info: r => r.liveStreamInfo(handle),
        close: r => {
          try { r.liveCloseStream(handle) }
          finally { r.livePinRelease(handle, pin.id, pin.owner) }
        },
      }, () => { activeStreams.delete(created.stream) })
      activeStreams.set(created.stream, created.detach)
      return created.stream
    },
    getGeometryAdmission() {
      assertModelState(['open', 'sealed', 'editing'], 'getGeometryAdmission()')
      const activeRaw = requireRaw()
      if (!activeRaw.liveGeometrySupported()) throw new IfcAbiError('WASM module does not support edited geometry')
      return editedGeometryAdmission(activeRaw, handle)
    },
    getEditedGeometryStats() {
      assertModelState(['open', 'sealed', 'editing'], 'getEditedGeometryStats()')
      return lastEditedGeometryStats(requireRaw(), handle)
    },
    openGeometryRefreshScene(caller: import('./geometry-refresh.types.js').IfcGeometryRefreshSceneOptions = {}) {
      const options = copySceneOptions(caller)
      checkOptionKeys(options, refreshSceneKeys, 'openGeometryRefreshScene()')
      const { modelOrigin: _origin, sceneProducts: _products, cacheState: _cache, cacheBailedOut: _bailed, maxRequestBytes: _cap, ...render } = options
      const request = resolveEditedGeometry('openGeometryRefreshScene()', render)
      const activeRaw = requireRaw()
      if (!activeRaw.refreshSupported()) throw new IfcAbiError('WASM module does not support geometry refresh')
      applyLiveCurveQuality(activeRaw, request.curveQuality, request.explicitQuality)
      const snapshot = options.cacheState === 'snapshot'
      const layout = snapshot ? snapshotLayout : editedLayout
      const scene = openGeometryRefreshScene(activeRaw, handle, request.flags, options, request.expected,
        refreshKey(request.flags, request.curveQuality), state === 'sealed' ? undefined : layout)
      sceneQualities.set(scene.id, { quality: request.curveQuality, explicit: request.explicitQuality })
      return scene
    },
    refreshGeometry(scene: import('./geometry-refresh.types.js').IfcGeometryRefreshScene, caller: import('./geometry-refresh.types.js').IfcGeometryRefreshOptions = {}) {
      assertModelState(['open', 'sealed', 'editing'], 'refreshGeometry()')
      const options = copyRefreshOptions(caller)
      checkOptionKeys(options, refreshKeys, 'refreshGeometry()')
      const activeRaw = requireRaw()
      if (!activeRaw.refreshSupported()) throw new IfcAbiError('WASM module does not support geometry refresh')
      if (activeBatchIterator) throw new IfcInvalidStateError('close the geometry batch iterator before refreshing geometry')
      // A closed or trapped model detaches a full stream without entering WASM.
      const result = refreshEditedGeometry(activeRaw, requireMemory(), handle, scene, options, () => lastEditedGeometryStats(activeRaw, handle), {
        opened: (stream, detach) => { activeStreams.set(stream, detach) },
        closed: stream => { activeStreams.delete(stream) },
      }, () => {
        const saved = sceneQualities.get(scene.id)
        if (saved !== undefined) {
          applyFixedLiveCurveQuality(activeRaw, saved.quality, saved.explicit)
        } else {
          const fallback = resolvePrepareOptions({ render: {}, metadata: false }).render!.curveQuality
          applyLiveCurveQuality(activeRaw, fallback, false)
        }
      })
      if (result.kind === 'full') {
        const saved = sceneQualities.get(scene.id)
        if (saved) editedLayout = captureRefreshInstances(activeRaw, result.geometry.renderData, result.contentRevision, refreshKey(scene.flags, saved.quality), state === 'sealed', !!scene.frame)
      }
      return result
    },
    publishGeometryRefresh(scene: import('./geometry-refresh.types.js').IfcGeometryRefreshScene, refresh: import('./geometry-refresh.types.js').IfcGeometryRefresh) {
      assertModelState(['open', 'sealed', 'editing'], 'publishGeometryRefresh()')
      assertPatchScene(scene, refresh)
      const activeRaw = requireRaw()
      if (refresh.kind === 'full_stream') {
        // Publication swaps in the whole drained scene; the native patch is
        // released either way, so the stream ends here too.
        const stream = refresh.stream as IfcEditedGeometryStream
        if (stream.getSummary()?.finished !== true) throw new IfcInvalidStateError('drain the full refresh stream before publishing it')
        stream.close()
      }
      try { activeRaw.refreshPublish(handle, scene.id, refresh.token, refresh.owner) }
      catch (error) {
        // Native refuses an unknown scene or a wrong owner before it reaches
        // the patch, and keeps it; any later refusal destroys it. A full
        // patch native still reports is kept (and stays discardable).
        if (!(refresh.kind === 'full_stream' && fullPatchLive(refresh))) nativePublishConsumed.add(refresh)
        throw error
      }
      nativePublishConsumed.add(refresh)
      // Do this only after native publication succeeds. A pending, discarded
      // or stale patch has no authority over registrations for another scene.
      const info = activeRaw.refreshSceneInfo(handle, scene.id, scene.owner)
      // Native scenes already registered retain their own copies. A newly
      // displayed table must not inherit an intervening preparation, even
      // if the caller reuses that preparation's origin object.
      if (editedLayout?.revision === info.revision) editedLayout = undefined
      return sceneOf(scene.flags, info)
    },
    discardGeometryRefresh(refresh: import('./geometry-refresh.types.js').IfcGeometryRefresh) {
      if (refresh.kind !== 'moves' && refresh.kind !== 'patch' && refresh.kind !== 'full_refresh_required' && refresh.kind !== 'full_stream') return
      if (state === 'closed') return
      if (refresh.kind === 'full_stream') (refresh.stream as IfcEditedGeometryStream).close()
      requireRaw().refreshDiscard(handle, refresh.token, refresh.owner)
    },
    closeGeometryRefreshScene(scene: import('./geometry-refresh.types.js').IfcGeometryRefreshScene) {
      if (state === 'closed') return
      requireRaw().refreshSceneClose(handle, scene.id, scene.owner)
      sceneQualities.delete(scene.id)
    },
    async prepare(options: Parameters<IfcModel['prepare']>[0] = {}) {
      assertModelState(['open'], 'prepare()')
      if (activeBatchIterator) throw new IfcInvalidStateError('close the geometry batch iterator before prepare()')
      checkPrepareOptions(options)
      const resolved = resolvePrepareOptions(options)
      const explicitQuality = typeof options.render === 'object' && options.render !== null && options.render.curveQuality !== undefined
      checkCurveQuality(resolved.render?.curveQuality, explicitQuality)
      const activeRaw = requireRaw()
      if (hasEdited) activeRaw.checkPrepare(handle)
      semanticTolerant = resolved.semanticIndex === 'tolerant'
      let diagnosticsConfigured = false
      state = 'preparing'
      try {
        const projection = resolved.metadata
        if (projection !== undefined) {
          if (projection.entityTypes.length > 0 && projection.includeSubtypes) {
            checkSubtypeQueriesSupported()
          }
          for (const type of projection.entityTypes) {
            activeRaw.projectMetadataType(handle, type)
          }
          for (const attribute of projection.attributes) {
            activeRaw.projectMetadataAttribute(handle, attribute)
          }
        }
        const render = resolved.render
        const selected = selectGeometryIDs(render)
        configureCurveQuality(render?.curveQuality, explicitQuality)
        if (render !== undefined && render.diagnostics !== 'off') {
          activeRaw.configureGeometryDiagnostics(handle, render.diagnostics === 'strict' ? 2 : 1, render.diagnosticCapacity)
          diagnosticsConfigured = true
        }
        if (render?.selector) activeRaw.prepareRepresentation(handle, prepareFlags(resolved), selected, render.selector)
        else if (selected === undefined) activeRaw.prepare(handle, prepareFlags(resolved))
        else activeRaw.prepareSelected(handle, prepareFlags(resolved), selected)
        const report = diagnosticsConfigured ? activeRaw.geometryReport(handle) : undefined
        state = 'sealed'
        const activeMemory = requireMemory()
        const sealed = new SealedMemory(
          activeMemory.buffer,
          () => memory?.buffer ?? new ArrayBuffer(0),
        )
        sealedMemory = sealed
        const descriptor = render && activeRaw.renderDescriptor(handle)
        const renderData = descriptor === undefined ? undefined : createRenderData(sealed, descriptor)
        if (render && renderData && selected === undefined && !render.selector) {
          const flags = prepareFlags({ render, metadata: undefined, semanticIndex: false }) & ~PREPARE_FLAG_RENDER
          snapshotKey = refreshKey(flags, configuredQuality ?? null)
          refreshSource(renderData.modelOrigin, BigInt(nativeRevision), snapshotKey)
        }
        if (descriptor !== undefined) sealedDescriptor = new Uint8Array(sealed.buffer, descriptor, RENDER_DESCRIPTOR_SIZE).slice()
        const metadata =
          projection === undefined
            ? undefined
            : createMetadataTable(
                sealed,
                activeRaw.metadataDescriptor(handle),
              )
        const semanticIndex = resolved.semanticIndex
          ? createSemanticRelationIndex(
              sealed,
              activeRaw.semanticIndexDescriptor(handle),
              info.entityCount,
            )
          : undefined
        preparedControl = createPreparedModel(
          model,
          renderData,
          metadata,
          semanticIndex,
          report,
        )
        return preparedControl.prepared
      } catch (error) {
        if (diagnosticsConfigured && fault === undefined && error instanceof IfcError) {
          try {
            const report = requireRaw().geometryReport(handle)
            if (report !== undefined) error.report = report
          }
          catch (reportError) { error.message += `; geometry report unavailable: ${String(reportError)}` }
        }
        model.close()
        throw error
      }
    },
    close() {
      if (state === 'closed') return
      const activeRaw = raw
      try {
        // A trapped instance must not be entered again, not even to close.
        if (fault === undefined) {
          try { activeBatchIterator?.close() }
          finally {
            // The edited iterator holds a pin and native batches of this model.
            try { activeEditedIterator?.close() }
            finally {
              // Each stream closes on its own: one failure leaves none attached.
              let failure: unknown
              for (const [stream, detach] of [...activeStreams]) {
                try { stream.close() } catch (error) { failure ??= error; detach() }
              }
              try { activeRaw?.close(handle) }
              finally { if (failure !== undefined) throw failure }
            }
          }
        }
      } finally {
        releaseInstance()
      }
    },
    [Symbol.dispose]() {
      model.close()
    },
    assertReadable,
    isLiveSlot(entityIndex: number) {
      if (entityIndex < 0 || entityIndex >= slotHighWater) return false
      if (!hasEdited && state !== 'editing') return true
      const activeRaw = requireRaw()
      if (activeRaw.isLiveSlot !== undefined) return activeRaw.isLiveSlot(handle, entityIndex)
      try { activeRaw.entityExpressID(handle, entityIndex); return true }
      catch (error) { if (error instanceof IfcIntegerRangeError) return false; throw error }
    },
    expressIDAt(entityIndex: number) {
      assertReadable('entity Express ID lookup')
      return requireRaw().entityExpressID(handle, entityIndex)
    },
    typeIDAt(entityIndex: number) {
      assertReadable('entity type lookup')
      // Unedited rows answer from the borrowed column; others (and errors) from WASM.
      const typeIDs = baseView()?.typeIDs
      if (typeIDs !== undefined && entityIndex >>> 0 === entityIndex && entityIndex < typeIDs.length) return typeIDs[entityIndex]!
      return requireRaw().entityTypeID(handle, entityIndex)
    },
    typeName(typeID: number) {
      assertReadable('entity type-name lookup')
      const cached = typeNames.get(typeID)
      if (cached !== undefined) return cached
      const name = requireRaw().typeName(handle, typeID)
      typeNames.set(typeID, name)
      return name
    },
    attributeCountAt(entityIndex: number) {
      assertReadable('entity attribute-count lookup')
      return requireRaw().entityAttributeCount(handle, entityIndex)
    },
    attributeIndex(typeID: number, name: string) {
      assertReadable('entity attribute-name lookup')
      const cached = attributeIndices.get(typeID)?.get(name)
      if (cached !== undefined) return cached
      const index = requireRaw().attributeIndex(handle, typeID, name)
      if (index !== undefined) {
        if (attributeCacheEntries >= 4096) {
          attributeIndices.clear()
          attributeCacheEntries = 0
        }
        let attributes = attributeIndices.get(typeID)
        if (attributes === undefined) {
          attributes = new Map()
          attributeIndices.set(typeID, attributes)
        }
        attributes.set(name, index)
        attributeCacheEntries++
      }
      return index
    },
    valueAt(entityIndex: number, path: readonly number[]) {
      assertReadable('entity value lookup')
      return requireRaw().entityValue(handle, entityIndex, path)
    },
    /** String/enum text; `null` for other scalars; `undefined` to decode fully. */
    stringAt(entityIndex: number, attributeIndex: number) {
      assertReadable('entity value lookup')
      return requireRaw().entityString(handle, entityIndex, attributeIndex)
    },
    *valueTokensAt(entityIndex: number, attributeIndex: number) {
      assertReadable('entity value stream')
      const cursorGeneration = wrapperGeneration
      const tokens = requireRaw().entityValueTokens(
        handle, entityIndex, attributeIndex,
      )
      while (true) {
        assertReadable('entity value stream')
        if (cursorGeneration !== wrapperGeneration) throw new IfcClosedModelError('value stream belongs to an older revision')
        const token = tokens.next()
        if (token.done) return
        yield token.value
      }
    },
    entityIndexForExpressID(expressID: bigint) {
      assertReadable('Express ID lookup')
      return requireRaw().entityIndexForExpressID(handle, expressID)
    },
    entityIndexForGuid(guid: string) {
      assertReadable('GUID lookup')
      // The raw adapter's immutable GUID cache belongs to M1-5. Do not reuse
      // that cache after publication of an edited revision; the uncached
      // export follows STEP output order through the overlay.
      if (state === 'editing') return requireRaw().entityIndexForGlobalId(handle, guid)
      return requireRaw().entityIndexForGuid(handle, guid)
    },
    typeIDForName(type: string) {
      assertReadable('type lookup')
      const cached = typeIDsByName.get(type)
      if (cached !== undefined || typeIDsByName.has(type)) return cached
      const id = requireRaw().typeIDForName(handle, type)
      if (typeIDsByName.size >= 1024) typeIDsByName.clear()
      typeIDsByName.set(type, id)
      return id
    },
    typeIsA(instanceTypeID: number, queryTypeID: number) {
      assertReadable('type hierarchy lookup')
      return requireRaw().typeIsA(handle, instanceTypeID, queryTypeID)
    },
    assertSubtypeQueriesSupported(typeID?: number) {
      assertReadable('entities.byType()')
      checkSubtypeQueriesSupported(typeID)
    },
    typeSelectionCount(typeID: number, includeSubtypes: boolean) {
      assertReadable('type selection count lookup')
      return requireRaw().typeSelectionCount(
        handle,
        typeID,
        includeSubtypes,
      )
    },
    nextEntityMatchingType(
      typeID: number,
      includeSubtypes: boolean,
      fromIndex: number,
    ) {
      assertReadable('type selection lookup')
      return requireRaw().nextEntityMatchingType(
        handle,
        typeID,
        includeSubtypes,
        fromIndex,
      )
    },
    /**
     * Present base types a selection matches, or `undefined` once edited or on
     * modules without borrowed base rows. Builds the type index on first use.
     */
    baseSelectionTypes(typeID: number, includeSubtypes: boolean) {
      assertReadable('type selection lookup')
      const index = baseTypeIndex()
      if (index === undefined) return undefined
      if (!includeSubtypes) return index.offsets[typeID] !== index.offsets[typeID + 1] ? [typeID] : []
      return index.present.filter(type => type === typeID || model.typeIsA(type, typeID))
    },
    /**
     * Ascending base rows of `types`, or `undefined` once edited. One type
     * borrows its bucket of the model's index: callers copy it before
     * retaining and never mutate it. Several types are gathered into a fresh
     * array by one scan of the type column.
     */
    baseRows(types: readonly number[]) {
      assertReadable('type selection lookup')
      const index = baseTypeIndex()
      const typeIDs = base?.typeIDs
      if (index === undefined || typeIDs === undefined) return undefined
      if (types.length === 0) return new Uint32Array(0)
      if (types.length === 1) return index.rows.subarray(index.offsets[types[0]!], index.offsets[types[0]! + 1])
      const mask = new Uint8Array(index.present[index.present.length - 1]! + 1)
      let count = 0
      for (const type of types) { mask[type] = 1; count += index.offsets[type + 1]! - index.offsets[type]! }
      const rows = new Uint32Array(count)
      for (let row = 0, at = 0; at < count; row++) if (mask[typeIDs[row]!] === 1) rows[at++] = row
      return rows
    },
    /** u32 Express IDs of base rows, or `undefined` when IDs need u64 or the model was edited. */
    baseExpressIDs(rows: Uint32Array) {
      assertReadable('type selection lookup')
      const ids = baseView()?.expressIDs
      if (ids === undefined) return undefined
      const out = new Uint32Array(rows.length)
      for (let i = 0; i < rows.length; i++) out[i] = ids[rows[i]!]!
      return out
    },
    rawLineAt(entityIndex: number) {
      assertReadable('entity source-line lookup')
      return requireRaw().entityLine(handle, entityIndex)
    },
  }
  // Detach every view and drop the instance. Runs on close and on a trap.
  function releaseInstance() {
    const activeMemory = memory
    try {
      activeMemory?.grow(0)
    } finally {
      sealedMemory?.detach()
      ownedIndex?.revoke()
      ownedIndex = undefined
      anchors = undefined
      observedBuffer = new ArrayBuffer(0)
      state = 'closed'
      preparedControl?.markDisposed()
      // A retained closed model must not keep the prepared tables: their
      // detached views still reference the whole WebAssembly.Memory.
      preparedControl = undefined
      activeBatchIterator = undefined
      // A trapped instance must not be entered to close the edited iterator.
      detachEditedIterator?.()
      for (const detach of [...activeStreams.values()]) detach()
      activeStreams.clear()
      sceneQualities.clear()
      snapshotLayout = editedLayout = undefined
      raw = undefined
      memory = undefined
      sealedMemory = undefined
      typeIndex = base = undefined
      subtypeQueriesSupported = undefined
      typeNames.clear()
      typeIDsByName.clear()
      attributeIndices.clear()
      attributeCacheEntries = 0
    }
  }
  // The listener must not capture `initialRaw`: every closure in this function
  // shares one context, so the closed model would keep the instance and its
  // linear memory alive for as long as the caller holds the model.
  initialRaw.onFault((trap) => {
    fault = trap
    releaseInstance()
  })
  modelFaults.set(model, () => fault)
  // M6 A1a read views borrow the raw adapter only for the duration of a call.
  readViewAccess.set(model, () => ({
    raw: requireRaw(),
    handle,
    memory: requireMemory(),
    hasActiveBatch: () => activeBatchIterator !== undefined,
    prepareClashGeometry(source, options, onTranslations) {
      const request = resolveEditedGeometry('detectClashes()', options)
      const activeRaw = requireRaw()
      applyLiveCurveQuality(activeRaw, request.curveQuality, request.explicitQuality)
      const flags = onTranslations ? request.flags + 0x80000000 : request.flags
      return prepareEditedGeometry(activeRaw, requireMemory(), handle, flags, request.ids, request.cap, undefined, undefined, source, request.selector, onTranslations).renderData
    },
    applyLiveCurveQuality: (quality, explicit) => applyLiveCurveQuality(requireRaw(), quality, explicit),
  }))
  editingControls.set(model, {
    rebindSessionPrepared() {
      // Reborrow the sealed descriptors after a clash run or intervening
      // live preparation has grown memory and detached the old views.
      if (!sealedMemory || !preparedControl || sealedMemory.buffer === requireMemory().buffer) return
      const old = preparedControl.prepared
      const raw = requireRaw()
      const sealed = new SealedMemory(requireMemory().buffer, () => requireMemory().buffer)
      const descriptor = old.renderData && raw.renderDescriptor(handle)
      const data = descriptor === undefined ? undefined : createRenderData(sealed, descriptor)
      // Memory growth detaches views, but the sealed descriptor still
      // identifies the same snapshot. Never transfer IDs to a new table.
      const source = old.renderData && refreshSources.get(old.renderData.modelOrigin)
      if (data && source) {
        const bytes = new Uint8Array(sealed.buffer, descriptor, RENDER_DESCRIPTOR_SIZE)
        if (sealedDescriptor?.every((value, i) => value === bytes[i])) refreshSources.set(data.modelOrigin, source)
      }
      const metadata = old.getMetadata() && createMetadataTable(sealed, raw.metadataDescriptor(handle))
      const index = old.getSemanticIndex() && createSemanticRelationIndex(sealed, raw.semanticIndexDescriptor(handle), info.entityCount)
      const next = createPreparedModel(model, data, metadata, index, old.report)
      preparedControl.markDisposed()
      preparedControl = next
      sealedMemory = sealed
      observeMemory()
      return next.prepared
    },
    hasPublishedEdits() { return nativeRevision !== 0 },
    canClearHistory() {
      assertModelState(['open', 'editing'], 'canClearHistory()')
      return requireRaw().editClearHistoryPreflight(handle)
    },
    summary() {
      assertModelState(['open', 'editing'], 'getChangeSummary()')
      const activeRaw = requireRaw()
      const summary = activeRaw.editSummary(handle)
      const current = activeRaw.modelInfo(handle)
      return {
        revision: toSafeNumber(summary.revision, 'model revision'),
        touchedIDs: summary.touchedIDs,
        ...(summary.createdRange === undefined ? {} : { createdRange: summary.createdRange }),
        semanticsChanged: summary.relationshipRecordsChanged,
        geometryChanged: summary.geometryAffectingChanged,
        slotHighWater: current.slotHighWater,
        entityCount: current.entityCount,
      }
    },
    mutate(operation, edits = [], beforeInvalidate) {
      assertModelState(['open', 'editing'], operation)
      if (state === 'open') {
        const before = requireRaw().editRevision(handle)
        if (operation === 'commit') model.edit.commit(edits)
        else model.edit[operation]()
        beforeInvalidate?.()
        const control = modelEditingControl(model), change = control.summary()
        return { contentRevision: requireRaw().editRevision(handle), editing: control.status(), change: BigInt(change.revision) === before ? { ...change, touchedIDs: [], semanticsChanged: false, geometryChanged: false } : change }
      }
      const activeRaw = requireRaw()
      let published = false
      try {
        const control = modelEditingControl(model)
        const beforeNative = toSafeNumber(activeRaw.editRevision(handle), 'model revision')
        if (beforeNative !== nativeRevision) control.refresh(control.summary(), beforeInvalidate)
        if (operation === 'commit') {
          // Encode and validate the complete host batch before opening a native
          // transaction. No staged transaction spans a worker/query boundary.
          const staged = edits.map((edit, requestIndex) => {
            try {
              if (!Number.isInteger(edit.attribute) || edit.attribute < 0 || edit.attribute > 0xffffffff) throw new IfcInvalidArgumentError(typeof edit.attribute === 'string' ? 'Attribute is a name. Use setAttribute(id, name, value) instead of commit({attribute: name}).' : 'attribute must be u32. Use setAttribute(id, name, value) for named attributes.')
              const normalized = copyEditValue(edit.value)
              return { id: editEntityId(edit.expressID), attribute: edit.attribute, value: validateAttributeInput(normalized, editContext, edit.expressID, edit.attribute, requestIndex) }
            } catch (error) { return editErrorContext(error, { requestIndex }) }
          })
          activeRaw.editBegin(handle)
          try {
            for (const [requestIndex, edit] of staged.entries()) {
              try { activeRaw.editSetTyped(handle, edit.id, edit.attribute, edit.value) }
              catch (error) { editErrorContext(error, { requestIndex }) }
            }
            activeRaw.editCommit(handle)
          } catch (error) {
            // Some core failures already abort. Preserve the original failure.
            try { activeRaw.editAbort(handle) } catch { /* Already aborted. */ }
            attributeBatchFailure(error, edits)
          }
        } else if (operation === 'clearHistory') { activeRaw.editClearHistory(handle); valueOnlyEntries.clear(); wrapperGeneration++ }
        else if (operation === 'undo') activeRaw.editUndo(handle)
        else activeRaw.editRedo(handle)
        published = true
        const change = control.summary()
        if (change.revision !== beforeNative) control.refresh(change, beforeInvalidate, false, operation)
        else {
          observeMemory()
          // No publication: do not return the preceding transaction's payload.
          return { contentRevision: requireRaw().editRevision(handle), editing: control.status(), change: { ...change, touchedIDs: [], semanticsChanged: false, geometryChanged: false } }
        }
        return { contentRevision: requireRaw().editRevision(handle), editing: control.status(), change }
      } catch (error) {
        // Publication succeeded but host follow-up failed (for example OOM).
        // Closing prevents any stale resolver/wrapper from appearing current.
        if (published) model.close()
        throw error
      }
    },
    enter(options = {}, beforeRelease) {
      // Check sealed both before and after reading caller options: a getter
      // cannot transition an open model into editing, nor close a session it
      // opened re-entrantly.
      assertModelState(['sealed'], 'enterEditing()')
      const requestedAnchors = options.anchors
      assertModelState(['sealed'], 'enterEditing()')
      const policy = requestedAnchors ?? (preparedControl?.prepared.renderData === undefined ? 'none' : 'owned')
      if (!['owned', 'retain-projection', 'none'].includes(policy)) throw new IfcInvalidArgumentError('unknown anchor policy')
      // All fallible host allocations precede release of the sealed owners.
      const nextAnchors = policy === 'owned' ? ownProductAnchors(model) : undefined
      modelEditingControl(model).rebindSessionPrepared()
      const displayed = preparedControl?.prepared.renderData
      if (displayed && snapshotKey !== undefined) {
        snapshotLayout = captureRefreshInstances(requireRaw(), displayed, BigInt(nativeRevision), snapshotKey, true)
      }
      // Without a prepared index, editing builds one on the first rich query.
      const index = preparedControl?.prepared.getSemanticIndex()
      const nextIndex = index === undefined ? undefined : ownSemanticIndex(index, info.entityCount)
      beforeRelease?.()
      sealedMemory?.detach()
      preparedControl?.markDisposed()
      preparedControl = undefined
      try {
        editingCall(requireRaw(), 'slopifc_wasm_edit_enter', handle, policy === 'retain-projection' ? 1 : 0)
        revision = nativeRevision = toSafeNumber(requireRaw().editRevision(handle), 'model revision')
        state = 'editing'
        wrapperGeneration++
        typeIndex = base = undefined
        anchors = nextAnchors
        retainedProjection = policy === 'retain-projection'
        ownedIndex = nextIndex
        topologyGeneration++
        indexGeneration++
        // Explicitly detach raw borrowed arrays even if no allocation grows memory.
        requireMemory().grow(0)
        observeMemory()
        sealedMemory = undefined
        return nextIndex?.index
      } catch (error) { nextIndex?.revoke(); model.close(); throw error }
    },
    refresh(requested, beforeInvalidate, forceSemantics = false, operation) {
      assertModelState(['editing'], 'refresh editing revision')
      const change = modelEditingControl(model).summary()
      if (requested.revision !== change.revision ||
          (requested.slotHighWater !== undefined && requested.slotHighWater !== change.slotHighWater) ||
          (requested.entityCount !== undefined && requested.entityCount !== change.entityCount) ||
          requested.semanticsChanged !== change.semanticsChanged || requested.geometryChanged !== change.geometryChanged) {
        throw new IfcInvalidArgumentError('revision and row counts must match the native summary')
      }
      if (change.revision < nativeRevision) throw new IfcAbiError('native revision moved backwards')
      if (change.revision === nativeRevision && !forceSemantics) return ownedIndex?.index
      // Registered scenes own their layouts. A new scene can only open at
      // the head, so release the host copies once that revision has passed.
      if (change.revision !== nativeRevision) snapshotLayout = editedLayout = undefined
      const nextBound = change.slotHighWater!
      const nextCount = change.entityCount!
      if (!Number.isSafeInteger(nextBound) || nextBound < slotHighWater || !Number.isSafeInteger(nextCount) || nextCount < 0 || nextCount > nextBound) throw new IfcInvalidArgumentError('invalid revision row counts')
      const old = ownedIndex
      if (forceSemantics || !operation || operation === 'commit' || operation === 'clearHistory') valueOnlyEntries.clear()
      const key = summaryKey(change)
      if (operation === 'propertyValues' && key && change.semanticsChanged && !change.geometryChanged) {
        const active = requireRaw()
        const property = active.typeIDForName(handle, 'IFCPROPERTYSINGLEVALUE')
        const propertySet = active.typeIDForName(handle, 'IFCPROPERTYSET')
        // setPropertyValues preserves existing record types. A new scalar and
        // a rewritten HasProperties list affect no semantic-index edge. Any
        // relationship/type-object change falls back to the native rebuild.
        if ((change.touchedIDs ?? []).every(id => {
          const row = active.entityIndexForExpressID(handle, BigInt(id))
          if (row === undefined) return false
          const type = active.entityTypeID(handle, row)
          return type === property || type === propertySet
        })) valueOnlyEntries.add(key)
      }
      const valueOnly = !!key && !!operation && valueOnlyEntries.has(key)
      const topologyChanged = forceSemantics || (change.semanticsChanged && !valueOnly)
      if (topologyChanged) topologyGeneration++
      // Invalidate immediately, rebuild only on the first rich query. Scalar
      // identity requests never pay the relationship-index scan.
      const next = !topologyChanged && old !== undefined
        ? ownSemanticIndex(old.index, nextBound) : undefined
      beforeInvalidate?.()
      old?.revoke()
      ownedIndex = next
      slotHighWater = nextBound
      liveCount = nextCount
      const skippedRevisions = change.revision > nativeRevision + 1
      revision = change.revision
      nativeRevision = change.revision
      wrapperGeneration++
      indexGeneration++
      observeMemory()
      queueEditIdentityInvalidation(model, change.touchedIDs ?? [], skippedRevisions || change.createdRange !== undefined)
      return ownedIndex?.index
    },
    topologyGeneration: () => topologyGeneration,
    index() {
      assertModelState(['editing'], 'editing semantic index')
      if (ownedIndex !== undefined) return ownedIndex.index
      editingCall(requireRaw(), 'slopifc_wasm_edit_index', handle, semanticTolerant ? 2 : 1)
      try {
        const borrowedMemory = new SealedMemory(requireMemory().buffer)
        const index = createSemanticRelationIndex(borrowedMemory, requireRaw().semanticIndexDescriptor(handle), slotHighWater)
        ownedIndex = ownSemanticIndex(index, slotHighWater)
        borrowedMemory.detach()
        indexGeneration++
        observeMemory()
        return ownedIndex.index
      } finally { editingCall(requireRaw(), 'slopifc_wasm_edit_index', handle, 0) }
    },
    status() {
      assertModelState(['open', 'editing'], 'editing state')
      observeMemory()
      return { state: 'editing', revision: state === 'open' ? toSafeNumber(requireRaw().editRevision(handle), 'model revision') : revision, renderedRevision: 0, memoryGeneration, indexGeneration,
        anchorTableBytes: anchors?.byteLength ?? 0, anchorCount: anchors?.anchorCount ?? 0,
        semanticBytes: ownedIndex?.byteLength ?? 0 }
    },
  })
  const profiledControl = editingControls.get(model)! as unknown as Record<string, unknown>
  if (editProfilingEnabled()) for (const name of ['enter', 'summary', 'refresh', 'index', 'mutate']) {
    const call = profiledControl[name]
    if (typeof call === 'function') profiledControl[name] = (...args: unknown[]) => profileSync(`model.${name}`, () => Reflect.apply(call, undefined, args))
  }
  // Extra entity-query methods are intentional; keep the public surface checked.
  const _public: IfcModel = model
  void _public
  entities = createEntityStore(model)
  return model
}

/** Prepare directly from the read-view registry in the owning session queue. */
export function prepareSelectedViewGeometry(model: IfcModel, selection: ViewSelection | number, options: IfcViewGeometryOptions) {
  if (model.getState() === 'sealed') throw new IfcInvalidStateError('enter editing before preparing read-view geometry')
  const { raw, handle, memory, hasActiveBatch, applyLiveCurveQuality } = modelReadViewAccess(model)
  if (!raw.viewSupported()) throw new IfcReadViewError('unsupported', 'view: this WASM binary has no read-view exports')
  if (!raw.liveGeometrySupported()) throw new IfcAbiError('WASM module does not support edited geometry')
  if (hasActiveBatch()) throw new IfcInvalidStateError('close the geometry batch iterator before edited geometry')
  checkOptionKeys(options, viewGeometryKeys, 'prepareViewGeometry()')
  if (!Array.isArray(options.expressIDs)) throw new IfcInvalidArgumentError('view geometry requires expressIDs')
  const { resolved, cap } = validateEditedOptions(options)
  const ids = resolved.render && resolved.render.expressIDs
  if (!ids) throw new IfcInvalidArgumentError('view geometry requires expressIDs')
  const acquired = typeof selection !== 'number'
  try {
    applyLiveCurveQuality(resolved.render!.curveQuality, options.curveQuality !== undefined)
    const view = acquired ? acquireSelectedView(raw, handle, selection) : selection
    const result = withCleanup(
      () => prepareEditedGeometry(raw, memory, handle, prepareFlags(resolved) & ~PREPARE_FLAG_RENDER, ids, cap, undefined, options.modelOrigin, view, resolved.render?.selector),
      () => { if (acquired) raw.viewRelease(handle, view) },
    )
    if (options.modelOrigin) rememberBatch(result.renderData.modelOrigin)
    return result
  } catch (error) {
    throw readViewError(error)
  }
}

/** Open model plus the internal entity/query surface used by stores and snapshots. */
export type IfcModelAccess = ReturnType<typeof createIfcModel>

function createPreparedModel(
  model: IfcModel,
  renderData: IfcRenderData | undefined,
  metadata: IfcMetadataTable | undefined,
  semanticIndex: IfcSemanticRelationIndex | undefined,
  report: import('./geometry-report.js').GeometryReport | undefined,
) {
  let isDisposed = false
  const prepared = {
    model,
    ...(renderData === undefined ? {} : { renderData }),
    ...(report === undefined ? {} : { report }),
    getMetadata() {
      if (isDisposed) throw new IfcClosedModelError()
      return metadata
    },
    getSemanticIndex() {
      if (isDisposed) throw new IfcClosedModelError()
      return semanticIndex
    },
    isDisposed() {
      return isDisposed
    },
    dispose() {
      if (isDisposed) return
      isDisposed = true
      model.close()
    },
    [Symbol.dispose]() {
      prepared.dispose()
    },
  } satisfies IfcPreparedModel
  return {
    prepared,
    markDisposed() {
      isDisposed = true
      // Views of a detached WASM buffer still reference their
      // WebAssembly.Memory in V8, so drop the tables nothing can read now.
      metadata = undefined
      semanticIndex = undefined
    },
  }
}
