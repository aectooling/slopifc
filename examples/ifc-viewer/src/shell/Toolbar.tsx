import { Box, ChevronDown, Footprints, Layers, Maximize, MousePointer2, PencilRuler, Ruler } from 'lucide-react'
import { forwardRef, type ReactNode } from 'react'
import { command, keyLabel } from '../lib/commands'
import { useAuthoring } from '../stores/authoring-store'
import { useEditStore } from '../stores/edit-store'
import { togglePopover, useUiStore } from '../stores/ui-store'
import { useViewerStore } from '../stores/viewer-store'
import type { ViewerTool } from '../types'
import BuildMenu from './BuildMenu'
import { buildElementName } from './build-elements'
import { ICON, SMALL_ICON } from './icons'
import ViewPopover from './ViewPopover'

const ICONS: Record<ViewerTool, ReactNode> = {
  select: <MousePointer2 {...ICON} />, measure: <Ruler {...ICON} />, section: <Box {...ICON} />,
  walk: <Footprints {...ICON} />, build: <PencilRuler {...ICON} />,
}

/** Re-renders when anything a command's `enabled` reads changes. */
function useCommandState() {
  useViewerStore(state => state.models)
  useViewerStore(state => state.model)
  useViewerStore(state => state.activeModelId)
  useEditStore(state => state.editingId)
}

function Tool({ id, active, children }: { id: ViewerTool; active: ViewerTool; children?: ReactNode }) {
  const item = command(`tool.${id}`)
  const pressed = active === id
  return <button type="button" className="tool" aria-label={item.label} aria-pressed={pressed} disabled={!item.enabled()}
    title={`${item.label}  ${keyLabel(item.key ?? '')}`} onClick={() => item.run()}>
    {ICONS[id]}{pressed && <span aria-hidden="true">{children ?? item.label}</span>}
  </button>
}

/** Build is a tool and, once active, the menu of what it builds (spec 6.3). */
function BuildTool({ active }: { active: ViewerTool }) {
  const item = command('tool.build')
  const pressed = active === 'build'
  const element = useAuthoring(state => buildElementName(state.tool))
  const open = useUiStore(state => state.popover === 'build')
  return <span className="tool-slot relative flex">
    <button type="button" className="tool menu-trigger" aria-label={item.label} aria-pressed={pressed} disabled={!item.enabled()}
      aria-haspopup={pressed ? 'menu' : undefined} aria-expanded={pressed ? open : undefined} data-popover-trigger="build"
      title={pressed ? 'Build menu' : `${item.label}  ${keyLabel(item.key ?? '')}`} onClick={() => pressed ? togglePopover('build') : item.run()}>
      <PencilRuler {...ICON} />{pressed && <span aria-hidden="true">{element ? `Build · ${element}` : 'Build'}</span>}<ChevronDown {...SMALL_ICON} className="chev" />
    </button>
    {open && pressed && <BuildMenu />}
  </span>
}

/** The toolbar (spec 6.3): five tools, then View and Fit. */
const Toolbar = forwardRef<HTMLDivElement>(function Toolbar(_, ref) {
  useCommandState()
  const tool = useViewerStore(state => state.tool)
  const hasModel = useViewerStore(state => state.models.length > 0)
  const viewOpen = useUiStore(state => state.popover === 'view')
  const fit = command('view.fit')
  return <div ref={ref} className="toolbar" role="toolbar" aria-label="Tools">
    <Tool id="select" active={tool} />
    <Tool id="measure" active={tool} />
    <Tool id="section" active={tool} />
    <Tool id="walk" active={tool} />
    <BuildTool active={tool} />
    <span className="div" aria-hidden="true" />
    <span className="tool-slot relative flex">
      <button type="button" className="tool menu-trigger" aria-label="View" title="View" aria-haspopup="dialog" aria-expanded={viewOpen} data-popover-trigger="view"
        disabled={!hasModel} onClick={() => togglePopover('view')}><Layers {...ICON} /><ChevronDown {...SMALL_ICON} className="chev" /></button>
      {viewOpen && <ViewPopover />}
    </span>
    <button type="button" className="tool" aria-label="Fit" title={`Fit  ${keyLabel(fit.key ?? '')}`} disabled={!fit.enabled()} onClick={() => fit.run()}><Maximize {...ICON} /></button>
  </div>
})
export default Toolbar
