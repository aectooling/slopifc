import { useEffect, type ReactNode } from 'react'
import { DeleteDialog } from '../components/AuthoringControls'
import Inspector from '../inspector/Inspector'
import { useImporting } from '../inspector/inspector-state'
import { useDeleteRequest } from '../lib/edit-actions'
import { openInspector, useUiStore } from '../stores/ui-store'
import { useViewerStore } from '../stores/viewer-store'

/** The inspector sheet (spec 6.3): the right sheet, full height. On a phone, `head` is the bottom sheet's header. */
export default function InspectorSheet({ head }: { head?: ReactNode }) {
  // Keep import auto-open and delete confirmation alive even while the Inspector sheet is closed.
  const importing = useImporting()
  useEffect(() => { if (importing) openInspector() }, [importing])
  const deleting = useDeleteRequest(state => state.request)
  const open = useUiStore(state => state.inspectorOpen)
  const full = useUiStore(state => state.sheetFull)
  const hasModels = useViewerStore(state => state.models.length > 0)
  const shown = open && hasModels
  return <>
    <section className={`sheet sheet-insp${full ? ' full' : ''}`} aria-label="Inspector" tabIndex={-1} hidden={!shown}>
      {shown && <>
        {head}
        <div className="sheet-scroll"><Inspector closable={!head} /></div>
      </>}
    </section>
    {deleting && <DeleteDialog id={deleting.id} products={deleting.products} onClose={() => useDeleteRequest.setState({ request: null })} />}
  </>
}
