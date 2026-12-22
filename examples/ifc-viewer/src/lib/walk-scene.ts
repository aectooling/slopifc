import { type Plane, Raycaster, Vector3 } from 'three'
import type { ViewerModel } from '../types'
import type { ViewerRenderMesh, ViewerRenderResources } from './batched-mesh-groups'
import { pickStaticChunksWithBvh } from './raycast-bvh'
import {
  blocksWalkMovement,
  slideAlong,
  WALK_EYE_HEIGHT,
  WALK_GROUND_SNAP,
  WALK_STEP_HEIGHT,
  WALK_WALL_CLEARANCE,
  type WalkDirection,
  type WalkHeadingClearance,
} from './walk-navigation'

type WalkModel = Pick<ViewerModel, 'model' | 'visible'>
type Hit = { distance: number; point: Vector3; door: boolean }

/** Wall rays run at waist height: over low furniture edges, under door heads. */
const WAIST = WALK_EYE_HEIGHT * 0.56
/** A step is checked in pieces this long, so stairs and floor edges hold at a run. */
const STRIDE = 0.3
const DOWN = new Vector3(0, -1, 0)

export type WalkScene = ReturnType<typeof createWalkScene>

/**
 * What a walker can stand on and bump into. Large models answer from the picking BVH; small and
 * still-streaming ones from their meshes. Positions are feet, not eyes, unless named so.
 */
export function createWalkScene(models: readonly WalkModel[], planes: readonly Plane[], exploded: boolean) {
  const raycaster = new Raycaster()
  const origin = new Vector3(), direction = new Vector3()
  const clipping = planes.length > 0
  const entries = models.filter(entry => entry.visible).map(entry => {
    const doors = new Set<number>()
    for (const item of entry.model.instances) if (!blocksWalkMovement(item.category)) doors.add(item.expressID)
    return { model: entry.model, doors }
  })
  const owners = new WeakMap<object, { resources: ViewerRenderResources; doors: ReadonlySet<number> }>()
  const meshes: ViewerRenderMesh[] = []

  /** The nearest surface along the raycaster's ray that the section cut leaves in place. */
  const nearest = (near: number, far: number): Hit | null => {
    let best: Hit | null = null
    meshes.length = 0
    for (const { model, doors } of entries) {
      const resources = model.renderResources
      if (resources.disposed) continue
      const picked = pickStaticChunksWithBvh(model, raycaster.ray, clipping, planes, exploded, near, best?.distance ?? far)
      for (const hit of [picked?.solid, picked?.veiled]) {
        if (hit && hit.distance < (best?.distance ?? far)) best = { distance: hit.distance, point: hit.point, door: doors.has(hit.expressID) }
      }
      for (const group of resources.groups) {
        if (picked !== undefined && group.kind === 'static') continue
        owners.set(group.mesh, { resources, doors })
        meshes.push(group.mesh)
      }
    }
    if (!meshes.length) return best
    raycaster.near = near
    raycaster.far = best?.distance ?? far
    for (const hit of raycaster.intersectObjects(meshes, false)) {
      if (clipping && !planes.every(plane => plane.distanceToPoint(hit.point) >= 0)) continue
      const owner = owners.get(hit.object)
      const id = owner?.resources.getExpressIDForIntersection(hit)
      return { distance: hit.distance, point: hit.point, door: id !== undefined && !!owner?.doors.has(id) }
    }
    return best
  }

  /** The nearest thing that stops a walker: doors are walked through. */
  const obstacle = (x: number, y: number, z: number, dx: number, dz: number, far: number): Hit | null => {
    raycaster.set(origin.set(x, y + WAIST, z), direction.set(dx, 0, dz))
    let near = 0
    // A door is a few leaves and a frame; past those, something is wrong with the geometry.
    for (let pass = 0; pass < 12; pass++) {
      const hit = nearest(near, far)
      if (!hit?.door) return hit
      near = hit.distance + 1e-3
    }
    return null
  }

  /** The highest floor at or below `top`, no further down than `depth`. */
  const floorBelow = (x: number, top: number, z: number, depth: number): number | null => {
    raycaster.set(origin.set(x, top, z), DOWN)
    return nearest(0, depth)?.point.y ?? null
  }

  const clearance = (x: number, y: number, z: number, heading: number, far: number) =>
    obstacle(x, y, z, -Math.sin(heading), -Math.cos(heading), far)?.distance ?? far

  /** Room to stand: no wall within arm's reach on any side. */
  const roomToStand = (x: number, y: number, z: number) => {
    for (let i = 0; i < 8; i++) if (clearance(x, y, z, i * Math.PI / 4, WALK_WALL_CLEARANCE * 1.5) < WALK_WALL_CLEARANCE * 1.5) return false
    return true
  }

  /**
   * The nearest place to stand around a point whose floor lies between `top` and `depth` below it;
   * `reachable`: with no wall between the two.
   */
  const standNear = (x: number, top: number, z: number, depth: number, reach: number, reachable = false): Vector3 | null => {
    for (let radius = 0; radius <= reach; radius += radius < 2 ? 0.5 : 1.5) {
      const count = radius === 0 ? 1 : 12
      for (let i = 0; i < count; i++) {
        const px = x + Math.cos(i / count * Math.PI * 2) * radius
        const pz = z + Math.sin(i / count * Math.PI * 2) * radius
        const floor = floorBelow(px, top, pz, depth)
        if (floor === null || !roomToStand(px, floor, pz)) continue
        if (reachable && radius > 0 && obstacle(x, floor, z, (px - x) / radius, (pz - z) / radius, radius)) continue
        return new Vector3(px, floor, pz)
      }
    }
    return null
  }

  return {
    empty: entries.length === 0,

    /** What lies along a view ray. */
    look(from: Vector3, along: Vector3, far: number): Hit | null {
      raycaster.set(from, along)
      return nearest(0.05, far)
    },

    /** Where to stand for a point someone looks at: on it if it is a floor, else on the floor before it. */
    standAt(point: Vector3, along: Vector3, depth: number): Vector3 | null {
      const x = point.x - along.x * 0.02, z = point.z - along.z * 0.02
      // Seen from below it is a ceiling or a wall: the floor is the one under it, never the one on top.
      const below = along.y > 0
      const floor = below ? null : floorBelow(x, point.y + WALK_STEP_HEIGHT, z, WALK_STEP_HEIGHT * 2)
      if (floor !== null && Math.abs(floor - point.y) < 0.05) return standNear(x, floor + WALK_STEP_HEIGHT, z, WALK_STEP_HEIGHT * 2, 1.5, true)
      const level = Math.hypot(along.x, along.z)
      if (level < 1e-3) return standNear(x, point.y - 0.05, z, depth, 1.5, true)
      return standNear(point.x - along.x / level * 0.8, point.y + (below ? -0.05 : 0.05), point.z - along.z / level * 0.8, depth, 1.5, true)
    },

    standNear,
    floorBelow,

    headings(at: Vector3, from: number, far: number): WalkHeadingClearance[] {
      return Array.from({ length: 16 }, (_, i) => {
        const heading = from + i * Math.PI / 8
        return { heading, clearance: clearance(at.x, at.y, at.z, heading, far) }
      })
    },

    /** Moves the feet by a step: along walls, up and down stairs, never off an edge. Returns whether they moved. */
    walk(feet: Vector3, step: WalkDirection): boolean {
      const pieces = Math.max(1, Math.ceil(Math.hypot(step.x, step.z) / STRIDE))
      let piece: WalkDirection = { x: step.x / pieces, z: step.z / pieces }
      let moved = false
      for (let i = 0; i < pieces; i++) {
        const blocked = (part: WalkDirection) => {
          const length = Math.hypot(part.x, part.z)
          return length > 0 && obstacle(feet.x, feet.y, feet.z, part.x / length, part.z / length, length + WALK_WALL_CLEARANCE) !== null
        }
        if (blocked(piece)) {
          // Two rays a little to each side find how the wall runs.
          const heading = Math.atan2(piece.x, piece.z), reach = Math.hypot(piece.x, piece.z) + WALK_WALL_CLEARANCE * 3
          const [left, right] = [heading - 0.2, heading + 0.2].map(angle => obstacle(feet.x, feet.y, feet.z, Math.sin(angle), Math.cos(angle), reach)?.point)
          const along = left && right ? slideAlong(piece, left, right) : null
          if (!along || blocked(along)) return moved
          piece = along
        }
        const floor = floorBelow(feet.x + piece.x, feet.y + WALK_STEP_HEIGHT, feet.z + piece.z, WALK_STEP_HEIGHT + WALK_GROUND_SNAP)
        if (floor === null) return moved
        feet.set(feet.x + piece.x, floor, feet.z + piece.z)
        moved = true
      }
      return moved
    },
  }
}
