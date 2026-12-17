import { createPortal } from 'react-dom'
import { useEffect, useLayoutEffect, useRef, useState, type ReactNode } from 'react'
import { editorQueue } from '../lib/edit-queue'
import { useEditStore } from '../stores/edit-store'
import { openInspector, openNav, PHONE_MAX, uiStore } from '../stores/ui-store'
import { restoreEditField } from '../lib/edit-focus'

/** Phone width: the scope preview folds to a bar (ui-store PHONE_MAX). */
const PHONE_QUERY = `(max-width: ${PHONE_MAX}px)`

const focusable = 'a[href],area[href],button,input,select,textarea,details > summary:first-of-type,iframe,object,embed,audio[controls],video[controls],[contenteditable=""],[contenteditable="true" i],[contenteditable="plaintext-only" i],[tabindex]'

/** `cancelWhileBusy`: Escape still reaches `onClose` while an edit commits (Export IFC cancels its own run). */
export default function EditDialog({ title, onClose, children, initialFocus, previewing = false, onBackToScope, previewSummary, pending = false, cancelWhileBusy = false }: { title: string; onClose: () => void; children: ReactNode; initialFocus?: string; previewing?: boolean; onBackToScope?: () => void; previewSummary?: string; pending?: boolean; cancelWhileBusy?: boolean }) {
  const ref = useRef<HTMLDialogElement>(null)
  const { error, canClear, busy, committing, clearHistory, dismissError } = useEditStore(state => state)
  const invoker = useRef(document.activeElement)
  const wasPreview = useRef(false)
  const alive = useRef(true)
  const [mobile, setMobile] = useState(() => window.matchMedia(PHONE_QUERY).matches)
  const collapsed = mobile && previewing
  useEffect(() => {
    const media = window.matchMedia(PHONE_QUERY)
    const update = () => setMobile(media.matches)
    media.addEventListener('change', update)
    return () => media.removeEventListener('change', update)
  }, [])
  useLayoutEffect(() => {
    const dialog = ref.current!
    if (dialog.open) dialog.close()
    // Folded to its bar, a phone's scope preview stays modal like the desktop dialog: the palette,
    // tools and Reset view cannot run under it, so its undo always meets the view it left (#543).
    dialog.showModal()
    if (collapsed) dialog.querySelector<HTMLElement>('[data-back-to-scope]')?.focus()
    else {
      const target = previewing || wasPreview.current ? dialog.querySelector<HTMLElement>('.scope-users button[aria-pressed]') : initialFocus ? dialog.querySelector<HTMLElement>(initialFocus) : null
      target?.focus({ preventScroll: true }); dialog.scrollTop = 0
    }
    wasPreview.current = previewing
  }, [collapsed, initialFocus, previewing])
  useLayoutEffect(() => {
    const dialog = ref.current!, previous = invoker.current
    alive.current = true
    return () => {
      alive.current = false
      dialog.close()
      if (!(previous instanceof HTMLElement)) return
      const key = previous.dataset.editFieldKey
      if (key && restoreEditField(key)) return
      if (previous.isConnected && previous.getClientRects().length && !previous.matches(':disabled')) { previous.focus(); return }
      const right = !!key || !!previous.closest('.sheet-insp')
      const left = !!previous.closest('.sheet-nav')
      const trigger = document.querySelector<HTMLElement>('.tb-name')
      // Keep focus on a visible trigger during B's drawer transition, then
      // restore the logical field after a resize has hidden its old drawer.
      trigger?.focus({ preventScroll: true })
      if (right) openInspector()
      else if (left) openNav(uiStore.getState().lastTab)
      requestAnimationFrame(() => {
        if (key && restoreEditField(key)) return
        if (previous.isConnected && previous.getClientRects().length) previous.focus({ preventScroll: true })
      })
    }
  }, [])
  return createPortal(<dialog ref={ref} className={`edit-dialog ${collapsed ? 'scope-preview' : ''}`} aria-label={collapsed ? 'Model isolation preview' : title} aria-modal="true" onKeyDown={event => {
    // The modal owns keyboard events; viewport Escape must not clear selection.
    event.stopPropagation()
    if (event.key !== 'Tab') return
    const controls = [...event.currentTarget.querySelectorAll<HTMLElement>(focusable)].filter(node => {
      if (node.matches(':disabled') || node.closest('[inert]') || (node.hasAttribute('tabindex') && node.tabIndex < 0)) return false
      // A closed disclosure keeps its first summary in the tab order.
      for (let parent = node.parentElement; parent && parent !== event.currentTarget; parent = parent.parentElement) {
        if (parent.matches('details:not([open])') && !parent.querySelector(':scope > summary')?.contains(node)) return false
      }
      if (!node.getClientRects().length || getComputedStyle(node).visibility !== 'visible') return false
      if (node instanceof HTMLInputElement && node.type === 'radio' && !node.checked && node.name) {
        return ![...event.currentTarget.querySelectorAll<HTMLInputElement>('input[type=radio]')].some(other => other.name === node.name && other.checked)
      }
      return true
    }).sort((left, right) => (left.tabIndex > 0 ? left.tabIndex : Infinity) - (right.tabIndex > 0 ? right.tabIndex : Infinity))
    const first = controls[0], last = controls.at(-1)
    if (event.shiftKey && document.activeElement === first) { event.preventDefault(); last?.focus() }
    else if (!event.shiftKey && document.activeElement === last) { event.preventDefault(); first?.focus() }
    else if (!controls.length) { event.preventDefault(); event.currentTarget.focus() }
  }} onCancel={event => { event.preventDefault(); if (cancelWhileBusy || !committing && !pending) onClose() }} onClose={() => {
    // The platform closed it without a cancel we could refuse (a second Android back press in a row):
    // end it as Cancel does, or open it again while an edit commits. Our own close-and-reopen leaves it open.
    const dialog = ref.current
    if (!alive.current || !dialog || dialog.open) return
    if (cancelWhileBusy || !committing && !pending) onClose()
    else dialog.showModal()
  }}>
    {collapsed && <div className="scope-preview-bar"><strong>{previewSummary} isolated</strong><button type="button" className="edit-button" data-back-to-scope onClick={onBackToScope}>Back to scope</button><button type="button" className="edit-button" onClick={onClose}>Cancel</button></div>}
    <h2 className="edit-section-heading" hidden={collapsed}>{title}</h2><div className="edit-dialog-body" hidden={collapsed}>{children}
      {error && <div className="edit-note" role="alert">{error}<div className="edit-actions">{canClear && <button className="edit-button solid" disabled={!!busy} onClick={() => void editorQueue.enqueue(clearHistory)}>Clear undo history</button>}<button className="edit-button" onClick={dismissError}>Dismiss</button></div></div>}
    </div>
  </dialog>, document.body)
}
