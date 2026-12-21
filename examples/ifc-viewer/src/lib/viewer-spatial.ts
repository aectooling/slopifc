import { Box3, Plane, Quaternion, Vector3 } from 'three'
import { hasRenderedInstance, instancesForExpressID } from './model-lookup'
import type {
  CropBounds,
  IfcGridAxis,
  IfcLevel,
  LoadedIfc,
  ModelBounds,
  ViewerInstance,
} from '../types'

export type CropFace = 'minX' | 'maxX' | 'minY' | 'maxY' | 'minZ' | 'maxZ'

export const MIN_CROP_SIZE = 0.02
export const DATUM_PADDING = 1

const LEVEL_ELEVATION_TOLERANCE = 0.05
type LevelDatum = { expressID: number; elevation: number }

function orderedLevelDatums(levels: readonly IfcLevel[]): LevelDatum[] {
  return levels
    .flatMap((level) => level.elevation == null || !Number.isFinite(level.elevation)
      ? []
      : [{ expressID: level.expressID, elevation: level.elevation }])
    .sort((left, right) => left.elevation - right.elevation || left.expressID - right.expressID)
}

function inferInstanceLevelFromDatums(
  instance: Pick<ViewerInstance, 'minElevation' | 'maxElevation'>,
  ordered: readonly LevelDatum[],
  tolerance: number,
): number | null {
  if (!Number.isFinite(instance.minElevation) || !Number.isFinite(instance.maxElevation) || ordered.length === 0) {
    return null
  }

  const minElevation = Math.min(instance.minElevation, instance.maxElevation)
  const maxElevation = Math.max(instance.minElevation, instance.maxElevation)
  const safeTolerance = Number.isFinite(tolerance) ? Math.max(0, tolerance) : 0
  const lowBound = minElevation - safeTolerance
  const highBound = maxElevation + safeTolerance

  // Binary search first datum with elevation >= lowBound.
  let lo = 0
  let hi = ordered.length
  while (lo < hi) {
    const mid = (lo + hi) >>> 1
    if (ordered[mid]!.elevation < lowBound) lo = mid + 1
    else hi = mid
  }

  let crossing: LevelDatum | undefined
  for (let i = lo; i < ordered.length; i++) {
    const level = ordered[i]!
    if (level.elevation > highBound) break
    if (
      crossing === undefined
      || Math.abs(level.elevation - minElevation) < Math.abs(crossing.elevation - minElevation)
    ) crossing = level
  }
  if (crossing !== undefined) return crossing.expressID

  // Highest datum with elevation <= minElevation + safeTolerance.
  const belowBound = minElevation + safeTolerance
  lo = 0
  hi = ordered.length
  while (lo < hi) {
    const mid = (lo + hi) >>> 1
    if (ordered[mid]!.elevation <= belowBound) lo = mid + 1
    else hi = mid
  }
  return lo > 0 ? ordered[lo - 1]!.expressID : null
}

/**
 * Infer a product's storey from its world-space vertical bounds.
 *
 * Datums crossing the product take precedence over a lower datum. This keeps
 * floor and slab geometry with a base just below its storey on that storey.
 * When several datums cross tall geometry, the datum nearest the product base
 * wins. If none cross, the highest datum below the product is used.
 */
export function inferInstanceLevel(
  instance: Pick<ViewerInstance, 'minElevation' | 'maxElevation'>,
  levels: readonly IfcLevel[],
  tolerance = LEVEL_ELEVATION_TOLERANCE,
): number | null {
  return inferInstanceLevelFromDatums(instance, orderedLevelDatums(levels), tolerance)
}

/** Keep usable IFC containment and fill missing or dangling assignments from geometry. */
export function resolveInstanceLevels(
  instances: readonly ViewerInstance[],
  levels: readonly IfcLevel[],
): ViewerInstance[] {
  const knownLevels = new Set(levels.map((level) => level.expressID))
  const ordered = orderedLevelDatums(levels)
  return instances.map((instance) => {
    if (instance.levelExpressID != null && knownLevels.has(instance.levelExpressID)) return instance
    const levelExpressID = inferInstanceLevelFromDatums(
      instance,
      ordered,
      LEVEL_ELEVATION_TOLERANCE,
    )
    return levelExpressID === instance.levelExpressID ? instance : { ...instance, levelExpressID }
  })
}

export function levelVerticalOffsets(
  levels: readonly IfcLevel[],
  gap: number,
): Map<number, number> {
  const offsets = new Map<number, number>()
  let floorIndex = 0
  for (const level of levels) {
    if (level.elevation == null) continue
    offsets.set(level.expressID, floorIndex * Math.max(0, gap))
    floorIndex++
  }
  return offsets
}

export function selectionBox(
  model: LoadedIfc,
  selected: ReadonlySet<number>,
  verticalOffsets: ReadonlyMap<number, number> = new Map(),
): Box3 {
  const box = new Box3()
  if (selected.size === 0) return box
  const min = new Vector3()
  const max = new Vector3()
  const itemBox = new Box3()
  const markerSize = new Vector3(2, 2, 2)
  for (const id of selected) {
    const items = instancesForExpressID(model, id)
    if (items.length > 0) {
      const offset = verticalOffsets.get(id) ?? 0
      for (let i = 0; i < items.length; i++) {
        const item = items[i]!
        itemBox.set(
          min.set(item.minX, item.minElevation + offset, item.minZ),
          max.set(item.maxX, item.maxElevation + offset, item.maxZ),
        )
        box.union(itemBox)
      }
      continue
    }
    const anchor = model.issueAnchors?.get(id)
    if (anchor && !hasRenderedInstance(model, id)) {
      min.set(anchor[0], anchor[1] + (verticalOffsets.get(id) ?? 0), anchor[2])
      box.union(itemBox.setFromCenterAndSize(min, markerSize))
    }
  }
  return box
}

/** Include meshless products so marker rendering and framing share offsets. */
type StoreyModel = Pick<LoadedIfc, 'instances' | 'snapshot' | 'levels'>
const storeyCache = new WeakMap<readonly ViewerInstance[], { rows: unknown; levels: readonly IfcLevel[]; storeys: Map<number, number> }>()

/**
 * The storey each product explodes with, for its meshes and its outlines
 * alike: the storey of its last instance on a storey with an elevation, else
 * its own in the product structure. A product moves as one, though its
 * instances may sit on different storeys.
 */
export function productStoreys(model: StoreyModel): ReadonlyMap<number, number> {
  const rows = model.snapshot.productStructure
  const cached = storeyCache.get(model.instances)
  if (cached && cached.rows === rows && cached.levels === model.levels) return cached.storeys
  const elevated = new Set(model.levels.flatMap(level => level.elevation == null ? [] : [level.expressID]))
  const storeys = new Map<number, number>()
  for (const instance of model.instances) {
    if (instance.levelExpressID != null && elevated.has(instance.levelExpressID)) storeys.set(instance.expressID, instance.levelExpressID)
  }
  for (const row of rows ?? []) {
    if (!storeys.has(row.expressID) && row.levelExpressID != null && elevated.has(row.levelExpressID)) storeys.set(row.expressID, row.levelExpressID)
  }
  storeyCache.set(model.instances, { rows, levels: model.levels, storeys })
  return storeys
}

/** Each product's exploded offset: its storey's (`productStoreys`). */
export function productVerticalOffsets(model: StoreyModel, levelOffsets: ReadonlyMap<number, number>): Map<number, number> {
  const offsets = new Map<number, number>()
  if (!levelOffsets.size) return offsets
  for (const [product, storey] of productStoreys(model)) {
    const offset = levelOffsets.get(storey)
    if (offset !== undefined) offsets.set(product, offset)
  }
  return offsets
}

export function modelBoundsBox(bounds: ModelBounds): Box3 {
  return new Box3(
    new Vector3(bounds.minX, bounds.minElevation, bounds.minZ),
    new Vector3(bounds.maxX, bounds.maxElevation, bounds.maxZ),
  )
}

export function modelBoundsBoxWithOffsets(
  model: LoadedIfc,
  verticalOffsets: ReadonlyMap<number, number>,
): Box3 {
  if (!model.instances.length && !model.streaming) {
    const { centerX, centerZ, sizeX, sizeZ } = datumFootprint(model, null)
    const { bottom, top } = gridDatumRange(model.bounds, 0, model.levels, false)
    return new Box3(new Vector3(centerX-sizeX/2, bottom, centerZ-sizeZ/2),
      new Vector3(centerX+sizeX/2, top, centerZ+sizeZ/2))
  }
  if (verticalOffsets.size === 0) return modelBoundsBox(model.bounds)
  const box = new Box3()
  const point = new Vector3()
  for (const item of model.instances) {
    const offset = verticalOffsets.get(item.expressID) ?? 0
    box.expandByPoint(point.set(item.minX, item.minElevation + offset, item.minZ))
    box.expandByPoint(point.set(item.maxX, item.maxElevation + offset, item.maxZ))
  }
  return box
}

export function cropBoundsFromBox(box: Box3, paddingRatio = 0.02): CropBounds {
  const size = box.getSize(new Vector3())
  const padding = new Vector3(
    Math.max(MIN_CROP_SIZE, size.x * paddingRatio),
    Math.max(MIN_CROP_SIZE, size.y * paddingRatio),
    Math.max(MIN_CROP_SIZE, size.z * paddingRatio),
  )
  const padded = box.clone().expandByVector(padding)
  const center = padded.getCenter(new Vector3())
  const paddedSize = padded.getSize(new Vector3())
  return {
    centerX: center.x,
    centerY: center.y,
    centerZ: center.z,
    sizeX: Math.max(MIN_CROP_SIZE, paddedSize.x),
    sizeY: Math.max(MIN_CROP_SIZE, paddedSize.y),
    sizeZ: Math.max(MIN_CROP_SIZE, paddedSize.z),
    rotationY: 0,
  }
}

export function cropBoundsToBox(bounds: CropBounds): Box3 {
  return new Box3().setFromPoints(cropCorners(bounds))
}

function cropQuaternion(bounds: Pick<CropBounds, 'rotationY'>): Quaternion {
  return new Quaternion().setFromAxisAngle(new Vector3(0, 1, 0), bounds.rotationY)
}

function cropCenter(bounds: CropBounds): Vector3 {
  return new Vector3(bounds.centerX, bounds.centerY, bounds.centerZ)
}

function cropHalfSize(bounds: CropBounds): Vector3 {
  return new Vector3(bounds.sizeX, bounds.sizeY, bounds.sizeZ).multiplyScalar(0.5)
}

export function cropLocalToWorld(bounds: CropBounds, point: Vector3): Vector3 {
  return point.clone().applyQuaternion(cropQuaternion(bounds)).add(cropCenter(bounds))
}

export function cropWorldToLocal(bounds: CropBounds, point: Vector3): Vector3 {
  return point.clone()
    .sub(cropCenter(bounds))
    .applyQuaternion(cropQuaternion(bounds).invert())
}

export function cropCorners(bounds: CropBounds): Vector3[] {
  const half = cropHalfSize(bounds)
  const corners: Vector3[] = []
  for (const x of [-half.x, half.x]) {
    for (const y of [-half.y, half.y]) {
      for (const z of [-half.z, half.z]) {
        corners.push(cropLocalToWorld(bounds, new Vector3(x, y, z)))
      }
    }
  }
  return corners
}

export function cropFacePose(bounds: CropBounds, face: CropFace): {
  position: Vector3
  normal: Vector3
  quaternion: Quaternion
} {
  const half = cropHalfSize(bounds)
  const definition = {
    minX: { normal: new Vector3(-1, 0, 0), position: new Vector3(-half.x, 0, 0) },
    maxX: { normal: new Vector3(1, 0, 0), position: new Vector3(half.x, 0, 0) },
    minY: { normal: new Vector3(0, -1, 0), position: new Vector3(0, -half.y, 0) },
    maxY: { normal: new Vector3(0, 1, 0), position: new Vector3(0, half.y, 0) },
    minZ: { normal: new Vector3(0, 0, -1), position: new Vector3(0, 0, -half.z) },
    maxZ: { normal: new Vector3(0, 0, 1), position: new Vector3(0, 0, half.z) },
  }[face]
  const rotation = cropQuaternion(bounds)
  return {
    position: definition.position.applyQuaternion(rotation).add(cropCenter(bounds)),
    normal: definition.normal.clone().applyQuaternion(rotation),
    quaternion: rotation.multiply(
      new Quaternion().setFromUnitVectors(new Vector3(0, 0, 1), definition.normal),
    ),
  }
}

export type DatumFootprint = {
  centerX: number
  centerZ: number
  sizeX: number
  sizeZ: number
  rotationY: number
}

export function cropFootprint(bounds: CropBounds): DatumFootprint {
  return {
    centerX: bounds.centerX,
    centerZ: bounds.centerZ,
    sizeX: bounds.sizeX,
    sizeZ: bounds.sizeZ,
    rotationY: bounds.rotationY,
  }
}

export function datumFootprint(model: LoadedIfc, crop: CropBounds | null): DatumFootprint {
  if (crop) return cropFootprint(crop)
  const empty = !model.instances.length && !model.streaming
  let minX = empty ? Infinity : model.bounds.minX
  let maxX = empty ? -Infinity : model.bounds.maxX
  let minZ = empty ? Infinity : model.bounds.minZ
  let maxZ = empty ? -Infinity : model.bounds.maxZ
  for (const grid of model.grids) {
    for (const axis of grid.axes) {
      const points: [number, number, number][] = []
      for (let offset = 0; offset < axis.points.length; offset += 3) {
        points.push([
          axis.points[offset] ?? 0,
          axis.points[offset + 1] ?? 0,
          axis.points[offset + 2] ?? 0,
        ])
      }
      for (const point of empty ? points : extendGridPoints(points, model.bounds)) {
        minX = Math.min(minX, point[0])
        maxX = Math.max(maxX, point[0])
        minZ = Math.min(minZ, point[2])
        maxZ = Math.max(maxZ, point[2])
      }
    }
  }
  if (!Number.isFinite(minX)) return { centerX: model.workspaceOffset?.[0] ?? 0, centerZ: model.workspaceOffset?.[2] ?? 0, sizeX: 12, sizeZ: 12, rotationY: 0 }
  return {
    centerX: (minX + maxX) / 2,
    centerZ: (minZ + maxZ) / 2,
    sizeX: Math.max(MIN_CROP_SIZE, maxX - minX),
    sizeZ: Math.max(MIN_CROP_SIZE, maxZ - minZ),
    rotationY: 0,
  }
}

export function datumFootprintPoints(
  footprint: DatumFootprint,
  elevation: number,
): [number, number, number][] {
  const halfX = footprint.sizeX / 2
  const halfZ = footprint.sizeZ / 2
  const quaternion = new Quaternion().setFromAxisAngle(new Vector3(0, 1, 0), footprint.rotationY)
  return [
    new Vector3(-halfX, 0, halfZ),
    new Vector3(-halfX, 0, -halfZ),
    new Vector3(halfX, 0, -halfZ),
    new Vector3(halfX, 0, halfZ),
  ].map((point) => {
    point.applyQuaternion(quaternion)
    return [point.x + footprint.centerX, elevation, point.z + footprint.centerZ]
  })
}

export function setCropFace(bounds: CropBounds, face: CropFace, worldPoint: Vector3): CropBounds {
  if (![worldPoint.x, worldPoint.y, worldPoint.z].every(Number.isFinite)) return bounds
  const local = cropWorldToLocal(bounds, worldPoint)
  const half = cropHalfSize(bounds)
  const localCenterOffset = new Vector3()
  const next = { ...bounds }

  const resize = (axis: 'x' | 'y' | 'z', positive: boolean) => {
    const currentHalf = half[axis]
    const fixed = positive ? -currentHalf : currentHalf
    const moving = positive
      ? Math.max(local[axis], fixed + MIN_CROP_SIZE)
      : Math.min(local[axis], fixed - MIN_CROP_SIZE)
    const center = (fixed + moving) / 2
    const size = Math.max(MIN_CROP_SIZE, Math.abs(moving - fixed))
    localCenterOffset[axis] = center
    if (axis === 'x') next.sizeX = size
    else if (axis === 'y') next.sizeY = size
    else next.sizeZ = size
  }

  switch (face) {
    case 'minX': resize('x', false); break
    case 'maxX': resize('x', true); break
    case 'minY': resize('y', false); break
    case 'maxY': resize('y', true); break
    case 'minZ': resize('z', false); break
    case 'maxZ': resize('z', true); break
  }
  const nextCenter = cropLocalToWorld(bounds, localCenterOffset)
  next.centerX = nextCenter.x
  next.centerY = nextCenter.y
  next.centerZ = nextCenter.z
  return next
}

export function translateCropBounds(
  bounds: CropBounds,
  offset: Pick<Vector3, 'x' | 'y' | 'z'>,
): CropBounds {
  if (![offset.x, offset.y, offset.z].every(Number.isFinite)) return bounds
  return {
    ...bounds,
    centerX: bounds.centerX + offset.x,
    centerY: bounds.centerY + offset.y,
    centerZ: bounds.centerZ + offset.z,
  }
}

export function cropContainsElevation(bounds: CropBounds, elevation: number): boolean {
  return elevation >= bounds.centerY - bounds.sizeY / 2
    && elevation <= bounds.centerY + bounds.sizeY / 2
}

export function cropContainsPoint(bounds: CropBounds, point: Vector3): boolean {
  const local = cropWorldToLocal(bounds, point)
  const half = cropHalfSize(bounds)
  return Math.abs(local.x) <= half.x
    && Math.abs(local.y) <= half.y
    && Math.abs(local.z) <= half.z
}

export function cropClippingPlanes(bounds: CropBounds): Plane[] {
  const center = cropCenter(bounds)
  const half = cropHalfSize(bounds)
  const quaternion = cropQuaternion(bounds)
  const xAxis = new Vector3(1, 0, 0).applyQuaternion(quaternion)
  const yAxis = new Vector3(0, 1, 0)
  const zAxis = new Vector3(0, 0, 1).applyQuaternion(quaternion)
  const at = (axis: Vector3, distance: number) => center.clone().addScaledVector(axis, distance)
  return [
    new Plane().setFromNormalAndCoplanarPoint(xAxis, at(xAxis, -half.x)),
    new Plane().setFromNormalAndCoplanarPoint(xAxis.clone().negate(), at(xAxis, half.x)),
    new Plane().setFromNormalAndCoplanarPoint(yAxis, at(yAxis, -half.y)),
    new Plane().setFromNormalAndCoplanarPoint(yAxis.clone().negate(), at(yAxis, half.y)),
    new Plane().setFromNormalAndCoplanarPoint(zAxis, at(zAxis, -half.z)),
    new Plane().setFromNormalAndCoplanarPoint(zAxis.clone().negate(), at(zAxis, half.z)),
  ]
}

export function extendGridPoints(
  source: readonly [number, number, number][],
  bounds: ModelBounds,
): [number, number, number][] {
  if (source.length < 2) return [...source]
  const points = source.map((point) => [...point] as [number, number, number])
  const modelDiagonal = Math.hypot(
    bounds.maxX - bounds.minX,
    bounds.maxZ - bounds.minZ,
  )
  const extension = Math.max(1, modelDiagonal * 0.15)

  const extendEnd = (index: number, neighborIndex: number) => {
    const point = points[index]!
    const neighbor = points[neighborIndex]!
    const dx = point[0] - neighbor[0]
    const dz = point[2] - neighbor[2]
    const length = Math.hypot(dx, dz)
    if (length <= 1e-10) return
    point[0] += dx / length * extension
    point[2] += dz / length * extension
  }
  extendEnd(0, 1)
  extendEnd(points.length - 1, points.length - 2)
  return points
}

function clipLineSegmentToCrop(
  start: readonly [number, number, number],
  end: readonly [number, number, number],
  bounds: CropBounds,
): [[number, number, number], [number, number, number]] | null {
  const localStart = cropWorldToLocal(bounds, new Vector3(...start))
  const localEnd = cropWorldToLocal(bounds, new Vector3(...end))
  const dx = localEnd.x - localStart.x
  const dy = localEnd.y - localStart.y
  const dz = localEnd.z - localStart.z
  const half = cropHalfSize(bounds)
  const edges = [
    [-dx, localStart.x + half.x],
    [dx, half.x - localStart.x],
    [-dz, localStart.z + half.z],
    [dz, half.z - localStart.z],
  ] as const
  let entry = 0
  let exit = 1

  for (const [direction, distance] of edges) {
    if (Math.abs(direction) <= 1e-10) {
      if (distance < 0) return null
      continue
    }
    const ratio = distance / direction
    if (direction < 0) entry = Math.max(entry, ratio)
    else exit = Math.min(exit, ratio)
    if (entry > exit) return null
  }

  const pointAt = (ratio: number): [number, number, number] => {
    const world = cropLocalToWorld(bounds, new Vector3(
      localStart.x + dx * ratio,
      localStart.y + dy * ratio,
      localStart.z + dz * ratio,
    ))
    return [world.x, world.y, world.z]
  }
  return [pointAt(entry), pointAt(exit)]
}

/** Clips an XZ polyline to the crop footprint, preserving disconnected runs. */
export function clipGridPointsToCrop(
  source: readonly [number, number, number][],
  bounds: CropBounds,
): [number, number, number][][] {
  const runs: [number, number, number][][] = []
  const samePoint = (
    left: readonly [number, number, number],
    right: readonly [number, number, number],
  ) => Math.abs(left[0] - right[0]) <= 1e-8
    && Math.abs(left[1] - right[1]) <= 1e-8
    && Math.abs(left[2] - right[2]) <= 1e-8

  for (let index = 0; index < source.length - 1; index++) {
    const start = source[index]
    const end = source[index + 1]
    if (!start || !end) continue
    const clipped = clipLineSegmentToCrop(start, end, bounds)
    if (!clipped || samePoint(clipped[0], clipped[1])) continue
    const current = runs[runs.length - 1]
    if (current && current.length > 0 && samePoint(current[current.length - 1]!, clipped[0])) {
      current.push(clipped[1])
    } else {
      runs.push(clipped)
    }
  }
  return runs
}

export function gridAxisKey(gridExpressID: number, axisExpressID: number): string {
  return `${gridExpressID}-${axisExpressID}`
}

function gridAxisPoints(axis: IfcGridAxis): Vector3[] {
  const points: Vector3[] = []
  for (let offset = 0; offset < axis.points.length; offset += 3) {
    points.push(new Vector3(
      axis.points[offset] ?? 0,
      axis.points[offset + 1] ?? 0,
      axis.points[offset + 2] ?? 0,
    ))
  }
  return points
}

function longestGridDirection(axis: IfcGridAxis): Vector3 | null {
  const points = gridAxisPoints(axis)
  let direction: Vector3 | null = null
  let longest = 0
  for (let index = 0; index < points.length - 1; index++) {
    const start = points[index]
    const end = points[index + 1]
    if (!start || !end) continue
    const candidate = end.clone().sub(start)
    candidate.y = 0
    const length = candidate.length()
    if (length <= longest) continue
    longest = length
    direction = candidate.divideScalar(length)
  }
  return direction
}

function selectedGridAxes(
  model: LoadedIfc,
  selected: ReadonlySet<string>,
): IfcGridAxis[] {
  return model.grids.flatMap((grid) => grid.axes.filter((axis) => (
    selected.has(gridAxisKey(grid.expressID, axis.expressID))
  )))
}

function singleLevelCropRange(
  model: LoadedIfc,
  selectedLevel: LevelDatum,
): { minY: number; maxY: number } {
  const levels = orderedLevelDatums(model.levels)
  let below: LevelDatum | undefined
  for (const level of levels) {
    if (level.elevation >= selectedLevel.elevation) break
    below = level
  }
  const above = levels.find((level) => level.elevation > selectedLevel.elevation)
  return {
    minY: below == null
      ? model.bounds.minElevation - DATUM_PADDING
      : selectedLevel.elevation - (selectedLevel.elevation - below.elevation) / 3,
    maxY: above == null
      ? model.bounds.maxElevation + DATUM_PADDING
      : selectedLevel.elevation + (above.elevation - selectedLevel.elevation) * 2 / 3,
  }
}

function projectedModelRange(
  model: LoadedIfc,
  inverseRotation: Quaternion,
): { minX: number; maxX: number; minZ: number; maxZ: number } {
  let minX = Number.POSITIVE_INFINITY
  let maxX = Number.NEGATIVE_INFINITY
  let minZ = Number.POSITIVE_INFINITY
  let maxZ = Number.NEGATIVE_INFINITY
  for (const x of [model.bounds.minX, model.bounds.maxX]) {
    for (const z of [model.bounds.minZ, model.bounds.maxZ]) {
      const point = new Vector3(x, 0, z).applyQuaternion(inverseRotation)
      minX = Math.min(minX, point.x)
      maxX = Math.max(maxX, point.x)
      minZ = Math.min(minZ, point.z)
      maxZ = Math.max(maxZ, point.z)
    }
  }
  return { minX, maxX, minZ, maxZ }
}

/** Build a crop box from selected grids and levels using metre-based datum padding. */
export function cropBoundsFromDatums(
  model: LoadedIfc,
  selectedGrids: ReadonlySet<string>,
  selectedLevels: ReadonlySet<number>,
): CropBounds | null {
  if (selectedGrids.size === 0 && selectedLevels.size === 0) return null

  const axes = selectedGridAxes(model, selectedGrids)
  const firstDirection = axes.map(longestGridDirection).find((direction) => direction != null)
  const rotationY = firstDirection == null ? 0 : Math.atan2(-firstDirection.z, firstDirection.x)
  const rotation = new Quaternion().setFromAxisAngle(new Vector3(0, 1, 0), rotationY)
  const inverseRotation = rotation.clone().invert()
  const modelRange = projectedModelRange(model, inverseRotation)
  const constrainedX: number[] = []
  const constrainedZ: number[] = []

  for (const axis of axes) {
    const direction = longestGridDirection(axis)
    if (direction == null) continue
    const localDirection = direction.clone().applyQuaternion(inverseRotation)
    const points = gridAxisPoints(axis).map((point) => point.applyQuaternion(inverseRotation))
    if (Math.abs(localDirection.x) >= Math.abs(localDirection.z)) {
      for (const point of points) constrainedZ.push(point.z)
    } else {
      for (const point of points) constrainedX.push(point.x)
    }
  }

  const range = (values: readonly number[], fallbackMin: number, fallbackMax: number) => {
    if (values.length === 0) return [fallbackMin - DATUM_PADDING, fallbackMax + DATUM_PADDING] as const
    return [Math.min(...values) - DATUM_PADDING, Math.max(...values) + DATUM_PADDING] as const
  }
  const [minX, maxX] = range(constrainedX, modelRange.minX, modelRange.maxX)
  const [minZ, maxZ] = range(constrainedZ, modelRange.minZ, modelRange.maxZ)

  const selectedLevelDatums = model.levels.flatMap((level) => (
    selectedLevels.has(level.expressID) && level.elevation != null && Number.isFinite(level.elevation)
      ? [{ expressID: level.expressID, elevation: level.elevation }]
      : []
  ))
  const singleLevelRange = selectedLevelDatums.length === 1
    ? singleLevelCropRange(model, selectedLevelDatums[0]!)
    : null
  const elevations = selectedLevelDatums.map((level) => level.elevation)
  const minY = singleLevelRange?.minY ?? (elevations.length > 1
    ? Math.min(...elevations) - DATUM_PADDING
    : model.bounds.minElevation - DATUM_PADDING)
  const maxY = singleLevelRange?.maxY ?? (elevations.length > 1
    ? Math.max(...elevations) + DATUM_PADDING
    : model.bounds.maxElevation + DATUM_PADDING)

  const localCenter = new Vector3((minX + maxX) / 2, 0, (minZ + maxZ) / 2)
  const worldCenter = localCenter.applyQuaternion(rotation)
  return {
    centerX: worldCenter.x,
    centerY: (minY + maxY) / 2,
    centerZ: worldCenter.z,
    sizeX: Math.max(MIN_CROP_SIZE, maxX - minX),
    sizeY: Math.max(MIN_CROP_SIZE, maxY - minY),
    sizeZ: Math.max(MIN_CROP_SIZE, maxZ - minZ),
    rotationY,
  }
}

/** A plan cut sits this far above its storey's level (spec 3.4). */
export const PLAN_CUT_HEIGHT = 1.1

/** Cut plan: the storey's datum crop, topped 1.1 m above its level. */
export function storeyCutBounds(model: LoadedIfc, levelID: number): CropBounds | null {
  const level = model.levels.find(item => item.expressID === levelID)
  const bounds = level?.elevation == null || !Number.isFinite(level.elevation) ? null : cropBoundsFromDatums(model, new Set(), new Set([levelID]))
  if (!bounds || level?.elevation == null) return null
  const minY = bounds.centerY - bounds.sizeY / 2
  const maxY = Math.max(minY + MIN_CROP_SIZE, level.elevation + PLAN_CUT_HEIGHT)
  return { ...bounds, centerY: (minY + maxY) / 2, sizeY: maxY - minY }
}

export function gridDatumRange(
  bounds: ModelBounds,
  explodedTopOffset = 0,
  levels: readonly IfcLevel[] = [],
  hasInstances = true,
): { bottom: number; top: number } {
  let min = hasInstances ? bounds.minElevation : Infinity
  let max = hasInstances ? bounds.maxElevation : -Infinity
  for (const { elevation } of levels) {
    if (elevation === null || !Number.isFinite(elevation)) continue
    min = Math.min(min, elevation)
    max = Math.max(max, elevation)
  }
  if (!hasInstances) return { bottom: (Number.isFinite(min) ? min : bounds.minElevation) - .5,
    top: (Number.isFinite(max) ? max : bounds.maxElevation) + Math.max(0, explodedTopOffset) + 3.5 }
  const modelHeight = Math.max(0.1, max - min)
  const margin = Math.max(0.02, modelHeight * 0.004)
  return {
    bottom: min - margin,
    top: max + Math.max(0, explodedTopOffset) + margin,
  }
}
