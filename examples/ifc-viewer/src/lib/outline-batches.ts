import { EdgesGeometry, Matrix4, Vector3, type BufferGeometry } from 'three'
import type { LoadedIfc, ViewerInstance } from '../types'
import { productStoreys } from './viewer-spatial'

type Resources = Pick<LoadedIfc['renderResources'], 'geometries' | 'worldMatrices' | 'createOverlayGeometry'>

/** Feature edges (20°) of rigid copies, shared in geometry-local space. */
const MAX_CACHED_RESOURCE_EDGES = 512
const edgeCacheByGeometry = new WeakMap<BufferGeometry, Float32Array | null>()
const edgeCacheByResources = new WeakMap<object, Map<number, Float32Array | null>>()

// EdgesGeometry ignores drawRange. The private overlay isolates this geometry
// from its chunk and can be scaled without modifying the shared render data.
function extractEdges(resources: Resources, geometryIndex: number, scale?: Vector3) {
  const overlay = resources.createOverlayGeometry(geometryIndex)
  if (!overlay) return null
  if (scale) overlay.scale(scale.x, scale.y, scale.z)
  const source = new EdgesGeometry(overlay, 20)
  const edges = Float32Array.from(source.getAttribute('position').array)
  source.dispose()
  overlay.dispose()
  return edges
}

function geometryEdges(resources: Resources, geometryIndex: number): Float32Array | null {
  const geometry = resources.geometries[geometryIndex]
  if (geometry !== undefined) {
    const cached = edgeCacheByGeometry.get(geometry)
    if (cached !== undefined) return cached
  } else {
    const byIndex = edgeCacheByResources.get(resources)
    if (byIndex?.has(geometryIndex)) {
      const value = byIndex.get(geometryIndex) ?? null
      // Refresh LRU recency.
      byIndex.delete(geometryIndex)
      byIndex.set(geometryIndex, value)
      return value
    }
  }
  const edges = extractEdges(resources, geometryIndex)
  if (geometry !== undefined) {
    edgeCacheByGeometry.set(geometry, edges)
  } else {
    let byIndex = edgeCacheByResources.get(resources)
    if (byIndex === undefined) {
      byIndex = new Map()
      edgeCacheByResources.set(resources, byIndex)
    }
    byIndex.set(geometryIndex, edges)
    if (byIndex.size > MAX_CACHED_RESOURCE_EDGES) {
      const oldest = byIndex.keys().next().value
      if (oldest !== undefined) byIndex.delete(oldest)
    }
  }
  return edges
}

/** Classify in scaled local space, before large world translations can round away a fold. */
export function instanceEdges(resources: Resources, item: ViewerInstance) {
  const matrix = new Matrix4().fromArray(resources.worldMatrices, item.instanceIndex * 16)
  const scale = new Vector3().setFromMatrixScale(matrix)
  // Allow for f32 rotation columns. Other scales affect welding or crease
  // angles, so bypass both rigid caches instead of retaining every variant.
  const rigid = Math.max(Math.abs(scale.x - 1), Math.abs(scale.y - 1), Math.abs(scale.z - 1)) < 1e-6
  const edges = rigid ? geometryEdges(resources, item.geometryIndex) : extractEdges(resources, item.geometryIndex, scale)
  if (!edges?.length) return null
  if (!rigid) matrix.scale(new Vector3(1 / scale.x, 1 / scale.y, 1 / scale.z))
  return { matrix, edges }
}

/**
 * Outlines for many elements as a few line batches (one draw call each):
 * each element's edges, placed by its world matrix, merged per storey
 * (`productStoreys`, the storey its meshes explode with). A storey moves as
 * one when exploded, so its batch takes the storey's offset as a translation
 * and the slider never rebuilds it.
 */
export function outlineBatches(model: Pick<LoadedIfc, 'snapshot' | 'instances' | 'levels'> & { renderResources: Resources }, instances: readonly ViewerInstance[]) {
  const storeys = productStoreys(model)
  const byStorey = new Map<number | null, { parts: { matrix: Matrix4; edges: Float32Array }[]; length: number }>()
  for (const item of instances) {
    const part = instanceEdges(model.renderResources, item)
    if (!part) continue
    const storey = storeys.get(item.expressID) ?? null
    const batch = byStorey.get(storey) ?? byStorey.set(storey, { parts: [], length: 0 }).get(storey)!
    batch.parts.push(part)
    batch.length += part.edges.length
  }
  const point = new Vector3()
  return [...byStorey].map(([storey, { parts, length }]) => {
    const positions = new Float32Array(length)
    let at = 0
    for (const { matrix, edges } of parts) {
      for (let i = 0; i < edges.length; i += 3) {
        point.set(edges[i]!, edges[i + 1]!, edges[i + 2]!).applyMatrix4(matrix)
        positions[at++] = point.x; positions[at++] = point.y; positions[at++] = point.z
      }
    }
    return { storey, positions }
  })
}
