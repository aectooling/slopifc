// One engines.py sample of web-ifc in a fresh Node process.
// node engines_web.mjs PACKAGE_DIR JOB FILE WARM OUT
import { readFileSync, writeFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'

const [folder, job, file, warm, out] = process.argv.slice(2)
const web = await import(pathToFileURL(`${folder}/web-ifc-api-node.js`))
const { IfcAPI, IFCPRODUCT, LogLevel } = web.IfcAPI ? web : web.default
const api = new IfcAPI()
await api.Init(undefined, true)
api.SetLogLevel(LogLevel.LOG_LEVEL_OFF)

const read = (path) => new Uint8Array(readFileSync(path))
function open(bytes) {
  // It samples circles by count only: 18 segments is the 0.35 rad the others get.
  const model = api.OpenModel(bytes, { CIRCLE_SEGMENTS: 18 })
  if (model < 0) throw new Error('OpenModel failed')
  return model
}

function stream(model, use) {
  api.StreamAllMeshes(model, (mesh) => {
    for (let i = 0; i < mesh.geometries.size(); i++) {
      const placed = mesh.geometries.get(i)
      const geometry = api.GetGeometry(model, placed.geometryExpressID)
      use(mesh.expressID, placed.flatTransformation,
        api.GetVertexArray(geometry.GetVertexData(), geometry.GetVertexDataSize()),
        api.GetIndexArray(geometry.GetIndexData(), geometry.GetIndexDataSize()))
      geometry.delete()
    }
  })
}

const work = {
  open: (model) => model,
  products: (model) => api.GetLines(model, [...api.GetLineIDsWithType(model, IFCPRODUCT, true)])
    .map((line) => [api.GetNameFromTypeCode(line.type), line.GlobalId?.value ?? null, line.Name?.value ?? null]),
  geometry: (model) => {
    const found = new Set()
    let triangles = 0
    stream(model, (id, _, vertices, indices) => {
      if (indices.length) found.add(id)
      triangles += indices.length / 3
    })
    return { items: found.size, triangles }
  },
  check: (model) => {
    const rows = new Map()
    stream(model, (id, m, v, t) => {
      if (!t.length) return
      const p = new Float64Array(v.length / 2)
      for (let i = 0, o = 0; i < v.length; i += 6, o += 3) { // x y z nx ny nz, Y up
        p[o] = m[0] * v[i] + m[4] * v[i + 1] + m[8] * v[i + 2] + m[12]
        p[o + 1] = -(m[2] * v[i] + m[6] * v[i + 1] + m[10] * v[i + 2] + m[14])
        p[o + 2] = m[1] * v[i] + m[5] * v[i + 1] + m[9] * v[i + 2] + m[13]
      }
      let row = rows.get(id)
      if (!row) rows.set(id, row = { n: 0, area: 0, lo: [1 / 0, 1 / 0, 1 / 0], hi: [-1 / 0, -1 / 0, -1 / 0] })
      for (let i = 0; i < t.length; i += 3) {
        for (let k = 0; k < 3; k++) for (let axis = 0; axis < 3; axis++) {
          const value = p[t[i + k] * 3 + axis]
          if (value < row.lo[axis]) row.lo[axis] = value
          if (value > row.hi[axis]) row.hi[axis] = value
        }
        const [a, b, c] = [t[i] * 3, t[i + 1] * 3, t[i + 2] * 3]
        const [ux, uy, uz] = [p[b] - p[a], p[b + 1] - p[a + 1], p[b + 2] - p[a + 2]]
        const [wx, wy, wz] = [p[c] - p[a], p[c + 1] - p[a + 1], p[c + 2] - p[a + 2]]
        row.area += Math.hypot(uy * wz - uz * wy, uz * wx - ux * wz, ux * wy - uy * wx) / 2
      }
      row.n += t.length / 3
    })
    let triangles = 0
    for (const row of rows.values()) triangles += row.n
    writeFileSync(out, JSON.stringify(Object.fromEntries([...rows].map(([id, r]) => [id, [r.n, r.area, ...r.lo, ...r.hi]]))))
    return { items: rows.size, triangles }
  },
}[job]

if (job !== 'check') work(open(read(warm)))
const source = read(file)
const cpu = process.cpuUsage(), start = performance.now()
const result = work(open(source))
const ms = performance.now() - start, used = process.cpuUsage(cpu)
const count = job === 'open' ? { items: api.GetAllLines(result).size() } : job === 'products' ? { items: result.length } : result
const line = { ms, cpu_ms: (used.user + used.system) / 1e3, ...count, peak_bytes: process.resourceUsage().maxRSS * 1024 }
process.stdout.write(`\n@@${JSON.stringify(line)}\n`, () => process.exit(0))
