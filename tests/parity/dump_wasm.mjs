// Dump IFC files through the built WASM package, in Node.
import { readFileSync } from 'node:fs'
import { createSlopIfc } from '../../packages/wasm/dist/index.js'

const runtime = await createSlopIfc()

async function withModel(path, read) {
  const model = await runtime.open(readFileSync(path))
  try { return await read(model) } finally { model.close() }
}

// Preparing seals a model, so each geometry mode opens its own.
const geometry = (path, options) => withModel(path, async model => {
  const prepared = await model.prepare(options)
  const r = prepared.renderData
  const instances = []
  for (let i = 0; i < r.instances.count; i++) {
    const g = r.instances.geometryIndices[i]
    const first = r.geometries.vertexOffsets[g]
    const start = r.geometries.indexOffsets[g]
    const vertices = r.vertexChunks[r.geometries.vertexChunkIndices[g]]
    const positions = []
    for (let v = first; v < first + r.geometries.vertexCounts[g]; v++) {
      positions.push(...vertices.subarray(v * r.vertexStride, v * r.vertexStride + 3))
    }
    instances.push({
      product: String(r.entities.expressIDs[r.instances.entityIndices[i]]),
      reflected: (r.instances.flags[i] & 1) === 1,
      matrix: [...r.instances.matrices.subarray(16 * i, 16 * i + 16)],
      positions,
      triangles: Array.from(r.indexChunks[r.geometries.indexChunkIndices[g]]
        .subarray(start, start + r.geometries.indexCounts[g]), index => index - first),
    })
  }
  const result = { model_origin: [...r.modelOrigin], world_from_model: [...r.worldFromModel], instances }
  prepared.dispose()
  return result
})

const dump = async path => ({
  ...await withModel(path, model => {
    const entities = model.getEntities()
    const types = {}
    for (let i = 0; i < model.getEntitySlotCount(); i++) {
      const type = entities.at(i).getTypeName()
      types[type] = (types[type] ?? 0) + 1
    }
    const products = {}
    for (const e of entities.byType('IfcProduct', { includeSubtypes: true })) {
      products[String(e.getExpressID())] = {
        type: e.getTypeName(), guid: e.getString('GlobalId') ?? null, name: e.getString('Name') ?? null,
      }
    }
    return { schema: model.getSchema(), count: model.getEntityCount(), types, products }
  }),
  geometry: {
    default: await geometry(path),
    'as-placed': await geometry(path, { render: { coordinateToOrigin: false } }),
    'to-origin': await geometry(path, { render: { coordinateToOrigin: true } }),
  },
})

const dumps = []
for (const path of process.argv.slice(2)) dumps.push(await dump(path))
console.log(JSON.stringify(dumps))
