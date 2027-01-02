import { IfcInvalidArgumentError } from '../errors.js'
import type { IdsOptions } from '../ids/ids.types.js'
import type { IfcElementDataOptions } from '../snapshot/element-data.js'
import type { PrepareSnapshotOptions } from '../snapshot/snapshot.types.js'
import type { OpenSessionOptions } from '../snapshot/session.types.js'
import type { IfcCreateModelOptions } from './authoring.js'
import type { IfcClashOptions, IfcClashSetEntry } from './clash.types.js'
import type { IfcCompareLimits, IfcFileCompareRequest, IfcSessionCompareRequest } from './compare.js'
import type { IfcConversionGeometryOptions, IfcConvertOptions } from './conversion.types.js'
import type { IfcEditedGeometryBatchOptions, IfcGeometryPrepareOptions, IfcViewGeometryOptions } from './edited-geometry.types.js'
import type { IfcGeometryBatchOptions } from './geometry-batches.types.js'
import type { IfcGeometryRefreshOptions, IfcGeometryRefreshSceneOptions } from './geometry-refresh.types.js'
import type { IfcEditedGeometryStreamOptions } from './geometry-stream.types.js'
import type { CurveQualityOptions, MetadataProjection, PrepareOptions, RenderOptions } from './prepare-options.types.js'
import type { CreateSlopIfcOptions } from './runtime.types.js'
import type { IfcLiveValidationOptions, IfcPreflightOptions } from './validation.js'

/** Every key of `T`, so the compiler refuses a table that misses or invents one. */
type Keys<T> = { readonly [K in keyof Required<T>]: true }

const representation = { representation: true, contextId: true, targetScale: true } as const
const selection = { expressIDs: true, entityTypes: true, includeSubtypes: true } as const
const output = { scopes: true, subtractOpenings: true, coordinateToOrigin: true, includeBounds: true, includeNormals: true, creaseNormals: true } as const
const batchLimits = { diagnostics: true, targetBytes: true, outputLimitBytes: true, scratchLimitBytes: true, contextLimitBytes: true, cacheLimitBytes: true } as const
const edited = { ...output, curveQuality: true, expectedRevision: true, maxRequestBytes: true } as const
const wasmSource = { wasmUrl: true, wasmBinary: true, wasmModule: true, initialMemoryPages: true, maximumMemoryPages: true } as const

export const createKeys: Keys<CreateSlopIfcOptions> = { ...wasmSource, fetch: true }
export const openKeys: Keys<{ sourceName?: string }> = { sourceName: true }
export const createModelKeys: Keys<IfcCreateModelOptions> = { schema: true, timestamp: true }
export const sessionKeys: Keys<OpenSessionOptions> = { transferInput: true, maxCacheEntries: true, sourceName: true, worker: true, workerUrl: true, signal: true, onDeleteIndexProgress: true }

const prepareKeys: Keys<PrepareOptions> = { render: true, metadata: true, semanticIndex: true }
const renderKeys: Keys<RenderOptions> = { ...output, ...selection, ...representation, diagnostics: true, diagnosticCapacity: true, curveQuality: true }
const curveKeys: Keys<CurveQualityOptions> = { chordErrorMetres: true, maxAngleRadians: true, maxSegments: true }
const metadataKeys: Keys<MetadataProjection> = { entityTypes: true, includeSubtypes: true, attributes: true }
const sessionSnapshotKeys: Keys<Omit<PrepareSnapshotOptions, 'transferInput'>> = {
  ...prepareKeys, includeGridAxes: true, includeLevels: true, includeProductStructure: true,
  includeElementData: true, worker: true, workerUrl: true, onProgress: true,
}
const snapshotKeys: Keys<PrepareSnapshotOptions & Omit<CreateSlopIfcOptions, 'fetch'>> = { ...sessionSnapshotKeys, ...wasmSource, transferInput: true }

const batchKeys: Keys<IfcGeometryBatchOptions> = { ...output, ...selection, ...representation, ...batchLimits, curveQuality: true }
export const editedPrepareKeys: Keys<IfcGeometryPrepareOptions> = { ...edited, ...selection, ...representation, modelOrigin: true }
export const editedBatchKeys: Keys<IfcEditedGeometryBatchOptions> = { ...edited, ...selection, ...representation, ...batchLimits }
export const editedStreamKeys: Keys<IfcEditedGeometryStreamOptions> = { ...edited, ...batchLimits, windowBytes: true, frame: true }
export const viewGeometryKeys: Keys<IfcViewGeometryOptions> = { ...output, ...representation, curveQuality: true, expressIDs: true, includeSubtypes: true, maxRequestBytes: true, modelOrigin: true }
export const refreshSceneKeys: Keys<IfcGeometryRefreshSceneOptions> = { ...edited, modelOrigin: true, sceneProducts: true, cacheState: true, cacheBailedOut: true }
export const refreshKeys: Keys<IfcGeometryRefreshOptions> = { maxRequestBytes: true, maxVisits: true, maxProducts: true, scenePercent: true, buildIndex: true, fullRefresh: true, fullMaxRequestBytes: true, windowBytes: true }

const convertKeys: Keys<IfcConvertOptions> = { format: true, outputName: true, geometry: true, dxf: true, stepMode: true }
const dxfKeys: Keys<NonNullable<IfcConvertOptions['dxf']>> = { layers: true, colors: true, units: true, geometry: true }
const convertGeometryKeys: Keys<IfcConversionGeometryOptions> = { ...selection, scopes: true, subtractOpenings: true, diagnostics: true, diagnosticCapacity: true }

const clashKeys: Keys<IfcClashOptions> = {
  representationA: true, representationB: true, contextIdA: true, contextIdB: true, targetScaleA: true, targetScaleB: true,
  betweenModelsOnly: true, mode: true, hardToleranceM: true, clearanceM: true, checkContainment: true, setA: true, setB: true, exclusionFlags: true,
  ignoreHosted: true, ignorePathConnected: true, ignoreSameAssembly: true, ignoreConnected: true, ignoreNonPhysical: true,
  workBudget: true, memoryLimitBytes: true, maxFindings: true, strictComplete: true, signal: true, cancelAtWork: true,
}
const clashSetKeys: Keys<IfcClashSetEntry> = { modelId: true, expressIDs: true }

export const idsKeys: Keys<IdsOptions> = { maxFailures: true, workBudget: true, memoryLimit: true, signal: true }
export const validateKeys: Keys<IfcLiveValidationOptions> = { expectedRevision: true, expected: true, view: true, profile: true, budgetVersion: true, workBudget: true, maxDiagnostics: true, memoryLimit: true, signal: true }
export const preflightKeys: Keys<IfcPreflightOptions> = { ...validateKeys, baseline: true, keyLimit: true }
export const elementDataKeys: Keys<IfcElementDataOptions> = { includeContext: true }
export const elementIdentityKeys: Keys<{ includeDescription?: boolean }> = { includeDescription: true }
const compareKeys: Keys<IfcSessionCompareRequest & IfcFileCompareRequest> = {
  from: true, to: true, worker: true, workerUrl: true,
  version: true, mode: true, categories: true, geometryToleranceMetres: true, limits: true, fastPath: true, head: true, group: true,
  maxScratchBytes: true, signal: true, admission: true, residentKey: true, cancelAtWork: true,
}
const compareLimitKeys: Keys<IfcCompareLimits> = { work: true, memoEntries: true, issues: true, toleranceVisits: true, tolerancePayloadBytes: true, depth: true, pageRows: true, previewBytes: true, roots: true, walkRows: true, walkPasses: true }

/**
 * Refuse a key the call does not know. Ignoring it does something other than
 * what was asked: `expressIds` for `expressIDs` would select the whole model.
 * A key set to `undefined` means the same as leaving it out.
 */
export function checkOptionKeys(options: unknown, keys: Readonly<Record<string, true>>, where: string): void {
  if (options === null || typeof options !== 'object') return
  for (const [key, value] of Object.entries(options)) {
    if (value === undefined || Object.hasOwn(keys, key)) continue
    const known = Object.keys(keys)
    const close = known.find(name => name.toLowerCase() === key.toLowerCase())
    throw new IfcInvalidArgumentError(`${where} has no option "${key}". ${close === undefined ? `Its options are ${known.sort().join(', ')}.` : `Did you mean "${close}"?`}`)
  }
}

export function checkCurveQualityKeys(curveQuality: unknown): void {
  checkOptionKeys(curveQuality, curveKeys, 'curveQuality')
}

function checkRenderKeys(render: unknown, keys: Readonly<Record<string, true>>, where: string): void {
  checkOptionKeys(render, keys, where)
  checkCurveQualityKeys((render as RenderOptions | undefined)?.curveQuality)
}

export function checkBatchOptions(options: IfcGeometryBatchOptions): void {
  checkRenderKeys(options, batchKeys, 'iterGeometry()')
}

export function checkPrepareOptions(options: PrepareOptions, keys: Readonly<Record<string, true>> = prepareKeys, where = 'prepare()'): void {
  checkOptionKeys(options, keys, where)
  if (options.render) checkRenderKeys(options.render, renderKeys, `${where} render`)
  if (options.metadata) checkOptionKeys(options.metadata, metadataKeys, `${where} metadata`)
}

export function checkSnapshotOptions(options: PrepareSnapshotOptions): void {
  checkPrepareOptions(options, snapshotKeys, 'prepareSnapshot()')
}

/** An open session already has its input and its WASM module. */
export function checkSessionSnapshotOptions(options: Omit<PrepareSnapshotOptions, 'transferInput'>): void {
  checkPrepareOptions(options, sessionSnapshotKeys, 'session.prepareSnapshot()')
}

export function checkConvertOptions(options: IfcConvertOptions): void {
  checkOptionKeys(options, convertKeys, 'convert()')
  checkOptionKeys(options.dxf, dxfKeys, 'convert() dxf')
  checkOptionKeys(options.geometry, convertGeometryKeys, 'convert() geometry')
}

export function checkClashOptions(options: IfcClashOptions): void {
  checkOptionKeys(options, clashKeys, 'detectClashes()')
  for (const name of ['setA', 'setB'] as const) for (const entry of options[name] ?? []) checkOptionKeys(entry, clashSetKeys, `detectClashes() ${name}`)
}

export function checkCompareRequest(request: IfcSessionCompareRequest | IfcFileCompareRequest): void {
  checkOptionKeys(request, compareKeys, 'compare()')
  checkOptionKeys(request.limits, compareLimitKeys, 'compare() limits')
}
