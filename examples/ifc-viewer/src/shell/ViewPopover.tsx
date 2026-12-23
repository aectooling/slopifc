import { useState } from 'react'
import { changeProjection } from '../stores/bcf-store'
import { uiStore, useUiStore } from '../stores/ui-store'
import { activeProjection, useViewerStore, viewerStore } from '../stores/viewer-store'

const EXPLODE_MAX = 8

function Seg<T extends string>({ label, value, options, onChange, disabled }: { label: string; value: T | null; options: readonly (readonly [T, string])[]; onChange: (value: T) => void; disabled?: (value: T) => boolean }) {
  return <div className="seg" role="group" aria-label={label}>
    {options.map(([option, text]) => <button key={option} type="button" aria-pressed={value === option} disabled={disabled?.(option)} onClick={() => onChange(option)}>{text}</button>)}
  </div>
}

/** View ▾ (spec 6.4): display, lens, geometry, layers, camera and storey explode in one popover. */
export default function ViewPopover() {
  const displayMode = useViewerStore(state => state.displayMode)
  const lens = useViewerStore(state => state.lens)
  const geometryMode = useViewerStore(state => state.geometryMode)
  const showOpenings = useViewerStore(state => state.showOpenings)
  const showGridAxes = useViewerStore(state => state.showGridAxes)
  const showLevelDatums = useViewerStore(state => state.showLevelDatums)
  const projection = useViewerStore(activeProjection)
  const gap = useViewerStore(state => state.explodeGap)
  const models = useViewerStore(state => state.models)
  const model = useViewerStore(state => state.model)
  const showMinimap = useUiStore(state => state.showMinimap)
  const [gapDraft, setGapDraft] = useState<string | null>(null)
  const viewer = viewerStore.getState()
  const hasRooms = models.some(entry => entry.model.rooms?.some(room => room.focusable))
  const hasOpenings = models.some(entry => entry.model.instances.some(item => item.category === 'IFCOPENINGELEMENT' || item.category === 'IFCVOIDINGFEATURE'))
  const hasGrids = models.some(entry => entry.model.grids.some(grid => grid.axes.some(axis => axis.points.length >= 6)))
  const hasLevels = models.some(entry => entry.model.levels.some(level => level.elevation != null))
  const setGap = (value: number) => viewer.setExplodeGap(value)
  const setLens = (next: 'authored' | 'class' | 'material') => viewer.setLens(next)
  return <div className="pop vpop" role="dialog" aria-label="View">
    <div className="g">
      <span className="lbl">Display</span>
      <Seg label="Display" value={displayMode} options={[['outline', 'Outline'], ['shaded', 'Shaded'], ['toon', 'Toon']] as const}
        onChange={mode => viewer.setDisplayMode(mode)} />
    </div>
    <div className="g" role="group" aria-label="Lens">
      <span className="lbl">Lens</span>
      {([['authored', 'As authored'], ['class', 'Class'], ['material', 'Material']] as const).map(([value, text]) => <div key={value} className="opt">
        <label className="opt"><input type="radio" name="lens" checked={lens === value} onChange={() => setLens(value)} />{text}</label>
        {value === 'class' && <button type="button" className="r" onClick={() => { setLens('class'); viewerStore.getState().shufflePalette() }}>Shuffle</button>}
      </div>)}
    </div>
    <div className="g">
      <span className="lbl">Geometry</span>
      <div className="row">
        <Seg label="Geometry" value={geometryMode} options={[['building', 'Building'], ['rooms', 'Rooms']] as const}
          disabled={mode => mode === 'rooms' && !hasRooms} onChange={mode => viewer.setGeometryMode(mode)} />
      </div>
      <label className={`opt mt-2${geometryMode === 'rooms' && hasOpenings ? '' : ' dis'}`}><input type="checkbox" checked={geometryMode === 'rooms' && showOpenings} disabled={geometryMode !== 'rooms' || !hasOpenings} onChange={() => viewer.toggleOpenings()} />Openings</label>
    </div>
    <div className="g">
      <span className="lbl">Show</span>
      <div className="row">
      <label className={`opt${hasGrids ? '' : ' dis'}`}><input type="checkbox" checked={showGridAxes} disabled={!hasGrids} onChange={() => viewer.toggleGridAxes()} />Grids</label>
      <label className={`opt${hasLevels ? '' : ' dis'}`}><input type="checkbox" checked={showLevelDatums} disabled={!hasLevels} onChange={() => viewer.toggleLevelDatums()} />Levels</label>
      <label className="opt"><input type="checkbox" checked={showMinimap} onChange={event => uiStore.setState({ showMinimap: event.target.checked })} />Minimap</label>
      </div>
    </div>
    <div className="g">
      <span className="lbl">Camera</span>
      <Seg label="Camera projection" value={projection} options={[['perspective', 'Perspective'], ['orthographic', 'Orthographic']] as const}
        onChange={mode => changeProjection(mode === 'orthographic')} />
    </div>
    <div className="g">
      <span className="lbl">Explode storeys</span>
      <div className="slider">
        <input type="range" min="0" max={Math.max(EXPLODE_MAX, gap)} step="0.1" value={gap} disabled={!model?.levels.length} aria-label="Exploded floor gap" className="accent-ink"
          onChange={event => setGap(Number(event.target.value))} />
        <span className="num"><input type="number" min="0" step="0.1" aria-label="Exploded floor gap in meters" disabled={!model?.levels.length}
          value={gapDraft ?? `${Math.round(gap * 10) / 10}`}
          onChange={event => {
            setGapDraft(event.target.value)
            const value = Number(event.target.value)
            if (event.target.value.trim() !== '' && Number.isFinite(value)) setGap(value)
          }} onBlur={() => setGapDraft(null)} /><span className="mute">m</span></span>
      </div>
    </div>
  </div>
}
