import { editStore, inspectionFields } from '../stores/edit-store'
import { flushEditDrafts } from './edit-drafts'
import { editorQueue } from './edit-queue'
import { getFieldDrafts } from './edit-draft-state'
import { showUnappliedDrafts } from './edit-feedback'
import { describeEditError } from './edit-errors'
import { ledgerEntries, groupAddedSets, ABSENT_FIELD, valueFromKey, type LedgerEntry } from './change-ledger'

/** Capture drafts before the queued action, as Download/Done do. Never flush
 * from inside a lane job: a flusher may itself enqueue a field write. */
export function enqueueLedgerRevert(entry: LedgerEntry, modelId: string, returnTo: HTMLElement) {
  const model = editStore.getState().documents[modelId]?.model
  const flushing = flushEditDrafts()
  return editorQueue.enqueue(async () => {
    await flushing
    await editStore.getState().waitForIdle()
    const state = editStore.getState()
    if (state.editingId !== modelId || state.documents[modelId]?.model !== model) return 'This document is no longer open for editing.'
    if (getFieldDrafts(model).size) { showUnappliedDrafts(returnTo); return 'Apply or discard the unapplied draft first.' }
    return revertLedgerEntry(entry, modelId)
  })
}

/** Current-target reversion. Never reuses a product/set link captured by an old
 * inspection. The core mapper supplies a live representative and exact record. */
export async function revertLedgerEntry(entry: LedgerEntry, modelId: string): Promise<string> {
  await editStore.getState().waitForIdle()
  const state = editStore.getState(), doc = state.documents[modelId]
  if (state.editingId !== modelId || !doc || state.busy) return 'This document is no longer ready for this edit.'
  const fresh = await doc.model.session.getEditLedger('saved')
  const currentState = editStore.getState()
  if (currentState.editingId !== modelId || currentState.busy || currentState.documents[modelId]?.model !== doc.model || currentState.documents[modelId]?.revision !== fresh.revision || fresh.revision !== doc.revision) return 'The document changed. Refresh changes and try again.'
  const rows = ledgerEntries(fresh)
  if (entry.addedSet) {
    const current = groupAddedSets(rows).find(row => row.set === entry.set && row.addedSet)
    if (!current) return ''
    const fields = Object.fromEntries(current.addedSet!.filter(row => row.kind === 'value').flatMap(row => (row.productIDs ?? [row.expressID]).map(id => [`${id}:${row.setName}:${row.field}`, ABSENT_FIELD])))
    return await state.removeAddedSet(current.set!, fields, current.expressID) ? '' : editStore.getState().error || 'The set could not be reverted.'
  }
  if (entry.members) {
    const members = entry.members.map(member => rows.find(row => row.key === member.key) ?? rows.find(row => row.field === member.field && row.setName === member.setName && row.before === member.before && row.native?.property === member.native?.property)).filter((row): row is LedgerEntry => !!row)
    if (!members.length) return ''
    if (members.some(row => row.native?.revert === 'none')) return 'Use Undo / Redo for this structural change.'
    const operation = state.captureOperation(); if (!operation) return 'Select the model again to revert this change.'
    const fields: Record<string, string> = {}
    try {
      let success: boolean
      if (members.every(row => row.native?.revert === 'attribute')) {
        const edits = members.flatMap(row => row.productIDs!.map(expressID => { fields[`${expressID}:${row.field}`] = row.before; return { expressID, attribute: row.native!.attribute!, value: valueFromKey(row.before) } }))
        success = await state.commit(edits, fields, operation)
      } else {
        const info = await doc.model.session.inspectEdit(members[0].expressID)
        if (info.revision !== operation.revision) return 'The document changed. Refresh changes and try again.'
        const edits = members.map(row => {
          const native = row.native!, definition = native.revert === 'definition', products = definition ? [BigInt(row.productIDs![0])] : row.productIDs!.map(BigInt)
          for (const id of row.productIDs!) fields[`${id}:${row.setName}:${row.field}`] = row.before
          if (definition) fields[`set:${native.set}:${row.field}`] = row.before
          const value = valueFromKey(row.before)
          return { products, propertySet: BigInt(native.set!), property: BigInt(native.property!), value, valueType: value.kind === 'typed' ? value.name : undefined, scope: definition ? 'shared-definition' as const : 'products' as const, ...(info.ownerHistory ? { ownerHistory: info.ownerHistory } : {}) }
        })
        success = await state.property(edits, fields, operation, members[0].native?.source)
      }
      return success ? '' : editStore.getState().error || 'The document changed. Refresh changes and try again.'
    } catch (error) { return describeEditError(error) }
    finally { editStore.getState().cancelOperation(operation) }
  }
  const current = (rows.find(row => row.key === entry.key) ?? rows.find(row => row.kind === 'value' && row.field === entry.field && row.setName === entry.setName && row.before === entry.before && row.native?.property === entry.native?.property))?.native
  if (!current) return ''
  if (current.revert === 'none') return current.explanation || 'Use Undo / Redo for this structural change.'
  const product = current.productIDs[0]
  if (product === undefined) return 'Use Undo / Redo for this record change.'
  const operation = state.captureOperation()
  if (!operation) return 'Select the model again to revert this change.'
  try {
    const info = await doc.model.session.inspectEdit(product)
    if (info.revision !== operation.revision) return 'The document changed. Refresh changes and try again.'
    const inspected = inspectionFields(product, info)
    for (const descriptor of Object.values(inspected.descriptors)) if (descriptor.field === current.field && descriptor.setName === current.setName) descriptor.sharedCount = current.count
    state.remember(modelId, inspected.fields, inspected.scopes, inspected.descriptors)
    const value = valueFromKey(current.before)
    const fieldKey = `${product}:${current.setName ? `${current.setName}:` : ''}${current.field}`
    let success: boolean
    if (current.revert === 'attribute') success = await state.commit([{ expressID: product, attribute: current.attribute!, value }], { [fieldKey]: current.before }, operation)
    else {
      const products = current.revert === 'definition' ? [BigInt(product)] : current.productIDs.map(BigInt)
      success = await state.property([{ products, propertySet: BigInt(current.set!), property: BigInt(current.property!), value, scope: current.revert === 'definition' ? 'shared-definition' : 'products', ...(info.ownerHistory ? { ownerHistory: info.ownerHistory } : {}) }], {
        ...Object.fromEntries(current.productIDs.map(id => [`${id}:${current.setName}:${current.field}`, current.before])), ...(current.revert === 'definition' ? { [`set:${current.set}:${current.field}`]: current.before } : {}),
      }, operation, current.source)
    }
    return success ? '' : editStore.getState().error || 'The document changed. Refresh the ledger and try again.'
  } catch (error) { return describeEditError(error) }
  finally { editStore.getState().cancelOperation(operation) }
}
