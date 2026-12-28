/**
 * What an open model shares with the calls that run on it, apart from the model
 * so that code which only forwards such calls to a worker does not load it.
 */
import type { WasmRawApi } from '../abi/raw-api.js'
import { IfcAbiError, IfcInvalidStateError } from '../errors.js'
import type { IfcPreparedModel } from './model.types.js'
import type { IfcSemanticRelationIndex } from '../tables/semantic-relation-index.types.js'
import type { EditValueInput, IfcRevisionChange, IfcAttributeEdit, IfcMutationResult, EnterEditingOptions, IfcEditingState } from '../snapshot/editing.types.js'

import type { CurveQualityOptions } from './prepare-options.types.js'

export interface ModelReadViewAccess {
  raw: WasmRawApi
  handle: number
  memory: WebAssembly.Memory
  hasActiveBatch: () => boolean
  prepareClashGeometry: (source: number | import('../abi/raw-api.types.js').RawLivePin, options: import('./edited-geometry.types.js').IfcEditedGeometryOptions, onTranslations?: (offsets: Float64Array) => void) => import('../tables/render-data.types.js').IfcRenderData
  applyLiveCurveQuality: (quality: Required<CurveQualityOptions> | null, explicit: boolean) => void
}

export const modelFaults = new WeakMap<object, () => IfcAbiError | undefined>()
export const readViewAccess = new WeakMap<object, () => ModelReadViewAccess>()
/** Internal seam for `core/read-view.ts`: the open model's raw adapter and handle. */
export function modelReadViewAccess(model: object): ModelReadViewAccess {
  const access = readViewAccess.get(model)
  if (access === undefined) throw new IfcInvalidStateError('unknown model')
  return access()
}
/** The trap that closed the model, if its WASM instance trapped. */
export function modelFault(model: object): IfcAbiError | undefined {
  return modelFaults.get(model)?.()
}
export interface ModelEditingControl {
  rebindSessionPrepared(): IfcPreparedModel | undefined
  /** Host-only check: plain reads must not query the edit ABI. */
  hasPublishedEdits(): boolean
  summary(): IfcRevisionChange
  canClearHistory(): import('../snapshot/editing.types.js').IfcClearHistoryPreflight
  mutate(operation: 'commit' | 'undo' | 'redo' | 'clearHistory', edits?: readonly IfcAttributeEdit<EditValueInput>[], beforeInvalidate?: () => void): IfcMutationResult
  enter(options?: EnterEditingOptions, beforeRelease?: () => void): IfcSemanticRelationIndex | undefined
  refresh(change: IfcRevisionChange, beforeInvalidate?: () => void, forceSemantics?: boolean, operation?: 'propertyValues' | 'commit' | 'undo' | 'redo' | 'clearHistory'): IfcSemanticRelationIndex | undefined
  topologyGeneration(): number
  index(): IfcSemanticRelationIndex
  status(): IfcEditingState
}
export const editingControls = new WeakMap<object, ModelEditingControl>()
export function modelHasPublishedEdits(model: object): boolean {
  return editingControls.get(model)?.hasPublishedEdits() ?? false
}
/** Internal session seam: callers must drain queries and own the render snapshot. */
export function modelEditingControl(model: object): ModelEditingControl {
  const control = editingControls.get(model)
  if (!control) throw new IfcInvalidStateError('unknown model')
  return control
}
