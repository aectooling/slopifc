import type { ReactNode } from 'react'
import Inspector from '../inspector/Inspector'
import { useUiStore } from '../stores/ui-store'
import { useViewerStore } from '../stores/viewer-store'

/** The inspector sheet (spec 6.3): the right sheet, full height. On a phone, `head` is the bottom sheet's header. */
export default function InspectorSheet({ head }: { head?: ReactNode }) {
  const open = useUiStore(state => state.inspectorOpen)
  const full = useUiStore(state => state.sheetFull)
  const hasModels = useViewerStore(state => state.models.length > 0)
  const shown = open && hasModels
  return <section className={`sheet sheet-insp${full ? ' full' : ''}`} aria-label="Inspector" tabIndex={-1} hidden={!shown}>
    {hasModels && <>
      {head}
      <div className="sheet-scroll"><Inspector closable={!head} /></div>
    </>}
  </section>
}
