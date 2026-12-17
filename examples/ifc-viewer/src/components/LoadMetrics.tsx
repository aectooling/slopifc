import { useSyncExternalStore } from 'react'
import type { LoadPerformance } from '../lib/load-performance'
import { formatBytes } from '../lib/format'

export default function LoadMetrics({ measurement }: { measurement: LoadPerformance }) {
  useSyncExternalStore(measurement.subscribe, measurement.getRevision)
  const metrics = measurement.report
  return <>
    <div><dt>First frame</dt><dd>{metrics.firstFrameMs === undefined ? 'Waiting for draw' : `${metrics.firstFrameMs.toFixed(0)} ms`}</dd></div>
    <div><dt>Scene build</dt><dd>{((metrics.sceneBuiltMs ?? 0) - (metrics.snapshotReadyMs ?? 0)).toFixed(0)} ms</dd></div>
    <div><dt>Snapshot buffers</dt><dd>{formatBytes(metrics.snapshotBytes ?? 0)}</dd></div>
    <div><dt>GPU buffers (estimate)</dt><dd>{formatBytes(metrics.gpuBufferBytes ?? 0)}</dd></div>
    {metrics.wasmPages !== undefined && <div><dt>WASM memory</dt><dd>{formatBytes(metrics.wasmPages * 65536)} ({metrics.wasmPages} pages)</dd></div>}
    {metrics.peakJsHeapBytes !== undefined && <div><dt>JS heap (sampled peak)</dt><dd>{formatBytes(metrics.peakJsHeapBytes)}</dd></div>}
  </>
}
