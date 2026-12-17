import {
  bcfClippingPlanesToViewer, viewerClippingPlanesToBcf,
  type BcfCamera, type BcfClippingPlane, type BcfComponent, type BcfComponents,
} from '@aectooling/slopifc-wasm/bcf'
import { OrthographicCamera, PerspectiveCamera, Plane, Vector3 } from 'three'
import type { CropBounds, ElementRef, LoadedIfc, ViewerModel, ViewerWorldOffset } from '../types'
import { cropClippingPlanes } from './viewer-spatial'

export type ReviewCamera = PerspectiveCamera | OrthographicCamera
export type ComponentColors = ReadonlyMap<string, ReadonlyMap<number, string>>

/** Pose in Y-up viewer space, including the roll about the optical axis. */
export function cameraPose(camera: ReviewCamera): BcfCamera {
  camera.updateWorldMatrix(true, false)
  const frame = {
    position: camera.getWorldPosition(new Vector3()).toArray(),
    direction: camera.getWorldDirection(new Vector3()).toArray(),
    up: new Vector3().setFromMatrixColumn(camera.matrixWorld, 1).normalize().toArray(),
  }
  return camera instanceof OrthographicCamera
    ? { ...frame, kind: 'orthogonal', viewToWorldScale: (camera.top - camera.bottom) / camera.zoom }
    : { ...frame, kind: 'perspective', fieldOfView: camera.getEffectiveFOV() }
}

function safeUnit(v: readonly [number, number, number]): Vector3 | null {
  if (!v.every(Number.isFinite)) return null
  const scale = Math.max(Math.abs(v[0]), Math.abs(v[1]), Math.abs(v[2]))
  if (!(scale > 0)) return null
  const vec = new Vector3(v[0] / scale, v[1] / scale, v[2] / scale)
  const len = vec.length()
  return Number.isFinite(len) && len > 0 ? vec.divideScalar(len) : null
}

export function validateCameraPose(pose: BcfCamera) {
  if (!pose.position.every(Number.isFinite)) throw new Error('Invalid BCF camera orientation.')
  const direction = safeUnit(pose.direction)
  const up = safeUnit(pose.up)
  const crossLenSq = direction && up ? direction.clone().cross(up).lengthSq() : NaN
  if (!direction || !up || !Number.isFinite(crossLenSq) || crossLenSq < 1e-16) {
    throw new Error('Invalid BCF camera orientation.')
  }
  if (pose.kind === 'orthogonal' && !(Number.isFinite(pose.viewToWorldScale) && pose.viewToWorldScale > 0)) {
    throw new Error('BCF orthogonal scale must be positive.')
  }
  if (pose.kind === 'perspective' && !(Number.isFinite(pose.fieldOfView) && pose.fieldOfView > 1 && pose.fieldOfView < 179)) {
    throw new Error('BCF perspective field of view must be between 1 and 179 degrees.')
  }
}

export function restoreCamera(camera: ReviewCamera, pose: BcfCamera, distance: number) {
  camera.position.fromArray(pose.position)
  const dir = safeUnit(pose.direction) ?? new Vector3(0, 0, -1)
  const rawUp = safeUnit(pose.up) ?? new Vector3(0, 1, 0)
  const right = dir.clone().cross(rawUp).normalize()
  const trueUp = right.clone().cross(dir).normalize()
  if (Math.abs(right.y) < 1e-5 && trueUp.y > 0 && Math.abs(dir.y) < 0.9999) {
    camera.up.set(0, 1, 0)
  } else {
    camera.up.copy(trueUp)
  }
  const target = dir.clone().multiplyScalar(distance).add(camera.position)
  camera.lookAt(target)
  if (camera instanceof OrthographicCamera && pose.kind === 'orthogonal') {
    camera.zoom = (camera.top - camera.bottom) / pose.viewToWorldScale
  } else if (camera instanceof PerspectiveCamera && pose.kind === 'perspective') {
    camera.zoom = 1
    camera.fov = pose.fieldOfView
  }
  camera.updateProjectionMatrix()
  camera.updateMatrixWorld()
  return target
}

export function activePlanes(crop: CropBounds | null, custom: Plane[]) {
  return crop ? [...cropClippingPlanes(crop), ...custom] : custom
}

// Plane stores just the plane equation. Preserve the supplier's particular
// coplanar point and normal magnitude for custom sections.
const original = new WeakMap<Plane, { plane: BcfClippingPlane; offset: ViewerWorldOffset }>()

export function exportPlanes(planes: Plane[], offset: ViewerWorldOffset) {
  return planes.map(p => {
    const source = original.get(p)
    if (source && source.offset.every((v, i) => v === offset[i])) return source.plane
    return viewerClippingPlanesToBcf([{ location: p.coplanarPoint(new Vector3()).toArray(), normal: p.normal.toArray() }], offset)[0]!
  })
}

function cropFromPlanes(planes: Plane[]): CropBounds | null {
  if (planes.length !== 6) return null
  const tolerance = 1e-5
  const vertical = planes.find(p => p.normal.y > 1 - tolerance)
  const horizontal = planes.find(p => Math.abs(p.normal.y) < tolerance)
  if (!vertical || !horizontal) return null
  const x = horizontal.normal.clone().setY(0).normalize()
  const y = new Vector3(0, 1, 0)
  const z = x.clone().cross(y)
  const center = new Vector3()
  const sizes = []
  for (const axis of [x, y, z]) {
    const positive = planes.find(p => p.normal.distanceTo(axis) < tolerance)
    const negative = planes.find(p => p.normal.clone().add(axis).length() < tolerance)
    if (!positive || !negative) return null
    const low = -positive.constant, high = negative.constant
    if (low >= high) return null
    center.addScaledVector(axis, (low + high) / 2)
    sizes.push(high - low)
  }
  return { centerX: center.x, centerY: center.y, centerZ: center.z,
    sizeX: sizes[0]!, sizeY: sizes[1]!, sizeZ: sizes[2]!, rotationY: Math.atan2(-x.z, x.x) }
}

export function importPlanes(source: BcfClippingPlane[], offset: ViewerWorldOffset) {
  const planes = bcfClippingPlanesToViewer(source, offset).map(({ normal, location }, i) => {
    const plane = new Plane().setFromNormalAndCoplanarPoint(new Vector3(...normal), new Vector3(...location))
    original.set(plane, { plane: source[i]!, offset })
    return plane
  })
  const cropBounds = cropFromPlanes(planes)
  return { cropBounds, customClippingPlanes: cropBounds ? [] : planes, clipping: planes.length > 0 }
}

const immutableIds = new WeakMap<LoadedIfc, Map<number, string>>()
function productGuids(model: LoadedIfc) {
  let ids = immutableIds.get(model)
  if (!ids) {
    ids = new Map()
    const table = model.snapshot.metadata
    const column = table?.column('GlobalId')
    if (table && column?.kind === 'utf8') for (let row = 0; row < table.count; row++) {
      const guid = column.get(row)
      if (guid) ids.set(Number(table.expressIDs[row]), guid)
    }
    immutableIds.set(model, ids)
  }
  if (!model.liveIdentity?.size && !model.unavailableIDs?.size) return ids
  const result = new Map(ids)
  for (const [id, record] of model.liveIdentity ?? []) {
    if (record.GlobalId !== undefined) result.set(id, record.GlobalId)
  }
  for (const id of model.unavailableIDs ?? []) result.delete(id)
  return result
}

export function globalIdIndex(models: readonly ViewerModel[]) {
  const byGuid = new Map<string, ElementRef[]>()
  for (const { id: modelId, model } of models) {
    const ids = productGuids(model)
    for (const [expressID, guid] of ids) {
      if (!guid) continue
      const ref = { modelId, expressID }
      const refs = byGuid.get(guid)
      if (refs) refs.push(ref)
      else byGuid.set(guid, [ref])
    }
  }
  return byGuid
}

export function resolveComponents(components: BcfComponents | undefined, models: ViewerModel[]) {
  const byGuid = globalIdIndex(models)
  const refs = (list?: BcfComponent[]) => list?.flatMap(c => byGuid.get(c.ifcGuid ?? '') ?? []) ?? []
  const colors = new Map<string, Map<number, string>>()
  for (const group of components?.coloring ?? []) {
    if (!group.color) continue
    for (const { modelId, expressID } of refs(group.components)) {
      if (!colors.has(modelId)) colors.set(modelId, new Map())
      colors.get(modelId)!.set(expressID, group.color)
    }
  }
  const selection = refs(components?.selection)
  const exceptions = refs(components?.visibility.exceptions)
  const isolate = components?.visibility.defaultVisibility === false
  return { colors, models: models.map(entry => {
    const ids = (items: ElementRef[]) => new Set(items.filter(ref => ref.modelId === entry.id).map(ref => ref.expressID))
    return { ...entry, visible: true, selectedLevels: new Set<number>(),
      selected: ids(selection), hidden: isolate ? new Set<number>() : ids(exceptions),
      isolated: isolate ? ids(exceptions) : null }
  }) }
}

export function captureComponents(models: ViewerModel[], colors: ComponentColors): BcfComponents {
  const selection = new Set<string>(), exceptions = new Set<string>()
  const groups = new Map<string, Set<string>>()
  const isolate = models.some(entry => entry.isolated !== null)
  for (const entry of models) {
    for (const [id, guid] of productGuids(entry.model)) {
      if (!guid) continue
      if (entry.selected.has(id)) selection.add(guid)
      const visible = entry.visible && !entry.hidden.has(id) && (!entry.isolated || entry.isolated.has(id))
      if (visible === isolate) exceptions.add(guid)
      const color = colors.get(entry.id)?.get(id)
      if (color) {
        if (!groups.has(color)) groups.set(color, new Set())
        groups.get(color)!.add(guid)
      }
    }
  }
  const refs = (ids: Set<string>) => [...ids].map(ifcGuid => ({ ifcGuid }))
  return { selection: refs(selection), visibility: { defaultVisibility: !isolate, exceptions: refs(exceptions) },
    coloring: [...groups].map(([color, ids]) => ({ color, components: refs(ids) })) }
}
