import { useEffect, useRef, type ReactNode } from 'react'
import { setPopover, togglePopover, useUiStore } from '../stores/ui-store'

export type MenuItem = { label: string; disabled?: boolean; run: () => void } | 'rule'

/**
 * A small menu under its trigger (Add ▾, a check's or a row's ⋯). It is a
 * shell popover, so it takes the plain keys while open, closes on a press
 * outside and is the first step of the Esc ladder; a choice closes it too.
 */
export default function Menu({ label, trigger, title, className = 'btn-q', items }: { label: string; trigger: ReactNode; title?: string; className?: string; items: readonly MenuItem[] }) {
  const id = `menu:${label}` as const
  const open = useUiStore(state => state.popover === id)
  const root = useRef<HTMLDivElement>(null), button = useRef<HTMLButtonElement>(null)
  useEffect(() => {
    if (open) requestAnimationFrame(() => root.current?.querySelector<HTMLButtonElement>('[role="menuitem"]:not(:disabled)')?.focus())
  }, [open])
  const close = () => { setPopover(null); button.current?.focus() }
  return <div className="cmenu" ref={root} onKeyDown={event => {
    if (!open || (event.key !== 'ArrowDown' && event.key !== 'ArrowUp')) return
    const list = [...root.current?.querySelectorAll<HTMLButtonElement>('[role="menuitem"]:not(:disabled)') ?? []]
    const at = list.indexOf(document.activeElement as HTMLButtonElement)
    list[(at + (event.key === 'ArrowDown' ? 1 : -1) + list.length) % list.length]?.focus()
    event.preventDefault()
  }}>
    <button ref={button} type="button" className={className} aria-label={label} title={title ?? label} aria-haspopup="menu" aria-expanded={open}
      data-popover-trigger={id} onClick={() => togglePopover(id)}>{trigger}</button>
    {open && <div className="pop menu" role="menu" aria-label={label}>
      {items.map((item, i) => item === 'rule' ? <hr key={i} />
        : <button key={item.label} type="button" role="menuitem" className="menu-item" disabled={item.disabled} onClick={() => { close(); item.run() }}>{item.label}</button>)}
    </div>}
  </div>
}
