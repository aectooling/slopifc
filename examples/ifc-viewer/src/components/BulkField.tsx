// Selection-scoped field; preserves draft generations and the shared edit queue.
import { formatBimNumber } from '../lib/bim-context'
import { useCallback, useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore } from 'react'
import type { EditValue } from '@aectooling/slopifc-wasm'
import { registerEditDraft, trackDraft } from '../lib/edit-drafts'
import { describeEditError } from '../lib/edit-errors'
import { booleanText, displayEditValue, displayEditKey, editValueKey, parseEditValue } from '../lib/edit-values'
import { editStore, useEditStore } from '../stores/edit-store'
import type { LoadedIfc } from '../types'
import { finishFieldDraft, getDraftJob, getFieldDrafts, keepFieldDraft, newFieldDraft, subscribeDrafts, trackDraftJob } from '../lib/edit-draft-state'
import { editorQueue } from '../lib/edit-queue'
import { announceImplicitEdit } from '../lib/edit-feedback'
import { closeEditField, openEditField } from '../lib/edit-focus'
import PropertyRow, { FieldError, RestText } from '../inspector/PropertyRow'
import { useFieldOpen } from '../inspector/inspector-state'

export type FieldApplyOptions = { scope?: { all: boolean } }
export default function BulkField({ model, label, value, template, fieldKey, onApply, onPrepare, hidden, valueType, unit, precision, projectLengthUnit, mixed = 1, dirty, products }: {
  products: readonly number[]; dirty?: boolean; mixed?: number; hidden?: boolean; valueType?: string; unit?: string; precision?: number; projectLengthUnit?: string
  model: LoadedIfc; label: string; value: EditValue; template?: EditValue; fieldKey: string
  onApply: (value: EditValue, options: FieldApplyOptions) => Promise<boolean | null>
  onPrepare?: () => void
}) {
  const targetCount = products.length
  const draft = useSyncExternalStore(subscribeDrafts, () => getFieldDrafts(model).get(fieldKey))
  const saved = useEditStore(state => state.editingId ? state.documents[state.editingId]?.savedValues[fieldKey] : undefined)
  const published = useEditStore(state => state.editingId ? state.documents[state.editingId]?.values[fieldKey] : undefined)
  const valueKey = published ?? editValueKey(value), text = displayEditKey(valueKey, displayEditValue(value))
  const initial = useRef(valueKey)
  const input = useRef<HTMLInputElement | HTMLSelectElement | null>(null)
  const [announcement, announce] = useState('')
  const effective = value.kind === 'omitted' ? template ?? value : value
  const typeName = effective.kind === 'typed' ? effective.name : valueType ?? effective.kind
  const scalar = effective.kind === 'typed' ? effective.value : effective
  const options = scalar.kind === 'boolean' ? ['', 'TRUE', 'FALSE'] : scalar.kind === 'logical' ? ['', 'TRUE', 'FALSE', 'UNKNOWN'] : undefined
  const revert = () => { keepFieldDraft(model, fieldKey); editStore.getState().dismissError(); announce('Draft reverted') }
  const submit = (implicit = false, recover = false): Promise<boolean> => {
    const owner = getFieldDrafts(model).get(fieldKey)
    if (!owner) return Promise.resolve(true)
    const existing = getDraftJob(model, owner.generation)
    if (existing) return existing
    try {
      const parsed = parseEditValue(value, owner.text, template, { label, unit, schema: model.stats.schema })
      if (mixed <= 1 && !editorQueue.getPending() && editValueKey(parsed) === valueKey) {
        finishFieldDraft(model, fieldKey, owner.generation)
        return Promise.resolve(true)
      }
      keepFieldDraft(model, fieldKey, { ...owner, phase: 'queued', error: '', oom: false })
      const work = trackDraft(editorQueue.enqueue(async () => {
        await editStore.getState().waitForIdle()
        if (recover && !await editStore.getState().clearHistory()) {
          const state = editStore.getState()
          throw Object.assign(new Error(state.error || 'History could not be cleared. Your draft is kept.'), { canClear: state.canClear })
        }
        // Scope approval belongs only to this failed generation, and only to
        // this explicit recovery action. Typing/revert/selection invalidates it.
        const current = getFieldDrafts(model).get(fieldKey)
        const scope = recover && current?.generation === owner.generation ? current.scope : undefined
        const success = await onApply(parsed, { scope })
        if (success === false) {
          const state = editStore.getState()
          throw Object.assign(new Error(state.error || 'The edit was not applied. Press Enter to retry.'), { canClear: state.canClear })
        }
        if (success === null) {
          finishFieldDraft(model, fieldKey, owner.generation, { ...owner, phase: 'draft', paused: true, scope: undefined })
          return false
        }
        finishFieldDraft(model, fieldKey, owner.generation)
        const message = `Applied ${label} on ${targetCount} elements`
        if (implicit) announceImplicitEdit(message)
        else announce(message)
        return true
      }).catch(reason => {
        const detail = reason && typeof reason === 'object' ? reason as { canClear?: boolean; scope?: { all: boolean } } : {}
        finishFieldDraft(model, fieldKey, owner.generation, { ...owner, phase: 'failed', error: describeEditError(reason, label), oom: !!detail.canClear, scope: detail.scope })
        return false
      }))
      return trackDraftJob(model, owner.generation, work)
    } catch (reason) {
      finishFieldDraft(model, fieldKey, owner.generation, { ...owner, phase: 'failed', error: describeEditError(reason, label), oom: false, scope: undefined })
      return Promise.resolve(false)
    }
  }
  const flush = useRef(submit); flush.current = submit
  useEffect(() => {
    if (!draft?.reviewRequested) return
    keepFieldDraft(model, fieldKey, { ...draft, reviewRequested: false, paused: false })
    input.current?.focus()
    void flush.current()
  }, [draft, model, fieldKey])
  useEffect(() => registerEditDraft(fieldKey, () => {
    const draft = getFieldDrafts(model).get(fieldKey)
    if (draft?.phase === 'failed' || draft?.paused) return Promise.resolve(false)
    return flush.current()
  }), [model, fieldKey])
  const changed = dirty ?? (mixed <= 1 && valueKey !== (saved ?? initial.current))
  const open = useFieldOpen(fieldKey)
  // The value is text at rest; it is an input while open or holding a draft.
  const live = open || !!draft
  const state = draft?.phase === 'failed' ? 'failed' : draft?.phase === 'queued' ? 'applying' : draft ? (open ? 'editing' : 'draft') : open ? 'editing' : changed ? 'unsaved' : 'rest'
  const real = scalar.kind === 'real64' || scalar.kind === 'real32'
  const numeric = real || scalar.kind === 'integer'
  const shown = mixed > 1 ? '' : open ? text : real ? formatBimNumber(text, precision, typeName, unit, projectLengthUnit) : options ? booleanText(text) : text
  // Focus on a select leaving (booleans) moves to the input arriving, and back.
  const refocus = useRef(false)
  const bind = useCallback((node: HTMLInputElement | HTMLSelectElement | null) => {
    if (node) input.current = node
    else if (input.current && document.activeElement === input.current) refocus.current = true
  }, [input])
  useLayoutEffect(() => { if (refocus.current) { refocus.current = false; input.current?.focus() } })
  const id = `edit-${fieldKey}`, errorId = `${id}-error`
  useLayoutEffect(() => {
    if (!open) return
    const node = input.current
    if (!node) return
    if (document.activeElement !== node) node.focus()
    if (node instanceof HTMLInputElement && !getFieldDrafts(model).get(fieldKey)) node.select()
  }, [open, model, fieldKey])
  const props = {
    'aria-label': label,
    id, className: 'edit-field bulk-edit-field', placeholder: mixed > 1 ? 'mixed' : live ? undefined : '—', title: live ? undefined : mixed > 1 ? `${mixed} different values. Double-click or Enter to edit` : 'Double-click or Enter to edit',
    'aria-description': `${mixed > 1 ? `Mixed (${mixed} values). ` : ''}${typeName}${unit ? `, ${unit}` : ''}${live ? '' : '. Double-click or Enter to edit'}`,
    value: draft?.text ?? (mixed > 1 && options && live ? '__mixed' : shown),
    readOnly: !live,
    onFocus: () => onPrepare?.(),
    'data-edit-field-key': fieldKey,
    'data-edit-draft': draft && draft.phase !== 'queued' ? 'true' : 'false',
    'aria-invalid': draft?.error ? true as const : undefined,
    'aria-describedby': draft?.error ? errorId : undefined,
    'aria-busy': draft?.phase === 'queued',
    onChange: (event: React.ChangeEvent<HTMLInputElement | HTMLSelectElement>) => {
      if (!live) return
      announce('')
      onPrepare?.()
      const state = editStore.getState()
      const current = state.editingId ? state.documents[state.editingId]?.values[fieldKey] : undefined
      // Native text undo can return to the model value. It is then clean,
      // provided no preceding queued history can still change that value.
      const clean = mixed <= 1 && !editorQueue.getPending() && event.target.value === displayEditKey(current ?? valueKey, text)
      keepFieldDraft(model, fieldKey, clean ? undefined : { ...newFieldDraft(event.target.value), products, label })
      state.dismissError()
      if (options) void submit()
    },
    onBlur: () => {
      closeEditField(fieldKey)
      const current = getFieldDrafts(model).get(fieldKey)
      if (document.hasFocus() && !document.querySelector('dialog[open]') && current?.phase === 'draft' && !current.paused) void submit(true)
    },
    onDoubleClick: () => { if (!live) openEditField(fieldKey) },
    onKeyDown: (event: React.KeyboardEvent<HTMLInputElement | HTMLSelectElement>) => {
      if (!live) {
        if (event.key === 'Enter' || event.key === 'F2') { event.preventDefault(); openEditField(fieldKey) }
        else if (event.key === 'Escape') { event.preventDefault(); event.stopPropagation(); document.querySelector<HTMLInputElement>('[aria-label="Find element"]')?.focus() }
        return
      }
      if (event.key === 'Enter') { event.preventDefault(); void submit(); closeEditField(fieldKey) }
      if (event.key === 'Escape') {
        event.preventDefault(); event.stopPropagation()
        if (getFieldDrafts(model).get(fieldKey)?.phase !== 'queued' && getFieldDrafts(model).has(fieldKey)) revert()
        closeEditField(fieldKey)
      }
    },
  }
  return <PropertyRow label={label} title={`${label} · ${typeName}`} htmlFor={id} state={state} numeric={numeric} hint={open && draft?.phase !== 'queued' ? 'Enter' : undefined} hidden={hidden}
    error={draft?.error && <FieldError id={errorId} message={draft.error} retryLabel={draft.oom ? 'Clear history and apply' : 'Retry'} onRetry={() => { input.current?.focus(); void submit(false, draft.oom) }} onRevert={revert} />}>
    {!live && <RestText text={shown} placeholder={mixed > 1 ? 'mixed' : '—'} />}
    {options && live
      ? <select {...props} ref={bind}>{mixed > 1 && <option value="__mixed" disabled>mixed</option>}{options.map(option => <option key={option} value={option}>{option ? booleanText(option) : 'Not set'}</option>)}</select>
      : <input {...props} ref={bind} type="text" inputMode={scalar.kind === 'integer' ? 'numeric' : real ? 'decimal' : undefined} />}
    {unit && <span className="u" title={typeName}>{unit}</span>}
    <span className="sr-only" role="status">{announcement}</span>
  </PropertyRow>
}
