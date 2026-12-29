// 1. Build: a small house with walls, a door, windows, a roof and two rooms.
import { writeFileSync } from 'node:fs'
import { createSlopIfc } from '@aectooling/slopifc-wasm'

type Point = [number, number]
const clay = [.87, .84, .79, 1] as const, oak = [.62, .47, .33, 1] as const, glass = [.70, .80, .84, .4] as const, dark = [.36, .37, .38, 1] as const
const L = 8, W = 5, H = 2.6, T = .3 // metres

const model = await (await createSlopIfc()).createModel({ schema: 'IFC4' })
const { edit } = model
const storeyId = edit.bootstrap({ projectName: 'Small house', spatial: { site: 'Garden', building: 'House', storey: 'Ground floor' } }).spatial!.storey

const wall = (name: string, start: Point, end: Point, thickness = T) =>
  edit.createWall({ storeyId, name, start, end, baseZ: 0, height: H, thickness, bodyRgba: clay }).wallId

// Walls run along their middle line. Joined, their corners are mitred.
const south = wall('South wall', [0, 0], [L, 0]), east = wall('East wall', [L, 0], [L, W])
const north = wall('North wall', [L, W], [0, W]), west = wall('West wall', [0, W], [0, 0])
for (const [wallAId, wallBId] of [[south, east], [east, north], [north, west], [west, south]] as const) edit.joinWalls({ wallAId, wallBId })
wall('Partition', [5, T / 2], [5, W - T / 2], .12)

// Doors and windows sit in a wall and cut their own opening.
const frame = { frameWidth: .06, frameDepth: .1, frameRgba: oak }
edit.placeHostedDoor({ wallId: south, name: 'Front door', offsetAlongWall: 3.6, width: 1, height: 2.1, ...frame, panelRgba: oak })
for (const [name, wallId, offsetAlongWall, width] of [['Kitchen window', south, 1, 1.6], ['Bedroom window', south, 5.8, 1.4], ['Garden window', north, 4.2, 2.6]] as const)
  edit.placeHostedWindow({ wallId, name, offsetAlongWall, sillHeight: .9, width, height: 1.3, ...frame, glassRgba: glass })

const edge = T / 2
edit.createSlab({ storeyId, name: 'Floor', outline: [[-edge, -edge], [L + edge, -edge], [L + edge, W + edge], [-edge, W + edge]], baseZ: -.2, thickness: .2, bodyRgba: clay })
edit.createRoof({ storeyId, name: 'Roof', outline: [[-.7, -.7], [L + .7, -.7], [L + .7, W + .7], [-.7, W + .7]], eaveZ: H, thickness: .25, pitchRadians: 0, bodyRgba: dark })
for (const [name, x0, x1] of [['Living room', edge, 4.94], ['Bedroom', 5.06, L - edge]] as const)
  edit.createSpace({ storeyId, name, outline: [[x0, edge], [x1, edge], [x1, W - edge], [x0, W - edge]], height: H })

writeFileSync('house.ifc', edit.saveBuffered().bytes)
model.close()
console.log('house.ifc')
