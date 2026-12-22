import * as THREE from 'three'

import {
  INSTANCE_FLAG_HIDDEN,
  INSTANCE_FLAG_MIRRORED,
  INSTANCE_FLAG_NO_INSTANCING
} from '../abi/constants.js'
import type { IfcRenderData } from '../tables/render-data.js'
import type { CreateThreeSceneOptions } from './create-scene.types.js'

export type { CreateThreeSceneOptions } from './create-scene.types.js'

const FALLBACK_BATCH_FLAGS =
  INSTANCE_FLAG_MIRRORED | INSTANCE_FLAG_NO_INSTANCING

function defaultMaterial(
  materialIndex: number,
  renderData: IfcRenderData,
) {
  const offset = materialIndex * 4
  const alpha = renderData.materials.rgba[offset + 3] ?? 1
  const material = new THREE.MeshStandardMaterial({
    color: new THREE.Color(
      renderData.materials.rgba[offset] ?? 1,
      renderData.materials.rgba[offset + 1] ?? 1,
      renderData.materials.rgba[offset + 2] ?? 1,
    ),
    opacity: alpha,
    transparent: alpha < 1,
    flatShading: renderData.vertexStride === 3,
  })
  const name = renderData.materials.name(materialIndex)
  if (name !== undefined) material.name = name
  return material
}

function createGeometryWrappers(renderData: IfcRenderData) {
  const vertexBuffers = renderData.vertexChunks.map(
    (chunk) => new THREE.InterleavedBuffer(chunk, renderData.vertexStride),
  )
  const indexBuffers = renderData.indexChunks.map(
    (chunk) => new THREE.BufferAttribute(chunk, 1),
  )

  return Array.from({ length: renderData.geometries.count }, (_, geometryIndex) => {
    const geometry = new THREE.BufferGeometry()
    const vertexChunkIndex = renderData.geometries.vertexChunkIndices[geometryIndex] ?? 0
    const indexChunkIndex = renderData.geometries.indexChunkIndices[geometryIndex] ?? 0
    const vertices = vertexBuffers[vertexChunkIndex]
    const index = indexBuffers[indexChunkIndex]
    if (vertices === undefined || index === undefined) return geometry
    const position = new THREE.InterleavedBufferAttribute(vertices, 3, 0)
    geometry.setAttribute('position', position)
    if (renderData.vertexStride === 6) {
      geometry.setAttribute(
        'normal',
        new THREE.InterleavedBufferAttribute(vertices, 3, 3),
      )
    }
    geometry.setIndex(index)
    geometry.setDrawRange(
      renderData.geometries.indexOffsets[geometryIndex] ?? 0,
      renderData.geometries.indexCounts[geometryIndex] ?? 0,
    )

    const bounds = renderData.geometries.bounds
    if (bounds !== undefined) {
      const offset = geometryIndex * 6
      geometry.boundingBox = new THREE.Box3(
        new THREE.Vector3(
          bounds[offset] ?? 0,
          bounds[offset + 1] ?? 0,
          bounds[offset + 2] ?? 0,
        ),
        new THREE.Vector3(
          bounds[offset + 3] ?? 0,
          bounds[offset + 4] ?? 0,
          bounds[offset + 5] ?? 0,
        ),
      )
      geometry.boundingSphere = geometry.boundingBox.getBoundingSphere(
        new THREE.Sphere(),
      )
    }
    return geometry
  })
}

function applyRootTransform(
  group: THREE.Group,
  renderData: IfcRenderData,
) {
  const worldFromModel = new THREE.Matrix4().fromArray(
    renderData.worldFromModel,
  )
  const zUpToYUp = new THREE.Matrix4().makeRotationX(-Math.PI / 2)
  group.matrix.multiplyMatrices(zUpToYUp, worldFromModel)
  group.matrixAutoUpdate = false
  group.matrixWorldNeedsUpdate = true
}

/**
 * Wrap sealed render data in Three.js objects without copying chunked
 * vertex/index arrays or per-batch instance matrices.
 */
export function createThreeScene(
  renderData: IfcRenderData,
  options: CreateThreeSceneOptions = {},
) {
  const includeUserData = options.includeUserData ?? true
  const geometries = createGeometryWrappers(renderData)
  const materials = Array.from(
    { length: renderData.materials.count },
    (_, materialIndex) =>
      options.materialFactory?.(materialIndex, renderData) ??
      defaultMaterial(materialIndex, renderData),
  )
  const group = new THREE.Group()
  applyRootTransform(group, renderData)

  const objects: THREE.Object3D[] = []
  const locations = new WeakMap<
    THREE.Object3D,
    {
      readonly instanceOffset: number
      readonly instanceCount: number
      /** Present for an ordinary Mesh representing one fallback instance. */
      readonly instanceIndex?: number
    }
  >()

  for (let batchIndex = 0; batchIndex < renderData.batches.count; batchIndex += 1) {
    const flags = renderData.batches.flags[batchIndex] ?? 0
    if ((flags & INSTANCE_FLAG_HIDDEN) !== 0) continue

    const geometryIndex = renderData.batches.geometryIndices[batchIndex] ?? 0
    const materialIndex = renderData.batches.materialIndices[batchIndex] ?? 0
    const instanceOffset = renderData.batches.instanceOffsets[batchIndex] ?? 0
    const instanceCount = renderData.batches.instanceCounts[batchIndex] ?? 0
    const geometry = geometries[geometryIndex]
    const material = materials[materialIndex]
    if (geometry === undefined || material === undefined) continue

    if ((flags & FALLBACK_BATCH_FLAGS) !== 0) {
      for (let localIndex = 0; localIndex < instanceCount; localIndex += 1) {
        const instanceIndex = instanceOffset + localIndex
        const mesh = new THREE.Mesh(geometry, material)
        mesh.matrix.fromArray(renderData.instances.matrices, instanceIndex * 16)
        mesh.matrixAutoUpdate = false
        mesh.matrixWorldNeedsUpdate = true
        locations.set(mesh, { instanceOffset, instanceCount, instanceIndex })
        if (includeUserData) {
          mesh.userData.ifcBatchIndex = batchIndex
          mesh.userData.ifcInstanceOffset = instanceIndex
        }
        objects.push(mesh)
        group.add(mesh)
      }
      continue
    }

    const mesh = new THREE.InstancedMesh(geometry, material, instanceCount)
    const firstMatrixElement = instanceOffset * 16
    const matrices = renderData.instances.matrices.subarray(
      firstMatrixElement,
      firstMatrixElement + instanceCount * 16,
    )
    mesh.instanceMatrix = new THREE.InstancedBufferAttribute(matrices, 16)
    locations.set(mesh, { instanceOffset, instanceCount })
    if (includeUserData) {
      mesh.userData.ifcBatchIndex = batchIndex
      mesh.userData.ifcInstanceOffset = instanceOffset
    }
    objects.push(mesh)
    group.add(mesh)
  }

  let disposed = false
  const readonlyObjects: readonly THREE.Object3D[] = Object.freeze(objects)

  const instanceIndexForIntersection = (
    intersection: THREE.Intersection,
  ) => {
    if (disposed) return undefined
    const location = locations.get(intersection.object)
    if (location === undefined) return undefined
    if (location.instanceIndex !== undefined) return location.instanceIndex
    const instanceId = intersection.instanceId
    if (
      instanceId === undefined ||
      !Number.isInteger(instanceId) ||
      instanceId < 0 ||
      instanceId >= location.instanceCount
    ) {
      return undefined
    }
    return location.instanceOffset + instanceId
  }

  const scene = {
    group,
    objects: readonlyObjects,
    get isDisposed() {
      return disposed
    },
    entityIndexForIntersection(intersection: THREE.Intersection) {
      const instanceIndex = instanceIndexForIntersection(intersection)
      return instanceIndex === undefined
        ? undefined
        : renderData.instances.entityIndices[instanceIndex]
    },
    expressIDForIntersection(intersection: THREE.Intersection) {
      const entityIndex = scene.entityIndexForIntersection(intersection)
      return entityIndex === undefined
        ? undefined
        : renderData.entities.expressIDs[entityIndex]
    },
    dispose() {
      if (disposed) return
      disposed = true
      group.clear()
      for (const object of objects) {
        if (object instanceof THREE.InstancedMesh) object.dispose()
      }
      for (const geometry of geometries) geometry.dispose()
      for (const material of new Set(materials)) material.dispose()
    },
    [Symbol.dispose]() {
      scene.dispose()
    },
  }
  return scene
}

/**
 * Three.js wrappers around a prepared model's render data.
 *
 * The scene owns only Three.js objects and GPU resources — never WASM memory —
 * so it must be disposed before the prepared model it was built from.
 */
export type IfcThreeScene = ReturnType<typeof createThreeScene>
