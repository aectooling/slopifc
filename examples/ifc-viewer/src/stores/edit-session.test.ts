import { afterEach, expect, it, vi } from 'vitest'
import type { BcfViewpoint } from '@aectooling/slopifc-wasm/bcf'
import { editStore, unsavedChanges } from './edit-store'
import { viewerStore } from './viewer-store'
import { restoreViewpoint } from './bcf-store'
import { authoringStore, enterBuild } from './authoring-store'
import { editorQueue } from '../lib/edit-queue'
import { getFieldDrafts, keepFieldDraft, newFieldDraft } from '../lib/edit-draft-state'
import { useEditFeedback } from '../lib/edit-feedback'
import { editValueKey } from '../lib/edit-values'
import type { LoadedIfc, ViewerModel } from '../types'

// No edit mode: a model's edit document opens on the first edit intent, stays
// open until the model closes, and `editingId` follows the active model.

function fakeModel(name: string, products: [number, string][]) {
  const session = {
    enterEditing: vi.fn(async () => ({ revision: 0 })),
    inspectEdit: vi.fn(async () => ({ revision: 0, identity: [], properties: [] })),
    prepareEditReferences: vi.fn(async () => {}),
    getEditLedger: vi.fn(async () => ({ baseline: 'saved', revision: 0, baselineRevision: 0, records: [], rows: [], affectedIDs: [] })),
  }
  const model = {
    name, session, dispose: vi.fn(), levels: [{ expressID: 17, name: 'Ground' }], grids: [],
    instances: products.map(([expressID]) => ({ expressID, category: 'IFCWALL' })),
    categories: new Map([['IFCWALL', products.length]]),
    bounds: { minX: -4, minZ: -4, minElevation: 0, maxX: 4, maxZ: 4, maxElevation: 2 },
    sceneStatus: { kind: 'current', revision: 0n },
    snapshot: { metadata: { count: products.length, expressIDs: products.map(([id]) => id), column: () => ({ kind: 'utf8', get: (row: number) => products[row][1] }) } },
  } as unknown as LoadedIfc
  return { model, session }
}
const entry = (id: string, model: LoadedIfc): ViewerModel => ({ id, model, visible: true, selected: new Set(), hidden: new Set(), isolated: null,
  selectedGridAxes: new Set(), selectedLevels: new Set() })
function workspace() {
  const a = fakeModel('a.ifc', [[2, 'GUID-A2']]), b = fakeModel('b.ifc', [[7, 'GUID-B7']])
  viewerStore.setState({ models: [entry('a', a.model), entry('b', b.model)], activeModelId: 'a', model: a.model })
  return { a, b }
}
/** An unsaved change, as the ledger reports one after an applied edit. */
function liveEdit(id: string) {
  const doc = editStore.getState().documents[id]
  editStore.setState(state => ({ documents: { ...state.documents, [id]: { ...doc, revision: 1, ledger: { ...doc.ledger!, revision: 1, records: [{ expressID: 2 } as never] } } } }))
}
const viewpoint = (guid: string) => ({ guid: 'view', visualization: { guid: 'view', components: { selection: [{ ifcGuid: guid }], visibility: { defaultVisibility: true, exceptions: [] } } } }) as unknown as BcfViewpoint

afterEach(() => {
  editStore.setState({ editingId: null, documents: {}, busy: '', committing: false, discard: null })
  viewerStore.setState(viewerStore.getInitialState())
  authoringStore.setState({ model: null, tool: 'select' })
})

it('opens one edit document on the first intent, and editingId follows the active model', async () => {
  const { a, b } = workspace()
  expect(editStore.getState()).toMatchObject({ editingId: null, documents: {} })
  const entering = editStore.getState().enter('a')
  expect(editStore.getState().busy).toBe('Preparing…')
  await entering
  expect(editStore.getState()).toMatchObject({ editingId: 'a', busy: '' })
  // Later intents find the document open.
  await editStore.getState().enter('a')
  expect(a.session.enterEditing).toHaveBeenCalledTimes(1)
  // A model without a document is not being edited; the other document stays.
  viewerStore.getState().setActiveModel('b')
  expect(editStore.getState().editingId).toBeNull()
  expect(editStore.getState().documents.a).toBeDefined()
  viewerStore.getState().setActiveModel('a')
  expect(editStore.getState().editingId).toBe('a')
  // A document opened only to read (Compare, IDS) is not an editing target,
  // for another model or the active one...
  await editStore.getState().enter('b', false)
  expect(b.session.enterEditing).toHaveBeenCalledTimes(1)
  expect(editStore.getState().editingId).toBe('a')
  viewerStore.getState().setActiveModel('b')
  expect(editStore.getState().editingId).toBeNull()
  // ...until the first edit intent on that model, which reuses the document.
  await editStore.getState().enter('b')
  expect(b.session.enterEditing).toHaveBeenCalledTimes(1)
  expect(editStore.getState().editingId).toBe('b')
})

it('asks before removing a model whose only unsaved work is a draft in a field no longer shown', async () => {
  const { a } = workspace()
  await editStore.getState().enter('a')
  // An invalid value typed in A, then B is shown: A's field is unmounted.
  keepFieldDraft(a.model, '2:Pset_StairFlightCommon:RiserHeight', { ...newFieldDraft('tall'), phase: 'failed', error: 'Enter a number.' })
  viewerStore.getState().setActiveModel('b')
  expect(unsavedChanges(editStore.getState().documents.a)).toBe(0)
  const removing = viewerStore.getState().removeModel('a')
  await vi.waitFor(() => expect(editStore.getState().discard?.names).toBe('a.ifc'))
  editStore.getState().resolveDiscard(false)
  await removing
  expect(viewerStore.getState().models.map(model => model.id)).toEqual(['a', 'b'])
  expect(getFieldDrafts(a.model).size).toBe(1)
  keepFieldDraft(a.model, '2:Pset_StairFlightCommon:RiserHeight')
})

it('writes a delayed post-commit inspection to the model that was edited, not the one now shown', async () => {
  const { a } = workspace()
  await editStore.getState().enter('b')
  viewerStore.getState().setActiveModel('a')
  await editStore.getState().enter('a')
  // The models share Express ID 2. A's edit commits; its inspection is slow.
  let revision = 0
  let inspected!: (data: unknown) => void
  Object.assign(a.session, {
    setPropertyValues: vi.fn(async () => { revision = 1; return { change: { revision: 1, touchedIDs: [2], semanticsChanged: true, geometryChanged: false } } }),
    getEditLedger: vi.fn(async (baseline: string) => ({ baseline, revision, baselineRevision: 0, records: [], rows: [], affectedIDs: [] })),
    inspectEdit: vi.fn(() => new Promise(resolve => { inspected = resolve })),
  })
  const value = { kind: 'string' as const, value: 'A value' }
  const editing = editStore.getState().property([{ products: [2n], propertySet: 10n, property: 11n, value, scope: 'products' }], { '2:Pset:Finish': editValueKey(value) })
  await vi.waitFor(() => expect(a.session.inspectEdit).toHaveBeenCalledWith(2))
  viewerStore.getState().setActiveModel('b')
  expect(editStore.getState().editingId).toBe('b')
  inspected({ revision: 1, identity: [{ name: 'Name', value: 'A wall', omitted: false, attribute: 2 }], properties: [] })
  expect(await editing).toBe(true)
  const { a: edited, b: other } = editStore.getState().documents
  expect(edited.values['2:Name']).toBe(editValueKey({ kind: 'string', value: 'A wall' }))
  expect(other.values['2:Name']).toBeUndefined()
  expect(other.savedValues).toEqual({})
})

it('keeps the document until the model closes, and asks to discard only unsaved work', async () => {
  const { a } = workspace()
  await editStore.getState().enter('a')
  // An open document with nothing unsaved closes without a question.
  await viewerStore.getState().removeModel('a')
  expect(a.model.dispose).toHaveBeenCalled()
  expect(editStore.getState()).toMatchObject({ discard: null, editingId: null })
  expect(editStore.getState().documents.a).toBeUndefined()
  await editStore.getState().enter('b')
  liveEdit('b')
  const removing = viewerStore.getState().removeModel('b')
  await vi.waitFor(() => expect(editStore.getState().discard?.names).toBe('b.ifc'))
  editStore.getState().resolveDiscard(false)
  await removing
  expect(viewerStore.getState().models.map(model => model.id)).toEqual(['b'])
  expect(unsavedChanges(editStore.getState().documents.b)).toBe(1)
})

it('restores a BCF viewpoint over a live edit, across two models, without touching the edit', async () => {
  const { a } = workspace()
  await editStore.getState().enter('a')
  liveEdit('a')
  const edited = editStore.getState().documents.a
  restoreViewpoint(viewpoint('GUID-B7'))
  expect(viewerStore.getState()).toMatchObject({ activeModelId: 'b', primarySelection: { modelId: 'b', expressID: 7 } })
  expect(editStore.getState().editingId).toBeNull()
  expect(editStore.getState().documents.a).toBe(edited)
  restoreViewpoint(viewpoint('GUID-A2'))
  expect(viewerStore.getState()).toMatchObject({ activeModelId: 'a', primarySelection: { modelId: 'a', expressID: 2 } })
  expect(editStore.getState().editingId).toBe('a')
  expect(editStore.getState().documents.a.revision).toBe(1)
  expect(unsavedChanges(editStore.getState().documents.a)).toBe(1)
  // The restored selection is inspected for editing, as a click would be.
  await vi.waitFor(() => expect(a.session.inspectEdit).toHaveBeenCalledWith(2))
})

it('Build is an edit intent: it opens the document and ends with its model', async () => {
  workspace()
  enterBuild()
  await editorQueue.idle()
  expect(editStore.getState().editingId).toBe('a')
  expect(viewerStore.getState().tool).toBe('build')
  expect(authoringStore.getState()).toMatchObject({ model: viewerStore.getState().models[0].model })
  viewerStore.getState().setTool('select')
  expect(authoringStore.getState()).toMatchObject({ tool: 'select' })
  expect(editStore.getState().documents.a).toBeDefined()
  enterBuild()
  viewerStore.getState().setActiveModel('b')
  expect(authoringStore.getState()).toMatchObject({ model: null })
  expect(viewerStore.getState().tool).toBe('select')
})

it('Build does not stay pressed when the document cannot open, and says why', async () => {
  workspace()
  editStore.setState({ busy: 'Applying edit…' })
  enterBuild()
  await editorQueue.idle()
  expect(viewerStore.getState().tool).toBe('select')
  expect(editStore.getState().documents.a).toBeUndefined()
  expect(useEditFeedback.getState().applied).toMatch(/^Wait for Applying edit to finish/)
})
