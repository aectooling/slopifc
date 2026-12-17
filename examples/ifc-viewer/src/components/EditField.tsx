import { formatBimNumber } from '../lib/bim-context'
import { useCallback, useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore } from 'react'
import type { EditValue } from '@aectooling/slopifc-wasm'
import { registerEditDraft, trackDraft } from '../lib/edit-drafts'
import { describeEditError } from '../lib/edit-errors'
import { booleanText, displayEditValue, displayEditKey, editValueKey, parseEditValue } from '../lib/edit-values'
import { editStore, useEditStore } from '../stores/edit-store'
import type { LoadedIfc } from '../types'
import { endHandoff, finishFieldDraft, getDraftJob, getFieldDrafts, keepFieldDraft, newFieldDraft, subscribeDrafts, trackDraftJob } from '../lib/edit-draft-state'
import { editorQueue } from '../lib/edit-queue'
import { announceImplicitEdit } from '../lib/edit-feedback'
import { closeEditField, openEditField } from '../lib/edit-focus'
import PropertyRow, { FieldError, RestText } from '../inspector/PropertyRow'
import { useFieldOpen } from '../inspector/inspector-state'

export type FieldApplyOptions = { scope?: { all: boolean } }
export default function EditField({ model, label, value, template, fieldKey, onApply, onPrepare, hidden, valueType, unit, precision, projectLengthUnit, mono }: {
  hidden?: boolean; valueType?: string; unit?: string; precision?: number; projectLengthUnit?: string
  /** Set in the data face (mono) rather than the body face. */
  mono?: boolean
  model: LoadedIfc; label: string; value: EditValue; template?: EditValue; fieldKey: string
  onApply: (text: string, options: FieldApplyOptions) => Promise<boolean | null>
  onPrepare?: () => void
}) {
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
      const parsed = parseEditValue(value, owner.text, template, { label, unit, schema: model.stats.schema, typeName })
      if (!editorQueue.getPending() && editValueKey(parsed) === valueKey) {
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
        const success = await onApply(owner.text, { scope })
        if (success === false) {
          const state = editStore.getState()
          throw Object.assign(new Error(state.error || 'The edit was not applied. Press Enter to retry.'), { canClear: state.canClear })
        }
        if (success === null) {
          finishFieldDraft(model, fieldKey, owner.generation, { ...owner, phase: 'draft', paused: true, scope: undefined })
          return false
        }
        finishFieldDraft(model, fieldKey, owner.generation)
        const message = `Applied ${label} on #${fieldKey.split(':')[0]}`
        if (implicit) announceImplicitEdit(message)
        else announce(message)
        return true
      }).catch(reason => {
        const detail = reason && typeof reason === 'object' ? reason as { canClear?: boolean; scope?: { all: boolean } } : {}
        finishFieldDraft(model, fieldKey, owner.generation, { ...owner, phase: 'failed', error: describeEditError(reason), oom: !!detail.canClear, scope: detail.scope })
        return false
      }))
      return trackDraftJob(model, owner.generation, work)
    } catch (reason) {
      finishFieldDraft(model, fieldKey, owner.generation, { ...owner, phase: 'failed', error: describeEditError(reason), oom: false, scope: undefined })
      return Promise.resolve(false)
    }
  }
  const flush = useRef(submit); flush.current = submit
  useEffect(() => {
    // Mounted after a first edit intent: take its draft (and its Enter), then end the hand-off.
    const draft = getFieldDrafts(model).get(fieldKey)
    if (draft?.apply) {
      keepFieldDraft(model, fieldKey, { ...draft, apply: undefined })
      void flush.current()
    }
    endHandoff(model, fieldKey)
  }, [model, fieldKey])
  useEffect(() => registerEditDraft(fieldKey, () => {
    const draft = getFieldDrafts(model).get(fieldKey)
    if (draft?.phase === 'failed' || draft?.paused) return Promise.resolve(false)
    return flush.current()
  }), [model, fieldKey])
  const changed = valueKey !== (saved ?? initial.current)
  const open = useFieldOpen(fieldKey)
  // The value is text at rest; it is an input while open or holding a draft.
  const live = open || !!draft
  const state = draft?.phase === 'failed' ? 'failed' : draft?.phase === 'queued' ? 'applying' : draft ? (open ? 'editing' : 'draft') : open ? 'editing' : changed ? 'unsaved' : 'rest'
  const real = scalar.kind === 'real64' || scalar.kind === 'real32'
  const numeric = real || scalar.kind === 'integer'
  const shown = open ? text : real ? formatBimNumber(text, precision, typeName, unit, projectLengthUnit) : options ? booleanText(text) : text
  const id = `edit-${fieldKey}`, errorId = `${id}-error`
  // A select (booleans) and an input swap as the field opens and closes:
  // focus that was on the one leaving moves to the one arriving.
  const refocus = useRef(false)
  const bind = useCallback((node: HTMLInputElement | HTMLSelectElement | null) => {
    if (node) input.current = node
    else if (input.current && document.activeElement === input.current) refocus.current = true
  }, [input])
  useLayoutEffect(() => { if (refocus.current) { refocus.current = false; input.current?.focus() } })
  // Opening takes focus and selects the value; a draft keeps its caret.
  useLayoutEffect(() => {
    if (!open) return
    const node = input.current
    if (!node) return
    if (document.activeElement !== node) node.focus()
    if (node instanceof HTMLInputElement && !getFieldDrafts(model).get(fieldKey)) node.select()
  }, [open, model, fieldKey])
  const props = {
    'aria-label': label,
    id, className: mono ? 'edit-field type-data' : 'edit-field', title: live ? undefined : 'Double-click or Enter to edit',
    'aria-description': `${typeName}${unit ? `, ${unit}` : ''}${live ? '' : '. Double-click or Enter to edit'}`,
    value: draft?.text ?? shown,
    readOnly: !live,
    placeholder: live ? undefined : '—',
    onFocus: () => onPrepare?.(),
    'data-edit-field-key': fieldKey,
    'data-edit-draft': draft && draft.phase !== 'queued' ? 'true' : 'false',
    'aria-invalid': draft?.error ? true as const : undefined,
    'aria-describedby': draft?.error ? errorId : undefined,
    'aria-busy': draft?.phase === 'queued',
    onChange: (event: React.ChangeEvent<HTMLInputElement | HTMLSelectElement>) => {
      if (!live) return
      onPrepare?.()
      const state = editStore.getState()
      const current = state.editingId ? state.documents[state.editingId]?.values[fieldKey] : undefined
      // Native text undo can return to the model value. It is then clean,
      // provided no preceding queued history can still change that value.
      const clean = !editorQueue.getPending() && event.target.value === displayEditKey(current ?? valueKey, text)
      keepFieldDraft(model, fieldKey, clean ? undefined : newFieldDraft(event.target.value))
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
  return <PropertyRow label={label} title={`${label} · ${typeName}`} htmlFor={id} state={state} numeric={numeric} mono={mono} hint={open && draft?.phase !== 'queued' ? 'Enter' : undefined} hidden={hidden}
    error={draft?.error && <FieldError id={errorId} message={draft.error} retryLabel={draft.oom ? 'Clear history and apply' : 'Retry'} onRetry={() => { input.current?.focus(); void submit(false, draft.oom) }} onRevert={revert} />}>
    {!live && <RestText text={shown} />}
    {options && live
      ? <select {...props} ref={bind}>{options.map(option => <option key={option} value={option}>{option ? booleanText(option) : 'Not set'}</option>)}</select>
      : <input {...props} ref={bind} type="text" inputMode={scalar.kind === 'integer' ? 'numeric' : real ? 'decimal' : undefined} />}
    {unit && <span className="u" title={typeName}>{unit}</span>}
    <span className="sr-only" role="status">{announcement}</span>
  </PropertyRow>
}
