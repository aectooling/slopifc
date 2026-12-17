import { writeFile } from 'node:fs/promises'
import { createSlopIfc } from '../../packages/wasm/dist/index.js'

const [output = 'new-project.ifc', schema = 'IFC4'] = process.argv.slice(2)
const runtime = await createSlopIfc()
const now = new Date()
const model = await runtime.createModel({ schema, timestamp: now.toISOString() })

try {
  const created = model.edit.bootstrap({
    projectName: 'Example project',
    lengthPrefix: 'milli',
    spatial: { site: 'Example site', building: 'Main building', storey: 'Ground floor' },
    ...(schema === 'IFC2X3' ? {
      owner: {
        person: 'Example author',
        organization: 'Example studio',
        application: 'Example IFC authoring',
        applicationIdentifier: 'example',
        applicationVersion: '1.0',
        timestamp: BigInt(Math.floor(now.getTime() / 1000)),
      },
    } : {}),
  })

  const { bytes, token } = model.edit.saveBuffered()
  try {
    await writeFile(output, bytes)
    model.edit.markSaved(token)
  } finally {
    model.edit.releaseSave(token)
  }
  console.log(`Wrote ${output} with project #${created.project} and storey #${created.spatial.storey}.`)
} finally {
  model.close()
}
