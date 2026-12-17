import * as Tooltip from '@radix-ui/react-tooltip'
import { useState, type ReactNode } from 'react'
import { IDENTITY, READ_ONLY, type FieldState } from './inspector-state'
import { ifcClassName } from '@aectooling/slopifc-wasm'
import { editorQueue } from '../lib/edit-queue'
import { fulfillEditFocus, requestEditFocus } from '../lib/edit-focus'
import { beginHandoff, endHandoff, getFieldDrafts, keepFieldDraft, newFieldDraft } from '../lib/edit-draft-state'
import { compactType, formatBimNumber } from '../lib/bim-context'
import { booleanText } from '../lib/edit-values'
import { editFieldKey, editStore } from '../stores/edit-store'
import { viewerStore } from '../stores/viewer-store'
import type { LoadedIfc, PropertyRow as PropertyData, PropertySection } from '../types'

/** One property: label 40%, value 60%. The value cell is the field. */
export default function PropertyRow({ label, title, htmlFor, state, numeric, mono, hint, hidden, error, children }: {
  label: string; title?: string; htmlFor?: string; state: FieldState; numeric?: boolean; mono?: boolean
  /** Right edge of the row: `Enter` while editing, `Preparing…` while the document opens. */
  hint?: string; hidden?: boolean; error?: ReactNode; children: ReactNode
}) {
  const live = state === 'editing' || state === 'draft' || state === 'applying' || state === 'failed' || state === 'preparing'
  const cell = ['v', live ? 'live' : '', state === 'readonly' ? 'ro' : 'ed', numeric ? 'num' : '', mono ? 'mono' : ''].filter(Boolean).join(' ')
  return <div className="prow" data-field-state={state} hidden={hidden}>
    {htmlFor ? <label className="k" htmlFor={htmlFor} title={title ?? label}>{label}</label> : <span className="k" title={title ?? label}>{label}</span>}
    <div className={cell}>{children}</div>
    {hint && <span className="hint" aria-hidden="true">{hint}</span>}
    {state === 'unsaved' && <i className="us" role="img" aria-label="Changed since last save" />}
    {error}
  </div>
}

/** The value as text at rest; the field's input sits over it, transparent, until it opens. */
export function RestText({ text, placeholder = '—' }: { text: string; placeholder?: string }) {
  return <span className={text ? 'txt' : 'txt faint'} aria-hidden="true">{text || placeholder}</span>
}

/** Failed: the message under the field, then Retry · Revert. */
export function FieldError({ id, message, retryLabel, onRetry, onRevert }: { id: string; message: string; retryLabel: string; onRetry: () => void; onRevert: () => void }) {
  return <div id={id} className="perr" role="alert"><p>{message}</p>
    <div className="acts">
      <button type="button" className="btn-q" onPointerDown={event => event.preventDefault()} onClick={onRetry}>{retryLabel}</button>
      <button type="button" className="btn-q" onPointerDown={event => event.preventDefault()} onClick={onRevert}>Revert</button>
    </div>
  </div>
}

/** A value this inspector cannot edit. Hover names the reason. */
export function ReadOnlyRow({ label, value, reason, numeric, mono, unit, detail, hidden }: { label: string; value: string; reason: string; numeric?: boolean; mono?: boolean; unit?: string | null; detail?: string; hidden?: boolean }) {
  return <PropertyRow label={label} title={detail ? `${label} · ${detail}` : label} state="readonly" numeric={numeric} mono={mono} hidden={hidden}>
    <Tooltip.Provider delayDuration={300}><Tooltip.Root>
      <Tooltip.Trigger asChild><span className="txt" tabIndex={0} aria-description={reason}>{value || '—'}</span></Tooltip.Trigger>
      <Tooltip.Portal><Tooltip.Content side="bottom" align="start" sideOffset={4} className="tooltip insp-tip z-50">{reason}</Tooltip.Content></Tooltip.Portal>
    </Tooltip.Root></Tooltip.Provider>
    {unit && <span className="u">{unit}</span>}
  </PropertyRow>
}

/** Between the value and the editable field there is a moment with neither
 * (the field waits for its inspection): focus is on the page. Keys and pastes
 * then still reach the draft, and Esc reverts it. Capture ends when the field
 * mounts, the selection changes, anything else takes focus, a pointer is
 * pressed, or the wait runs out. Ended without the field, an Enter is dropped:
 * the draft stays for review, never applied unseen. */
function bufferHandoff(model: LoadedIfc, key: string, raw: string, typed: Handoff, selected: () => boolean) {
  const write = (text: string) => { typed.text = text; keepFieldDraft(model, key, text === raw ? undefined : newFieldDraft(text)) }
  const gap = () => document.activeElement === document.body || !document.activeElement
  const keydown = (event: KeyboardEvent) => {
    if (!gap() || event.ctrlKey || event.metaKey || event.altKey) return
    if (event.key.length !== 1 && !['Backspace', 'Escape', 'Enter'].includes(event.key)) return
    event.preventDefault(); event.stopPropagation()
    if (event.key === 'Escape') revertHandoff(model, key, typed)
    else if (event.key === 'Enter') applyOnMount(model, key)
    else write(event.key === 'Backspace' ? (typed.text ?? '').slice(0, -1) : (typed.text ?? '') + event.key)
  }
  const paste = (event: ClipboardEvent) => {
    if (!gap()) return
    event.preventDefault()
    write((typed.text ?? '') + (event.clipboardData?.getData('text/plain') ?? ''))
  }
  const focusin = (event: FocusEvent) => {
    const target = event.target instanceof Element ? event.target : null
    if (target?.hasAttribute('data-edit-handoff')) return
    // Focus moved by the user (Tab) is not taken back when the field is ready.
    if (!target?.hasAttribute('data-edit-field-key')) requestEditFocus(null)
    endHandoff()
  }
  const timer = setTimeout(() => endHandoff(), 10_000)
  const unsubscribe = viewerStore.subscribe(() => { if (!selected()) endHandoff() })
  const end = () => endHandoff()
  const stop = () => {
    clearTimeout(timer); unsubscribe()
    window.removeEventListener('keydown', keydown, true)
    window.removeEventListener('pointerdown', end, true)
    document.removeEventListener('paste', paste, true)
    document.removeEventListener('focusin', focusin)
    const draft = getFieldDrafts(model).get(key)
    if (draft?.apply) keepFieldDraft(model, key, { ...draft, apply: undefined })
  }
  window.addEventListener('keydown', keydown, true)
  window.addEventListener('pointerdown', end, true)
  document.addEventListener('paste', paste, true)
  document.addEventListener('focusin', focusin)
  beginHandoff(model, key, stop)
}
type Handoff = { text?: string }
/** Enter while the document opens: the field applies the draft when it mounts. */
function applyOnMount(model: LoadedIfc, key: string) {
  const draft = getFieldDrafts(model).get(key)
  if (draft) keepFieldDraft(model, key, { ...draft, apply: true })
}
/** Esc while the document opens: drop what was typed, as Esc on a field does. */
function revertHandoff(model: LoadedIfc, key: string, typed: Handoff) {
  endHandoff(model, key)
  typed.text = undefined
  keepFieldDraft(model, key)
}

const SCALAR = /^(IFC(LABEL|TEXT|IDENTIFIER|BOOLEAN|LOGICAL|INTEGER|REAL|.*MEASURE)|STRING|REAL|INTEGER|BOOLEAN)$/i

/**
 * A value before its model has an edit document. It reads as the open field
 * will: the first edit intent opens the document, and meanwhile the value is
 * already an input. What is typed becomes the field's draft, which the
 * editable field shows once the document is ready.
 */
export function ViewRow({ modelId, expressID, section, property, hidden, absent }: { modelId: string; expressID: number; section: PropertySection; property: PropertyData; hidden?: boolean; absent?: boolean }) {
  const attribute = section.key === 'identity' ? IDENTITY.find(row => row.attribute === property.name) : undefined
  const identity = !!attribute?.editable && !absent
  const scalar = section.key.startsWith('property-set-') && SCALAR.test(property.detail ?? '')
  const label = attribute?.label ?? property.name
  const field = identity ? label : `${section.title}:${property.name}`
  const kind = compactType(property.detail, property.numericContext?.schema)
  const numeric = property.fullValue !== undefined && ['REAL', 'INT'].includes(kind)
  const truth = /BOOLEAN|LOGICAL/i.test(property.detail ?? '')
  const value = truth ? booleanText(property.value) : numeric ? formatBimNumber(property.fullValue!, property.numericContext?.precision, property.detail, property.unit ?? '', property.numericContext?.projectLengthUnit) : /class/i.test(property.name) ? ifcClassName(property.value) : property.value
  const shown = value === '—' ? '' : value
  const mono = property.name === 'GlobalId' || property.name === 'Tag'
  const unit = numeric ? property.unit ?? undefined : undefined
  const [preparing, setPreparing] = useState(false)
  // A boolean edits as TRUE or FALSE, as the open field does.
  const key = editFieldKey(expressID, field), raw = truth ? value.toUpperCase() : property.fullValue ?? property.value
  const model = () => viewerStore.getState().models.find(entry => entry.id === modelId)?.model
  const [typed] = useState<Handoff>({})
  if (!identity && !scalar) {
    const reason = absent ? READ_ONLY.absent
      : section.key === 'identity' && property.name === 'GlobalId' ? READ_ONLY.globalId
      : section.key.startsWith('quantity-set-') ? READ_ONLY.quantity
      : section.key === 'materials' ? READ_ONLY.material
      : READ_ONLY.other
    // A quantity names its set in the tooltip: the sets read as one section.
    const detail = section.key.startsWith('quantity-set-') ? [section.title, property.detail].filter(Boolean).join(' · ') : property.detail
    return <ReadOnlyRow label={label} value={value} unit={unit} numeric={numeric} mono={mono} reason={reason} detail={detail} hidden={hidden} />
  }
  const enter = () => {
    const target = model()
    if (!target) return
    requestEditFocus('field', key)
    setPreparing(true)
    typed.text = undefined
    bufferHandoff(target, key, raw, typed, () => {
      const viewer = viewerStore.getState()
      return viewer.activeModelId === modelId && viewer.primarySelection?.modelId === modelId && viewer.primarySelection.expressID === expressID
    })
    void editorQueue.enqueue(() => editStore.getState().enter(modelId)).then(() => {
      if (editStore.getState().documents[modelId]?.model !== target) revertHandoff(target, key, typed)
      fulfillEditFocus()
    }).finally(() => setPreparing(false))
  }
  const type = (text: string) => {
    typed.text = text
    const target = model()
    if (target) keepFieldDraft(target, key, text === raw ? undefined : newFieldDraft(text))
    // Typing clears a pending focus request; this one should still land.
    requestEditFocus('field', key)
  }
  const id = `view-${key}`
  return <PropertyRow label={label} title={property.detail ? `${label} · ${property.detail}` : label} htmlFor={id} state={preparing ? 'preparing' : 'rest'} numeric={numeric} mono={mono} hint={preparing ? 'Preparing…' : undefined} hidden={hidden}>
    {preparing ? <input id={id} className="edit-field" aria-label={label} aria-busy="true" data-edit-handoff aria-description="Preparing…" title="Preparing…" defaultValue={raw} autoFocus onFocus={event => event.currentTarget.select()} onChange={event => type(event.target.value)} onKeyDown={event => {
      const target = model()
      if (event.key === 'Enter') { event.preventDefault(); if (target) applyOnMount(target, key) }
      if (event.key === 'Escape') {
        event.preventDefault(); event.stopPropagation()
        if (target) revertHandoff(target, key, typed)
        event.currentTarget.value = raw; event.currentTarget.select()
      }
    }} />
      : <><RestText text={shown} /><input id={id} className="edit-field" readOnly aria-label={label} value={shown} title="Double-click or Enter to edit" aria-description="Double-click or Enter to edit"
        onDoubleClick={enter} onKeyDown={event => { if (event.key === 'Enter' || event.key === 'F2') { event.preventDefault(); enter() } }} /></>}
    {unit && <span className="u">{unit}</span>}
  </PropertyRow>
}
