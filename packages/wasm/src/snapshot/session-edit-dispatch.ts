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
/** Dispatch runs in the owning model queue. No lookup or revision check spans a round-trip. */
export function dispatchSessionEdit(model: IfcModel, call: SessionEditCall): SessionEditResult {
  switch (call.method) {
    case 'placeGeometry': return model.edit.placeGeometry(...call.args)
    case 'replaceProductGeometry': return model.edit.replaceProductGeometry(...call.args)
    case 'recognizeStorey': return model.edit.recognizeStorey(...call.args)
    case 'recognizeGrid': return model.edit.recognizeGrid(...call.args)
    case 'recognizeSlab': return model.edit.recognizeSlab(...call.args)
    case 'recognizeHostedDoor': return model.edit.recognizeHostedDoor(...call.args)
    case 'recognizeSpace': return model.edit.recognizeSpace(...call.args)
    case 'recognizeRoof': return model.edit.recognizeRoof(...call.args)
    case 'recognizeWallDetails': return model.edit.recognizeWallDetails(...call.args)
    case 'recognizeGableRoof': return model.edit.recognizeGableRoof(...call.args)
    case 'detectRoomBoundary': return model.edit.detectRoomBoundary(...call.args)
    case 'joinWalls': return model.edit.joinWalls(...call.args)
    case 'unjoinWall': return model.edit.unjoinWall(...call.args)
    case 'createGableRoof': return model.edit.createGableRoof(...call.args)
    case 'updateGableRoof': return model.edit.updateGableRoof(...call.args)
    case 'clipWallToRoof': return model.edit.clipWallToRoof(...call.args)
    case 'unclipWall': return model.edit.unclipWall(...call.args)
    case 'recognizeCurtainWall': return model.edit.recognizeCurtainWall(...call.args)
    case 'createStorey': return model.edit.createStorey(...call.args)
    case 'updateStorey': return model.edit.updateStorey(...call.args)
    case 'createGrid': return model.edit.createGrid(...call.args)
    case 'updateGrid': return model.edit.updateGrid(...call.args)
    case 'createSlab': return model.edit.createSlab(...call.args)
    case 'updateSlab': return model.edit.updateSlab(...call.args)
    case 'addSlabVoid': return model.edit.addSlabVoid(...call.args)
    case 'placeHostedDoor': return model.edit.placeHostedDoor(...call.args)
    case 'updateHostedDoor': return model.edit.updateHostedDoor(...call.args)
    case 'createSpace': return model.edit.createSpace(...call.args)
    case 'updateSpace': return model.edit.updateSpace(...call.args)
    case 'createRoof': return model.edit.createRoof(...call.args)
    case 'updateRoof': return model.edit.updateRoof(...call.args)
    case 'createCurtainWall': return model.edit.createCurtainWall(...call.args)
    case 'updateCurtainWall': return model.edit.updateCurtainWall(...call.args)
    case 'resolveAuthoringContext': return model.edit.resolveAuthoringContext(...call.args)
    case 'recognizeWall': return model.edit.recognizeWall(...call.args)
    case 'recognizeHostedWindow': return model.edit.recognizeHostedWindow(...call.args)
    case 'createWall': return model.edit.createWall(...call.args)
    case 'placeHostedWindow': return model.edit.placeHostedWindow(...call.args)
    case 'updateWall': return model.edit.updateWall(...call.args)
    case 'updateHostedWindow': return model.edit.updateHostedWindow(...call.args)
    case 'getOwnerHistory': return model.getOwnerHistory(call.args[0])
    case 'findElementByGuid': return model.getEntities().byGuid(call.args[0])?.getExpressID()
    case 'getRevision': return model.edit.getRevision()
    case 'setAttribute': return model.edit.setAttribute(...call.args)
    case 'setAttributes': return model.edit.setAttributes(...call.args)
    case 'setProperty': return model.edit.setProperty(...call.args)
    case 'setPropertyValue': return model.edit.setPropertyValue(...call.args)
    case 'findPropertiesByName': return model.findPropertiesByName(...call.args)
    case 'findPropertyByName': return model.findPropertyByName(...call.args)
    case 'save': return model.edit.save(...call.args)
    case 'addStoreysWithPlacements': return model.edit.addStoreysWithPlacements(...call.args)
    case 'addStoreys': return model.edit.addStoreys(...call.args)
    case 'addSweptSolids': return model.edit.addSweptSolids(...call.args)
    case 'addProducts': return model.edit.addProducts(...call.args)
    case 'addMappedItems': return model.edit.addMappedItems(...call.args)
    case 'stampHeader': return model.edit.stampHeader(...call.args)
    case 'addAnalyticBreps': return model.edit.addAnalyticBreps(...call.args)
    case 'createPlacedProduct': return model.edit.createPlacedProduct(...call.args)
    case 'previewProductDelete': return model.edit.previewProductDelete(...call.args)
    case 'removeProducts': return model.edit.removeProducts(...call.args)
    case 'readSceneStructure': return readSceneStructure(model, ...call.args)
    case 'getLengthUnit': return { symbol: projectUnits(model).get('LENGTHUNIT') ?? 'model units', metresPerUnit: resolveLengthScale(model) }
  }
}
