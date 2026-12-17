import type { ReactNode } from 'react'
import ChangesTab from '../changes/ChangesTab'
import CheckTab from '../check/CheckList'
import ModelTab from '../nav/ModelTree'
import { useUiStore } from '../stores/ui-store'
import { useViewerStore } from '../stores/viewer-store'
import { useNavAvailable } from './shell-actions'

/** The navigator sheet (spec 6.3): the left sheet under the title block. */
export default function NavigatorSheet({ head }: { head?: ReactNode }) {
  const open = useUiStore(state => state.navTab)
  const tab = useUiStore(state => state.navTab ?? state.lastTab)
  const full = useUiStore(state => state.sheetFull)
  const hasModels = useViewerStore(state => state.models.length > 0)
  const available = useNavAvailable()
  // With no model open, a comparison still shows in Changes.
  const shown = hasModels ? tab : 'changes'
  // Closed, the sheet keeps its last tab mounted: panels hold drafts and pending focus.
  return <section id="navigator-sheet" className={`sheet sheet-nav${full ? ' full' : ''}`} aria-label="Navigator" tabIndex={-1} hidden={!open || !available} data-tab={shown}>
    {available && <>
      {head}
      {shown === 'model' ? <ModelTab /> : shown === 'check' ? <CheckTab /> : <ChangesTab />}
    </>}
  </section>
}
