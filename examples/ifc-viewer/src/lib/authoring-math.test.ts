import { expect, it } from 'vitest'
import type { LoadedIfc } from '../types'
import { Matrix4, Ray, Vector3 } from 'three'
import type { IfcAuthoringContext, IfcRecognizedWall } from '@aectooling/slopifc-wasm'
import { dragWall, dragWindow, intersectPlane, openingRects, parseDimension, storeyFrame, validWindow, wallEnd, wallOffset, wallPoint, workplaneLayout } from './authoring-math'

const c = Math.cos(Math.PI / 6), s = .5
const context: IfcAuthoringContext = { revision:0n, containerId:17n, project:11n, modelContext:8n, bodyContext:9n,
  world:{ origin:[120000,-45000,3500], axes:[[c,s,0],[-s,c,0],[0,0,1]] }, metresPerUnit:.001 }
const frame = storeyFrame(context, [-120,-3.5,-45])
const wall: IfcRecognizedWall = { revision:0n, storeyId:17n, baseZ:40, startLocal:[10,20], endLocal:[4010,20], length:4000, thickness:200,
  height:2700, xDir:[1,0,0], localOrigin:[10,20,40], openingIds:[], sharedPlacement:false, sharedRepresentation:false }
const win = { offsetAlongWall:1200, sillHeight:900, width:1200, height:1400 }
it('intersects the elevated millimetre plane after rotation and workspace rebasing', () => {
  const hit = new Vector3(), p = new Vector3(2*c-3*s, 0, -(2*s+3*c))
  expect(intersectPlane(new Ray(p.clone().setY(10), new Vector3(0,-1,0)), frame.origin, frame.n, 500, hit)).toBe(true)
  const local = frame.toLocal(hit)
  expect(Math.abs(local[0]-2000)*frame.m).toBeLessThan(1e-9)
  expect(Math.abs(local[1]-3000)*frame.m).toBeLessThan(1e-9)
  expect(local[2]).toBe(0)
  expect(frame.toViewer(local).distanceTo(p)).toBeLessThan(1e-9)
  for (const [y,dy] of [[1,1],[1,1e-7],[501,-1]]) {
    expect(intersectPlane(new Ray(new Vector3(0,y,0), new Vector3(0,dy,0)), frame.origin, frame.n, 500, hit)).toBe(false)
  }
})
it('locks typed length on storey axes and keeps unsnapped clicks exact', () => {
  for (const text of ['4000','4m','400cm','4000mm']) expect(parseDimension(text,frame.m)).toBe(4000)
  expect(parseDimension('4x',frame.m)).toBeNaN()
  const end = wallEnd([0,0],[3,.4],true,4000)
  expect(frame.toViewer([...end,0]).distanceTo(new Vector3(4*c,0,-4*s))).toBeLessThan(1e-9)
  const raw = [5,8] as const
  expect(wallEnd([2,4],raw,false)).toBe(raw)
})
it('projects from the wall start and checks rectangular clearances and overlap', () => {
  const at = frame.toViewer(wallPoint(wall,1200,900))
  expect(wallOffset(wall,frame.toLocal(at))).toBeCloseTo(1200,8)
  expect(validWindow(wall, win, [])).toBe(true)
  expect(validWindow(wall, win, [win])).toBe(false)
  expect(validWindow(wall, win, [{ ...win, offsetAlongWall:2400 }])).toBe(true)
  expect(validWindow(wall, win, [{ ...win, sillHeight:2300 }])).toBe(true)
  for (const patch of [{width:3000},{sillHeight:1400},{height:0},{offsetAlongWall:-1}])
    expect(validWindow(wall, { ...win, ...patch }, [])).toBe(false)
})
it('moves and resizes relative to the grabbed handle with optional axis locking', () => {
  expect(dragWall(wall,'start',[5,10,0],false).start).toEqual([15,30])
  expect(dragWall(wall,'end',[50,15,0],true).end).toEqual([4060,20])
  expect(dragWall(wall,'height',[5,10,300],false).height).toBe(3000)
  expect(dragWindow(wall,win,'move',30,50,false)).toMatchObject({offsetAlongWall:1230,sillHeight:950})
  expect(dragWindow(wall,win,'move',30,50,true)).toMatchObject({offsetAlongWall:1200,sillHeight:950})
  expect(dragWall(wall,'height',[0,0,-3000],false).height).toBe(0)
  expect(dragWindow(wall,win,'width',30,50,false).width).toBe(1230)
  expect(dragWindow(wall,win,'height',30,50,false).height).toBe(1450)
  expect(dragWindow(wall,win,'move',-5000,5000,false)).toMatchObject({offsetAlongWall:0,sillHeight:1300})
})

it('includes a translated workplane in camera bounds for an empty new model', () => {
  const frame = storeyFrame(context)
  const layout = workplaneLayout(frame, { instances:[], bounds:{} } as unknown as LoadedIfc)
  expect(layout.bounds.containsPoint(frame.origin)).toBe(true)
  expect(layout.bounds.getSize(new Vector3()).length()).toBeGreaterThan(100)
})

it.each([1, .3048, .0254])('projects a rotated wall on a foreign storey with %s metres per unit', m => {
  const hostFrame = storeyFrame({ ...context, metresPerUnit: m, world: {
    ...context.world, origin: [25/m, -12/m, 6/m],
  } }, [-23, -3, -11])
  const host = { ...wall, startLocal: [2/m,-1/m] as const, baseZ: .5/m, xDir: [.6,.8,0] as const }
  const position = hostFrame.toViewer(wallPoint(host, 2/m, 1/m))
  // Along the wall, the local point is (3.2, .6) metres before the storey rotation.
  expect(position.distanceTo(new Vector3(2 + c*3.2 - s*.6, 4.5, 1 - s*3.2 - c*.6))).toBeLessThan(1e-10)
  expect(wallOffset(host, hostFrame.toLocal(position))*m).toBeCloseTo(2, 12)
  expect(parseDimension('120cm', m)*m).toBeCloseTo(1.2, 12)
})

it('accepts the clamped metre boundary and flush contacts within mesh precision', () => {
  const host = { ...wall, length:3.6, height:3.6 }
  const w = { offsetAlongWall:0, sillHeight:0, width:1.2, height:1.2 }
  const clamped = dragWindow(host, w, 'move', 4, 4, false)
  expect(clamped.offsetAlongWall + clamped.width).toBeGreaterThan(host.length)
  expect(validWindow(host, clamped, [])).toBe(true)
  expect(validWindow(host, { ...clamped, height:1.20001 }, [])).toBe(false)
  for (const field of ['offsetAlongWall','sillHeight'] as const) {
    expect(validWindow(host, w, [{ ...w, [field]:1.2 - 1e-6 }], 1e-5)).toBe(true)
    expect(validWindow(host, w, [{ ...w, [field]:1.2 - 1e-4 }], 1e-5)).toBe(false)
  }
})

it('projects all corners of oriented opening meshes and excludes the selected opening', () => {
  const host = { ...wall, xDir:[.6,.8,0] as const, openingIds:[71n,72n] }
  const along = frame.u.clone().multiplyScalar(.6).addScaledVector(frame.v,.8)
  const across = frame.n.clone().cross(along)
  // Tilt the box so its bottom and left extremes occur at different corners.
  const a = Math.SQRT1_2
  const x = along.clone().multiplyScalar(a).addScaledVector(frame.n, a)
  const tilted = along.clone().multiplyScalar(-a).addScaledVector(frame.n, a)
  const y = across.clone().multiplyScalar(c).addScaledVector(tilted,-s)
  const z = across.clone().multiplyScalar(s).addScaledVector(tilted,c)
  const matrices = new Float32Array(3*16)
  for (let i=0; i<3; i++) {
    new Matrix4().makeBasis(x,y,z).setPosition(frame.toViewer(wallPoint(host,1000+1000*i,900))).toArray(matrices,i*16)
  }
  const model = {
    instances:[71,72,73].map((expressID,instanceIndex) => ({ expressID, instanceIndex, geometryIndex:0 })),
    sceneRenderData:{ geometries:{ bounds:Float32Array.of(0,0,0,.4,.2,.6) } },
    renderResources:{ worldMatrices:matrices },
  } as unknown as LoadedIfc
  const rects = openingRects(model,host,frame)
  expect(rects).toHaveLength(2)
  for (const [i,rect] of rects.entries()) {
    expect(rect.offsetAlongWall).toBeCloseTo(1000+1000*i-600*c*a, 3)
    expect(rect.sillHeight).toBeCloseTo(900-200*s*a, 3)
    expect(rect.width).toBeCloseTo((400+200*s+600*c)*a, 3)
    expect(rect.height).toBeCloseTo((400+200*s+600*c)*a, 3)
  }
  expect(openingRects(model,host,frame,71n)).toEqual([rects[1]])
})
