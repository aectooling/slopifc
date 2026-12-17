export { exportClashesToBcf, type ClashToBcfOptions } from './clash-to-bcf.js'
export type * from './bcf-model.js'
export { readBcfArchive, writeBcfArchive } from './bcf-archive.js'
export { engineeringDirectionToViewer, viewerDirectionToEngineering } from '../core/coordinates.js'
import {
  engineeringToViewer, viewerToEngineering, engineeringDirectionToViewer, viewerDirectionToEngineering, type IfcPoint3,
} from '../core/coordinates.js'
import type { BcfCamera, BcfClippingPlane } from './bcf-model.js'

/** Position is in world metres. Supply the actual camera world-up vector to preserve roll at nadir. */
export function bcfCameraToViewer<T extends BcfCamera>(cam: T, offset: IfcPoint3): T {
  return { ...cam, position: engineeringToViewer(cam.position, offset),
    direction: engineeringDirectionToViewer(cam.direction), up: engineeringDirectionToViewer(cam.up) }
}
export function viewerCameraToBcf<T extends BcfCamera>(cam: T, offset: IfcPoint3): T {
  return { ...cam, position: viewerToEngineering(cam.position, offset),
    direction: viewerDirectionToEngineering(cam.direction), up: viewerDirectionToEngineering(cam.up) }
}

/** A coplanar point plus a unit normal directed into the retained half-space. */
export interface ViewerClippingPlane { location: IfcPoint3; normal: IfcPoint3 }
function oppositeUnit([x, y, z]: IfcPoint3): IfcPoint3 {
  const length = Math.hypot(x, y, z)
  if (!Number.isFinite(length) || length === 0) throw new Error('Invalid clipping-plane normal')
  return [-x / length, -y / length, -z / length]
}
export function bcfClippingPlanesToViewer(planes: readonly BcfClippingPlane[], offset: IfcPoint3): ViewerClippingPlane[] {
  return planes.map(({ location, direction }) => ({
    location: engineeringToViewer(location, offset), normal: oppositeUnit(engineeringDirectionToViewer(direction)),
  }))
}
export function viewerClippingPlanesToBcf(planes: readonly ViewerClippingPlane[], offset: IfcPoint3): BcfClippingPlane[] {
  return planes.map(({ location, normal }) => ({
    location: viewerToEngineering(location, offset), direction: oppositeUnit(viewerDirectionToEngineering(normal)),
  }))
}
