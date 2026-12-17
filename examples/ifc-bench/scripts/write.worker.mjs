import { parentPort, workerData as job } from 'node:worker_threads'
import { closeSync, openSync, readFileSync, writeSync } from 'node:fs'
import { createRequire } from 'node:module'
import { createSlopIfc, IfcProductKind } from '../../../packages/wasm/dist/index.js'
import { entropy, extrusion, guid, mapPosition, mesh, position, productID, productName, rename, scaffold as s, spec } from './write-input.mjs'

const require = createRequire(import.meta.url)
const log = row => parentPort.postMessage(row)
const counters = { inputMs: 0, authorAndCommitMs: 0, instrumentedCommitMs: 0, ranges: [] }

function phase(bucket, work) {
  const start = performance.now()
  try { return work() }
  finally { counters[bucket] = (counters[bucket] ?? 0) + performance.now() - start }
}

function builder(work) {
  const result = phase('authorAndCommitMs', work)
  counters.instrumentedCommitMs += result.metrics.commitMs
  counters.ranges.push({ firstID: String(result.firstID), recordCount: result.recordCount, revision: String(result.revision), metrics: result.metrics })
  return result
}

function products(editor, items, start, count, perProduct = 1) {
  const input = phase('inputMs', () => ({
    kinds: new Uint8Array(count).fill(IfcProductKind.buildingElementProxy),
    placements: { positions: Float64Array.from(Array.from({ length: count }, (_, i) => position(start + i)).flat()) },
    containers: new BigUint64Array(count).fill(BigInt(s.storey)),
    bodyContext: s.body,
    ownerHistory: s.owner,
    items,
    itemOffsets: BigUint64Array.from({ length: count + 1 }, (_, i) => BigInt(Math.min(items.length, i * perProduct))),
    names: Array.from({ length: count }, (_, i) => productName(start + i)),
    randomBytes: entropy(100_000_000 + start * 2, count + 1),
  }))
  return builder(() => editor.addProducts(input, { measureTimings: true }))
}

function sweeps(editor, start, count) {
  const input = phase('inputMs', () => {
    const params = new Float64Array(count * 4)
    const directions = new Float64Array(count * 3)
    const depths = new Float64Array(count)
    for (let row = 0; row < count; row++) {
      const [width, height, depth] = extrusion(start + row)
      params.set([width, height], row * 4)
      directions[row * 3 + 2] = 1
      depths[row] = depth
    }
    return {
      kinds: new Uint8Array(count), profileKinds: new Uint8Array(count), profileParameters: params,
      placements: { positions: new Float64Array(count * 3) }, directions, depthsOrAngles: depths,
    }
  })
  return builder(() => editor.addSweptSolids(input, { measureTimings: true }))
}

function slopWork(model) {
  const editor = model.edit
  const operation = job.operation
  const count = job.count
  if (operation === 'rename') {
    const edits = phase('inputMs', () => Array.from({ length: count }, (_, i) => ({
      expressID: productID(i), attribute: 2, value: { kind: 'string', value: rename(i) },
    })))
    phase('authorAndCommitMs', () => editor.commit(edits))
  } else if (operation === 'pset') {
    const properties = phase('inputMs', () => spec.properties.map(([name, type, value]) => ({
      name, value: { kind: 'typed', name: type.toUpperCase(), value: {
        kind: { string: 'string', number: type === 'IfcInteger' ? 'integer' : 'real64', boolean: 'boolean' }[typeof value],
        value: type === 'IfcInteger' ? BigInt(value) : value,
      } },
    })))
    const targets = phase('inputMs', () => Array.from({ length: count }, (_, i) => productID(i)))
    phase('authorAndCommitMs', () => editor.addPropertySet({ products: targets, name: spec.psetName, properties, ownerHistory: s.owner, randomBytes: entropy(200_000_000, 2) }))
  } else if (operation === 'mesh') {
    for (let start = 0; start < count; start += spec.meshBatch) {
      const rows = Math.min(spec.meshBatch, count - start)
      const input = phase('inputMs', () => {
        const Float = job.width === 'f32' ? Float32Array : Float64Array
        const positions = new Float(rows * 502 * 3)
        const indices = new Uint32Array(rows * 1000 * 3)
        const offsets = new Uint32Array(rows * 2)
        for (let row = 0; row < rows; row++) {
          const data = mesh(start + row, job.width)
          positions.set(data.points.flat(), row * 502 * 3)
          indices.set(data.triangles.flat(), row * 1000 * 3)
          offsets.set([row * 502, row * 1000], row * 2)
        }
        return { positions, indices, offsets, closed: new Uint8Array(rows).fill(1) }
      })
      const { meshIDs } = builder(() => editor.addTriangleMeshes(input, { measureTimings: true }))
      products(editor, meshIDs, start, rows)
    }
  } else if (operation === 'extrusion') {
    for (let start = 0; start < count; start += spec.extrusionBatch) {
      const rows = Math.min(spec.extrusionBatch, count - start)
      const { solidIDs } = sweeps(editor, start, rows)
      products(editor, solidIDs, start, rows)
    }
  } else if (operation === 'mapped') {
    const { solidIDs } = sweeps(editor, 0, 1)
    const positions = phase('inputMs', () => {
      const column = new Float64Array(count * 3)
      for (let i = 0; i < count; i++) column[i * 3] = mapPosition(i)[0]
      return column
    })
    const maps = builder(() => editor.addMappedItems({ bodyContext: s.body, items: solidIDs, transforms: { positions } }, { measureTimings: true }))
    counters.representationMap = String(maps.representationMap)
    products(editor, maps.mappedItemIDs, 0, Math.ceil(count / spec.mappedPerProduct), spec.mappedPerProduct)
  }
}

const settings = { MEMORY_LIMIT: 2147483648 }
async function webWork(api, Web, model) {
  let next = api.GetMaxExpressID(model) + 1
  const first = next
  const ref = value => ({ type: Web.REF, value })
  const real = value => ({ type: Web.REAL, value, internalValue: String(value) })
  const int = value => ({ type: Web.INTEGER, value })
  const str = value => ({ type: Web.STRING, value })
  const en = value => ({ type: Web.ENUM, value })
  const refs = ids => ids.map(ref)
  const legacy = job.schema === 'IFC2X3'
  function add(type, ...args) {
    const ID = next++
    api.WriteRawLineData(model, { ID, type: Web[type], arguments: args })
    return ID
  }

  const point = xyz => add('IFCCARTESIANPOINT', xyz.map(real))
  const placement = xyz => add('IFCAXIS2PLACEMENT3D', ref(point(xyz)), null, null)
  const shape = (ids, type) => add('IFCSHAPEREPRESENTATION', ref(s.body), str('Body'), str(type), refs(ids))
  const memberIDs = []
  function product(index, items, type) {
    const local = add('IFCLOCALPLACEMENT', ref(s.storeyPlacement), ref(placement(position(index))))
    const definition = add('IFCPRODUCTDEFINITIONSHAPE', null, null, refs([shape(items, type)]))
    memberIDs.push(add('IFCBUILDINGELEMENTPROXY', str(guid(30_000_000 + index)), ref(s.owner),
      str(productName(index)), null, null, ref(local), ref(definition), null, en(legacy ? 'ELEMENT' : 'NOTDEFINED')))
  }
  const solid = index => {
    const [width, height, depth] = extrusion(index)
    const profile = add('IFCRECTANGLEPROFILEDEF', en('AREA'), null,
      legacy ? ref(add('IFCAXIS2PLACEMENT2D', ref(point([0, 0])), null)) : null, real(width), real(height))
    const z = add('IFCDIRECTION', [real(0), real(0), real(1)])
    return add('IFCEXTRUDEDAREASOLID', ref(profile), ref(s.position), ref(z), real(depth))
  }
  const brep = ({ points, triangles }) => {
    const ids = points.map(point)
    const faces = triangles.map(triangle => {
      const loop = add('IFCPOLYLOOP', refs(triangle.map(index => ids[index])))
      const bound = add('IFCFACEOUTERBOUND', ref(loop), en('T'))
      return add('IFCFACE', refs([bound]))
    })
    return add('IFCFACETEDBREP', ref(add('IFCCLOSEDSHELL', refs(faces))))
  }

  const count = job.count
  if (job.operation === 'rename') {
    const edits = phase('inputMs', () => Array.from({ length: count }, (_, i) => ({ id: productID(i), value: str(rename(i)) })))
    phase('authorAndCommitMs', () => {
      for (const { id, value } of edits) {
        const line = api.GetRawLineData(model, id)
        line.arguments[2] = value
        api.WriteRawLineData(model, line)
      }
    })
  } else if (job.operation === 'pset') {
    const ids = phase('inputMs', () => Array.from({ length: count }, (_, i) => productID(i)))
    phase('authorAndCommitMs', () => {
      // Use the generated high-level types here to preserve the SELECT wrapper.
      const properties = spec.properties.map(([name, type, value]) => {
        const entity = api.CreateIfcEntity(model, Web.IFCPROPERTYSINGLEVALUE,
          api.CreateIfcType(model, Web.IFCIDENTIFIER, name), null, api.CreateIfcType(model, Web[type.toUpperCase()], value), null)
        entity.expressID = next++
        api.WriteLine(model, entity)
        return entity.expressID
      })
      const set = add('IFCPROPERTYSET', str(guid(40_000_000)), ref(s.owner), str(spec.psetName), null, refs(properties))
      add('IFCRELDEFINESBYPROPERTIES', str(guid(40_000_001)), ref(s.owner), null, null, refs(ids), ref(set))
    })
  } else if (job.operation === 'mesh') {
    for (let index = 0; index < count; index++) {
      const data = phase('inputMs', () => mesh(index, job.width))
      phase('authorAndCommitMs', () => {
        const item = legacy ? brep(data) : add('IFCTRIANGULATEDFACESET',
          ref(add('IFCCARTESIANPOINTLIST3D', data.points.map(p => p.map(real)))),
          null, en('T'), data.triangles.map(triangle => triangle.map(n => int(n + 1))), null)
        product(index, [item], legacy ? 'Brep' : 'Tessellation')
      })
    }
  } else if (job.operation === 'extrusion') {
    phase('authorAndCommitMs', () => {
      for (let index = 0; index < count; index++) product(index, [solid(index)], 'SweptSolid')
    })
  } else if (job.operation === 'mapped') {
    phase('authorAndCommitMs', () => {
      const map = add('IFCREPRESENTATIONMAP', ref(s.position), ref(shape([solid(0)], 'SweptSolid')))
      counters.representationMap = map
      for (let start = 0; start < count; start += spec.mappedPerProduct) {
        const items = []
        for (let index = start; index < Math.min(count, start + spec.mappedPerProduct); index++) {
          const transform = add('IFCCARTESIANTRANSFORMATIONOPERATOR3D', null, null, ref(point(mapPosition(index))), real(1), null)
          items.push(add('IFCMAPPEDITEM', ref(map), ref(transform)))
        }
        product(start / spec.mappedPerProduct, items, 'MappedRepresentation')
      }
    })
  } else {
    phase('authorAndCommitMs', () => product(0, [brep({ points: spec.tetraPoints, triangles: spec.tetraFaces })], 'Brep'))
  }
  if (memberIDs.length) phase('authorAndCommitMs', () =>
    add('IFCRELCONTAINEDINSPATIALSTRUCTURE', str(guid(50_000_000)), ref(s.owner), null, null, refs(memberIDs), ref(s.storey)))
  counters.ranges.push({ firstID: first, recordCount: next - first })
}

async function run() {
  const start = performance.now()
  let model
  let dispose
  let save
  let engineBytes
  let engineVersion
  const source = phase('inputMs', () => readFileSync(job.input))
  try {
    if (job.engine === 'slopifc') {
      const runtime = await createSlopIfc({ wasmBinary: readFileSync(new URL('../../../packages/wasm/dist/slopifc.wasm', import.meta.url)), maximumMemoryPages: 65536 })
      engineVersion = runtime.version
      const open = performance.now()
      model = await runtime.open(source)
      counters.openMs = performance.now() - open
      dispose = () => model.close()
      engineBytes = () => model.getMemoryStats().wasmPagesCurrent * 65536
      save = emit => emit(model.edit.save())
      slopWork(model)
    } else {
      const Web = require('web-ifc')
      engineVersion = JSON.parse(readFileSync(new URL('../node_modules/web-ifc/package.json', import.meta.url))).version
      const api = new Web.IfcAPI()
      await api.Init()
      api.SetLogLevel(Web.LogLevel.LOG_LEVEL_OFF)
      model = phase('openMs', () => api.OpenModel(source, settings))
      if (model < 0) throw new Error('OpenModel refused the shared fixture')
      dispose = () => api.CloseModel(model)
      engineBytes = () => api.wasmModule.HEAPU8.buffer.byteLength
      save = emit => api.SaveModelToCallback(model, emit)
      await webWork(api, Web, model)
    }
    log({ phase: 'authored', engineVersion, ...counters, wasmRetainedBytes: engineBytes(), host: { ...process.memoryUsage(), peakRssBytes: process.resourceUsage().maxRSS * 1024 } })
    const output = openSync(job.output, 'w')
    const saveStart = performance.now()
    let firstChunkMs
    let bytes = 0
    let chunks = 0
    try {
      save(chunk => {
        firstChunkMs ??= performance.now() - saveStart
        for (let offset = 0; offset < chunk.length;) offset += writeSync(output, chunk, offset, chunk.length - offset)
        bytes += chunk.length
        chunks++
      })
    } finally { closeSync(output) }
    const saveMs = performance.now() - saveStart
    log({ phase: 'saved', engineVersion, saveMs, firstChunkMs, bytes, chunks, bytesPerSecond: bytes / (saveMs / 1000),
      wallMs: performance.now() - start, wasmRetainedBytes: engineBytes(), host: { ...process.memoryUsage(), peakRssBytes: process.resourceUsage().maxRSS * 1024 },
      outputMode: job.engine === 'slopifc' ? 'buffered' : 'callback' })
  } catch (error) {
    log({ phase: 'error', engineVersion, name: error.name, code: error.code, message: error.message, stack: error.stack, ...counters,
      wasmRetainedBytes: engineBytes?.(), host: { ...process.memoryUsage(), peakRssBytes: process.resourceUsage().maxRSS * 1024 } })
    process.exitCode = 1
  } finally { dispose?.() }
}

await run()
