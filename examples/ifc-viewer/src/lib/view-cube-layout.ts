/** drei's GizmoViewcube is a 60 px cube: its bounding sphere radius is 30√3 px. */
export const VIEW_CUBE_RADIUS = 52
/** Distance of the cube centre from the window's top and right edges (spec 4.1). */
export const VIEW_CUBE_MARGIN = 52
/** A phone draws the cube at this scale: 48 px under the top bar (spec 4.4). */
export const PHONE_CUBE_SCALE = 0.5
const PHONE_CUBE_MARGIN = 34

/** The cube's screen square for a canvas width and margin, in canvas CSS pixels. */
export function viewCubeRect(width: number, [marginX, marginY]: readonly [number, number], scale = 1) {
  const x = width - marginX, radius = VIEW_CUBE_RADIUS * scale
  return { left: x - radius, right: x + radius, top: marginY - radius, bottom: marginY + radius }
}

/**
 * GizmoHelper margin for the top-right cube. It sits in the window's corner and
 * moves left of the inspector while the inspector is open. On a phone it sits
 * under the top bar, at half size.
 */
export function viewCubeMargin(inspector: number, phoneTop?: number): [number, number] {
  if (phoneTop !== undefined) return [PHONE_CUBE_MARGIN, PHONE_CUBE_MARGIN + phoneTop]
  return [VIEW_CUBE_MARGIN + inspector, VIEW_CUBE_MARGIN]
}
