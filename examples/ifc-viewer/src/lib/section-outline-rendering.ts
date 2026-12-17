import { sceneTheme as theme } from './scene-theme'
import { DoubleSide, MeshBasicMaterial, type Plane } from 'three'
import { LineMaterial } from 'three/examples/jsm/lines/LineMaterial.js'

export const CROP_FACE_RENDER_ORDER = 2
export const SECTION_FILL_RENDER_ORDER = 3
export const SECTION_OUTLINE_RENDER_ORDER = 4
export const CROP_EDGE_RENDER_ORDER = 1000
export const CROP_HANDLE_RENDER_ORDER = 1002

export function sectionOutlineClippingPlanes(
  clippingPlanes: readonly Plane[],
  sourcePlaneIndex: number,
): Plane[] {
  return clippingPlanes.filter((_, index) => index !== sourcePlaneIndex)
}

export function createSectionOutlineMaterial(): LineMaterial {
  return new LineMaterial({
    color: theme.ink,
    linewidth: theme.sectionWidth,
    transparent: true,
    opacity: 1,
    depthTest: true,
    depthWrite: false,
    polygonOffset: true,
    polygonOffsetFactor: -1,
    polygonOffsetUnits: -2,
  })
}

export function createSectionFillMaterial(): MeshBasicMaterial {
  return new MeshBasicMaterial({
    color: theme.sectionCap,
    // Keep the opaque-looking cap in the transparent queue so renderOrder places
    // it after the crop face. An opacity of 1 still produces a solid fill.
    transparent: true,
    opacity: 1,
    depthTest: true,
    depthWrite: false,
    polygonOffset: true,
    polygonOffsetFactor: -1,
    polygonOffsetUnits: -1,
    side: DoubleSide,
  })
}
