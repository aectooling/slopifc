import { refreshSources } from '../core/geometry-options.js'
import { createEngine } from '../core/engine.js'
import type { CreateSlopIfcOptions, IfcSource, SlopIfcEngine } from '../core/runtime.types.js'
import type {
  IfcModel,
  IfcModelAccess,
  IfcPreparedModel,
} from '../core/model.js'
import { createOwnedSnapshot } from './owned-snapshot.js'
import type { PrepareOptions } from '../core/prepare-options.js'
import type {
  PrepareSnapshotOptions,
  PrepareSnapshotPhase,
} from './snapshot.types.js'
import {
  extractGridSnapshots,
  extractLevelSnapshots,
  extractProductStructureSnapshots,
  resolveLengthScale,
} from './grid-axes.js'
import { extractElementDataSnapshots } from './element-data.js'

type ProgressReporter = (
  phase: PrepareSnapshotPhase,
  model?: IfcModel,
) => void

function createProgressReporter(
  callback: PrepareSnapshotOptions['onProgress'],
): ProgressReporter {
  const started = performance.now()
  return (phase, model) => {
    const modelInfo = model === undefined
      ? {}
      : {
          schema: model.getSchema(),
          entityCount: model.getEntityCount(),
          sourceByteLength: model.getSourceByteLength(),
        }
    callback?.({
      phase,
      elapsedMs: performance.now() - started,
      ...modelInfo,
    })
  }
}

async function prepareSnapshotOnRuntimeWithProgress(
  runtime: SlopIfcEngine,
  input: IfcSource,
  options: PrepareSnapshotOptions,
  report: ProgressReporter,
) {
  const {
    worker: _worker,
    workerUrl: _workerUrl,
    onProgress: _onProgress,
    ...prepareOptions
  } = options
  report('opening')
  const model = await runtime.open(input)
  try {
    return await snapshotFromModelWithProgress(model, prepareOptions, report)
  } finally {
    model.close()
  }
}

/**
 * Open, prepare, copy renderer-ready buffers into owned ArrayBuffers, then
 * release the parser. Prefer {@link SlopIfcRuntime.prepareSnapshot}.
 */
export async function prepareSnapshotOnRuntime(
  runtime: SlopIfcEngine,
  input: IfcSource,
  options: PrepareSnapshotOptions = {},
) {
  return prepareSnapshotOnRuntimeWithProgress(
    runtime,
    input,
    options,
    createProgressReporter(options.onProgress),
  )
}

/** Prepare an already-open model into an owned snapshot and close it. */
export async function snapshotFromModel(
  model: IfcModel,
  options: PrepareOptions & {
    includeGridAxes?: boolean
    includeLevels?: boolean
    includeProductStructure?: PrepareSnapshotOptions['includeProductStructure']
    includeElementData?: boolean
    onProgress?: PrepareSnapshotOptions['onProgress']
  } = {},
) {
  const { onProgress, ...snapshotOptions } = options
  try {
    return await snapshotFromModelWithProgress(
      model,
      snapshotOptions,
      createProgressReporter(onProgress),
    )
  } finally {
    model.close()
  }
}

async function snapshotFromModelWithProgress(
  model: IfcModel,
  options: PrepareOptions & {
    includeGridAxes?: boolean
    includeLevels?: boolean
    includeProductStructure?: PrepareSnapshotOptions['includeProductStructure']
    includeElementData?: boolean
  },
  report: ProgressReporter,
) {
  const result = await prepareSessionSnapshotWithProgress(model, options, report)
  try {
    return result.snapshot
  } finally {
    result.prepared.dispose()
  }
}

async function prepareSessionSnapshotWithProgress(
  model: IfcModel,
  options: PrepareOptions & {
    includeGridAxes?: boolean
    includeLevels?: boolean
    includeProductStructure?: PrepareSnapshotOptions['includeProductStructure']
    includeElementData?: boolean
  },
  report: ProgressReporter,
): Promise<{
  snapshot: ReturnType<typeof createOwnedSnapshot>
  prepared: IfcPreparedModel
}> {
  const {
    includeGridAxes = false,
    includeLevels = false,
    includeProductStructure = false,
    includeElementData = false,
    render,
    metadata: projection,
    semanticIndex: wantsSemanticIndex,
  } = options
  const lengthScale = includeGridAxes || includeLevels
    ? resolveLengthScale(model)
    : undefined
  const needsSemanticIndex = includeLevels
    || Boolean(includeProductStructure)
    || includeElementData
  report('preparing', model)
  // Only what prepare() knows: the caller's options also say where the WASM is.
  const prepared = await model.prepare({
    ...(render === undefined ? {} : { render }),
    ...(projection === undefined ? {} : { metadata: projection }),
    semanticIndex: wantsSemanticIndex ?? needsSemanticIndex,
  })
  try {
    const semanticIndex = prepared.getSemanticIndex()
    const semanticWarnings = semanticIndex === undefined ||
      semanticIndex.skippedOmittedSubjectCount === 0
      ? undefined
      : {
          skippedOmittedSubjectCount: semanticIndex.skippedOmittedSubjectCount,
        }
    report('structure', model)
    const grids = includeGridAxes
      ? extractGridSnapshots(model, lengthScale)
      : undefined
    const levels = includeLevels
      ? extractLevelSnapshots(model, lengthScale, semanticIndex)
      : undefined
    const productStructure = includeProductStructure
      ? extractProductStructureSnapshots(model, semanticIndex, includeProductStructure === 'inherited')
      : undefined
    const elementData = includeElementData
      ? extractElementDataSnapshots(model, semanticIndex)
      : undefined
    const metadata = prepared.getMetadata()
    const typeNames = new Map<number, string>()
    const access = model as IfcModelAccess
    const collectType = (typeID: number) => {
      if (typeNames.has(typeID)) return
      typeNames.set(typeID, access.typeName(typeID))
    }
    const renderData = prepared.renderData
    if (renderData !== undefined) {
      for (let i = 0; i < renderData.entities.typeIDs.length; i++) {
        collectType(renderData.entities.typeIDs[i] ?? 0)
      }
    }
    if (metadata !== undefined) {
      for (let i = 0; i < metadata.typeIDs.length; i++) {
        collectType(metadata.typeIDs[i] ?? 0)
      }
    }
    report('copying', model)
    const snapshot = createOwnedSnapshot({
      schema: model.getSchema(),
      entityCount: model.getEntityCount(),
      sourceByteLength: model.getSourceByteLength(),
      typeNames,
      ...(prepared.report === undefined ? {} : { report: prepared.report }),
      ...(semanticWarnings === undefined ? {} : { semanticWarnings }),
      ...(grids === undefined ? {} : { grids }),
      ...(levels === undefined ? {} : { levels }),
      ...(productStructure === undefined ? {} : { productStructure }),
      ...(elementData === undefined ? {} : { elementData }),
      ...(renderData === undefined ? {} : { renderData }),
      ...(metadata === undefined ? {} : { metadata }),
    })
    // Only this owned copy has the prepared snapshot's instance order.
    const source = renderData && refreshSources.get(renderData.modelOrigin)
    if (source && snapshot.renderData) refreshSources.set(snapshot.renderData.modelOrigin, source)
    return { snapshot, prepared }
  } catch (error) {
    prepared.dispose()
    throw error
  }
}

/**
 * Prepare an open model and copy an owned snapshot while retaining the sealed
 * parser model for lazy semantic queries. The caller owns `prepared`.
 */
export async function prepareSessionSnapshot(
  model: IfcModel,
  options: PrepareOptions & {
    includeGridAxes?: boolean
    includeLevels?: boolean
    includeProductStructure?: PrepareSnapshotOptions['includeProductStructure']
    includeElementData?: boolean
    onProgress?: PrepareSnapshotOptions['onProgress']
  } = {},
) {
  const { onProgress, ...snapshotOptions } = options
  return prepareSessionSnapshotWithProgress(
    model,
    snapshotOptions,
    createProgressReporter(onProgress),
  )
}

/**
 * Build a snapshot using a fresh runtime instance. Useful inside workers where
 * the WASM module URL/binary is known.
 */
export async function prepareSnapshotLocal(
  input: IfcSource,
  options: PrepareSnapshotOptions & CreateSlopIfcOptions = {},
) {
  const {
    worker: _worker,
    workerUrl: _workerUrl,
    wasmUrl,
    wasmBinary,
    wasmModule,
    fetch: fetchImpl,
    initialMemoryPages,
    maximumMemoryPages,
    onProgress,
    includeGridAxes,
    includeLevels,
    includeProductStructure,
    includeElementData,
    ...prepareOptions
  } = options
  const report = createProgressReporter(onProgress)
  report('initializing')
  const createOptions: CreateSlopIfcOptions = {}
  if (wasmModule !== undefined) createOptions.wasmModule = wasmModule
  if (wasmUrl !== undefined) createOptions.wasmUrl = wasmUrl
  if (wasmBinary !== undefined) createOptions.wasmBinary = wasmBinary
  if (fetchImpl !== undefined) createOptions.fetch = fetchImpl
  if (initialMemoryPages !== undefined) {
    createOptions.initialMemoryPages = initialMemoryPages
  }
  if (maximumMemoryPages !== undefined) {
    createOptions.maximumMemoryPages = maximumMemoryPages
  }
  const runtime = await createEngine(createOptions)
  return prepareSnapshotOnRuntimeWithProgress(runtime, input, {
    ...prepareOptions,
    ...(includeGridAxes === undefined ? {} : { includeGridAxes }),
    ...(includeLevels === undefined ? {} : { includeLevels }),
    ...(includeProductStructure === undefined ? {} : { includeProductStructure }),
    ...(includeElementData === undefined ? {} : { includeElementData }),
  }, report)
}
