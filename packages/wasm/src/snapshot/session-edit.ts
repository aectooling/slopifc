import { isArrayBuffer, requireAttached } from './input-transfer.js'
import type { IfcByogEditor } from '../core/byog-editor.js'
import type { IfcBimEditor } from '../core/bim-authoring.js'
type SessionBim = { [K in keyof (IfcBimEditor & IfcByogEditor)]: (...args: Parameters<(IfcBimEditor & IfcByogEditor)[K]>) => Promise<ReturnType<(IfcBimEditor & IfcByogEditor)[K]>> }
import type { IfcModel } from '../core/model.types.js'
import { copyCleanupOptions, copyMutationOptions, copyNamedAttributes, copyNamedAttributeOptions, copyNamedPropertyOptions, copyNamedTarget, type IfcNamedEditor, type IfcNamedEditResult, type IfcMutationOptions } from '../core/named-editor.js'
import { IfcInvalidArgumentError } from '../errors.js'
import { copyArray, copyBytes, copyEditValue } from '../abi/edit-values.js'
import { copyPropertyEdits } from '../core/property-copies.js'
import type { IfcPropertyEditor } from '../core/property-editor.js'
import { brepEncoding, copyAnalyticBrepColumns, copyMappedItemColumns, copyProductColumns, copySweptSolidColumns, builderAbortReason } from '../core/builders.js'
import { copyProductDeleteOptions, copyHeaderStamp, copyPlacedProduct } from '../core/authoring.js'
import type { readSceneStructure } from './session-edit-dispatch.js'

type Methods = {
  getOwnerHistory(id: number | bigint): bigint | undefined
  findElementByGuid(guid: string): bigint | undefined
  getLengthUnit(): { symbol: string; metresPerUnit: number }
  readSceneStructure(types: readonly number[], options?: IfcMutationOptions): ReturnType<typeof readSceneStructure>
} & IfcBimEditor & IfcByogEditor & Pick<IfcPropertyEditor, 'getRevision' | 'setAttribute' | 'setAttributes' | 'setProperty' | 'setPropertyValue' | 'save' | 'addStoreys' | 'addStoreysWithPlacements' | 'addSweptSolids' | 'addProducts' | 'addMappedItems' | 'addAnalyticBreps' | 'createPlacedProduct' | 'previewProductDelete' | 'removeProducts' | 'removeProductsWithResult' | 'stampHeader' | 'purgeUnreferenced' | 'removeRelationshipMember' | 'dropPropertySet'> & Pick<IfcModel, 'findPropertyByName' | 'findPropertiesByName' | 'readColumns' | 'readProperties'>
export type SessionEditCall = { [K in keyof Methods]: { method: K; args: Parameters<Methods[K]> } }[keyof Methods]
export type SessionEditResult = ReturnType<Methods[keyof Methods]>
export interface IfcSessionEditMethods extends SessionBim, IfcNamedEditor<Promise<IfcNamedEditResult>> {
  /** Existing target OwnerHistory, usable headlessly for IFC2X3 add-set requests. */
  getOwnerHistory(id: number | bigint): Promise<bigint | undefined>
  /** Resolve a GlobalId to an owned bigint ID without geometry preparation. */
  findElementByGuid(guid: string): Promise<bigint | undefined>
  /** Canonical monotonic revision, matching model.edit.getRevision(). */
  getRevision(): Promise<bigint>
  purgeUnreferenced(...args: Parameters<Methods['purgeUnreferenced']>): Promise<ReturnType<Methods['purgeUnreferenced']>>
  removeRelationshipMember(...args: Parameters<Methods['removeRelationshipMember']>): Promise<ReturnType<Methods['removeRelationshipMember']>>
  dropPropertySet(...args: Parameters<Methods['dropPropertySet']>): Promise<ReturnType<Methods['dropPropertySet']>>
  readProperties(...args: Parameters<Methods['readProperties']>): Promise<ReturnType<Methods['readProperties']>>
  readColumns(...args: Parameters<Methods['readColumns']>): Promise<ReturnType<Methods['readColumns']>>
  findPropertiesByName(...args: Parameters<Methods['findPropertiesByName']>): Promise<ReturnType<Methods['findPropertiesByName']>>
  findPropertyByName(...args: Parameters<Methods['findPropertyByName']>): Promise<ReturnType<Methods['findPropertyByName']>>
  setPropertyValue(...args: Parameters<Methods['setPropertyValue']>): Promise<bigint>
  /** Owned bytes, immediately acknowledged as saved, matching model.edit.save(). */
  save(...args: Parameters<Methods['save']>): Promise<Uint8Array>
  /** Input is copied when called; matches model.edit.addStoreys(). */
  addStoreysWithPlacements(...args: Parameters<Methods['addStoreysWithPlacements']>): Promise<ReturnType<Methods['addStoreysWithPlacements']>>
  addStoreys(...args: Parameters<Methods['addStoreys']>): Promise<ReturnType<Methods['addStoreys']>>
  /** Columns are copied when called; matches model.edit.addSweptSolids(). */
  addSweptSolids(...args: Parameters<Methods['addSweptSolids']>): Promise<ReturnType<Methods['addSweptSolids']>>
  /** Columns are copied when called; matches model.edit.addProducts(). */
  addProducts(...args: Parameters<Methods['addProducts']>): Promise<ReturnType<Methods['addProducts']>>
  /** Columns are copied when called; matches model.edit.addMappedItems(). */
  addMappedItems(...args: Parameters<Methods['addMappedItems']>): Promise<ReturnType<Methods['addMappedItems']>>
  /** Update FILE_NAME as one undoable transaction (M3-A); matches model.edit.stampHeader(). */
  stampHeader(...args: Parameters<Methods['stampHeader']>): Promise<void>
  /** Columns are copied when called; matches model.edit.addAnalyticBreps(). */
  addAnalyticBreps(...args: Parameters<Methods['addAnalyticBreps']>): Promise<ReturnType<Methods['addAnalyticBreps']>>
  createPlacedProduct(...args: Parameters<Methods['createPlacedProduct']>): Promise<bigint>
  previewProductDelete(...args: Parameters<Methods['previewProductDelete']>): Promise<ReturnType<Methods['previewProductDelete']>>
  removeProductsWithResult(...args: Parameters<Methods['removeProductsWithResult']>): Promise<ReturnType<Methods['removeProductsWithResult']>>
  removeProducts(...args: Parameters<Methods['removeProducts']>): Promise<bigint>
  getLengthUnit(): Promise<ReturnType<Methods['getLengthUnit']>>
  /** Read current datum positions and containment at the displayed geometry revision. */
  readSceneStructure(...args: Parameters<Methods['readSceneStructure']>): Promise<ReturnType<Methods['readSceneStructure']>>
}

export function isSessionEditRead(method: SessionEditCall['method']): boolean {
  return ['resolveAuthoringContext', 'recognizeWall', 'recognizeHostedWindow', 'recognizeStorey', 'recognizeGrid', 'recognizeSlab', 'recognizeHostedDoor', 'recognizeSpace', 'recognizeRoof', 'recognizeCurtainWall', 'recognizeWallDetails', 'recognizeGableRoof', 'detectRoomBoundary', 'getOwnerHistory', 'findElementByGuid', 'getRevision', 'findPropertyByName', 'findPropertiesByName', 'readProperties', 'readColumns', 'previewProductDelete', 'readSceneStructure', 'getLengthUnit'].includes(method)
}
// Copy each occurrence of a point or axis. A caller may reuse the same value
// in several rings or grid directions, including across a worker boundary.
function copyBimInput(value: unknown, depth = 0): unknown {
  if (depth > 16) throw new IfcInvalidArgumentError('BIM input nesting exceeds 16')
  if (Array.isArray(value)) return copyArray(value, item => copyBimInput(item, depth + 1))
  if (ArrayBuffer.isView(value)) return copyBytes(value as Uint8Array, 'randomBytes')
  if (value && typeof value === 'object') {
    return Object.fromEntries(copyArray(Object.entries(value), ([key, item]) => [key, copyBimInput(item, depth + 1)]))
  }
  return value
}
export function sessionEditTransferables(call: SessionEditCall): ArrayBuffer[] {
  if ((call.method !== 'placeGeometry' && call.method !== 'replaceProductGeometry') || !call.args[1]?.transferBuffers) return []
  const buffers = new Set<ArrayBuffer>()
  const visited = new Set<object>()
  function collect(value: unknown) {
    if (!value || typeof value !== 'object' || visited.has(value)) return
    visited.add(value)
    if (ArrayBuffer.isView(value)) {
      if (!isArrayBuffer(value.buffer)) throw new IfcInvalidArgumentError('BYOG transfer requires ArrayBuffer-backed columns')
      requireAttached(value.buffer as ArrayBuffer)
      if (value.byteLength === value.buffer.byteLength) buffers.add(value.buffer as ArrayBuffer)
    } else {
      for (const child of Object.values(value)) collect(child)
    }
  }
  collect(call.args[0])
  return [...buffers]
}
/** Copy partial views into owned buffers so a small column never ships its entire backing store. */
function ownedByogViews(value: unknown, seen = new WeakMap<object,unknown>()): unknown {
  if (!value || typeof value !== 'object') return value
  if (seen.has(value)) return seen.get(value)
  if (ArrayBuffer.isView(value)) {
    if (!isArrayBuffer(value.buffer)) throw new IfcInvalidArgumentError('BYOG transfer requires ArrayBuffer-backed columns')
    requireAttached(value.buffer as ArrayBuffer)
    const result = value.byteLength === value.buffer.byteLength ? value : Uint8Array.prototype.slice.call(value as Uint8Array)
    seen.set(value,result)
    return result
  }
  const copy: Record<string,unknown> = Array.isArray(value) ? [] as unknown as Record<string,unknown> : {}
  seen.set(value,copy)
  for(const [key,field] of Object.entries(value)) copy[key]=ownedByogViews(field,seen)
  return copy
}
/** Snapshot revision expectations before caller-controlled payloads in either session. */
function copySessionEdit(call: SessionEditCall): SessionEditCall {
  switch (call.method) {
    case 'purgeUnreferenced': {
      const settings = copyCleanupOptions(call.args[1])
      return { method: call.method, args: [structuredClone(call.args[0]), settings] }
    }
    case 'removeRelationshipMember': {
      const [relationship, member, options] = call.args
      const settings = copyCleanupOptions(options, 'cascadeDependents')
      return { method: call.method, args: [relationship, member, { ...settings, cascadeDependents: options?.cascadeDependents ?? false }] }
    }
    case 'dropPropertySet': {
      const [set, scope, options] = call.args
      const settings = copyCleanupOptions(options, 'randomBytes')
      const bytes = options?.randomBytes
      return { method: call.method, args: [set, structuredClone(scope), bytes === undefined ? settings : { ...settings, randomBytes: copyBytes(bytes, 'randomBytes') }] }
    }
    case 'previewProductDelete':
    case 'removeProducts':
    case 'removeProductsWithResult': {
      const options = copyProductDeleteOptions(call.args[1])
      return { method: call.method, args: [structuredClone(call.args[0]), options] }
    }
    case 'placeGeometry':
    case 'replaceProductGeometry': {
      const options = call.args[1]
      if (options?.signal?.aborted) throw builderAbortReason(options.signal)
      const snapshot = options?.transferBuffers ? {method:call.method,args:[ownedByogViews(call.args[0]),options]} as SessionEditCall : call
      return {method:call.method,args:[structuredClone(snapshot.args[0],{transfer:sessionEditTransferables(snapshot)}),
        {...copyMutationOptions(options),transferBuffers:options?.transferBuffers === true}]} as SessionEditCall
    }
    case 'resolveAuthoringContext': {
      const options = copyMutationOptions(call.args[1])
      return { method: call.method, args: [call.args[0], options] }
    }
    case 'recognizeStorey':
    case 'recognizeGrid':
    case 'recognizeSlab':
    case 'recognizeHostedDoor':
    case 'recognizeSpace':
    case 'recognizeRoof':
    case 'recognizeCurtainWall':
    case 'recognizeWallDetails':
    case 'recognizeGableRoof':
    case 'unjoinWall':
    case 'unclipWall':
    case 'recognizeWall': {
      const options = copyMutationOptions(call.args[1])
      return { method: call.method, args: [call.args[0], options] }
    }
    case 'recognizeHostedWindow': {
      const options = copyMutationOptions(call.args[1])
      return { method: call.method, args: [call.args[0], options] }
    }
    case 'detectRoomBoundary':
    case 'joinWalls':
    case 'createGableRoof':
    case 'updateGableRoof':
    case 'clipWallToRoof':
    case 'createStorey':
    case 'updateStorey':
    case 'moveToStorey':
    case 'setContainer':
    case 'setType':
    case 'setMaterial':
    case 'moveElements':
    case 'createGrid':
    case 'updateGrid':
    case 'createSlab':
    case 'updateSlab':
    case 'addSlabVoid':
    case 'placeHostedDoor':
    case 'updateHostedDoor':
    case 'createSpace':
    case 'updateSpace':
    case 'createRoof':
    case 'updateRoof':
    case 'createCurtainWall':
    case 'updateCurtainWall':
    {
      const options = copyMutationOptions(call.args[1])
      return {method:call.method, args:[copyBimInput(call.args[0]), options]} as SessionEditCall
    }
    case 'createWall': {
      const options = copyMutationOptions(call.args[1])
      return { method: call.method, args: [structuredClone(call.args[0]), options] }
    }
    case 'placeHostedWindow': {
      const options = copyMutationOptions(call.args[1])
      return { method: call.method, args: [structuredClone(call.args[0]), options] }
    }
    case 'updateWall': {
      const options = copyMutationOptions(call.args[1])
      return { method: call.method, args: [structuredClone(call.args[0]), options] }
    }
    case 'updateHostedWindow': {
      const options = copyMutationOptions(call.args[1])
      return { method: call.method, args: [structuredClone(call.args[0]), options] }
    }
    case 'setAttribute': {
      const [target, name, value, options] = call.args
      const settings = copyNamedAttributeOptions(options)
      return { method: call.method, args: [copyNamedTarget(target), name, typeof value === 'string' ? value : copyEditValue(value), settings] }
    }
    case 'setAttributes': {
      const [edits, options] = call.args
      const settings = copyNamedAttributeOptions(options)
      return { method: call.method, args: [copyNamedAttributes(edits), settings] }
    }
    case 'setProperty': {
      const [target, setName, propertyName, value, options] = call.args
      const settings = copyNamedPropertyOptions(options)
      return { method: call.method, args: [copyNamedTarget(target), setName, propertyName,
        typeof value === 'object' && value !== null ? copyEditValue(value) : value, settings] }
    }
    case 'setPropertyValue': {
      const [edit, randomBytes, options] = call.args
      const settings = copyMutationOptions(options)
      return { method: call.method, args: [copyPropertyEdits([edit])[0]!,
        randomBytes === undefined ? undefined : copyBytes(randomBytes, 'randomBytes'), settings] }
    }
    case 'save': return { method: call.method, args: [copyMutationOptions(call.args[0])] }
    case 'addSweptSolids': return { method: call.method, args: [copySweptSolidColumns(call.args[0]), copyBuilderOptions(call.args[1])] }
    case 'addProducts': return { method: call.method, args: [copyProductColumns(call.args[0]), copyBuilderOptions(call.args[1])] }
    case 'addMappedItems': return { method: call.method, args: [copyMappedItemColumns(call.args[0]), copyBuilderOptions(call.args[1])] }
    case 'stampHeader': {
      const [stamp, options] = call.args
      const settings = copyMutationOptions(options)
      return { method: call.method, args: [copyHeaderStamp(stamp), settings] }
    }
    case 'addAnalyticBreps': {
      const [columns, options] = call.args
      const settings = { ...copyBuilderOptions(options), encoding: brepEncoding(options?.encoding) }
      return { method: call.method, args: [copyAnalyticBrepColumns(columns), settings] }
    }
    case 'createPlacedProduct': return { method: call.method, args: [copyPlacedProduct(call.args[0]), copyMutationOptions(call.args[1])] }
    default: return structuredClone(call)
  }
}

function copyBuilderOptions(options?: import('../core/builders.js').IfcBuilderOptions): import('../core/builders.js').IfcBuilderOptions {
  // A signal cannot cross into a session worker: it is checked once, here.
  if (options?.signal?.aborted) throw builderAbortReason(options.signal)
  const measureTimings = options?.measureTimings
  return { ...copyMutationOptions(options), ...(measureTimings === undefined ? {} : { measureTimings: measureTimings === true }) }
}

/** One definition supplies both local and worker async signatures and forwarding. */
export function sessionEditMethods(invoke: (call: SessionEditCall) => Promise<SessionEditResult>): IfcSessionEditMethods {
  return Object.fromEntries(['placeGeometry', 'replaceProductGeometry', 'resolveAuthoringContext', 'recognizeWall', 'recognizeHostedWindow', 'recognizeStorey', 'recognizeGrid', 'recognizeSlab', 'recognizeHostedDoor', 'recognizeSpace', 'recognizeRoof', 'recognizeCurtainWall', 'recognizeWallDetails', 'recognizeGableRoof', 'detectRoomBoundary', 'createWall', 'placeHostedWindow', 'updateWall', 'updateHostedWindow', 'createStorey', 'updateStorey', 'moveToStorey', 'moveElements', 'setContainer', 'setType', 'setMaterial', 'createGrid', 'updateGrid', 'createSlab', 'updateSlab', 'addSlabVoid', 'placeHostedDoor', 'updateHostedDoor', 'createSpace', 'updateSpace', 'createRoof', 'updateRoof', 'createCurtainWall', 'updateCurtainWall', 'joinWalls', 'unjoinWall', 'createGableRoof', 'updateGableRoof', 'clipWallToRoof', 'unclipWall', 'getOwnerHistory', 'findElementByGuid', 'getRevision', 'setAttribute', 'setAttributes', 'setProperty', 'setPropertyValue', 'findPropertyByName', 'findPropertiesByName', 'readProperties', 'readColumns', 'save', 'addStoreys', 'addStoreysWithPlacements', 'addSweptSolids', 'addProducts', 'addMappedItems', 'stampHeader', 'addAnalyticBreps', 'createPlacedProduct', 'purgeUnreferenced', 'removeRelationshipMember', 'dropPropertySet', 'previewProductDelete', 'removeProducts', 'removeProductsWithResult', 'readSceneStructure', 'getLengthUnit'].map(method => [method, async (...args: unknown[]) => invoke(copySessionEdit({ method, args } as SessionEditCall))])) as unknown as IfcSessionEditMethods
}
