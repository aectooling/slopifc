import { BoxGeometry, Mesh, MeshBasicMaterial, Plane, Vector3 } from 'three'
import { describe, expect, it } from 'vitest'
import type { ViewerModel } from '../types'
import { createWalkScene } from './walk-scene'

type Box = { size: [number, number, number]; at: [number, number, number]; category?: string }

/** A model of boxes, each its own mesh, as a small or still-streaming model is picked. */
function model(boxes: Box[]) {
  const groups = boxes.map(({ size, at }) => {
    const mesh = new Mesh(new BoxGeometry(...size), new MeshBasicMaterial())
    mesh.position.set(...at)
    mesh.updateMatrixWorld()
    return { kind: 'static', mesh }
  })
  return { visible: true, model: {
    streaming: true,
    instances: boxes.map(({ category = 'IFCWALL' }, expressID) => ({ expressID, category })),
    renderResources: { disposed: false, groups, getExpressIDForIntersection: (hit: { object: unknown }) => groups.findIndex(group => group.mesh === hit.object) },
  } } as unknown as ViewerModel
}

const floor: Box = { size: [20, 0.2, 20], at: [0, -0.1, 0] }
const walk = (boxes: Box[], from: [number, number, number], step: { x: number; z: number }) => {
  const feet = new Vector3(...from)
  createWalkScene([model(boxes)], [], false).walk(feet, step)
  return feet
}

describe('walking', () => {
  it('stops at a wall however fast it is met', () => {
    const wall: Box = { size: [20, 3, 0.2], at: [0, 1.5, -5] }
    expect(walk([floor, wall], [0, 0, 0], { x: 0, z: -30 }).z).toBeGreaterThan(-4.9)
  })
  it('slides along a wall met at an angle', () => {
    const feet = walk([floor, { size: [20, 3, 0.2], at: [0, 1.5, -2] }], [0, 0, -1.6], { x: 1, z: -1 })
    expect(feet.x).toBeGreaterThan(0.5)
    expect(feet.z).toBeGreaterThan(-1.9)
  })
  it('goes through a door', () => {
    const door: Box = { size: [1, 2, 0.1], at: [0, 1, -2], category: 'IFCDOOR' }
    expect(walk([floor, door], [0, 0, 0], { x: 0, z: -4 }).z).toBeCloseTo(-4)
  })
  it('climbs a stair and does not walk off an edge', () => {
    const steps = Array.from({ length: 10 }, (_, i): Box => ({ size: [2, 0.18, 0.3], at: [0, 0.09 + i * 0.18, -1 - i * 0.3] }))
    expect(walk([floor, ...steps], [0, 0, 0], { x: 0, z: -3.6 }).y).toBeCloseTo(1.8)
    expect(walk([floor], [0, 0, 0], { x: 0, z: -30 }).z).toBeGreaterThan(-10.01)
  })
})

describe('choosing a place to stand', () => {
  const upper: Box = { size: [20, 0.2, 20], at: [0, 3.9, 0] }
  const wall: Box = { size: [20, 4, 0.2], at: [0, 2, -5] }
  const scene = createWalkScene([model([floor, upper, wall])], [], false)

  it('stands before a wall that is looked at', () => {
    const along = new Vector3(0, 0, -1)
    const hit = scene.look(new Vector3(0, 1.65, 0), along, 50)!
    expect(hit.distance).toBeCloseTo(4.9)
    const at = scene.standAt(hit, along, 10)!
    expect(at.y).toBeCloseTo(0)
    expect(at.z).toBeGreaterThan(-4.7)
  })
  it('stays on this storey when the ceiling is looked at', () => {
    for (const along of [new Vector3(0, 1, 0), new Vector3(0, 0.94, -0.34).normalize()]) {
      const hit = scene.look(new Vector3(0, 1.65, 0), along, 50)!
      expect(hit.point.y).toBeCloseTo(3.8)
      expect(scene.standAt(hit, along, 10)?.y).toBeCloseTo(0)
    }
  })
  it('stays under a stair whose underside is looked at', () => {
    const flight = Array.from({ length: 12 }, (_, i): Box => ({ size: [2, 0.3, 0.3], at: [0, 2 + i * 0.2, 1 - i * 0.3] }))
    const under = createWalkScene([model([floor, ...flight])], [], false)
    const along = new Vector3(0, 1, -1).normalize()
    const hit = under.look(new Vector3(0, 1.65, 1), along, 50)!
    expect(hit.point.y).toBeGreaterThan(1.8)
    expect(under.standAt(hit, along, 10)?.y).toBeCloseTo(0)
  })
  it('stays in a narrow corridor when looking steeply up', () => {
    const corridor = createWalkScene([model([floor, upper, { size: [0.1, 4, 20], at: [-0.45, 2, 0] }, { size: [0.1, 4, 20], at: [0.45, 2, 0] }])], [], false)
    for (const x of [-0.03, 0.03]) {
      const along = new Vector3(x, 1, 0).normalize()
      const hit = corridor.look(new Vector3(0, 1.65, 0), along, 50)!
      expect(Math.abs(corridor.standAt(hit, along, 10)?.x ?? 0)).toBeLessThan(0.4)
    }
  })
  it('never picks a spot on the far side of a wall', () => {
    // A shaft too narrow to stand in, with open floor all around it.
    const shaft = createWalkScene([model([floor, ...[-0.25, 0.25].flatMap((at): Box[] => [{ size: [0.05, 3, 0.55], at: [at, 1.5, 0] }, { size: [0.55, 3, 0.05], at: [0, 1.5, at] }])])], [], false)
    expect(shaft.standAt({ point: new Vector3(0, 0, 0), distance: 5 }, new Vector3(0, -1, 0), 10)).toBeNull()
  })
  it('finds the floor of the storey asked for', () => {
    expect(scene.standNear(0, 4.5, 0, 1, 2)?.y).toBeCloseTo(4)
    expect(scene.standNear(0, 0.5, 0, 1, 2)?.y).toBeCloseTo(0)
    expect(scene.standNear(40, 0.5, 0, 1, 2)).toBeNull()
  })
  it('sees through what the section cut removes', () => {
    const cut = createWalkScene([model([floor, wall])], [new Plane(new Vector3(0, 0, 1), 3)], false)
    expect(cut.look(new Vector3(0, 1.65, 0), new Vector3(0, 0, -1), 50)).toBeNull()
  })
})
