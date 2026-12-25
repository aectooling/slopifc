import { INSTANCE_FLAG_HIDDEN } from '../abi/constants.js'
import { toSafeNumber } from '../core/values.js'
import type { IfcModel } from '../core/model.types.js'
import { ifcClassName } from '../snapshot/schema-presentation.js'
import type { IfcGridSnapshot, IfcLevelSnapshot } from '../snapshot/grid-axes.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import type { IfcMetadataTable } from '../tables/metadata-table.types.js'
import { chainSegments, clipLine, compareEdges, cropContours, mergeStitchedPolygons, ringEdges, ringOrder } from './plan-loops.js'
import type { PlanBounds, PlanContours, PlanPoint, PlanPolygon, PlanSegment, PlanSourcedPolygon } from './plan-loops.js'

export const pens = {
  'A-WALL-CUT': [0.35, '#444444', 7], 'A-COLS-CUT': [0.35, '#555555', 7],
  'A-FLOR-CUT': [0.25, '#dddddd', 8], 'A-DOOR-CUT': [0.18, 'none', 2],
  'A-GLAZ-CUT': [0.15, '#d4eef2', 4], 'A-OPEN-CUT': [0.13, 'none', 8],
  'A-FURN-CUT': [0.13, 'none', 8], 'A-GRID': [0.13, 'none', 1],
  'A-ANNO-SYMB': [0.18, 'none', 7], 'A-ANNO-TEXT': [0.18, 'none', 7],
} as const
export type PlanLayer = keyof typeof pens
const layerOrder = Object.keys(pens)
function layerFor(name: string): PlanLayer {
  if (/^Ifc(Wall|CurtainWall)/.test(name)) return 'A-WALL-CUT'
  if (/^Ifc(Column|Beam|Member|Footing)/.test(name)) return 'A-COLS-CUT'
  if (/^Ifc(Slab|Stair|Ramp|Roof)/.test(name)) return 'A-FLOR-CUT'
  if (name.startsWith('IfcDoor')) return 'A-DOOR-CUT'
  if (/^Ifc(Window|Plate)/.test(name)) return 'A-GLAZ-CUT'
  if (name.startsWith('IfcOpening')) return 'A-OPEN-CUT'
  return 'A-FURN-CUT'
}

/** Spread an owned snapshot prepared with coordinateToOrigin, levels, grids and GlobalId metadata. */
export interface PlanCutInput {
  renderData: IfcRenderData | undefined
  typeNames: ReadonlyMap<number, string>
  metadata?: IfcMetadataTable | undefined
  grids?: readonly IfcGridSnapshot[] | undefined
  levels?: readonly IfcLevelSnapshot[] | undefined
  storeyId?: number
  storey?: IfcLevelSnapshot
  absoluteElevationMetres?: number
  cutOffsetMetres?: number
  scaleDenominator?: number
  visibleExpressIDs?: ReadonlySet<number>
  cropEngineeringXY?: PlanBounds
  includeGrids?: boolean
  includeOpenings?: boolean
  /** Draw horizontal slab, stair and window surfaces between the storey and the cut as context lines. */
  includeBelowCut?: boolean
  /** Engineering XY direction ratios from the representation context's TrueNorth. */
  trueNorth?: PlanPoint
}
export interface PlanElement extends PlanContours {
  expressID: number
  globalId: string
  ifcClass: string
  layer: PlanLayer
}
export interface PlanGrid {
  axisExpressID: number
  gridExpressID: number
  tag: string
  segments: PlanSegment[]
}
export interface PlanCutResult {
  cutElevationMetres: number
  scaleDenominator: number
  bounds: PlanBounds
  trueNorth: PlanPoint
  elements: PlanElement[]
  grids: PlanGrid[]
}

/** Read TrueNorth before releasing the model, then pass the direction to slicePlanCut. */
export function readPlanTrueNorth(model: IfcModel): PlanPoint {
  for (const context of model.getEntities().byType('IFCGEOMETRICREPRESENTATIONCONTEXT')) {
    const ratios = context.getRef('TrueNorth')?.get('DirectionRatios')
    if (ratios?.kind !== 'list') continue
    const [x, y] = ratios.values.map(v => v.kind === 'real' || v.kind === 'integer' ? Number(v.value) : NaN)
    if (x === undefined || y === undefined) continue
    const length = Math.hypot(x, y)
    if (Number.isFinite(length) && length > 0) return [x / length, y / length]
  }
  return [0, 1]
}

type Vec3 = readonly [number, number, number]
type Row = readonly [number, number, number, number]
const dot = (r: Row, p: Vec3) => r[0] * p[0] + r[1] * p[1] + r[2] * p[2] + r[3]

// Pull back one affine engineering covector through the instance placement.
// For Z, subtract cutZ before composing: this is the transformed cutting plane.
function instanceRow(data: IfcRenderData, instance: number, axis: number, offset = 0): Row {
  const w = data.worldFromModel, m = data.instances.matrices, base = instance * 16
  const column = (c: number) => w[axis]! * m[base + c]! + w[axis + 4]! * m[base + c + 1]! + w[axis + 8]! * m[base + c + 2]!
  return [column(0), column(4), column(8), (w[axis + 12]! - offset) + column(12)]
}

function sliceInstance(data: IfcRenderData, instance: number, cut: number, below: number | undefined, edges: PlanSegment[], context: PlanSegment[]) {
  const geom = data.instances.geometryIndices[instance]!, table = data.geometries
  const plane = instanceRow(data, instance, 2, cut)
  const bounds = table.bounds
  const eps = 1e-9
  if (bounds) {
    let lo = plane[3], hi = lo
    for (let i = 0; i < 3; i++) {
      const a = plane[i]! * bounds[geom * 6 + i]!, b = plane[i]! * bounds[geom * 6 + i + 3]!
      lo += Math.min(a, b)
      hi += Math.max(a, b)
    }
    if (lo > eps || hi < Math.min(below ?? 0, 0) - eps) return
  }
  const x = instanceRow(data, instance, 0), y = instanceRow(data, instance, 1)
  const xy = (p: Vec3): PlanPoint => [dot(x, p), dot(y, p)]
  const vertices = data.vertexChunks[table.vertexChunkIndices[geom]!]!
  const indices = data.indexChunks[table.indexChunkIndices[geom]!]!
  const vertex = (j: number): Vec3 => {
    const k = indices[j]! * data.vertexStride
    return [vertices[k]!, vertices[k + 1]!, vertices[k + 2]!]
  }
  const start = table.indexOffsets[geom]!, end = start + table.indexCounts[geom]!
  const cutFaces: PlanSegment[] = []
  const belowFaces: { z: number; edges: PlanSegment[] }[] = []
  const faceTol = 1e-5
  for (let j = start; j < end; j += 3) {
    const tri = [vertex(j), vertex(j + 1), vertex(j + 2)]
    const d = tri.map(p => dot(plane, p)).map(v => Math.abs(v) <= eps ? 0 : v)
    const min = Math.min(...d), max = Math.max(...d)
    if (max - min <= eps && min === 0) {
      cutFaces.push(...ringEdges(tri.map(xy)))
      continue
    }
    if (below !== undefined && max - min <= faceTol && min >= below - faceTol && max < -eps) {
      belowFaces.push({ z: (min + max) * 0.5, edges: ringEdges(tri.map(xy)) })
      continue
    }
    if (min > 0 || max < 0) continue
    const hits: PlanPoint[] = []
    for (let k = 0; k < 3; k++) {
      const n = (k + 1) % 3, a = tri[k]!, b = tri[n]!, da = d[k]!, db = d[n]!
      if (da === 0) hits.push(xy(a))
      if (da * db < 0) {
        const t = da / (da - db)
        hits.push(xy([a[0] + t * (b[0] - a[0]), a[1] + t * (b[1] - a[1]), a[2] + t * (b[2] - a[2])]))
      }
    }
    if (hits.length === 2) edges.push([hits[0]!, hits[1]!])
  }
  const emitOutline = (triangles: PlanSegment[], target: PlanSegment[]) => {
    const outline = chainSegments(triangles, true)
    for (const p of outline.polygons) for (const r of [p.outer, ...p.holes]) for (const edge of ringEdges(r)) target.push(edge)
    for (const edge of outline.segments) target.push(edge)
  }
  if (cutFaces.length) emitOutline(cutFaces, edges)
  if (belowFaces.length) {
    belowFaces.sort((a, b) => a.z - b.z)
    let clusterZ = belowFaces[0]!.z
    let cluster: PlanSegment[] = [...belowFaces[0]!.edges]
    for (let i = 1; i < belowFaces.length; i++) {
      const f = belowFaces[i]!
      if (f.z - clusterZ <= faceTol) {
        cluster.push(...f.edges)
      } else {
        emitOutline(cluster, context)
        clusterZ = f.z
        cluster = [...f.edges]
      }
    }
    emitOutline(cluster, context)
  }
}

export function slicePlanCut(input: PlanCutInput): PlanCutResult {
  const data = input.renderData
  if (!data) throw new Error('Plan cuts require prepared render data')
  const storey = input.storey ?? input.levels?.find(level => level.expressID === input.storeyId)
  const cut = input.absoluteElevationMetres ?? ((storey?.elevation ?? NaN) + (input.cutOffsetMetres ?? 1.2))
  if (!Number.isFinite(cut)) throw new Error('A resolved storey elevation or absolute cut elevation is required')
  const scale = input.scaleDenominator ?? 100
  if (!Number.isFinite(scale) || scale <= 0) throw new Error('Scale denominator must be finite and positive')
  const north = input.trueNorth ?? [0, 1], length = Math.hypot(...north)
  if (!Number.isFinite(length) || length === 0) throw new Error('Invalid true north vector')
  const crop = input.cropEngineeringXY
  if (crop && (!crop.every(Number.isFinite) || crop[0] >= crop[2] || crop[1] >= crop[3])) throw new Error('Invalid crop bounds')
  const ids = new Map<number, string>()
  const metadata = input.metadata, col = metadata?.column('GlobalId')
  if (metadata && col?.kind === 'utf8') for (let i = 0; i < metadata.count; i++) {
    const value = col.get(i)
    if (value) ids.set(toSafeNumber(metadata.expressIDs[i]!, 'product ID'), value)
  }
  const groups = new Map<number, { ifcClass: string; layer: PlanLayer; polygons: PlanSourcedPolygon[]; looseEdges: PlanSegment[]; looseInstances: number; context: PlanSegment[] }>()
  for (let i = 0; i < data.instances.count; i++) {
    const e = data.instances.entityIndices[i]!, id = toSafeNumber(data.entities.expressIDs[e]!, 'product ID')
    if (input.visibleExpressIDs && !input.visibleExpressIDs.has(id)) continue
    const ifcClass = ifcClassName(input.typeNames.get(data.entities.typeIDs[e]!) ?? 'IfcProduct')
    const layer = layerFor(ifcClass)
    if (layer === 'A-OPEN-CUT' ? input.includeOpenings === false : data.instances.flags[i]! & INSTANCE_FLAG_HIDDEN) continue
    let group = groups.get(id)
    if (!group) {
      group = { ifcClass, layer, polygons: [], looseEdges: [], looseInstances: 0, context: [] }
      groups.set(id, group)
    }
    const below = input.includeBelowCut && storey?.elevation != null && storey.elevation < cut && /^(IfcSlab|IfcStair|IfcWindow)/.test(ifcClass)
      ? storey.elevation - cut : undefined
    const instanceEdges: PlanSegment[] = []
    sliceInstance(data, i, cut, below, instanceEdges, group.context)
    if (instanceEdges.length) {
      const part = chainSegments(instanceEdges)
      for (const polygon of part.polygons) group.polygons.push({ polygon, sourceId: i })
      if (part.segments.length) {
        group.looseInstances++
        for (const s of part.segments) group.looseEdges.push(s)
      }
    }
  }
  const elements: PlanElement[] = []
  const extents: [number, number, number, number] = [Infinity, Infinity, -Infinity, -Infinity]
  const extend = ([x, y]: PlanPoint) => {
    extents[0] = Math.min(extents[0], x)
    extents[1] = Math.min(extents[1], y)
    extents[2] = Math.max(extents[2], x)
    extents[3] = Math.max(extents[3], y)
  }
  for (const [expressID, { ifcClass, layer, polygons, looseEdges, looseInstances, context }] of groups) {
    let shape: PlanContours = { polygons: [], segments: [] }
    if (looseInstances > 1) {
      const combined = chainSegments(looseEdges)
      shape.polygons = mergeStitchedPolygons(polygons, combined.polygons)
      for (const s of combined.segments) shape.segments.push(s)
    } else {
      const plain: PlanPolygon[] = []
      for (const entry of polygons) plain.push(entry.polygon)
      plain.sort((a, b) => ringOrder(a.outer, b.outer))
      shape.polygons = plain
      for (const s of looseEdges) shape.segments.push(s)
    }
    shape.segments.sort(compareEdges)
    if (context.length) {
      const lines = chainSegments(context)
      for (const p of lines.polygons) for (const ring of [p.outer, ...p.holes]) for (const edge of ringEdges(ring)) shape.segments.push(edge)
      for (const line of lines.segments) shape.segments.push(line)
    }
    if (crop) shape = cropContours(shape, crop)
    if (!shape.polygons.length && !shape.segments.length) continue
    for (const p of shape.polygons) p.outer.forEach(extend)
    for (const edge of shape.segments) edge.forEach(extend)
    elements.push({ expressID, globalId: ids.get(expressID) ?? '', ifcClass, layer, ...shape })
  }
  elements.sort((a, b) => layerOrder.indexOf(a.layer) - layerOrder.indexOf(b.layer) || a.expressID - b.expressID)
  const axes = input.includeGrids === false ? [] : (input.grids ?? [])
    .filter(g => !input.visibleExpressIDs || input.visibleExpressIDs.has(g.expressID)).flatMap(g => g.axes)
  if (!elements.length) for (const axis of axes) for (let j = 0; j < axis.points.length; j += 3) extend([axis.points[j]!, axis.points[j + 1]!])
  const bounds = crop ?? (Number.isFinite(extents[0]) ? extents : [0, 0, 1, 1] as const)
  const grids: PlanGrid[] = []
  for (const { points, axisExpressID, gridExpressID, tag } of axes) {
    const segments: PlanSegment[] = []
    for (let j = 3; j < points.length; j += 3) {
      const line = clipLine([[points[j - 3]!, points[j - 2]!], [points[j]!, points[j + 1]!]], bounds,
        j === 3 ? -Infinity : 0, j + 3 === points.length ? Infinity : 1)
      if (line) segments.push(line)
    }
    if (segments.length) grids.push({ segments, axisExpressID, gridExpressID, tag })
  }
  grids.sort((a, b) => a.gridExpressID - b.gridExpressID || a.axisExpressID - b.axisExpressID)
  return { cutElevationMetres: cut, scaleDenominator: scale, bounds, trueNorth: [north[0] / length, north[1] / length], elements, grids }
}
