import { ifcAttributeIndex } from '@aectooling/slopifc-wasm/schema'
import { createContext, useContext, useSyncExternalStore } from 'react'
import { flushEditDrafts } from '../lib/edit-drafts'
import { showUnappliedDrafts } from '../lib/edit-feedback'
import { openFieldKey, subscribeOpenField } from '../lib/edit-focus'
import { editorQueue } from '../lib/edit-queue'
import { shellFields } from '../lib/shell-fields'
import { categoryOf } from '../stores/authoring-store'
import { editStore } from '../stores/edit-store'
import { useImportPreview } from '../stores/import-preview-store'
import type { LoadedIfc } from '../types'

/**
 * Identity, in both states and in this order. An editable attribute edits in
 * place; `label` is what its row reads and what Find matches.
 */
export const IDENTITY: readonly { attribute: string; label: string; editable: boolean }[] = [
  { attribute: 'Name', label: 'Name', editable: true },
  { attribute: 'Description', label: 'Description', editable: true },
  { attribute: 'ObjectType', label: 'Object type', editable: true },
  { attribute: 'Tag', label: 'Tag', editable: true },
  { attribute: 'GlobalId', label: 'GlobalId', editable: false },
  { attribute: 'PredefinedType', label: 'Predefined type', editable: false },
]

/**
 * Whether an element of this IFC class has the identity attribute, from the
 * schema, so its row reads the same before and after the document opens: Tag
 * belongs to IfcElement subtypes and, before IFC4X3, IfcProxy. An unknown class
 * has no Tag.
 */
export function classHasAttribute(ifcClass: string | undefined, attribute: string, schema: string) {
  return attribute !== 'Tag' || (!!ifcClass && ifcAttributeIndex(ifcClass, attribute, schema) !== undefined)
}

/** Every label the Geometry section can show, for Find before its fields exist. */
export const GEOMETRY_LABELS = ['Geometry', 'Length', 'Thickness', 'Height', 'Width', 'Offset', 'Sill height', 'Ends', 'Join', 'Top', 'Roof', 'Clip',
  'Base elevation', 'Add void', 'Ridge axis', 'Walls under roof', 'Clip all walls to roof', 'Edit level', 'Edit grid', ...Object.values(shellFields).map(([label]) => label)]

/**
 * Whether the element has geometry the inspector can try to edit: walls,
 * windows and doors, shell elements (slabs, rooms, roofs, curtain walls) and
 * levels and grids. Opening the document reads it; a shape the recognisers
 * refuse then says so.
 */
export function hasEditableGeometry(model: LoadedIfc, id: number) {
  if (model.unavailableIDs?.has(id)) return false
  if (model.levels.some(row => row.expressID === id) || model.grids.some(row => row.expressID === id) || model.rooms?.some(row => row.expressID === id)) return true
  return /^IFC(WALL|WINDOW|DOOR|SLAB|SPACE|ROOF|MEMBER|PLATE|CURTAINWALL)/.test(categoryOf(model, id))
}

/**
 * The eight field states (spec 6.8). `draft` is an unapplied value that is not
 * being typed in: a dropped Enter, a paused scope choice.
 */
export type FieldState = 'rest' | 'readonly' | 'editing' | 'draft' | 'applying' | 'unsaved' | 'failed' | 'preparing'

/** Whether this value is the one being edited. */
export function useFieldOpen(key: string) {
  return useSyncExternalStore(subscribeOpenField, () => openFieldKey() === key)
}

/** Why a value is read-only: the hover tooltip of its row. */
export const READ_ONLY = {
  globalId: 'GlobalId identifies this element across files.',
  quantity: 'Quantities are authored measurements; this inspector does not edit them.',
  material: 'Material assignments need a material editor.',
  classification: 'Classification references need a classification editor.',
  other: 'This inspector edits identity text and single-value properties.',
  absent: 'This class of element has no such attribute.',
}

/** The inspector's find query, lower case; empty when not finding. */
export const FindQuery = createContext('')
export const useFind = () => {
  const query = useContext(FindQuery)
  return (text: string) => !query || text.toLowerCase().includes(query)
}

/** Whether an import holds the inspector. */
export function useImporting() {
  return useImportPreview(s => !!s.request)
}

/** An edit intent from a button or key: apply open drafts, open the model's
 * edit document if it has none (no edit mode), then run `then`. */
export async function launchEdit(id: string, invoker: HTMLElement | null, then: () => void) {
  const flushed = flushEditDrafts()
  await editorQueue.drain(async () => {
    if (!await flushed) { showUnappliedDrafts(invoker); return }
    await editStore.getState().enter(id)
    if (editStore.getState().editingId === id) { editStore.getState().dismissError(); then() }
  })
}
