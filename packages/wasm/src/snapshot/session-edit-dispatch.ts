/** The model's half of session edits. */
import type { IfcBootstrapOptions } from '../core/authoring.js'
import { modelEditingControl } from '../core/model-access.js'
import type { IfcModelAccess } from '../core/model.js'
import type { IfcModel } from '../core/model.types.js'
import { type IfcMutationOptions, checkExpectedRevision } from '../core/named-editor.js'
import type { SlopIfcEngine } from '../core/runtime.types.js'
import { projectUnits } from './element-data.js'
import { resolveLengthScale, extractProductStructureSnapshots, extractRoomSnapshots, extractLevelSnapshots, extractGridSnapshots } from './grid-axes.js'
import type { SessionEditCall, SessionEditResult } from './session-edit.js'

/** Use a temporary model so the new session has a clean, reopenable IFC baseline. */
export async function bootstrapSessionSource(runtime: SlopIfcEngine, bootstrap: IfcBootstrapOptions): Promise<Blob> {
  const model = await runtime.createModel()
  try {
    model.edit.bootstrap(bootstrap)
    return new Blob([new Uint8Array(model.edit.save())], { type: 'application/x-step' })
  } finally { model.close() }
}
export function readSceneStructure(model: IfcModel, types: readonly number[], options?: IfcMutationOptions) {
  const revision = model.edit.getRevision()
  checkExpectedRevision(revision, options)
  const index = model.getState() === 'editing' ? modelEditingControl(model).index() : undefined
  const scale = resolveLengthScale(model)
  const productStructure = extractProductStructureSnapshots(model, index)
  const rooms = extractRoomSnapshots(model, productStructure)
  return {
    revision,
    typeNames: new Map(types.map(type => [type, (model as IfcModelAccess).typeName(type)])),
    levels: extractLevelSnapshots(model, scale, index),
    grids: extractGridSnapshots(model, scale),
    productStructure,
    rooms,
    roomIDs: new Set(rooms.map(room => room.expressID)),
  }
}
type DirectMethod = SessionEditCall['method'] & keyof IfcModel['edit']
type DirectArgs = { [K in DirectMethod]: Parameters<IfcModel['edit'][K]> }

// Keep each argument tuple paired with its editor method through the indexed call.
function forwardEdit<K extends DirectMethod>(
  edit: { [M in DirectMethod]: (...args: DirectArgs[M]) => SessionEditResult },
  method: K,
  call: { [M in K]: { method: M; args: DirectArgs[M] } }[K],
): SessionEditResult {
  return edit[method](...call.args)
}

/** Dispatch runs in the owning model queue. No lookup or revision check spans a round-trip. */
export function dispatchSessionEdit(model: IfcModel, call: SessionEditCall): SessionEditResult {
  const method = call.method
  switch (method) {
    case 'placeGeometry':
    case 'replaceProductGeometry':
    case 'recognizeStorey':
    case 'recognizeGrid':
    case 'recognizeSlab':
    case 'recognizeHostedDoor':
    case 'recognizeSpace':
    case 'recognizeRoof':
    case 'recognizeWallDetails':
    case 'recognizeGableRoof':
    case 'detectRoomBoundary':
    case 'joinWalls':
    case 'unjoinWall':
    case 'createGableRoof':
    case 'updateGableRoof':
    case 'clipWallToRoof':
    case 'unclipWall':
    case 'recognizeCurtainWall':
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
    case 'resolveAuthoringContext':
    case 'recognizeWall':
    case 'recognizeHostedWindow':
    case 'createWall':
    case 'placeHostedWindow':
    case 'updateWall':
    case 'updateHostedWindow':
    case 'setAttribute':
    case 'setAttributes':
    case 'setProperty':
    case 'setPropertyValue':
    case 'save':
    case 'addStoreysWithPlacements':
    case 'addStoreys':
    case 'addSweptSolids':
    case 'addProducts':
    case 'addMappedItems':
    case 'stampHeader':
    case 'addAnalyticBreps':
    case 'createPlacedProduct':
    case 'purgeUnreferenced':
    case 'removeRelationshipMember':
    case 'dropPropertySet':
    case 'previewProductDelete':
    case 'removeProducts':
    case 'removeProductsWithResult':
      return forwardEdit(model.edit, method, call)
    case 'getOwnerHistory': return model.getOwnerHistory(call.args[0])
    case 'findElementByGuid': return model.getEntities().byGuid(call.args[0])?.getExpressID()
    case 'getRevision': return model.edit.getRevision()
    case 'readProperties': return model.readProperties(...call.args)
    case 'readColumns': return model.readColumns(...call.args)
    case 'findPropertiesByName': return model.findPropertiesByName(...call.args)
    case 'findPropertyByName': return model.findPropertyByName(...call.args)
    case 'readSceneStructure': return readSceneStructure(model, ...call.args)
    case 'getLengthUnit': return { symbol: projectUnits(model).get('LENGTHUNIT') ?? 'model units', metresPerUnit: resolveLengthScale(model) }
  }
}
