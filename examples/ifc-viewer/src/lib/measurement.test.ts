import { expect, it } from 'vitest'
import { BatchedMesh, BufferAttribute, BufferGeometry, InstancedMesh, Matrix4, Mesh, MeshBasicMaterial, Vector3 } from 'three'
import { extractFeatureEdges, hitFeatureEdges, snapHitFeatureEdge, toWorldFeatureEdges } from './measurement'

const positionsOf = (points: readonly [number, number, number][]) => new BufferAttribute(new Float32Array(points.flat()), 3)
const lengths = (edges: { start: Vector3; end: Vector3 }[]) => edges.map(edge => edge.start.distanceTo(edge.end)).sort((a, b) => a - b)

it('keeps boundary and crease edges, drops coplanar tessellation edges and merges collinear runs', () => {
  // A 2 x 1 planar strip of four triangles: diagonals and the shared interior
  // edge are coplanar, and each long side is split into two collinear segments.
  const strip = positionsOf([[0, 0, 0], [1, 0, 0], [2, 0, 0], [0, 1, 0], [1, 1, 0], [2, 1, 0]])
  const stripIndex = [0, 1, 4, 0, 4, 3, 1, 2, 5, 1, 5, 4]
  expect(lengths(extractFeatureEdges(strip, stripIndex, 0, stripIndex.length))).toEqual([1, 1, 2, 2])

  // Two triangles folded 90 degrees along (0,0,0)-(2,0,0) keep that crease.
  const fold = positionsOf([[0, 0, 0], [2, 0, 0], [0, 2, 0], [0, 0, 2]])
  const crease = extractFeatureEdges(fold, [0, 1, 2, 0, 3, 1], 0, 6).find(edge =>
    new Set([edge.start.x, edge.end.x]).size === 2 && edge.start.y === 0 && edge.end.y === 0 && edge.start.z === 0 && edge.end.z === 0)
  expect(crease && crease.start.distanceTo(crease.end)).toBe(2)
})

function shallowFold() {
  const geometry = new BufferGeometry()
  geometry.setAttribute('position', positionsOf([[0, 0, 0], [2, 0, 0], [0, 1, 0], [2, -1, 0.02]]))
  geometry.setIndex([0, 1, 2, 1, 0, 3])
  return geometry
}

it.each([[1.5, 5], [5, 1.5]])('measures a shared fold at Z scales %s then %s', (first, second) => {
  const geometry = shallowFold()
  for (const scale of [first, second]) {
    const object = new Mesh(geometry)
    object.scale.z = scale
    object.updateMatrixWorld()
    const hit = { object, point: new Vector3(1, 0.001, 0), distance: 1 }
    const edges = hitFeatureEdges(hit)!
    expect(edges).toHaveLength(scale === 5 ? 5 : 4)
    expect(hitFeatureEdges(hit)).toBe(edges)
    const snap = snapHitFeatureEdge(hit.point, toWorldFeatureEdges(edges, object.matrixWorld), 0.015)
    if (scale === 5) expect(snap?.start.distanceTo(snap.end)).toBe(2)
    else expect(snap).toBeNull()
  }
})

it('invalidates feature edges when the draw count or position version changes', () => {
  const geometry = shallowFold()
  const hit = { object: new Mesh(geometry), point: new Vector3(), distance: 1 }
  geometry.setDrawRange(0, 3)
  expect(hitFeatureEdges(hit)).toHaveLength(3)
  geometry.setDrawRange(0, 6)
  expect(hitFeatureEdges(hit)).toHaveLength(4)
  const position = geometry.getAttribute('position')
  position.setZ(3, 0.1)
  position.needsUpdate = true
  expect(hitFeatureEdges(hit)).toHaveLength(5)
})

it('combines the world and per-instance scales for batched and instanced hits', () => {
  const geometry = shallowFold()
  const batched = new BatchedMesh(2, 4, 6)
  const id = batched.addGeometry(geometry)
  batched.addInstance(id)
  batched.addInstance(id)
  const instanced = new InstancedMesh(geometry, new MeshBasicMaterial(), 2)
  for (const object of [batched, instanced]) {
    object.matrixWorld.makeScale(1, 1, 5)
    object.setMatrixAt(0, new Matrix4().makeScale(1, 1, 0.3))
    object.setMatrixAt(1, new Matrix4())
    const hit = { object, point: new Vector3(), distance: 1 }
    const key = object === batched ? 'batchId' : 'instanceId'
    expect(hitFeatureEdges({ ...hit, [key]: 0 })).toHaveLength(4)
    expect(hitFeatureEdges({ ...hit, [key]: 1 })).toHaveLength(5)
  }
})
