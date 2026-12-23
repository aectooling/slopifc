import { useEffect, useSyncExternalStore } from 'react'
import { COMMANDS, canRun, command, drafting, escStep, eventKey, historyCancelsDraft, runCommand, sectionDrag, typedDimension } from '../lib/commands'
import { getFieldDrafts } from '../lib/edit-draft-state'
import { fulfillEditFocus, requestEditFocus } from '../lib/edit-focus'
import { modalDialogOpen } from '../lib/modal'
import { stepStorey } from '../lib/walk-storeys'
import { authoringStore } from '../stores/authoring-store'
import { useClashStore } from '../stores/clash-store'
import { compareStore } from '../stores/compare-store'
import { editStore } from '../stores/edit-store'
import { useImportPreview } from '../stores/import-preview-store'
import { closePopover, openInspector, openNav, uiStore } from '../stores/ui-store'
import { viewerStore } from '../stores/viewer-store'
import { walkActions, walkStore } from '../stores/walk-store'

/** The physical keys that move the camera in Walk; whatever they type, they are never shortcuts (R6). */
const MOVEMENT_CODES = new Set(['KeyW', 'KeyA', 'KeyS', 'KeyD', 'KeyQ', 'KeyE'])

const textControl = (target: EventTarget | null) => target instanceof Element ? target.closest<HTMLElement>('input,textarea,select,[contenteditable]') : null
/** Space acts on the model only from the canvas or the page; on a button it presses the button. */
const canvasTarget = (target: EventTarget | null) => !(target instanceof Element) || target === document.body || !!target.closest('.frame-canvas')

/** The Undo or Redo key now held went down over a draft and cancelled it. */
let historyHeldOverDraft = false

/** The edit keys: Undo, Redo, Export, and the edit-focus keys F2 and F6. They run first, in capture. */
function editKey(event: KeyboardEvent) {
  if (useImportPreview.getState().request) return
  if (event.key === 'Escape') {
    // Esc that ends an IME composition is the composition's; a held Esc takes one step, not one per repeat.
    const composing = event.isComposing || event.keyCode === 229
    // While the palette is open it owns Esc, before any dialog or preview behind it (ladder step 1).
    if (uiStore.getState().popover === 'palette') {
      event.stopImmediatePropagation()
      if (composing) return
      event.preventDefault()
      if (!event.repeat) closePopover()
      return
    }
    if (composing) return
    // Repeats are swallowed, so a held Esc cannot step back and then close the dialog it stepped back to (its native cancel).
    if (event.repeat) { event.preventDefault(); return }
    // The delete plan's preview steps back to its scope list instead of closing.
    const back = document.querySelector<HTMLButtonElement>('dialog.scope-preview[open] [data-back-to-scope]')
    if (back) { event.preventDefault(); event.stopImmediatePropagation(); back.click() }
    return
  }
  const target = event.target instanceof HTMLElement ? event.target : null
  const key = eventKey(event)
  // Ctrl/Cmd+K opens the palette from anywhere but a modal, a field included; inside the palette it closes it.
  if (key === 'Mod+K') {
    if (event.defaultPrevented || modalDialogOpen()) return
    event.preventDefault()
    run('palette.open')
    return
  }
  // A modal dialog owns the keyboard even when focus fell to <body> (B4).
  if (event.defaultPrevented || target?.closest('dialog,[role="dialog"]') || modalDialogOpen()) return
  const control = textControl(target)
  const state = editStore.getState()
  if (key === 'Mod+Z' || key === 'Mod+Shift+Z') {
    if (!state.editingId) return
    // Unapplied text owns native undo. Committed fields use model history.
    if (control) {
      const field = control.getAttribute('data-edit-field-key')
      const model = state.documents[state.editingId]?.model
      const draft = field ? getFieldDrafts(model).get(field) : undefined
      if (!field || (draft && draft.phase !== 'queued')) return
    }
    event.preventDefault()
    // A press that cancelled a draft is that press's step: its repeats must not undo a committed edit.
    if (event.repeat && historyHeldOverDraft) return
    if (!event.repeat) historyHeldOverDraft = historyCancelsDraft()
    run(key === 'Mod+Z' ? 'edit.undo' : 'edit.redo')
  } else if (key === 'Mod+S') {
    if (!viewerStore.getState().activeModelId) return
    event.preventDefault()
    run('file.export')
  } else if (key === 'F6' && state.editingId) {
    event.preventDefault()
    const selected = !!viewerStore.getState().primarySelection
    if (selected) openInspector()
    else openNav('model')
    requestEditFocus(selected ? 'field' : 'filter')
    fulfillEditFocus()
    requestAnimationFrame(fulfillEditFocus)
  } else if (key === 'F2' && !control) {
    if (!command('edit.name').enabled()) return
    event.preventDefault()
    run('edit.name')
  }
}

/** Walk's own keys; every other letter is left to the camera (spec 3.6). */
function walkKey(key: string, event: KeyboardEvent) {
  if (key === 'PageUp' || key === 'PageDown') stepStorey(key === 'PageUp' ? 1 : -1)
  else if (key === 'M') {
    if (event.repeat) return
    // The map needs the cursor; closing it hands the mouse back to the view.
    if (walkStore.getState().map) { walkStore.setState({ map: false }); walkActions.lock?.() }
    else { walkStore.setState({ map: true }); if (document.pointerLockElement) document.exitPointerLock() }
  } else return
  event.preventDefault()
}

function run(id: string, event?: KeyboardEvent) {
  runCommand(command(id), event)
}

/**
 * Esc, one ladder step per press; then the single-letter tool and view keys.
 * They run last, in bubble: a component that takes a key marks it with
 * preventDefault, and the ladder leaves it alone.
 */
function plainKey(event: KeyboardEvent) {
  if (event.defaultPrevented || event.altKey || useImportPreview.getState().request || modalDialogOpen()) return
  if (event.isComposing || event.keyCode === 229) return
  if (event.key === 'Escape') {
    // A held Esc takes one step, not the whole ladder.
    if (event.ctrlKey || event.metaKey || event.repeat) return

    const step = escStep()
    // A field that did not take Escape itself is left (step 2) once no popover is open.
    const control = textControl(event.target)
    if (control && step?.hint !== 'Esc close') {
      if (step?.hint === 'Esc revert' || step?.hint === 'Esc cancel') { event.preventDefault(); step.run(); return }
      control.blur()
      return
    }
    if (!step) return
    event.preventDefault()
    step.run()
    return
  }
  if (event.ctrlKey || event.metaKey || MOVEMENT_CODES.has(event.code)) return
  if (textControl(event.target) || (event.target instanceof Element && event.target.closest('dialog,[role="dialog"],[role="listbox"],[role="combobox"]'))) return
  // An open popover or menu takes the keys until it closes (Esc).
  if (uiStore.getState().popover) return
  const key = eventKey(event)
  const walking = viewerStore.getState().tool === 'walk'
  if (key === 'Space') {
    if (!canvasTarget(event.target)) return
    // Space is swallowed so the page does not scroll, and never leaves a half-drawn element for Walk.
    event.preventDefault()
    if (event.repeat || drafting()) return
    run('tool.walk', event)
    return
  }
  if (walking) { walkKey(key, event); return }
  // Delete acts on the selection from the canvas, the page or the model tree (spec 3.4).
  if (key === 'Delete' && !canvasTarget(event.target) && !(event.target instanceof Element && event.target.closest('[role="tree"]'))) return
  const found = COMMANDS.find(item => item.key === key && !item.capture)
  // A draft keeps its keys: `m` and `c` are units of a typed length, and only commands that keep a draft run during one (canRun).
  if (!found || !canRun(found) || (/^[MC]$/.test(key) && typedDimension())) return
  event.preventDefault()
  found.run(event)
}

/** One keyboard dispatcher for the viewer, installed once by the shell. */
export function useKeys() {
  useEffect(() => {
    const pointer = () => requestEditFocus(null)
    const typing = () => requestEditFocus(null)
    window.addEventListener('keydown', editKey, true)
    window.addEventListener('keydown', plainKey)
    window.addEventListener('pointerdown', pointer, true)
    document.addEventListener('beforeinput', typing, true)
    return () => {
      window.removeEventListener('keydown', editKey, true)
      window.removeEventListener('keydown', plainKey)
      window.removeEventListener('pointerdown', pointer, true)
      document.removeEventListener('beforeinput', typing, true)
    }
  }, [])
}

const stores = [uiStore, viewerStore, walkStore, authoringStore, useClashStore, compareStore] as const
function subscribe(listener: () => void) {
  const stops = [...stores.map(store => store.subscribe(listener)), sectionDrag.subscribe(listener)]
  return () => stops.forEach(stop => stop())
}
const hint = () => escStep()?.hint ?? null

/** What the next Esc press does, for the context bar's last cell. */
export function useEscHint() {
  return useSyncExternalStore(subscribe, hint)
}
