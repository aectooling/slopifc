import type { CropBounds, IfcLevel, ViewerInstance, ViewerModel } from '../types'
import { passesInstanceVisibilityFilters } from './instance-visibility'
import { levelVerticalOffsets } from './viewer-spatial'

export const MINIMAP_PIXELS = 256
export const MINIMAP_PADDING = 14
export const MINIMAP_LEVEL_MARKER_TOLERANCE = 1
export const MINIMAP_LOCAL_SIZE = 60
export const MINIMAP_RECENTER_DISTANCE = 15
export const MINIMAP_FLOOR_SURFACE_TOLERANCE = 0.25

export type MiniMapCameraPose = {
  x: number
  z: number
  directionX: number
  directionZ: number
  floorElevation: number
}

export type MiniMapJumpRequest = {
  x: number
  z: number
  floorElevation: number
}

type MiniMapPoseListener = (pose: MiniMapCameraPose) => void
let latestMiniMapPose: MiniMapCameraPose | null = null
const miniMapPoseListeners = new Set<MiniMapPoseListener>()
type MiniMapJumpListener = (request: MiniMapJumpRequest) => void
const miniMapJumpListeners = new Set<MiniMapJumpListener>()

export function publishMiniMapCameraPose(pose: MiniMapCameraPose): void {
  if (
    latestMiniMapPose != null
    && Math.abs(latestMiniMapPose.x - pose.x) < 1e-4
    && Math.abs(latestMiniMapPose.z - pose.z) < 1e-4
    && Math.abs(latestMiniMapPose.directionX - pose.directionX) < 1e-4
    && Math.abs(latestMiniMapPose.directionZ - pose.directionZ) < 1e-4
    && Math.abs(latestMiniMapPose.floorElevation - pose.floorElevation) < 1e-4
  ) return
  latestMiniMapPose = pose
  for (const listener of miniMapPoseListeners) listener(pose)
}

export function subscribeMiniMapCameraPose(listener: MiniMapPoseListener): () => void {
  miniMapPoseListeners.add(listener)
  if (latestMiniMapPose != null) listener(latestMiniMapPose)
  return () => miniMapPoseListeners.delete(listener)
}

/** The last published pose: where the camera is now. */
export const latestMiniMapCameraPose = () => latestMiniMapPose

export function requestMiniMapJump(request: MiniMapJumpRequest): void {
  for (const listener of miniMapJumpListeners) listener(request)
}

export function subscribeMiniMapJump(listener: MiniMapJumpListener): () => void {
  miniMapJumpListeners.add(listener)
  return () => miniMapJumpListeners.delete(listener)
}

export function miniMapMarkerIsOnFloor(
  poseFloorElevation: number,
  selectedFloorElevation: number | null,
): boolean {
  return selectedFloorElevation == null
    || Math.abs(poseFloorElevation - selectedFloorElevation) <= MINIMAP_LEVEL_MARKER_TOLERANCE
}

export type MiniMapItem = Pick<
  ViewerInstance,
  'minX' | 'maxX' | 'minZ' | 'maxZ' | 'category'
> & {
  selected: boolean
}

export type MiniMapBounds = {
  minX: number
  maxX: number
  minZ: number
  maxZ: number
}

export type MiniMapFloorSelection = {
  key: string
  label: string
  levelByModel: ReadonlyMap<string, {
    expressID: number
    elevation: number
    sourceElevation: number
  } | null>
}

export type MiniMapView = {
  bounds: MiniMapBounds
  floorKey: string
  floorLabel: string
  selectedLevelKey: string | null
  items: MiniMapItem[]
  followsCamera: boolean
  focusX: number
  focusZ: number
}

export type MiniMapTransform = {
  centerX: number
  centerZ: number
  scale: number
  pixelCenterX: number
  pixelCenterY: number
}

export type MiniMapPoint = { x: number; y: number }

export type MiniMapLevelOption = {
  key: string
  label: string
  /** The height in the scene, for the camera. */
  elevation: number
  /** The height the file gives, for people. */
  ifcElevation: number | null
}

type EffectiveMiniMapLevel = IfcLevel & {
  elevation: number
  effectiveElevation: number
}

function effectiveLevels(entry: ViewerModel, explodeGap: number): EffectiveMiniMapLevel[] {
  const offsets = explodeGap > 0
    ? levelVerticalOffsets(entry.model.levels, explodeGap)
    : new Map<number, number>()
  return entry.model.levels.flatMap((level) => {
    if (level.elevation == null || !Number.isFinite(level.elevation)) return []
    return [{
      ...level,
      elevation: level.elevation,
      effectiveElevation: level.elevation + (offsets.get(level.expressID) ?? 0),
    }]
  }).sort((left, right) => (
    left.effectiveElevation - right.effectiveElevation || left.expressID - right.expressID
  ))
}

export function miniMapLevelOptions(
  models: readonly ViewerModel[],
  activeModelId: string | null,
  explodeGap: number,
): MiniMapLevelOption[] {
  const active = models.find((entry) => entry.id === activeModelId && entry.visible)
    ?? models.find((entry) => entry.visible)
  if (active == null) return []
  return effectiveLevels(active, explodeGap).map((level) => ({
    key: `${active.id}:${level.expressID}`,
    label: level.name,
    elevation: level.effectiveElevation,
    ifcElevation: level.ifcElevation,
  }))
}

function levelAtElevation(
  entry: ViewerModel,
  floorElevation: number,
  explodeGap: number,
): { level: IfcLevel; elevation: number; sourceElevation: number } | null {
  const levels = effectiveLevels(entry, explodeGap)
  if (levels.length === 0) return null
  let selected = levels[0]!
  for (const level of levels) {
    if (level.effectiveElevation > floorElevation + 0.05) break
    selected = level
  }
  return {
    level: selected,
    elevation: selected.effectiveElevation,
    sourceElevation: selected.elevation,
  }
}

export function selectMiniMapFloors(
  models: readonly ViewerModel[],
  floorElevation: number,
  activeModelId: string | null,
  explodeGap: number,
): MiniMapFloorSelection {
  const levelByModel = new Map<string, {
    expressID: number
    elevation: number
    sourceElevation: number
  } | null>()
  let label = 'All levels'
  let labelAssigned = false
  for (const entry of models) {
    if (!entry.visible) continue
    const selected = levelAtElevation(entry, floorElevation, explodeGap)
    levelByModel.set(entry.id, selected == null
      ? null
      : {
          expressID: selected.level.expressID,
          elevation: selected.elevation,
          sourceElevation: selected.sourceElevation,
        })
    if (selected != null && (!labelAssigned || entry.id === activeModelId)) {
      label = selected.level.name
      labelAssigned = entry.id === activeModelId
    }
  }
  const key = [...levelByModel]
    .map(([modelId, level]) => `${modelId}:${level?.expressID ?? 'all'}`)
    .join('|')
  return { key, label, levelByModel }
}

function itemIsVisible(entry: ViewerModel, item: ViewerInstance): boolean {
  return passesInstanceVisibilityFilters(item, entry)
}

function itemIsOnFloor(
  item: ViewerInstance,
  floor: { expressID: number; sourceElevation: number } | null,
): boolean {
  if (floor == null) return true
  if (item.levelExpressID === floor.expressID) return true
  const crossesLevel = item.minElevation <= floor.sourceElevation + MINIMAP_FLOOR_SURFACE_TOLERANCE
    && item.maxElevation >= floor.sourceElevation - MINIMAP_FLOOR_SURFACE_TOLERANCE
  if (item.levelExpressID == null) return crossesLevel
  // A slab commonly belongs to the storey below while forming the next storey's floor.
  return /SLAB|ROOF|COVERING/.test(item.category) && crossesLevel
}

function localMiniMapBounds(
  bounds: MiniMapBounds,
  focusX: number,
  focusZ: number,
): { bounds: MiniMapBounds; followsCamera: boolean } {
  const sizeX = bounds.maxX - bounds.minX
  const sizeZ = bounds.maxZ - bounds.minZ
  const followsCamera = sizeX > MINIMAP_LOCAL_SIZE || sizeZ > MINIMAP_LOCAL_SIZE
  if (!followsCamera) return { bounds, followsCamera }
  const width = Math.min(sizeX, MINIMAP_LOCAL_SIZE)
  const height = Math.min(sizeZ, MINIMAP_LOCAL_SIZE)
  const centerX = Math.max(bounds.minX + width / 2, Math.min(bounds.maxX - width / 2, focusX))
  const centerZ = Math.max(bounds.minZ + height / 2, Math.min(bounds.maxZ - height / 2, focusZ))
  return {
    bounds: {
      minX: centerX - width / 2,
      maxX: centerX + width / 2,
      minZ: centerZ - height / 2,
      maxZ: centerZ + height / 2,
    },
    followsCamera,
  }
}

function clampMiniMapBounds(bounds: MiniMapBounds, limit: MiniMapBounds): MiniMapBounds | null {
  const clamped = {
    minX: Math.max(limit.minX, bounds.minX),
    maxX: Math.min(limit.maxX, bounds.maxX),
    minZ: Math.max(limit.minZ, bounds.minZ),
    maxZ: Math.min(limit.maxZ, bounds.maxZ),
  }
  return clamped.maxX - clamped.minX > 0.001 && clamped.maxZ - clamped.minZ > 0.001
    ? clamped
    : null
}

export function miniMapViewNeedsRecenter(view: MiniMapView, x: number, z: number): boolean {
  return view.followsCamera && (
    Math.abs(x - view.focusX) >= MINIMAP_RECENTER_DISTANCE
    || Math.abs(z - view.focusZ) >= MINIMAP_RECENTER_DISTANCE
  )
}

function itemIntersectsBounds(item: ViewerInstance, bounds: MiniMapBounds): boolean {
  return item.maxX >= bounds.minX
    && item.minX <= bounds.maxX
    && item.maxZ >= bounds.minZ
    && item.minZ <= bounds.maxZ
}

export function miniMapCropPoints(bounds: CropBounds | null): { x: number; z: number }[] {
  if (bounds == null) return []
  const halfX = bounds.sizeX / 2
  const halfZ = bounds.sizeZ / 2
  const cosine = Math.cos(bounds.rotationY)
  const sine = Math.sin(bounds.rotationY)
  return [
    [-halfX, -halfZ],
    [halfX, -halfZ],
    [halfX, halfZ],
    [-halfX, halfZ],
  ].map(([x = 0, z = 0]) => ({
    x: bounds.centerX + x * cosine + z * sine,
    z: bounds.centerZ - x * sine + z * cosine,
  }))
}

export function buildMiniMapView({
  models,
  floorElevation,
  activeModelId,
  explodeGap,
  focusX,
  focusZ,
  extent,
}: {
  models: readonly ViewerModel[]
  floorElevation: number
  activeModelId: string | null
  explodeGap: number
  focusX: number
  focusZ: number
  extent?: MiniMapBounds | null
}): MiniMapView | null {
  const visibleModels = models.filter((entry) => entry.visible)
  if (visibleModels.length === 0) return null
  const floors = selectMiniMapFloors(models, floorElevation, activeModelId, explodeGap)
  const active = visibleModels.find((entry) => entry.id === activeModelId) ?? visibleModels[0]!
  const selectedFloor = floors.levelByModel.get(active.id) ?? null
  const modelBounds = visibleModels.reduce<MiniMapBounds>((result, entry) => ({
    minX: Math.min(result.minX, entry.model.bounds.minX),
    maxX: Math.max(result.maxX, entry.model.bounds.maxX),
    minZ: Math.min(result.minZ, entry.model.bounds.minZ),
    maxZ: Math.max(result.maxZ, entry.model.bounds.maxZ),
  }), { minX: Infinity, maxX: -Infinity, minZ: Infinity, maxZ: -Infinity })
  const manualBounds = extent == null ? null : clampMiniMapBounds(extent, modelBounds)
  const localView = localMiniMapBounds(modelBounds, focusX, focusZ)
  const bounds = manualBounds ?? localView.bounds
  const followsCamera = manualBounds == null && localView.followsCamera
  const items: MiniMapItem[] = []
  for (const entry of visibleModels) {
    const floor = floors.levelByModel.get(entry.id) ?? null
    for (const item of entry.model.instances) {
      if (
        !itemIsVisible(entry, item)
        || !itemIsOnFloor(item, floor)
        || !itemIntersectsBounds(item, bounds)
      ) continue
      items.push({
        minX: item.minX,
        maxX: item.maxX,
        minZ: item.minZ,
        maxZ: item.maxZ,
        category: item.category,
        selected: entry.selected.has(item.expressID),
      })
    }
  }
  return {
    bounds,
    floorKey: floors.key,
    floorLabel: floors.label,
    selectedLevelKey: selectedFloor == null
      ? null
      : `${active.id}:${selectedFloor.expressID}`,
    items,
    followsCamera,
    focusX,
    focusZ,
  }
}

export function miniMapTransform(
  bounds: MiniMapBounds,
  width = MINIMAP_PIXELS,
  height = MINIMAP_PIXELS,
  padding = MINIMAP_PADDING,
): MiniMapTransform {
  const sizeX = Math.max(0.001, bounds.maxX - bounds.minX)
  const sizeZ = Math.max(0.001, bounds.maxZ - bounds.minZ)
  return {
    centerX: (bounds.minX + bounds.maxX) / 2,
    centerZ: (bounds.minZ + bounds.maxZ) / 2,
    scale: Math.min((width - padding * 2) / sizeX, (height - padding * 2) / sizeZ),
    pixelCenterX: width / 2,
    pixelCenterY: height / 2,
  }
}

export function projectMiniMapPoint(
  transform: MiniMapTransform,
  x: number,
  z: number,
): { x: number; y: number } {
  return {
    x: transform.pixelCenterX + (x - transform.centerX) * transform.scale,
    y: transform.pixelCenterY - (z - transform.centerZ) * transform.scale,
  }
}

export function unprojectMiniMapPoint(
  transform: MiniMapTransform,
  x: number,
  y: number,
): { x: number; z: number } {
  return {
    x: transform.centerX + (x - transform.pixelCenterX) / transform.scale,
    z: transform.centerZ - (y - transform.pixelCenterY) / transform.scale,
  }
}

export function miniMapZoomBounds(
  transform: MiniMapTransform,
  start: MiniMapPoint,
  end: MiniMapPoint,
  minimumPixels = 8,
): MiniMapBounds | null {
  if (end.x - start.x < minimumPixels || end.y - start.y < minimumPixels) return null
  const topLeft = unprojectMiniMapPoint(transform, start.x, start.y)
  const bottomRight = unprojectMiniMapPoint(transform, end.x, end.y)
  return {
    minX: topLeft.x,
    maxX: bottomRight.x,
    minZ: bottomRight.z,
    maxZ: topLeft.z,
  }
}
