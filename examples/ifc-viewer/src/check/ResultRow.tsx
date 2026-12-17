import { ChevronDown, ChevronRight } from 'lucide-react'
import { useEffect, useRef, type ReactNode } from 'react'
import { single } from '../stores/ui-store'
import { RESULT_STEP } from './result-keys'

/**
 * A result row (spec 6.7): `[marker][title][figure]` over `[detail]`, 44 high.
 * The row's button activates the result (Enter, click); ↑ ↓ step to it, which
 * selects and frames without moving focus out of the list. A first tap or
 * click on an unfocused row steps on a touch screen or a one-sheet layout, so
 * the result shows before Properties covers the list; a second activates. An
 * expandable row has a chevron that opens its table in place, and a ledger
 * row carries Revert on hover, focus or the stepped row; a clash row its `⋯`.
 * One row for every result list: clash, IDS, geometry, changes and the ledger.
 */
export default function ResultRow({ marker, title, figure, detail, label, status, focused, selected, disabled, nested, expanded, onToggle, onActivate, onStep = onActivate, action, note, children }: {
  marker: ReactNode
  title: ReactNode
  figure?: ReactNode
  detail: ReactNode
  /** The button's accessible name, when the visible text is not enough. */
  label?: string
  status?: string
  focused?: boolean
  selected?: boolean
  /** The result cannot be shown now (a stale run); the row still reads. */
  disabled?: boolean
  /** A row under an expanded row (an IDS failure under its specification), indented one step. */
  nested?: boolean
  /** Undefined: the row does not expand. */
  expanded?: boolean
  onToggle?: () => void
  onActivate: () => void
  /** Select and frame only; defaults to `onActivate`. */
  onStep?: () => void
  action?: ReactNode
  /** A short line under the detail, always shown (why Revert is off). */
  note?: ReactNode
  children?: ReactNode
}) {
  const expandable = expanded !== undefined
  const main = useRef<HTMLButtonElement>(null), touch = useRef(false)
  const step = useRef(onStep)
  useEffect(() => { step.current = onStep })
  useEffect(() => {
    const button = main.current
    const listener = () => step.current()
    button?.addEventListener(RESULT_STEP, listener)
    return () => button?.removeEventListener(RESULT_STEP, listener)
  }, [])
  return <li className={`rrow${nested ? ' nest' : ''}${focused ? ' focus' : ''}${selected ? ' sel' : ''}${expandable ? ' twisty' : ''}${expanded ? ' open' : ''}${action ? ' act' : ''}`} data-status={status} aria-current={focused ? 'true' : undefined}>
    <button ref={main} type="button" className="rr-main" aria-label={label} disabled={disabled}
      onPointerDown={event => { touch.current = event.pointerType === 'touch' }}
      onClick={event => {
        // One sheet at a time (a phone, or narrow): a first press on an unfocused row only steps, so
        // the row and its place in 3D show before Properties covers the list. Enter (detail 0) activates.
        if (event.detail > 0 && (touch.current || single()) && !focused) onStep(); else onActivate()
        touch.current = false
      }}>
      <span className="l1"><span className="mk20" aria-hidden="true">{marker}</span><span className="t">{title}</span>{figure !== undefined && figure !== '' && <span className="fg">{figure}</span>}</span>
      <span className="l2">{detail}</span>
    </button>
    {note && <p className="rr-why">{note}</p>}
    {expandable && <button type="button" className="rr-twist" aria-expanded={expanded} aria-label={expanded ? 'Hide details' : 'Show details'} onClick={onToggle}>
      {expanded ? <ChevronDown size={12} strokeWidth={1.5} /> : <ChevronRight size={12} strokeWidth={1.5} />}
    </button>}
    {action && <span className="rev">{action}</span>}
    {expanded && children}
  </li>
}
