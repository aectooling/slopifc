import { ChevronDown, ChevronRight } from 'lucide-react'
import { useContext, useState, type ReactNode } from 'react'
import { FindQuery } from './inspector-state'
import { SMALL_ICON } from '../shell/icons'

// Sections closed by title stay closed for the session.
const closed = new Set<string>(['Quantities']) // Quantities start closed, as in the mock.

/** A section: a 28 px header on wash with its title, badges and a chevron (spec 6.8). */
export default function Section({ title, badges, hidden, className, children }: { title: string; badges?: ReactNode; hidden?: boolean; className?: string; children: ReactNode }) {
  const [open, setOpen] = useState(() => !closed.has(title))
  const finding = !!useContext(FindQuery)
  const shown = open || finding
  const Chevron = shown ? ChevronDown : ChevronRight
  return <div className={className ? `sec ${className}` : 'sec'} hidden={hidden}>
    <button type="button" className="sh" aria-expanded={shown} onClick={() => {
      if (open) closed.add(title); else closed.delete(title)
      setOpen(!open)
    }}><span className="lbl" title={title}>{title || '(unnamed set)'}</span>{badges}<Chevron className="chev" {...SMALL_ICON} /></button>
    {/* Closed sections keep their fields mounted, so their drafts still flush. */}
    <div className="body" hidden={!shown}>{children}</div>
  </div>
}

export function Badge({ children }: { children: ReactNode }) {
  return <span className="badge">{children}</span>
}
