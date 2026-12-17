/** Local, headless 260-wall timing comparison. Run: bun scripts/bench-named-edit.ts */
import { readFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'
import { createSlopIfc } from '../src/index.js'

const baseline = process.argv[2]
const entry = baseline ? pathToFileURL(baseline.replaceAll('\\', '/') + '/dist/index.js') : undefined
const factory: typeof createSlopIfc = entry ? (await import(entry.href)).createSlopIfc : createSlopIfc
const runtime = await factory({ wasmBinary: readFileSync(entry ? new URL('slopifc.wasm', entry) : new URL('../dist/slopifc.wasm', import.meta.url)) })
const bytes = readFileSync(new URL('../../../samples/2026_BIMprojects/model_0_arc.ifc', import.meta.url))
const results = []
for (let run = 0; run < 3; run++) {
  for (const mode of ['named', 'indexed'] as const) {
    const model = await runtime.open(bytes)
    try {
      const ids = [...model.getEntities().byType('IfcWall', { includeSubtypes: true })].map(w => w.getExpressID())
      if (ids.length !== 260) throw new Error(`Expected 260 walls, got ${ids.length}`)
      const start = performance.now()
      let lookupMs = 0
      if (mode === 'named') {
        if (baseline) model.edit.setProperty(ids[0]!, 'Pset_WallCommon', 'LoadBearing', true, { products: ids })
        else model.edit.setProperty({ products: ids }, 'Pset_WallCommon', 'LoadBearing', true)
      }
      else {
        const found = baseline ? ids.map(id => model.findPropertyByName(id, 'Pset_WallCommon', 'LoadBearing')) : model.findPropertiesByName(ids, 'Pset_WallCommon', 'LoadBearing')
        lookupMs = performance.now() - start
        const groups = new Map<string, { products: bigint[]; propertySet: bigint; property: bigint }>()
        found.forEach((f, i) => {
          if (!f) throw new Error(`Missing LoadBearing on ${ids[i]}`)
          const key = `${f.propertySet}:${f.property}`
          const group = groups.get(key) ?? { products: [], propertySet: f.propertySet, property: f.property }
          group.products.push(ids[i]!); groups.set(key, group)
        })
        model.edit.setPropertyValues([...groups.values()].map(group => ({ ...group, value: { kind: 'typed', name: 'IFCBOOLEAN', value: { kind: 'boolean', value: true } } })))
      }
      results.push({ run, mode, walls: ids.length, lookupMs, totalMs: performance.now() - start })
    } finally { model.close() }
  }
}
console.log(JSON.stringify(results, null, 2))
