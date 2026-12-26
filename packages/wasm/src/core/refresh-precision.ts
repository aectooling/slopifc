import type { IfcRenderData } from '../tables/render-data.types.js'

// Like MeshSummary.ensureDistinctGap, bound the sweep even on a large
// constant-X face. Unknown separation means ordinary refresh for this mesh.
const comparisonLimit = 200_000

/** Reduce one immutable upload to absolute coordinate maxima and a local
 * perturbation radius. Only the four numbers survive the full preparation.
 * Leave the radius zero on degenerate or inconclusive geometry. */
function summarize(data: IfcRenderData, g: number, out: Float32Array) {
  const { geometries: table, vertexStride: stride } = data
  const v = data.vertexChunks[table.vertexChunkIndices[g]!]!
  const indices = data.indexChunks[table.indexChunkIndices[g]!]!
  const start = table.indexOffsets[g]!, end = start + table.indexCounts[g]!
  const first = table.vertexOffsets[g]!, count = table.vertexCounts[g]!
  if (!count || count > comparisonLimit || start === end) return
  const order = new Uint32Array(count)
  for (let i = 0; i < count; i++) {
    const p = (first + i) * stride
    order[i] = p
    for (let j = 0; j < 3; j++) out[j] = Math.max(out[j]!, Math.abs(v[p + j]!))
  }

  // Use the same origin as the rendered closed-volume test. A vertex
  // perturbation d changes each of these relative vectors by at most 2d.
  const origin = indices[start]! * stride
  let altitude = Infinity, volume6 = 0, squared = 0
  for (let i = start; i < end; i += 3) {
    const a = indices[i]! * stride, b = indices[i + 1]! * stride, c = indices[i + 2]! * stride
    const ux = v[b]! - v[a]!, uy = v[b + 1]! - v[a + 1]!, uz = v[b + 2]! - v[a + 2]!
    const vx = v[c]! - v[a]!, vy = v[c + 1]! - v[a + 1]!, vz = v[c + 2]! - v[a + 2]!
    const nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx
    const longest2 = Math.max(ux * ux + uy * uy + uz * uz, vx * vx + vy * vy + vz * vz,
      (ux - vx) ** 2 + (uy - vy) ** 2 + (uz - vz) ** 2)
    altitude = Math.min(altitude, Math.sqrt((nx * nx + ny * ny + nz * nz) / longest2))
    const x = v[a]! - v[origin]!, y = v[a + 1]! - v[origin + 1]!, z = v[a + 2]! - v[origin + 2]!
    volume6 += x * nx + y * ny + z * nz
    squared += x * x + y * y + z * z + (x + ux) ** 2 + (y + uy) ** 2 + (z + uz) ** 2
      + (x + vx) ** 2 + (y + vy) ** 2 + (z + vz) ** 2
  }
  // For d <= h/64, the relative cross-product error is bounded by
  // 4d/h + 4(d/h)^2 < sin(5°). Expanding the scalar triple products
  // bounds volume6 error by 8d times the sum of squared vector lengths.
  // Reserve roundoff for cancellation in the signed volume sum.
  const roundoff = (64 + 4 * (end - start)) * Number.EPSILON * Math.sqrt(squared)
  let radius = Math.min(altitude / 64, Math.abs(volume6) / (8 * squared) - roundoff)
  if (!(radius > 0)) return

  // Distinct positions need not share an edge. Skip coincident split-normal
  // vertices, and only compare pairs close enough to tighten the bound.
  order.sort((a, b) => v[a]! - v[b]! || v[a + 1]! - v[b + 1]! || v[a + 2]! - v[b + 2]!)
  let distinct = 0
  for (const p of order) {
    const prev = order[distinct - 1]
    if (prev === undefined || v[p] !== v[prev] || v[p + 1] !== v[prev + 1] || v[p + 2] !== v[prev + 2]) order[distinct++] = p
  }
  let comparisons = 0
  for (let i = 0; i < distinct; i++) {
    const a = order[i]!
    for (let j = i + 1; j < distinct; j++) {
      const b = order[j]!, x = v[b]! - v[a]!
      if (x >= 4 * radius) break
      if (++comparisons > comparisonLimit) return
      const y = v[b + 1]! - v[a + 1]!, z = v[b + 2]! - v[a + 2]!
      radius = Math.min(radius, Math.sqrt(x * x + y * y + z * z) / 4)
    }
  }
  if (Number.isFinite(radius)) out[3] = radius * (1 - 2 ** -23)
}

/** Inspect shared geometry once, before worker transfer or snapshot release. */
export function captureRefreshPrecision(data: IfcRenderData): Float32Array {
  const meshes = new Float32Array(4 * data.geometries.count)
  for (let g = 0; g < data.geometries.count; g++) summarize(data, g, meshes.subarray(4 * g, 4 * g + 4))
  const precision = new Float32Array(4 * data.instances.count)
  for (let i = 0; i < data.instances.count; i++) {
    const base = 4 * data.instances.geometryIndices[i]!
    for (let j = 0; j < 4; j++) precision[4 * i + j] = meshes[base + j]!
  }
  return precision
}
