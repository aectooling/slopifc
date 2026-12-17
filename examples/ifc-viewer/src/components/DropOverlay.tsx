import { Files, RefreshCw, Upload } from 'lucide-react'
import type { IfcOpenMode } from '../types'

export default function DropOverlay({
  mode,
  fileCount,
  hasModels,
}: {
  mode: IfcOpenMode
  fileCount: number
  hasModels: boolean
}) {
  const count = hasModels
    ? (fileCount > 0 ? `${fileCount} file${fileCount === 1 ? '' : 's'}` : 'files')
    : (fileCount > 0 ? `${fileCount} IFC file${fileCount === 1 ? '' : 's'}` : 'IFC files')
  if (!hasModels) {
    return (
      <div className="pointer-events-none fixed inset-3 z-[100] flex flex-col items-center justify-center gap-2 border border-dashed border-ink bg-canvas/85 text-ink" aria-hidden="true">
        <Upload size={40} strokeWidth={1.5} />
        <strong className="mt-2 type-title">Drop to open</strong>
        <span className="type-data text-soft">{count} · stays on this device</span>
      </div>
    )
  }
  return (
    <div className="pointer-events-none fixed inset-3 z-[100] grid grid-cols-2 border border-dashed border-ink bg-canvas/85 phone:grid-cols-1 phone:grid-rows-2" aria-hidden="true">
      <div className={`flex flex-col items-center justify-center gap-2 border-r border-rule text-ink phone:border-r-0 phone:border-b ${mode === 'append' ? 'bg-wash outline -outline-offset-1 outline-ink' : ''}`}>
        <Files size={40} strokeWidth={1.5} />
        <strong className="mt-2 type-title">{mode === 'append' ? 'Release to add' : 'Add to scene'}</strong>
        <span className="type-data text-soft">Keep loaded models · {count}</span>
      </div>
      <div className={`flex flex-col items-center justify-center gap-2 text-ink ${mode === 'replace' ? 'bg-wash outline -outline-offset-1 outline-ink' : ''}`}>
        <RefreshCw size={40} strokeWidth={1.5} />
        <strong className="mt-2 type-title">{mode === 'replace' ? 'Release to replace' : 'Replace scene'}</strong>
        <span className="type-data text-soft">Remove loaded models · {count}</span>
      </div>
    </div>
  )
}
