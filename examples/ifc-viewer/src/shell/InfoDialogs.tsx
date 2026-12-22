import EditDialog from '../components/EditDialog'
import LoadMetrics from '../components/LoadMetrics'
import { COMMANDS, keyLabel } from '../lib/commands'
import { formatBytes, formatNumber } from '../lib/format'
import { openDialog, useUiStore } from '../stores/ui-store'
import { useViewerStore } from '../stores/viewer-store'

/** Shortcut groups, by command id prefix. */
const GROUPS: [string, string][] = [['palette', 'Find'], ['find', 'Find'], ['tool', 'Tools'], ['view', 'View'], ['panel', 'Panels'], ['result', 'Results'], ['edit', 'Edit'], ['file', 'File'], ['help', 'Help']]

/** Mouse and camera gestures: not commands, so not in the registry. */
const GESTURES: [string, string][] = [
  ['Orbit', 'Right drag'],
  ['Pan', 'Middle drag'],
  ['Zoom to cursor', 'Wheel'],
  ['Move the camera', 'W A S D · Q E'],
]

/** Walk's keys and gestures, while the tool is active. */
const WALK: [string, string][] = [
  ['Move', 'W A S D'],
  ['Run, or boost in the air', 'Shift'],
  ['Go to the spot under the crosshair', 'Click'],
  ['Change speed', 'Wheel'],
  ['Fly · come down and land', 'E · Q'],
  ['Storey up · down', 'PageUp · PageDown'],
  ['Large map', 'M'],
  ['Free the cursor', 'Esc'],
]

/** The Shortcuts dialog, generated from the command registry so it cannot drift (spec 3.9). */
function Shortcuts() {
  const groups = new Map<string, [string, string][]>()
  for (const item of COMMANDS) {
    if (!item.key) continue
    const group = GROUPS.find(([prefix]) => item.id.startsWith(`${prefix}.`))?.[1] ?? 'Other'
    const rows = groups.get(group) ?? groups.set(group, []).get(group)!
    rows.push([item.label, keyLabel(item.key)])
  }
  groups.set('Camera', GESTURES)
  groups.set('Walk', WALK)
  return <div className="shortcuts" aria-label="Keyboard shortcuts" role="group">
    {[...groups].map(([group, rows]) => <table key={group} className="info-table"><tbody>
      <tr><th colSpan={2} scope="colgroup">{group}</th></tr>
      {rows.map(([action, keys]) => <tr key={action}><td className="type-body">{action}</td><td className="keys">{keys}</td></tr>)}
    </tbody></table>)}
  </div>
}

function ModelInformation() {
  const model = useViewerStore(state => state.model)
  const models = useViewerStore(state => state.models)
  if (!model) return <p>No model is open.</p>
  const meshes = models.reduce((sum, entry) => sum + entry.model.stats.meshCount, 0)
  return <dl className="m-0 [&>div]:flex [&>div]:justify-between [&>div]:gap-4 [&>div]:border-b [&>div]:border-rule [&>div]:py-[5px] [&>div]:type-body [&_dt]:text-mute [&_dd]:m-0 [&_dd]:type-data">
    <div><dt>Name</dt><dd>{model.name}</dd></div>
    <div><dt>Schema</dt><dd>{model.stats.schema}</dd></div>
    <div><dt>Entities</dt><dd>{formatNumber(model.stats.entityCount)}</dd></div>
    <div><dt>Triangles</dt><dd>{formatNumber(model.stats.triangleCount)}</dd></div>
    <div><dt>Meshes in the scene</dt><dd>{formatNumber(meshes)} · {models.length} model{models.length === 1 ? '' : 's'}</dd></div>
    <div><dt>File size</dt><dd>{formatBytes(model.stats.fileSize)}</dd></div>
    <div><dt>Open time</dt><dd>{model.stats.parseMs.toFixed(0)} ms</dd></div>
    {model.performance && <LoadMetrics measurement={model.performance} />}
  </dl>
}

/** The file menu's three information dialogs. */
export default function InfoDialogs() {
  const dialog = useUiStore(state => state.dialog)
  const version = useViewerStore(state => state.model?.stats.slopifcVersion)
  if (!dialog) return null
  const close = () => openDialog(null)
  const done = <div className="edit-actions"><button type="button" className="edit-button solid" onClick={close}>Close</button></div>
  if (dialog === 'model') return <EditDialog title="Model information" onClose={close}><ModelInformation />{done}</EditDialog>
  if (dialog === 'shortcuts') return <EditDialog title="Shortcuts" onClose={close}>
    <Shortcuts />
    {done}
  </EditDialog>
  return <EditDialog title="About slopifc" onClose={close}>
    <p className="type-body">An IFC viewer and editor. Files open and stay in this browser tab; parsing and geometry run locally in WebAssembly.</p>
    <p className="type-body">Each model is an owned snapshot read through <span className="type-data">@aectooling/slopifc-wasm</span>{version && <> (<span className="type-data">{version}</span>)</>}; its parser session stays open to answer the inspector.</p>
    <p className="type-body"><a href="https://github.com/tsoumdoa/slopifc" target="_blank" rel="noreferrer">Source on GitHub</a></p>
    {done}
  </EditDialog>
}
