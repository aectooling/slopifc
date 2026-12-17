import { Search } from 'lucide-react'
import { useMemo } from 'react'
import { useCheckCount } from '../check/use-checks'
import { useCompareStore } from '../stores/compare-store'
import { useUnsaved } from '../stores/edit-store'
import { commandTitle } from '../lib/commands'
import { openPalette, toggleNav, togglePopover, useUiStore, type NavTab } from '../stores/ui-store'
import { useViewerStore } from '../stores/viewer-store'
import FileMenu from './FileMenu'
import { ICON } from './icons'
import type { IfcOpenMode } from '../types'

const TABS: [NavTab, string][] = [['model', 'Model'], ['check', 'Check'], ['changes', 'Changes']]

export default function TitleBlock({ onOpenFile, onNewIfc }: { onOpenFile: (mode: IfcOpenMode) => void; onNewIfc: () => void }) {
  const models = useViewerStore(state => state.models)
  const activeModelId = useViewerStore(state => state.activeModelId)
  const navTab = useUiStore(state => state.navTab)
  const menuOpen = useUiStore(state => state.popover === 'file')
  // Every open model's unsaved records, hidden ones too: the count is always in view (S12).
  const unsaved = useUnsaved()
  const checks = useCheckCount()
  const comparing = useCompareStore(state => state.active)
  const active = useMemo(() => models.find(entry => entry.id === activeModelId) ?? models[0], [models, activeModelId])
  const name = active?.model.name ?? 'No model'
  const paletteOpen = useUiStore(state => state.popover === 'palette')
  return <header className="title-block" aria-label="Title block">
    <h1 className="sr-only">IFC model viewer and editor</h1>
    <button type="button" className="tb-find" aria-label="Find" title={commandTitle('palette.open', 'Find')} aria-haspopup="dialog" aria-expanded={paletteOpen}
      data-popover-trigger="palette" onClick={openPalette}><Search {...ICON} /></button>
    <button type="button" className="tb-name" data-active-model={active?.model.name} aria-haspopup="menu" aria-expanded={menuOpen} aria-controls={menuOpen ? 'file-menu' : undefined}
      title={models.map(entry => entry.model.name).join(', ') || 'File'} onClick={() => togglePopover('file')}>
      {unsaved > 0 && <span className="sq ink" aria-label="Unsaved changes" />}
      <span className="ell">{name}</span>
      {models.length > 1 && <span className="plus">+{models.length - 1}</span>}
    </button>
    {menuOpen && <FileMenu onOpenFile={onOpenFile} onNewIfc={onNewIfc} />}
    {TABS.map(([tab, label]) => {
      const count = tab === 'check' ? checks : tab === 'changes' ? unsaved : 0
      // A comparison shows in Changes even with no model open.
      const enabled = models.length > 0 || tab === 'changes' && comparing
      return <button key={tab} type="button" className="tb-tab" data-tab={tab} aria-expanded={navTab === tab && enabled} aria-controls="navigator-sheet" disabled={!enabled}
        title={commandTitle(`panel.${tab}`, label)} onClick={event => {
          // Opened from the keyboard, focus moves into the sheet; closing leaves it on the tab.
          const keyboard = event.detail === 0 && navTab !== tab
          toggleNav(tab)
          if (keyboard) requestAnimationFrame(() => document.querySelector<HTMLElement>('.sheet-nav:not([hidden])')?.focus())
        }}>
        {label}{count > 0 && <span className="cnt att" aria-label={`${count} ${tab === 'check' ? 'open results' : 'unsaved changes'}`}>{count}</span>}
      </button>
    })}
  </header>
}
