import { useState } from 'react'
import { NewIfcDialog } from './components/AuthoringControls'
import DropOverlay from './components/DropOverlay'
import { DiscardEditsDialog } from './components/EditNotices'
import { useViewerApp } from './hooks/use-viewer-app'
import Shell from './shell/Shell'

export default function App() {
  const app = useViewerApp()
  const [creating, setCreating] = useState(false)

  return (
    <div
      className="h-full"
      onDragEnter={app.handleDragEnter}
      onDragOver={app.handleDragOver}
      onDragLeave={app.handleDragLeave}
      onDrop={app.handleDrop}
    >
      <input ref={app.inputRef} hidden multiple type="file" accept=".ifc" onChange={app.handleFileChange} />
      <Shell onOpenFile={app.openFilePicker} onNewIfc={() => setCreating(true)} />
      <DiscardEditsDialog />
      {creating && <NewIfcDialog onClose={() => setCreating(false)} />}
      <span className="sr-only" role="status" aria-live="polite">
        {app.dragState.active
          ? `${app.dragState.mode === 'append' ? 'Add to scene' : 'Replace scene'} drop target active`
          : ''}
      </span>
      {app.dragState.active && <DropOverlay
        mode={app.dragState.mode}
        fileCount={app.dragState.fileCount}
        hasModels={app.hasModels}
      />}
    </div>
  )
}
