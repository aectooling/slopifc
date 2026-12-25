/** Coordinates remain in the original rendered revision's frame. */
export interface EnterEditingOptions {
  anchors?: 'owned' | 'retain-projection' | 'none'
}

/** Published by the core after a successful commit, undo or redo. */
export interface IfcRevisionChange {
  revision: number
  semanticsChanged: boolean
  geometryChanged: boolean
  /** Current native live counts; omitted only for externally supplied revision hooks. */
  slotHighWater?: number
  entityCount?: number
  touchedIDs?: readonly (bigint | number)[]
  /** Contiguous bulk range affected by the commit, undo or redo. */
  createdRange?: import('../core/triangle-meshes.js').IfcCreatedIdRange
}

export interface IfcMutationResult {
  /** Canonical bigint revision. Nested numeric revisions are legacy presentation fields. */
  readonly contentRevision: bigint
  readonly editing: IfcEditingState
  readonly change: IfcRevisionChange
}

export interface IfcEditingState {
  readonly state: 'editing'
  readonly revision: number
  readonly renderedRevision: number
  readonly memoryGeneration: number
  readonly indexGeneration: number
  readonly anchorTableBytes: number
  readonly anchorCount: number
  readonly semanticBytes: number
}
import type { EditValue, EditValueInput } from '../abi/edit-values.js'

export type { EditValue, EditValueInput } from '../abi/edit-values.js'

/** One typed attribute update, staged atomically with the rest of its batch. */
export interface IfcAttributeEdit<V extends EditValueInput = EditValue> {
  expressID: bigint | number
  attribute: number
  value: V
}

/** One Express ID or a batch of Express IDs to delete in a single transaction. */
export type IfcDeleteTarget = number | bigint | readonly (number | bigint)[]

/** Allocation-free estimate; committed free body pages cannot fund metadata. */
export interface IfcClearHistoryPreflight {
  fits: boolean
  neededBytes: number
  availableBytes: number
  liveBytes: number
  reclaimableBytes: number
}
