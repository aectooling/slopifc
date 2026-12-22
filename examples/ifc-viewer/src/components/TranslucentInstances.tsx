import { useEffect, useLayoutEffect, useMemo, useState } from 'react'
import { BatchedMesh, Color, DoubleSide, Matrix4, MeshBasicMaterial, SRGBColorSpace, type Plane } from 'three'
import { sceneTheme as theme } from '../lib/scene-theme'
import type { LoadedIfc, ViewerInstance } from '../types'

/** Keep opaque slots in the depth buffer even when they share an IFC
 * material with ghost slots. The originals remain available to the picker.
 * One BatchedMesh draws every ghost in a single multi-draw call: a mesh per
 * geometry cost thousands of draw calls on large models. */
export default function TranslucentInstances({ model, instances, offsets, planes, glass = false }: {
  model: LoadedIfc
  instances: readonly ViewerInstance[]
  offsets: ReadonlyMap<number, number>
  planes: Plane[]
  glass?: boolean
}) {
  const resources = model.renderResources
  const data = model.sceneRenderData ?? model.snapshot.renderData
  const material = useMemo(() => new MeshBasicMaterial({
    color: glass ? theme.paper : theme.ghost, opacity: glass ? theme.compare.glassOpacity : theme.ghostOpacity,
    transparent: true, side: DoubleSide, depthWrite: false, toneMapped: false,
    // A veil without depth writes needs no back-then-front pass.
    forceSinglePass: true,
  }), [glass])
  useLayoutEffect(() => {
    material.clippingPlanes = planes
    material.needsUpdate = true
  }, [material, planes])
  // The mesh is built in the effect that disposes it, so the two pair up: StrictMode's
  // dev remount disposes one mesh and builds the next, never rendering a disposed one (#533).
  const [mesh, setMesh] = useState<BatchedMesh | null>(null)
  useLayoutEffect(() => {
    // Static opaque chunks draw their own zero-copy ghost veil in ViewerRenderResources.
    const activeInstances = glass
      ? instances
      : instances.filter((item) => !resources.hasStaticGhostSupport(item.instanceIndex))
    if (activeInstances.length === 0) {
      setMesh(null)
      return
    }
    const geometries = new Map<number, ReturnType<typeof resources.tightGeometry>>()
    for (const item of activeInstances) {
      if (geometries.has(item.geometryIndex)) continue
      const geometry = resources.tightGeometry(item.geometryIndex)
      if (geometry.index?.count) geometries.set(item.geometryIndex, geometry)
      else geometry.dispose()
    }
    let vertices = 0, indices = 0
    for (const geometry of geometries.values()) {
      vertices += geometry.getAttribute('position').count
      indices += geometry.index!.count
    }
    const mesh = new BatchedMesh(activeInstances.length, Math.max(1, vertices), Math.max(1, indices), material)
    const ids = new Map<number, number>()
    for (const [index, geometry] of geometries) {
      ids.set(index, mesh.addGeometry(geometry))
      geometry.dispose()
    }
    const matrix = new Matrix4(), color = new Color(), canvas = new Color(theme.canvas)
    for (const item of activeInstances) {
      const geometryId = ids.get(item.geometryIndex)
      if (geometryId === undefined) continue
      const id = mesh.addInstance(geometryId)
      matrix.fromArray(resources.worldMatrices, item.instanceIndex * 16)
      matrix.elements[13] += offsets.get(item.expressID) ?? 0
      mesh.setMatrixAt(id, matrix)
      // Ghosts take the material colour as is; glass recedes each IFC colour to grey.
      color.setScalar(1)
      if (glass && data) {
        const mo = (data.instances.materialIndices[item.instanceIndex] ?? 0) * 4
        color.setRGB(
          data.materials.rgba[mo] ?? 1,
          data.materials.rgba[mo + 1] ?? 1,
          data.materials.rgba[mo + 2] ?? 1,
          SRGBColorSpace,
        )
        color.setScalar(0.2126 * color.r + 0.7152 * color.g + 0.0722 * color.b).lerp(canvas, theme.compare.recede)
      }
      mesh.setColorAt(id, color)
    }
    mesh.computeBoundingBox()
    mesh.computeBoundingSphere()
    // One flat veil colour needs no per-frame depth sort of every instance.
    mesh.sortObjects = false
    mesh.raycast = () => {}
    setMesh(mesh)
    return () => { mesh.dispose() }
  }, [data, glass, instances, material, offsets, resources])
  useEffect(() => () => material.dispose(), [material])
  return mesh && <primitive object={mesh} dispose={null} />
}
