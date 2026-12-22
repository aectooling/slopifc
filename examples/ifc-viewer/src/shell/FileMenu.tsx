import { useEffect, useRef, type KeyboardEvent } from 'react'
import { openExport } from '../lib/edit-actions'
import { isPlanExportSupported } from '../lib/plan-export'
import { openDialog, setPopover, uiStore } from '../stores/ui-store'
import { useViewerStore } from '../stores/viewer-store'
import type { IfcOpenMode } from '../types'

/** The title block's file menu (spec 6.2). Escape closes it and returns focus to the file cell (ui-store). */
export default function FileMenu({ onOpenFile, onNewIfc }: { onOpenFile: (mode: IfcOpenMode) => void; onNewIfc: () => void }) {
  const active = useViewerStore(state => state.models.find(entry => entry.id === state.activeModelId))
  const menu = useRef<HTMLDivElement>(null)
  const items = () => [...menu.current?.querySelectorAll<HTMLButtonElement>('[role="menuitem"]:not(:disabled)') ?? []]
  useEffect(() => { items()[0]?.focus() }, [])
  const keys = (event: KeyboardEvent) => {
    if (event.key === 'Tab') { setPopover(null); return }
    const list = items()
    const at = list.indexOf(document.activeElement as HTMLButtonElement)
    const next = event.key === 'ArrowDown' ? (at + 1) % list.length
      : event.key === 'ArrowUp' ? (at - 1 + list.length) % list.length
        : event.key === 'Home' ? 0 : event.key === 'End' ? list.length - 1 : -1
    if (next < 0) return
    event.preventDefault()
    list[next]?.focus()
  }
  const run = (action: () => void) => () => { setPopover(null); action() }
  // Dialogs return focus to their invoker; the menu item unmounts, so hand them the file cell.
  const fromTitle = (action: () => void) => () => { document.querySelector<HTMLElement>('.tb-name')?.focus({ preventScroll: true }); setPopover(null); action() }
  const planSupported = !!active?.visible && !active.sceneUnavailable && isPlanExportSupported(active.model)
  return <div ref={menu} id="file-menu" role="menu" aria-label="File" className="pop menu" style={{ left: 32, top: 'calc(100% + 1px)' }} onKeyDown={keys}>
    <button type="button" role="menuitem" tabIndex={-1} className="menu-item" onClick={run(() => onOpenFile('replace'))}>Open…</button>
    <button type="button" role="menuitem" tabIndex={-1} className="menu-item" onClick={run(() => onOpenFile('append'))}>Add model…</button>
    <button type="button" role="menuitem" tabIndex={-1} className="menu-item" onClick={fromTitle(onNewIfc)}>New IFC…</button>
    <hr />
    <button type="button" role="menuitem" tabIndex={-1} className="menu-item" disabled={!active} onClick={fromTitle(() => void openExport(document.querySelector<HTMLElement>('.tb-name')))} aria-keyshortcuts="Control+S">Export IFC…<span className="k" aria-hidden="true">Ctrl S</span></button>
    <button type="button" role="menuitem" tabIndex={-1} className="menu-item" disabled={!planSupported} title={active && !planSupported ? '2D plan export is unavailable for large streamed models.' : undefined} onClick={fromTitle(() => uiStore.setState({ planCut: active?.id ?? null }))}>Export 2D plan…</button>
    <hr />
    <button type="button" role="menuitem" tabIndex={-1} className="menu-item" disabled={!active} onClick={fromTitle(() => openDialog('model'))}>Model information</button>
    <button type="button" role="menuitem" tabIndex={-1} className="menu-item" onClick={fromTitle(() => openDialog('shortcuts'))} aria-keyshortcuts="?">Shortcuts<span className="k" aria-hidden="true">?</span></button>
    <button type="button" role="menuitem" tabIndex={-1} className="menu-item" onClick={fromTitle(() => openDialog('about'))}>About</button>
  </div>
}
