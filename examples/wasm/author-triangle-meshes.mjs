import { writeFile } from 'node:fs/promises'
import { createSlopIfc } from '../../packages/wasm/dist/index.js'

const [output = 'triangle-meshes.ifc', schema = 'IFC4'] = process.argv.slice(2)
const runtime = await createSlopIfc()
const model = await runtime.createModel({ schema })

try {
  model.edit.bootstrap({
    projectName: 'Triangle mesh example',
    ...(schema === 'IFC2X3' ? {
      owner: {
        person: 'Example author',
        organization: 'Example studio',
        application: 'Triangle mesh example',
        applicationIdentifier: 'example-mesh',
        applicationVersion: '1.0',
        timestamp: 1_700_000_000n,
      },
    } : {}),
  })
  const { meshIDs } = model.edit.addTriangleMeshes({
    // A closed tetrahedron and an open mesh with two connected components.
    positions: Float32Array.of(
      0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1,
      2, 0, 0, 3, 0, 0, 2, 1, 0, 3, 1, 0, 4, 0, 0, 5, 0, 0, 4, 1, 0,
    ),
    indices: Uint32Array.of(0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3, 0, 1, 2, 1, 3, 2, 4, 5, 6),
    offsets: Uint32Array.of(0, 0, 4, 4),
    closed: Uint8Array.of(1, 0),
  })
  const { bytes, token } = model.edit.saveBuffered()
  try {
    await writeFile(output, bytes)
    model.edit.markSaved(token)
  } finally {
    model.edit.releaseSave(token)
  }
  console.log(`Wrote ${output} with geometry items ${Array.from(meshIDs, id => '#' + id).join(', ')}.`)
} finally {
  model.close()
}
