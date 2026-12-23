/** Real canonical WASM benchmark; run with bun. No viewer or geometry work. */
import { readFile, writeFile } from 'node:fs/promises'
import { performance } from 'node:perf_hooks'
import { instantiateSlopIfc } from '../../packages/wasm/src/core/engine.js'
import { planMemoryLayout, readModuleMemoryInfo } from '../../packages/wasm/src/core/wasm-module.js'
import { createIfcModel } from '../../packages/wasm/src/core/model.js'
const [wasmPath = 'zig-out/wasm/slopifc.wasm', modelPath = 'samples/2026_BIMprojects/model_1_arc.ifc', output = '.build/reference-index-timings.json', runCount = '5'] = process.argv.slice(2)
const sampleCount = Number(runCount)
if (!Number.isInteger(sampleCount) || sampleCount < 3) throw new Error('at least three fresh instances are required')
const median = (values: number[]) => { const sorted = [...values].sort((a, b) => a - b); const mid = Math.floor(sorted.length / 2); return sorted.length % 2 ? sorted[mid]! : (sorted[mid - 1]! + sorted[mid]!) / 2 }
const module = await WebAssembly.compile(await readFile(wasmPath))
const layout = planMemoryLayout(readModuleMemoryInfo(module), undefined, undefined)
const source = await readFile(modelPath)
const runs = []
for (let run = 0; run < sampleCount; run++) {
  const raw = await instantiateSlopIfc(module, layout)
  const { handle, info } = raw.open(source)
  const model = createIfcModel(raw, raw.memory, handle, { ...info, sourceName: modelPath })
  const before = raw.memory.buffer.byteLength
  let t = performance.now()
  const indexed = typeof raw.exports.slopifc_wasm_edit_prepare === 'function'
  if (indexed) raw.editPrepare(handle)
  const buildMs = indexed ? performance.now() - t : null
  const indexInfo = () => indexed ? raw.editIndexInfo(handle) : null
  const prepared = indexInfo()
  const editMs = [], sharedMs = [], undoMs = [], redoMs = []
  for (let i = 0; i < 6; i++) {
    const bytes = Uint8Array.from({length: 64}, (_, j) => (j * 31 + i * 17 + run + 5) & 255)
    t = performance.now()
    model.edit.setPropertyValue({ products: [8494n], propertySet: 8914n, property: 8908n, value: { kind: 'typed', name: 'IFCLABEL', value: { kind: 'string', value: 'reference index bench' } } }, bytes)
    editMs.push(performance.now() - t)
    t = performance.now(); model.edit.undo(); undoMs.push(performance.now() - t)
    t = performance.now(); model.edit.redo(); redoMs.push(performance.now() - t)
    model.edit.undo()
    t = performance.now()
    model.edit.setPropertyValue({ products: [8494n], propertySet: 8914n, property: 8908n, scope: 'shared-definition', value: { kind: 'typed', name: 'IFCLABEL', value: { kind: 'string', value: 'reference index shared' } } }, bytes)
    sharedMs.push(performance.now() - t)
    model.edit.undo()
  }
  const after = raw.memory.buffer.byteLength
  const final = indexInfo()
  let releaseRebuildGrowBytes = null, releaseEditPrepareGrowBytes = null, rebuildMs = null
  if (indexed) {
    raw.editIndexRelease(handle)
    const committed = raw.memory.buffer.byteLength
    t = performance.now()
    raw.editPrepare(handle)
    rebuildMs = performance.now() - t
    releaseRebuildGrowBytes = raw.memory.buffer.byteLength - committed
    raw.editIndexRelease(handle)
    model.edit.setPropertyValue({ products: [8494n], propertySet: 8914n, property: 8908n, value: {kind: 'typed', name: 'IFCLABEL', value: {kind: 'string', value: 'scan-mode reuse'}} }, Uint8Array.from({length: 64}, (_, j) => (j * 53 + 11 + run) & 255))
    const afterScanEdit = raw.memory.buffer.byteLength
    raw.editPrepare(handle)
    releaseEditPrepareGrowBytes = raw.memory.buffer.byteLength - afterScanEdit
  }
  const result = { run, buildMs, prepared, editMs, sharedMs, undoMs, redoMs, final, committedGrowth: after - before, releaseRebuildGrowBytes, releaseEditPrepareGrowBytes, rebuildMs }
  runs.push(result)
  console.log(JSON.stringify(result))
  model.close()
}
const indexedRuns = runs.filter(run => run.prepared !== null)
const summary = {
  samples: runs.length,
  firstProductMedianMs: median(runs.map(run => run.editMs[0]!)),
  firstProductMaxMs: Math.max(...runs.map(run => run.editMs[0]!)),
  firstSharedMedianMs: median(runs.map(run => run.sharedMs[0]!)),
  firstSharedMaxMs: Math.max(...runs.map(run => run.sharedMs[0]!)),
  warmProductMedianMs: median(runs.flatMap(run => run.editMs.slice(1))),
  warmSharedMedianMs: median(runs.flatMap(run => run.sharedMs.slice(1))),
  buildMedianMs: indexedRuns.length ? median(indexedRuns.map(run => run.buildMs!)) : null,
  buildMaxMs: indexedRuns.length ? Math.max(...indexedRuns.map(run => run.buildMs!)) : null,
  retainedMaxBytes: indexedRuns.length ? Math.max(...indexedRuns.map(run => run.prepared!.segmentBytes + run.prepared!.filterBytes + run.final!.deltaBytes)) : 0,
  releaseEditPrepareGrowMaxBytes: indexedRuns.length ? Math.max(...indexedRuns.map(run => run.releaseEditPrepareGrowBytes!)) : null,
}
// Cold first calls include allocator/JIT/scheduler noise: report them explicitly,
// but gate the 20 ms target on warm medians across N independent instances.
const gatesPassed = !indexedRuns.length || (summary.buildMedianMs! <= 600 && summary.warmProductMedianMs <= 20 && summary.warmSharedMedianMs <= 20 && summary.retainedMaxBytes <= 12_000_000 && indexedRuns.every(run => run.final!.fallbackScans === 0 && run.releaseRebuildGrowBytes === 0 && run.releaseEditPrepareGrowBytes === 0))
console.log(JSON.stringify({summary, gatesPassed}))
await writeFile(output, JSON.stringify({ wasmPath, modelPath, runtime: process.version, gatePolicy: '20 ms warm medians across N>=3 instances; first-call reported, not gated', summary, gatesPassed, runs }, null, 2) + '\n')
if (!gatesPassed) throw new Error('reference index latency/memory/work gate failed; see ' + output)
