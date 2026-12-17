import { ChevronDown, X } from 'lucide-react'
import { forwardRef, useEffect, useLayoutEffect, useRef, useState } from 'react'
import { commandTitle } from '../lib/commands'
import { setPopover, togglePopover, useUiStore } from '../stores/ui-store'
import { useViewerStore } from '../stores/viewer-store'
import { SMALL_ICON } from './icons'
import { removeViewChip, selectViewChip, useViewChips, type ViewChip } from './shell-actions'

const X_ICON = { ...SMALL_ICON, size: 12 } as const

function Chip({ chip }: { chip: ViewChip }) {
  // Hidden and Isolated select what they hold; Section reopens its tool on the cut.
  const acts = chip.kind === 'hidden' || chip.kind === 'isolated' || chip.kind === 'section'
  const title = chip.kind === 'section' ? 'Edit the cut  X' : acts ? `Select ${chip.label.toLowerCase()}` : undefined
  return <div className="chip" data-chip={chip.kind}>
    <button type="button" className="l" disabled={!acts} title={title} onClick={() => selectViewChip(chip.kind)}>
      <span>{chip.label}</span>{chip.value !== undefined && <span className={chip.kind === 'lens' || chip.kind === 'storey' ? undefined : 'v'}>{chip.value}</span>}
    </button>
    <button type="button" className="x" aria-label={`Remove ${chip.label.toLowerCase()}`} title={`Remove ${chip.label.toLowerCase()}`} onClick={() => removeViewChip(chip.kind)}><X {...X_ICON} /></button>
  </div>
}

/**
 * The view strip (spec 6.4): one chip per way the view differs from the file,
 * then Reset view. A fresh model shows nothing. When the chips do not fit
 * `maxWidth`, they fold into `n view changes` (A3); a phone always folds.
 */
const ViewStrip = forwardRef<HTMLDivElement, { maxWidth: number; folded?: boolean }>(function ViewStrip({ maxWidth, folded }, ref) {
  const chips = useViewChips()
  const resetView = useViewerStore(state => state.resetView)
  const measureRef = useRef<HTMLDivElement>(null)
  const [fullWidth, setFullWidth] = useState(0)
  // The fold is a shell popover: it owns the keys while open, and Esc or a click outside closes it.
  const open = useUiStore(state => state.popover === 'strip')
  const signature = chips.map(chip => `${chip.kind}:${chip.value ?? ''}`).join()
  // An off-screen copy measures the strip unfolded.
  useLayoutEffect(() => setFullWidth(measureRef.current?.offsetWidth ?? 0), [signature])
  const fold = folded || fullWidth > maxWidth
  useEffect(() => { if (open && (!fold || !chips.length)) setPopover(null) }, [open, fold, chips.length])
  if (!chips.length) return null
  const count = `${chips.length} view change${chips.length > 1 ? 's' : ''}`
  return <div ref={ref} className="view-strip" role="group" aria-label="View changes">
    <div ref={measureRef} className="vs-measure" aria-hidden="true" inert>
      {chips.map(chip => <Chip key={chip.kind} chip={chip} />)}<button type="button" className="reset">Reset view</button>
    </div>
    {fold
      ? <div className="chip"><button type="button" className="l" aria-expanded={open} data-popover-trigger="strip" onClick={() => togglePopover('strip')}>{count}<ChevronDown {...X_ICON} /></button></div>
      : chips.map(chip => <Chip key={chip.kind} chip={chip} />)}
    {fold && open && <div className="pop view-strip-pop">{chips.map(chip => <Chip key={chip.kind} chip={chip} />)}</div>}
    <button type="button" className="reset" title={commandTitle('view.reset')} onClick={resetView}>Reset view</button>
  </div>
})
export default ViewStrip
