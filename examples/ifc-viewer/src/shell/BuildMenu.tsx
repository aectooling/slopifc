import { useEffect, useRef, type KeyboardEvent } from 'react'
import { openBuildDialog } from '../lib/edit-actions'
import { setTool, useAuthoring, type Tool } from '../stores/authoring-store'
import { useEditStore } from '../stores/edit-store'
import { openImport } from '../stores/import-preview-store'
import { setPopover, type BuildDialog } from '../stores/ui-store'
import { useViewerStore, viewerStore } from '../stores/viewer-store'
import { BUILD_ELEMENTS } from './build-elements'

/** Build ▾ (spec 6.3): elements, then product and geometry, then datums. It opens upward from the toolbar or the context bar. */
export default function BuildMenu() {
  const tool = useAuthoring(state => state.tool)
  const ready = useAuthoring(state => !!state.model && !!state.plane)
  const model = useViewerStore(state => state.model)
  const busy = useEditStore(state => !!state.busy)
  const stale = model?.sceneStatus?.kind === 'stale'
  const menu = useRef<HTMLDivElement>(null)
  const items = () => [...menu.current?.querySelectorAll<HTMLButtonElement>('[role^="menuitem"]:not(:disabled)') ?? []]
  const noDatums = !model?.levels.length
  // Focus follows the checked or first enabled item while the menu sets it: when it opens, and as
  // items enable while the first edit prepares. A key or a pointer move in the menu hands focus to the user.
  const autoFocus = useRef(true)
  const handOver = () => { autoFocus.current = false }
  useEffect(() => {
    if (!autoFocus.current) return
    const list = items()
    const first = list.find(item => item.getAttribute('aria-checked') === 'true') ?? list[0]
    first?.focus()
  }, [ready, busy, stale, noDatums])
  const keys = (event: KeyboardEvent) => {
    handOver()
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
  const trigger = () => document.querySelector<HTMLElement>('[data-popover-trigger="build"]')
  const choose = (element: Tool) => { setPopover(null); trigger()?.focus(); setTool(element) }
  const dialog = (kind: BuildDialog) => { const invoker = trigger(); setPopover(null); invoker?.focus(); void openBuildDialog(kind, invoker) }
  return <div ref={menu} role="menu" aria-label="Build" className="pop menu build-menu" onKeyDown={keys} onPointerMove={handOver}>
    {BUILD_ELEMENTS.map(([id, label]) => <button key={id} type="button" role="menuitemradio" aria-checked={tool === id} tabIndex={-1} className="menu-item"
      disabled={!ready || busy || stale} onClick={() => choose(id)}>{label}</button>)}
    <hr />
    <button type="button" role="menuitem" tabIndex={-1} className="menu-item" disabled={busy || noDatums} onClick={() => dialog('product')}>Add product…</button>
    <button type="button" role="menuitem" tabIndex={-1} className="menu-item" disabled={busy}
      onClick={() => { const id = viewerStore.getState().activeModelId; setPopover(null); if (id) void openImport(id) }}>Import geometry…</button>
    <hr />
    <button type="button" role="menuitem" tabIndex={-1} className="menu-item" disabled={busy || noDatums} onClick={() => dialog('grid')}>Grids…</button>
    <button type="button" role="menuitem" tabIndex={-1} className="menu-item" disabled={busy || noDatums} onClick={() => dialog('level')}>Levels…</button>
  </div>
}
