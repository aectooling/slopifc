import { expect, it } from 'vitest'
import { BufferAttribute, Vector3 } from 'three'
import { extractFeatureEdges } from './measurement'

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
