import { sceneTheme as theme } from './scene-theme'
import { Box3, BufferGeometry, EdgesGeometry, Float32BufferAttribute, Group, Matrix4, Vector3, type Plane } from 'three'
import { LineMaterial } from 'three/examples/jsm/lines/LineMaterial.js'
import { LineSegments2 } from 'three/examples/jsm/lines/LineSegments2.js'
import { LineSegmentsGeometry } from 'three/examples/jsm/lines/LineSegmentsGeometry.js'
import type { IfcModelSession, IfcRenderData, IfcViewGeometryOptions } from '@aectooling/slopifc-wasm'
import type { LoadedIfc, ViewerWorldOffset } from '../types'
import { createTightGeometry, rootTransformFromRenderData } from './batched-mesh-groups'
import { VIEWER_SNAPSHOT_OPTIONS } from './load-ifc'
import type { CompareProductRow, CompareSide } from './compare-run'

export const GHOST_PRODUCT_CAP = 2_000
export const GHOST_TRIANGLE_CAP = 100_000
type GhostKind = 'removed' | 'modifiedBefore'
export type GhostSelection = { ids: Map<number, GhostKind>; capped: boolean }

/**
 * The Before model of a fresh two-model comparison: the scene draws only its
 * removed products, as dashed outlines over After. A stale result, one whose
 * After model was closed, an exploded view (which draws no outlines) or an
 * unticked Removed ghost draws every open model again.
 */
export function outlinedBeforeModel(
  compare: { active: boolean; phase: string; stale: string; showRemovedGhost: boolean; from?: CompareSide; to?: CompareSide },
  models: readonly { id: string; visible: boolean }[],
  exploded = false,
): string | undefined {
  const { active, phase, stale, showRemovedGhost, from, to } = compare
  if (!active || phase !== 'ready' || stale || !showRemovedGhost || from?.kind !== 'model' || to?.kind !== 'model' || from.modelId === to.modelId) return undefined
  if (exploded) return undefined
  return models.some(entry => entry.id === to.modelId) ? from.modelId : undefined
}

export function selectGhosts(
  rows: Iterable<Pick<CompareProductRow, 'from' | 'status' | 'categories'>>,
  removed: boolean,
  modified: boolean,
  cap = GHOST_PRODUCT_CAP,
  truncated = false,
): GhostSelection {
  const ids = new Map<number, GhostKind>()
  if (!removed && !modified) return { ids, capped: false }
  for (const row of rows) {
    const kind = removed && row.status === 'removed' ? 'removed'
      : modified && row.status === 'changed' && row.categories.some(c => c === 'placement' || c === 'representation') ? 'modifiedBefore' : undefined
    if (!kind || !row.from) continue
    const id = Number(row.from.id)
    if (!Number.isSafeInteger(id) || ids.has(id)) continue
    if (ids.size === cap) return { ids, capped: true }
    ids.set(id, kind)
  }
  return { ids, capped: truncated }
}

interface GhostSource {
  count: number
  id(index: number): number
  triangles(index: number): number
  geometry(index: number): BufferGeometry | undefined
  matrix(index: number, out: Matrix4): Matrix4
}

function preparedSource(data: IfcRenderData, offset: ViewerWorldOffset): GhostSource {
  const root = new Matrix4().makeTranslation(...offset).multiply(rootTransformFromRenderData(data))
  const geometryIndex = (i: number) => data.instances.geometryIndices[i]!
  return {
    count: data.instances.count,
    id: i => Number(data.entities.expressIDs[data.instances.entityIndices[i]!]),
    triangles: i => data.geometries.indexCounts[geometryIndex(i)]! / 3,
    geometry: i => createTightGeometry(data, geometryIndex(i), true),
    matrix: (i, out) => out.fromArray(data.instances.matrices, i * 16).premultiply(root),
  }
}

type GhostRequest = {
  from: CompareSide; before?: LoadedIfc; after?: LoadedIfc; secondModel: boolean
  revision?: string; offset: ViewerWorldOffset; selection: GhostSelection; signal: AbortSignal
  openFile(file: File, signal: AbortSignal): Promise<Pick<IfcModelSession, 'prepareEditedGeometry' | 'dispose'>>
}

export async function loadGhostSource({ from, before, after, secondModel, revision, offset, selection, openFile, signal }: GhostRequest): Promise<GhostSource> {
  const origin = (after?.sceneRenderData ?? after?.snapshot.renderData)?.modelOrigin
  const options: IfcViewGeometryOptions = {
    expressIDs: [...selection.ids.keys()], includeNormals: false, maxRequestBytes: 32 * 1024 * 1024,
    scopes: [...VIEWER_SNAPSHOT_OPTIONS.render.scopes],
    modelOrigin: origin,
  }
  if (from.kind === 'file') {
    const session = await openFile(from.file, signal)
    const close = () => session.dispose()
    signal.addEventListener('abort', close, { once: true })
    try {
      signal.throwIfAborted()
      return preparedSource((await session.prepareEditedGeometry(options)).renderData, offset)
    } finally {
      signal.removeEventListener('abort', close)
      session.dispose()
    }
  }
  if (!before) throw new Error('The Before model was closed.')
  // Reuse workspace geometry only when it is current, undisposed, and matches the compared revision.
  if (
    secondModel
    && (!before.sceneStatus || before.sceneStatus.kind === 'current')
    && !before.renderResources.disposed
    && String(before.sceneStatus?.revision ?? 0) === revision
  ) {
    const { instances, renderResources } = before
    const beforeRenderData = before.sceneRenderData ?? before.snapshot.renderData
    return {
      count: instances.length,
      id: i => instances[i]!.expressID,
      triangles: i => {
        const geomIndex = instances[i]!.geometryIndex
        return (renderResources.geometries[geomIndex]?.drawRange.count ?? beforeRenderData?.geometries.indexCounts[geomIndex] ?? 0) / 3
      },
      geometry: i => renderResources.disposed ? undefined : renderResources.createOverlayGeometry(instances[i]!.geometryIndex),
      matrix: (i, out) => out.fromArray(renderResources.worldMatrices, instances[i]!.instanceIndex * 16),
    }
  }
  const result = await before.session.prepareViewGeometry(from.at, options)
  if (revision !== undefined && String(result.revision) !== revision) throw new Error('The Before revision changed. Refresh Compare to show its geometry.')
  return preparedSource(result.renderData, offset)
}

function makeLayer(kind: GhostKind, vertices: number[]) {
  const surface = new BufferGeometry()
  surface.setAttribute('position', new Float32BufferAttribute(vertices, 3))
  const edges = new EdgesGeometry(surface, 20)
  const geometry = new LineSegmentsGeometry().fromEdgesGeometry(edges)
  surface.dispose()
  edges.dispose()
  const material = new LineMaterial({
    color: theme.ink, linewidth: theme.stroke, dashed: true, dashSize: theme.compare.dash, gapSize: theme.compare.gap,
    transparent: true, depthTest: false, depthWrite: false, toneMapped: false,
  })
  const line = new LineSegments2(geometry, material)
  line.computeLineDistances()
  line.name = `compare-ghost-${kind}`
  line.renderOrder = 100
  line.raycast = () => {}
  return line
}

/** Admit complete products before allocating triangle or edge buffers. */
export function buildGhostOverlay(source: GhostSource, selection: GhostSelection, triangleCap = GHOST_TRIANGLE_CAP) {
  const counts = new Map<number, number>()
  for (let i = 0; i < source.count; i++) {
    const id = source.id(i)
    if (selection.ids.has(id)) counts.set(id, (counts.get(id) ?? 0) + source.triangles(i))
  }
  let remaining = triangleCap, capped = selection.capped
  for (const id of selection.ids.keys()) {
    const count = counts.get(id)
    if (count === undefined) continue
    if (count > remaining) { counts.delete(id); capped = true }
    else remaining -= count
  }
  const bounds = new Map<number, Box3>()
  const vertices = { removed: [] as number[], modifiedBefore: [] as number[] }
  const matrix = new Matrix4(), point = new Vector3()
  for (let i = 0; i < source.count; i++) {
    const id = source.id(i)
    if (!counts.get(id)) continue
    const geometry = source.geometry(i)
    if (!geometry) continue
    try {
      source.matrix(i, matrix)
      const indices = geometry.index, positions = geometry.getAttribute('position')
      if (!positions || !indices?.count) continue
      const target = vertices[selection.ids.get(id)!]
      const box = bounds.get(id) ?? new Box3()
      for (let j = 0; j < indices.count; j++) {
        point.fromBufferAttribute(positions, indices.getX(j)).applyMatrix4(matrix)
        target.push(point.x, point.y, point.z)
        box.expandByPoint(point)
      }
      bounds.set(id, box)
    } finally { geometry.dispose() }
  }
  const group = new Group()
  const layers: ReturnType<typeof makeLayer>[] = []
  try {
    for (const kind of ['removed', 'modifiedBefore'] as const) {
      if (vertices[kind].length) layers.push(makeLayer(kind, vertices[kind]))
    }
  } catch (error) {
    for (const line of layers) {
      line.geometry.dispose(); line.material.dispose()
    }
    throw error
  }
  for (const line of layers) group.add(line)
  return {
    group, bounds, capped,
    style(planes: Plane[], width: number, height: number) {
      for (const line of layers) {
        line.material.resolution.set(width, height)
        line.material.clippingPlanes = planes
        line.material.clipping = planes.length > 0
      }
    },
    dispose() {
      group.clear()
      for (const line of layers) {
        line.geometry.dispose(); line.material.dispose()
      }
    },
  }
}
