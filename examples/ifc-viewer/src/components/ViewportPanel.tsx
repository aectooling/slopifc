import { useMemo } from 'react'
import { useShallow } from 'zustand/react/shallow'
import Viewer from '../Viewer'
import { materialDiagramColors } from '../lib/material-legend'
import { compareStore, useCompareStore } from '../stores/compare-store'
import { useUiStore } from '../stores/ui-store'
import { activeProjection, clipShown, useViewerStore } from '../stores/viewer-store'
import { useWalk, walkTip } from '../stores/walk-store'
import MiniMap from './MiniMap'

const NO_MATERIAL_COLORS: ReadonlyMap<string, string> = new Map()

/** The full-bleed canvas host, with the scene's own overlays and the empty state. */
export default function ViewportPanel({ onOpenFile, onNewIfc }: { onOpenFile: () => void; onNewIfc: () => void }) {
  const showMinimap = useUiStore(state => state.showMinimap)
  const largeMap = useWalk(state => state.map), coach = useWalk(state => state.coach)
  const comparing = useCompareStore(state => state.active)
  const {
    models, activeModelId, loading, clipping, cropBounds,
    walking, walkPointerLocked, explodeGap, lens, displayMode, cameraProjection, openSample,
  } = useViewerStore(useShallow((state) => ({
    models: state.models,
    activeModelId: state.activeModelId,
    loading: state.loading !== null,
    clipping: clipShown(state),
    cropBounds: state.cropBounds,
    walking: state.tool === 'walk',
    walkPointerLocked: state.walkPointerLocked,
    explodeGap: state.explodeGap,
    lens: state.lens,
    displayMode: state.displayMode,
    cameraProjection: activeProjection(state),
    openSample: state.openSample,
  })))
  const hasVisibleModel = models.some((entry) => entry.visible)
  const materialColors = useMemo(
    () => lens === 'material' ? materialDiagramColors(models) : NO_MATERIAL_COLORS,
    [lens, models],
  )
  return (
    <main aria-label="Model viewport" className="frame-canvas" tabIndex={-1} data-camera-projection={cameraProjection} data-display-mode={displayMode} data-lens={lens}>
      <Viewer materialColors={materialColors} />
      {walking && walkPointerLocked && <div className="pointer-events-none absolute top-1/2 left-1/2 z-3 size-1.5 -translate-x-1/2 -translate-y-1/2 border border-paper bg-ink" aria-hidden="true" />}
      {walking && <div ref={walkTip} className="walk-tip" hidden aria-hidden="true" />}
      {walking && coach && <p className="walk-coach" role="status">Drag to look · Tap to go there</p>}
      {hasVisibleModel && (showMinimap || walking) && <MiniMap
        models={models}
        activeModelId={activeModelId}
        explodeGap={explodeGap}
        cropBounds={clipping ? cropBounds : null}
        walking={walking}
        large={walking && largeMap}
      />}
      {models.length === 0 && !loading && !comparing && <div className="empty-state">
        <span className="type-label text-mute">slopifc</span>
        <h2 className="mt-2 mb-2 type-display text-ink">Open an IFC model</h2>
        <p className="m-0 max-w-[360px] type-body text-mute">Drop .ifc files anywhere. Nothing leaves this browser tab.</p>
        <div className="actions">
          <button type="button" className="edit-button solid" onClick={onOpenFile}>Open IFC…</button>
          <button type="button" className="edit-button" onClick={onNewIfc}>New IFC</button>
          <button type="button" className="edit-button" onClick={() => compareStore.getState().choose({})}>Compare two files</button>
        </div>
        <button type="button" className="edit-button quiet mt-2" onClick={() => void openSample()}>Open the sample</button>
      </div>}
    </main>
  )
}
