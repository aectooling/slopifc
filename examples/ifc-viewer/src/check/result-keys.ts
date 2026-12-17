import type { KeyboardEvent } from 'react'
import { uiStore } from '../stores/ui-store'

/** The event ↑ ↓ send a row's button: select and frame it, and nothing more. */
export const RESULT_STEP = 'result-step'

/**
 * Keys in a result list (spec 6.7): ↑ ↓ move to the next row, select it and
 * frame it in 3D, keeping focus in the list (Enter activates); → ← open and
 * close the row's table.
 */
export function resultListKeys(event: KeyboardEvent<HTMLElement>) {
  const row = (event.target as HTMLElement).closest<HTMLElement>('.rrow')
  // An open popover or menu (a row's ⋯) takes the keys until it closes.
  if (!row || !event.currentTarget.contains(row) || event.altKey || event.ctrlKey || event.metaKey || uiStore.getState().popover) return
  if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
    // A disabled row (a stale result) is passed over: it cannot take focus, and focusResult refuses it.
    const rows = [...event.currentTarget.querySelectorAll<HTMLElement>(':scope > .rrow')]
    const delta = event.key === 'ArrowDown' ? 1 : -1
    let next: HTMLButtonElement | null | undefined
    for (let at = rows.indexOf(row) + delta; at >= 0 && at < rows.length && !next; at += delta) next = rows[at]!.querySelector<HTMLButtonElement>('.rr-main:not(:disabled)')
    if (!next) return
    event.preventDefault()
    next.focus()
    next.dispatchEvent(new Event(RESULT_STEP))
  } else if (event.key === 'ArrowRight' || event.key === 'ArrowLeft') {
    const twist = row.querySelector<HTMLButtonElement>(':scope > .rr-twist')
    if (!twist || (twist.getAttribute('aria-expanded') === 'true') === (event.key === 'ArrowRight')) return
    event.preventDefault()
    twist.click()
  }
}
