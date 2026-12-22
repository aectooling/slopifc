import { EdgesGeometry, Matrix4, Vector3, type BufferGeometry } from 'three'
import type { LoadedIfc, ViewerInstance } from '../types'
import { productStoreys } from './viewer-spatial'

type Resources = Pick<LoadedIfc['renderResources'], 'geometries' | 'worldMatrices' | 'createOverlayGeometry'>

/** Feature edges (20°) of one element geometry, in its own space: computed once per geometry. */
const MAX_CACHED_RESOURCE_EDGES = 512
const edgeCacheByGeometry = new WeakMap<BufferGeometry, Float32Array | null>()
const edgeCacheByResources = new WeakMap<object, Map<number, Float32Array | null>>()

export function geometryEdges(resources: Resources, geometryIndex: number): Float32Array | null {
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
  // Shared geometry wrappers use drawRange into a larger index chunk, which EdgesGeometry ignores:
  // the overlay geometry isolates this element so no neighbour's edges come with it.
  const overlay = resources.createOverlayGeometry(geometryIndex)
  let edges: Float32Array | null = null
  if (overlay !== undefined) {
    const source = new EdgesGeometry(overlay, 20)
    edges = Float32Array.from(source.getAttribute('position').array)
    source.dispose()
    overlay.dispose()
  }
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

/**
 * Outlines for many elements as a few line batches (one draw call each):
 * each element's cached edges, placed by its world matrix, merged per storey
 * (`productStoreys`, the storey its meshes explode with). A storey moves as
 * one when exploded, so its batch takes the storey's offset as a translation
 * and the slider never rebuilds it.
 */
export function outlineBatches(model: Pick<LoadedIfc, 'snapshot' | 'instances' | 'levels'> & { renderResources: Resources }, instances: readonly ViewerInstance[]) {
  const storeys = productStoreys(model)
  const byStorey = new Map<number | null, { parts: [ViewerInstance, Float32Array][]; length: number }>()
  for (const item of instances) {
    const edges = geometryEdges(model.renderResources, item.geometryIndex)
    if (!edges?.length) continue
    const storey = storeys.get(item.expressID) ?? null
    const batch = byStorey.get(storey) ?? byStorey.set(storey, { parts: [], length: 0 }).get(storey)!
    batch.parts.push([item, edges])
    batch.length += edges.length
  }
  const matrix = new Matrix4(), point = new Vector3()
  return [...byStorey].map(([storey, { parts, length }]) => {
    const positions = new Float32Array(length)
    let at = 0
    for (const [item, edges] of parts) {
      matrix.fromArray(model.renderResources.worldMatrices, item.instanceIndex * 16)
      for (let i = 0; i < edges.length; i += 3) {
        point.set(edges[i]!, edges[i + 1]!, edges[i + 2]!).applyMatrix4(matrix)
        positions[at++] = point.x; positions[at++] = point.y; positions[at++] = point.z
      }
    }
    return { storey, positions }
  })
}
