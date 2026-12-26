// 4. Draw: a floor plan as SVG. Every shape becomes triangles; where they cross a level plane there is a line.
import { readFileSync, writeFileSync } from 'node:fs'
import { createSlopIfc } from '@aectooling/slopifc-wasm'

const LEVEL = 1.2, SCALE = 100 // metres above the floor, pixels per metre
const model = await (await createSlopIfc()).open(readFileSync('house-2.ifc'))
const { geometries, instances, vertexChunks, indexChunks, vertexStride } = (await model.prepare({ render: { coordinateToOrigin: false } })).renderData!
const lines: string[] = []
instances.geometryIndices.forEach((shape, i) => {
  // One shape can stand in many places: a matrix of 16 numbers for each.
  const m = instances.matrices.subarray(16 * i, 16 * i + 16)
  const vertices = vertexChunks[geometries.vertexChunkIndices[shape]], indices = indexChunks[geometries.indexChunkIndices[shape]]
  const corner = (at: number) => {
    const v = indices[geometries.indexOffsets[shape] + at] * vertexStride
    return [0, 1, 2].map(k => m[k] * vertices[v] + m[k + 4] * vertices[v + 1] + m[k + 8] * vertices[v + 2] + m[k + 12])
  }
  for (let t = 0; t < geometries.indexCounts[shape]; t += 3) {
    const corners = [corner(t), corner(t + 1), corner(t + 2)]
    const cut = corners.flatMap((p, k) => {
      const q = corners[(k + 1) % 3], along = (LEVEL - p[2]) / (q[2] - p[2])
      return p[2] > LEVEL !== q[2] > LEVEL ? [p[0] + along * (q[0] - p[0]), -(p[1] + along * (q[1] - p[1]))] : []
    }).map(v => (v * SCALE).toFixed(2))
    if (cut.length) lines.push(`M${cut[0]} ${cut[1]}L${cut[2]} ${cut[3]}`)
  }
})
writeFileSync('plan.svg', `<svg xmlns="http://www.w3.org/2000/svg" viewBox="-60 -560 920 620"><path d="${lines.join('')}" fill="none" stroke="#222" stroke-width="2"/></svg>`)
console.log(`plan.svg, ${lines.length} lines`)
model.close()
