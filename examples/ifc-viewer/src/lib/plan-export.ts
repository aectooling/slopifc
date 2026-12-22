import { createSlopIfc } from '@aectooling/slopifc-wasm'
import { emitPlanDxf, emitPlanSvg, readPlanTrueNorth, slicePlanCut } from '@aectooling/slopifc-wasm/plan'
import type { PlanBounds, PlanCutInput, PlanCutResult, PlanDxfOptions, PlanPoint, PlanSegment } from '@aectooling/slopifc-wasm/plan'
import type { CropBounds, ViewerGeometryMode, ViewerModel } from '../types'
import { viewerToIfc } from './geometry-export'
import { instanceIsVisible, isOpeningCategory, passesInstanceVisibilityFilters } from './instance-visibility'

export function isPlanExportSupported(model: ViewerModel['model']): boolean {
  const data = model.sceneRenderData ?? model.snapshot.renderData
  if (!data) return false
  return !(data.instances.count > 0 && (data.vertexChunks.length === 0 || data.indexChunks.length === 0))
}

export function planScene(entry: ViewerModel, geometryMode: ViewerGeometryMode, showOpenings: boolean, crop: CropBounds | null) {
  const { model } = entry
  const { snapshot, liveStructure } = model
  const data = model.sceneRenderData ?? snapshot.renderData
  if (!data) throw new Error('Plan cuts require prepared geometry.')
  if (data.instances.count > 0 && (data.vertexChunks.length === 0 || data.indexChunks.length === 0)) {
    throw new Error('Plan cuts are unavailable for large streamed models.')
  }
  const view = { ...entry, geometryMode, showOpenings }
  const grids = liveStructure?.grids ?? snapshot.grids ?? []
  const visibleExpressIDs = new Set<number>()
  if (entry.visible) {
    for (const item of model.instances) {
      if (instanceIsVisible(item, view) || (isOpeningCategory(item.category) && passesInstanceVisibilityFilters(item, view))) {
        visibleExpressIDs.add(item.expressID)
      }
    }
    for (const grid of grids) {
      if (!entry.hidden.has(grid.expressID) && (!entry.isolated || entry.isolated.has(grid.expressID))) visibleExpressIDs.add(grid.expressID)
    }
  }
  const globalIds = new Map<number, string>()
  const metadata = snapshot.metadata, ids = metadata?.column('GlobalId')
  if (metadata && ids?.kind === 'utf8') for (let i = 0; i < metadata.count; i++) {
    const id = Number(metadata.expressIDs[i])
    if (visibleExpressIDs.has(id)) globalIds.set(id, ids.get(i) ?? '')
  }
  for (const [id, identity] of model.liveIdentity ?? []) {
    if (identity.GlobalId !== undefined) globalIds.set(id, identity.GlobalId)
  }
  // Typed arrays stay attached to the live renderer. Strip the material lookup
  // method before structured clone, and send the scene only once per worker.
  const { count, rgba, nameData, nameOffsets } = data.materials
  const center = crop && viewerToIfc([crop.centerX, crop.centerY, crop.centerZ], model.workspaceOffset ?? [0, 0, 0])
  return {
    renderData: { ...data, materials: { count, rgba, nameData, nameOffsets } },
    levels: liveStructure?.levels ?? snapshot.levels ?? [],
    grids,
    typeNames: liveStructure ? new Map([...snapshot.typeNames, ...liveStructure.typeNames]) : snapshot.typeNames,
    globalIds, visibleExpressIDs,
    crop: crop && center ? { x: center[0], y: center[1], width: crop.sizeX, height: crop.sizeZ, angle: crop.rotationY } : null,
  }
}

type PlanScene = ReturnType<typeof planScene>
type Cut = Pick<PlanCutInput, 'storeyId' | 'cutOffsetMetres' | 'absoluteElevationMetres' | 'includeOpenings' | 'includeGrids' | 'includeBelowCut'>

export type PlanOptions = { cut: Cut; scale: number; dxf: PlanDxfOptions }
export type PlanSource = { blob?: Blob; wasmUrl: string; trueNorth?: PlanPoint }
export type PlanRequest = { scene: PlanScene; source: PlanSource } | { id: number; options: PlanOptions }
export type PlanReply = { id: number; result: PlanOutput } | { id: number; error: string }

async function sourceNorth({ blob, wasmUrl, trueNorth }: PlanSource): Promise<{ direction: PlanPoint; resolved: boolean }> {
  if (trueNorth) return { direction: trueNorth, resolved: true }
  if (!blob) return { direction: [0, 1], resolved: true }
  // The sealed viewer session exposes geometry and identity but no context
  // direction. Read just the representation context on first plan use.
  try {
    const runtime = await createSlopIfc({ wasmUrl })
    const model = await runtime.open(blob)
    try { return { direction: readPlanTrueNorth(model), resolved: true } } finally { model.close() }
  } catch {
    return { direction: [0, 1], resolved: false }
  }
}

// The slicer clips an XY rectangle. For a rotated CropBox, slice in its local
// axes and put every contour and grid segment back in absolute IFC metres.
function cropFrame(scene: PlanScene, input: PlanCutInput) {
  const crop = scene.crop
  if (!crop || !input.renderData) return
  const { x, y, width, height, angle } = crop
  if (!angle) {
    input.cropEngineeringXY = [x - width / 2, y - height / 2, x + width / 2, y + height / 2]
    return
  }
  const c = Math.cos(angle), s = Math.sin(angle)
  const m = input.renderData.worldFromModel.slice()
  for (let i = 0; i < 16; i += 4) {
    const dx = m[i] - x * m[i + 3], dy = m[i + 1] - y * m[i + 3]
    m[i] = c * dx + s * dy
    m[i + 1] = -s * dx + c * dy
  }
  input.renderData = { ...input.renderData, worldFromModel: m }
  input.grids = scene.grids.map(grid => ({ ...grid, axes: grid.axes.map(axis => {
    const points = axis.points.slice()
    for (let i = 0; i < points.length; i += 3) {
      const dx = points[i] - x, dy = points[i + 1] - y
      points[i] = c * dx + s * dy
      points[i + 1] = -s * dx + c * dy
    }
    return { ...axis, points }
  }) }))
  input.cropEngineeringXY = [-width / 2, -height / 2, width / 2, height / 2]
  const point = ([u, v]: PlanPoint): PlanPoint => [x + c * u - s * v, y + s * u + c * v]
  const segment = ([a, b]: PlanSegment): PlanSegment => [point(a), point(b)]
  const dx = (Math.abs(c) * width + Math.abs(s) * height) / 2
  const dy = (Math.abs(s) * width + Math.abs(c) * height) / 2
  const bounds: PlanBounds = [x - dx, y - dy, x + dx, y + dy]
  return (plan: PlanCutResult) => {
    plan.bounds = bounds
    for (const element of plan.elements) {
      element.segments = element.segments.map(segment)
      for (const polygon of element.polygons) {
        polygon.outer = polygon.outer.map(point)
        polygon.holes = polygon.holes.map(ring => ring.map(point))
      }
    }
    for (const grid of plan.grids) grid.segments = grid.segments.map(segment)
  }
}

export async function preparePlanExport(scene: PlanScene, source: PlanSource) {
  const { direction: trueNorth, resolved: trueNorthResolved } = await sourceNorth(source)
  const material = scene.renderData.materials
  const decoder = new TextDecoder()
  const input: PlanCutInput = { ...scene, trueNorth, renderData: { ...scene.renderData,
    materials: { ...material, name: i => i >= 0 && i < material.count
      ? decoder.decode(material.nameData.subarray(material.nameOffsets[i], material.nameOffsets[i + 1])) : undefined },
  } }
  const toEngineering = cropFrame(scene, input)
  let lastCut: string | undefined
  let plan: PlanCutResult
  return ({ cut, scale, dxf }: PlanOptions) => {
    if (!Number.isFinite(scale) || scale <= 0) throw new Error('Scale denominator must be finite and positive.')
    const key = JSON.stringify(cut)
    if (key !== lastCut) {
      plan = slicePlanCut({ ...input, ...cut })
      toEngineering?.(plan)
      for (const element of plan.elements) element.globalId = scene.globalIds.get(element.expressID) ?? ''
      lastCut = key
    }
    const sheet = { ...plan, scaleDenominator: scale }
    const contours = sheet.elements.reduce((sum, e) => sum + e.segments.length
      + e.polygons.reduce((rings, p) => rings + 1 + p.holes.length, 0), 0)
    return {
      svg: new Blob([emitPlanSvg(sheet)], { type: 'image/svg+xml' }),
      dxf: new Blob([emitPlanDxf(sheet, dxf)], { type: 'application/dxf' }),
      elements: sheet.elements.length, contours, trueNorth, trueNorthResolved, elevation: sheet.cutElevationMetres,
    }
  }
}
export type PlanOutput = ReturnType<Awaited<ReturnType<typeof preparePlanExport>>>
