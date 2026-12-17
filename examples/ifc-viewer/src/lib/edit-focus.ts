// A keyboard request survives the async inspection, but pointer selection clears it.
let requested: 'filter' | 'field' | null = null
let requestedField: string | undefined
export function requestEditFocus(target: 'filter' | 'field' | null, fieldKey?: string) { requested = target; requestedField = fieldKey }
export function takeEditFocus(target: 'filter' | 'field') {
  if (requested !== target) return false
  requested = null
  return true
}

// Values are text at rest. The one value being edited is an input; Enter,
// double-click or F2 opens it, and Enter, Esc or leaving the field closes it.
let open: string | null = null
const openListeners = new Set<() => void>()
export function openEditField(key: string | null) {
  if (open === key) return
  open = key
  for (const listener of openListeners) listener()
}
export function closeEditField(key: string) { if (open === key) openEditField(null) }
export const subscribeOpenField = (listener: () => void) => { openListeners.add(listener); return () => { openListeners.delete(listener) } }
export const openFieldKey = () => open

export function focusEditField() {
  const named = requestedField
  const field = (named ? document.getElementById(`edit-${named}`) : null) ?? document.querySelector<HTMLInputElement>('.inspector input.edit-field')
  if (!field || !field.getClientRects().length) return false
  requestedField = undefined
  // A first edit intent on a value opens that value for typing.
  if (named) openEditField(named)
  field.focus()
  // A draft typed while the document opened keeps its caret at the end.
  if (field instanceof HTMLInputElement) { if (field.dataset.editDraft === 'true') field.setSelectionRange(field.value.length, field.value.length); else field.select() }
  return true
}
export function fulfillEditFocus() {
  if (requested === 'field') {
    if (focusEditField()) requested = null
  } else if (requested === 'filter') {
    const filter = document.querySelector<HTMLInputElement>('[aria-label="Find element"]')
    if (filter?.getClientRects().length) { requested = null; filter.focus() }
  }
}

/** Logical keys survive an inherited field moving into an occurrence section. */
export function restoreEditField(key: string) {
  const field = [...document.querySelectorAll<HTMLInputElement | HTMLSelectElement>('[data-edit-field-key]')].find(node => node.dataset.editFieldKey === key)
  if (!field || field.disabled || !field.getClientRects().length) return false
  field.focus(); field.scrollIntoView({ block: 'nearest' })
  if (field instanceof HTMLInputElement) field.select()
  return true
}
