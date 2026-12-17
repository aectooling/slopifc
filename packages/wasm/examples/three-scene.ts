/**
 * Compile-only example: the Three.js adapter and the picking path.
 *
 * Type-checked, never executed. It also pins the documented disposal order:
 * the scene goes first, the prepared model second.
 */
import type * as THREE from 'three'

import { createSlopIfc } from '../src/index.js'
import { createThreeScene } from '../src/three/index.js'

export async function loadModel(
  file: File,
  parent: THREE.Object3D,
): Promise<() => void> {
  const runtime = await createSlopIfc()
  const model = await runtime.open(file)

  const prepared = await model.prepare({
    render: { subtractOpenings: true, coordinateToOrigin: true },
    metadata: {
      entityTypes: ['IFCPRODUCT'],
      includeSubtypes: true,
      attributes: ['GlobalId', 'Name'],
    },
  })

  const renderData = prepared.renderData
  if (renderData === undefined) {
    prepared.dispose()
    throw new Error('render data was not prepared')
  }

  const scene = createThreeScene(renderData, { includeUserData: true })
  parent.add(scene.group)

  return () => {
    // GPU wrappers first, then the WASM-backed views they point at.
    parent.remove(scene.group)
    scene.dispose()
    prepared.dispose()
  }
}

export function describePick(
  intersection: THREE.Intersection,
  scene: ReturnType<typeof createThreeScene>,
  model: Awaited<ReturnType<Awaited<ReturnType<typeof createSlopIfc>>['open']>>,
): string | undefined {
  const entityIndex = scene.entityIndexForIntersection(intersection)
  if (entityIndex === undefined) return undefined

  const entity = model.getEntities().at(entityIndex)
  if (entity === undefined) return undefined
  return `${entity.getTypeName()} #${entity.getExpressID()} ${entity.getString('Name') ?? ''}`
}
