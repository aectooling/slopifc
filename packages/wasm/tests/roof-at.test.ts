import { readFileSync } from 'node:fs'
import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { expect, it } from 'vitest'
import { cloneOwnedRenderData } from '../src/snapshot/owned-snapshot.js'
import { createSlopIfc, IfcInvalidArgumentError, IfcInvalidStateError, roofAtGeometry, type IfcRenderData } from '../src/index.js'

const runtime = createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })

it.each([1, 1000])('samples both slopes, ridge, eaves and moved storey at %i units per metre', async units => {
  const model = await (await runtime).createModel({ schema: 'IFC4' })
  try {
    const edit = model.edit
    const { spatial } = edit.bootstrap({
      projectName: 'P', ...(units === 1000 ? { lengthPrefix: 'milli' } : {}),
      spatial: { site: 'S', building: 'B', storey: 'Ground' },
    })
    const storeyId = edit.createStorey({ buildingId: spatial!.building, name: 'Attic', elevation: 5.6 * units }).id
    const { roofId, slab1Id, slab2Id } = edit.createGableRoof({
      storeyId, name: 'Roof', ridgeStart: [-0.35 * units, 3.5 * units], ridgeEnd: [8.75 * units, 3.5 * units],
      span: 7.8 * units, eaveZ: 0.5 * units, thickness: 0.22 * units, pitchRadians: 40 * Math.PI / 180,
    })
    const grid = [-0.35, 5.95, 8.75].flatMap(x => [-0.4, 2.65, 3.5, 5, 7.4].map(y => [x, y] as const))
    const points = grid.map(([x, y]) => [x * units, y * units] as const)
    const check = (elevation: number, angle: number) => {
      const before = edit.getRevision()
      const hits = edit.roofAt({ roofId, points })
      expect(edit.getRevision()).toBe(before)
      for (const [i, [, y]] of grid.entries()) {
        const underside = elevation + 0.5 + (3.9 - Math.abs(y - 3.5)) * Math.tan(angle)
        expect(hits[i]?.slabId).toBe(y <= 3.5 ? slab1Id : slab2Id)
        expect(hits[i]!.underside / units).toBeCloseTo(underside, 5)
        expect(hits[i]!.top / units).toBeCloseTo(underside + 0.22 / Math.cos(angle), 5)
      }
      const [front, back] = edit.roofAt({ roofId: slab1Id, points: [points[1]!, points[3]!] })
      expect(front?.slabId).toBe(slab1Id)
      expect(front!.top / units).toBeCloseTo(hits[1]!.top / units, 5)
      expect(back).toBeNull()
    }
    check(5.6, 40 * Math.PI / 180)
    edit.updateStorey({ storeyId, elevation: 6.6 * units })
    edit.updateGableRoof({ roofId, pitchRadians: 50 * Math.PI / 180 })
    check(6.6, 50 * Math.PI / 180)
    expect(edit.roofAt({ roofId, points: [[0, -units], [9 * units, 3 * units]] })).toEqual([null, null])
    expect(edit.roofAt({ roofId, points: [] })).toEqual([])
    expect(() => edit.roofAt({ roofId: storeyId, points })).toThrow(IfcInvalidArgumentError)
    expect(() => edit.roofAt({ roofId, points: [[NaN, 0]] })).toThrow(IfcInvalidArgumentError)
  } finally { model.close() }
})

// A hand-written IFC, with a through-cut independent of any authoring recipe.
const cutRoof = `ISO-10303-21;
HEADER;
FILE_DESCRIPTION(('Pierced roof'),'2;1');
FILE_NAME('roof.ifc','2026-09-06',('A'),('B'),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCDIRECTION((0.,0.,1.));
#2=IFCCARTESIANPOINT((10.,-2.,7.));
#3=IFCAXIS2PLACEMENT3D(#2,$,$);
#4=IFCLOCALPLACEMENT($,#3);
#5=IFCCARTESIANPOINT((0.,0.,0.));
#6=IFCAXIS2PLACEMENT3D(#5,$,$);
#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,6.,4.);
#11=IFCEXTRUDEDAREASOLID(#10,#6,#1,0.25);
#12=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#11));
#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));
#20=IFCROOF('R',$,'Flat',$,$,#4,#13,$,.FLAT_ROOF.);
#30=IFCCARTESIANPOINT((0.,0.,-1.));
#31=IFCAXIS2PLACEMENT3D(#30,$,$);
#32=IFCLOCALPLACEMENT(#4,#31);
#40=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);
#41=IFCEXTRUDEDAREASOLID(#40,#6,#1,3.);
#42=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#41));
#43=IFCPRODUCTDEFINITIONSHAPE($,$,(#42));
#50=IFCOPENINGELEMENT('O',$,'Opening',$,$,#32,#43,$,.OPENING.);
#60=IFCRELVOIDSELEMENT('V',$,$,$,#20,#50);
ENDSEC;
END-ISO-10303-21;`

it('leaves holes empty even with void bodies present and includes the rim and corners', async () => {
  const model = await (await runtime).open(new TextEncoder().encode(cutRoof))
  try {
    const points = [[10, -2], [9, -2], [11, -1], [12, -2], [7, 0], [13.01, -2], [10, -2]] as const
    const hit = { slabId: 20n, top: 7.25, underside: 7 }
    const expected = [null, hit, hit, hit, hit, null, null]
    expect(model.edit.roofAt({ roofId: 20, points })).toEqual(expected)
    const { renderData } = model.prepareEditedGeometry({ scopes: ['building', 'void'], modelOrigin: [22, 3, -4] })
    expect(renderData.instances.count).toBeGreaterThan(1)
    expect(roofAtGeometry({ renderData, productIds: [20], points })).toEqual(expected)
    expect(() => model.edit.roofAt({ roofId: 50, points })).toThrow(IfcInvalidArgumentError)
  } finally { model.close() }
})

it('uses the prepared scene while sealed and supports direct queries again after entering editing', async () => {
  const model = await (await runtime).open(new TextEncoder().encode(cutRoof))
  try {
    const points = [[10, -2], [12, -2]] as const
    const expected = model.edit.roofAt({ roofId: 20, points })
    const empty = model.prepareEditedGeometry({ expressIDs: [] }).renderData
    expect(empty.instances.count).toBe(0)
    expect(roofAtGeometry({ renderData: empty, productIds: [20], points })).toEqual([null, null])
    const { renderData } = await model.prepare()
    const copy = cloneOwnedRenderData(renderData!)
    expect(() => model.edit.roofAt({ roofId: 20, points: [] })).toThrow(IfcInvalidStateError)
    expect(() => model.edit.roofAt({ roofId: 20, points })).toThrow(IfcInvalidStateError)
    expect(roofAtGeometry({ renderData: renderData!, productIds: [20], points })).toEqual(expected)
    model.enterEditing()
    expect(renderData!.instances.entityIndices.buffer.byteLength).toBe(0)
    expect(() => roofAtGeometry({ renderData: renderData!, productIds: [20], points })).toThrow(IfcInvalidStateError)
    expect(() => roofAtGeometry({ renderData: [copy, renderData!], productIds: [20], points: [] })).toThrow(IfcInvalidStateError)
    expect(roofAtGeometry({ renderData: copy, productIds: [20], points })).toEqual(expected)
    expect(model.edit.roofAt({ roofId: 20, points: [] })).toEqual([])
    expect(model.edit.roofAt({ roofId: 20, points })).toEqual(expected)
  } finally { model.close() }
})

it('resolves mapped slabs by batch-local entity index and restores each preparation origin', async () => {
  const mapped = readFileSync(new URL('../../../src/slopifc/testing/geometry.ifc.txt', import.meta.url), 'utf8')
    .replaceAll('IFCCOLUMN(', 'IFCSLAB(').replaceAll('.COLUMN.', '.ROOF.')
  const model = await (await runtime).open(new TextEncoder().encode(mapped))
  try {
    const productIds = [100n, 4294967396n]
    const points = [[1002000, 2000000], [1001000, 2000000], [1000000, 2000000]] as const
    const expected = [{ slabId: 4294967396n, top: 3000, underside: 0 }, null, { slabId: 100n, top: 3000, underside: 0 }]
    const batches = productIds.map(id => model.prepareEditedGeometry({ expressIDs: [id] }).renderData)
    expect(batches[0]!.modelOrigin).not.toEqual(batches[1]!.modelOrigin)
    for (const renderData of [batches, model.prepareEditedGeometry().renderData, model.iterEditedGeometry({ targetBytes: 1024 })]) {
      expect(roofAtGeometry({ renderData, productIds, points, metresPerUnit: 0.001 })).toEqual(expected)
    }
    expect(model.edit.roofAt({ roofId: productIds[0]!, points })).toEqual([null, null, expected[2]])
  } finally { model.close() }
})

it('cuts a vertical opening through an imported sloping component of a roof', async () => {
  // Sweep a YZ section along X. The lower surface rises 0.25 m per metre along Y.
  const slope = cutRoof.replace('#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,6.,4.);', `
#100=IFCCARTESIANPOINT((-2.,-0.5));
#101=IFCCARTESIANPOINT((2.,0.5));
#102=IFCCARTESIANPOINT((2.,0.75));
#103=IFCCARTESIANPOINT((-2.,-0.25));
#104=IFCPOLYLINE((#100,#101,#102,#103,#100));
#105=IFCCARTESIANPOINT((-3.,0.,0.));
#106=IFCDIRECTION((1.,0.,0.));
#107=IFCDIRECTION((0.,1.,0.));
#108=IFCAXIS2PLACEMENT3D(#105,#106,#107);
#10=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#104);`)
    .replace('(#10,#6,#1,0.25)', '(#10,#108,#1,6.)')
    .replace("#20=IFCROOF('R',$,'Flat',$,$,#4,#13,$,.FLAT_ROOF.);", `
#20=IFCSLAB('S',$,'Slope',$,$,#4,#13,$,.ROOF.);
#21=IFCROOF('R',$,'Roof',$,$,#4,$,$,.SHED_ROOF.);
#22=IFCRELAGGREGATES('A',$,$,$,#21,(#20));`)
  const model = await (await runtime).open(new TextEncoder().encode(slope))
  try {
    for (const roofId of [20, 21]) {
      const hits = model.edit.roofAt({ roofId, points: [[10, -2], [8, -3], [12, -1]] })
      expect(hits[0]).toBeNull()
      for (const [i, z] of [[1, 6.75], [2, 7.25]] as const) {
        expect(hits[i]?.slabId).toBe(20n)
        expect(hits[i]?.top).toBeCloseTo(z + 0.25, 5)
        expect(hits[i]?.underside).toBeCloseTo(z, 5)
      }
      // Check both sides of the hole rim and the outside eave. A point
      // just beyond the solid snaps to the edge, an interior point does not.
      const d = 2 ** -20
      for (const [y, direction] of [[-3, 1], [-4, -1]] as const) {
        const rim = model.edit.roofAt({ roofId, points: [
          [10, y - direction * d], [10, y], [10, y + direction * d], [10, y + direction * 2 * d],
        ] })
        const underside = 7 + (y + 2) / 4
        for (const [i, z] of [underside - direction * d / 4, underside, underside].entries()) {
          expect(rim[i]?.top).toBeCloseTo(z + 0.25, 10)
          expect(rim[i]?.underside).toBeCloseTo(z, 10)
        }
        expect(rim[3]).toBeNull()
      }
    }
  } finally { model.close() }
})

async function meshFactory(origin: readonly [number, number, number], u: number, v: number, zScale: number) {
  const model = await (await runtime).open(new TextEncoder().encode(cutRoof))
  const { renderData: base } = model.prepareEditedGeometry({ expressIDs: [20], includeNormals: false })
  model.close()
  return (id: bigint, z: number, vertices: number[], indices: number[]): IfcRenderData => ({
    ...base,
    // Nonzero chunk and index offsets. The indices already include the dummy vertex.
    vertexChunks: [new Float32Array(), Float32Array.of(0, 0, 0, ...vertices)],
    indexChunks: [new Uint32Array(), Uint32Array.of(0, 0, 0, ...indices)],
    geometries: {
      ...base.geometries, vertexChunkIndices: Uint32Array.of(1), indexChunkIndices: Uint32Array.of(1),
      vertexOffsets: Uint32Array.of(1), vertexCounts: Uint32Array.of(vertices.length / 3),
      indexOffsets: Uint32Array.of(3), indexCounts: Uint32Array.of(indices.length),
    },
    instances: {
      ...base.instances, count: 1, geometryIndices: Uint32Array.of(0), entityIndices: Uint32Array.of(0),
      matrices: Float32Array.of(u, v, 0, 0, -v, u, 0, 0, 0, 0, zScale, 0, 0, 0, z, 1),
    },
    entities: { expressIDs: BigUint64Array.of(id), typeIDs: Uint16Array.of(1) },
    modelOrigin: Float64Array.from(origin),
    worldFromModel: Float64Array.of(1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, ...origin, 1),
  })
}

it('keeps the one micrometre tie inclusive on horizontal faces and snapped edges', async () => {
  const vertices = [0, 0, 0, 10, 0, 0, 0, 10, 0]
  // Use distinct f64 world origins so the separation survives float32 mesh storage.
  const low = (await meshFactory([0, 0, 0], 1, 0, 1))(8n, 0, vertices, [1, 2, 3])
  const points = [[1.66, 0], [1.66, 0.25], [1.66, -9e-7], [1.66, -1.1e-6]] as const
  const ulp = 2 ** -72 // One double-precision step at 1e-6.
  for (const dz of [1e-6, 1e-6 - ulp, 1e-6 + ulp]) {
    const high = (await meshFactory([0, 0, dz], 1, 0, 1))(18n, 0, vertices, [1, 2, 3])
    const upper = { slabId: 18n, top: dz, underside: dz }
    const winner = dz <= 1e-6 ? { slabId: 8n, top: 0, underside: 0 } : upper
    const renderData = [high, low]
    expect(roofAtGeometry({ renderData, productIds: [8, 18], points })).toEqual([winner, winner, winner, null])
    expect(roofAtGeometry({ renderData, productIds: [18], points })).toEqual([upper, upper, upper, null])
  }
})

it.each([0, 1])('compares sloped tops at the micrometre cutoff before rounding (offset %i)', async offset => {
  const mesh = await meshFactory([0, 0, 0], 1, 0, 1)
  const slab = (id: bigint, z: number, rise: number, depth: number) => {
    const vertices = [0, 0, 0, 10, 0, 0, 10, 4, rise, 0, 4, rise]
    return [
      mesh(id, z, vertices, [1, 2, 3, 1, 3, 4]),
      mesh(id, z - depth, vertices, [3, 2, 1, 4, 3, 1]),
    ]
  }
  const data = [...slab(105n, 0, 0, 0.5), ...slab(115n, -offset, 2, 0.125)]
  // y/2 - offset is exactly at or just inside the cutoff. The next
  // representable y is outside it. Include points snapped to the side edges.
  const y = 2 * offset + 2e-6, next = y + (offset ? 2 ** -51 : 2 ** -71)
  const xs = [-5e-7, 0.04, 1.66, 5, 9.99, 10 + 5e-7]
  for (const renderData of [data, data.slice().reverse()]) {
    const points = xs.flatMap(x => [[x, y], [x, next]] as const)
    const hits = roofAtGeometry({ renderData, productIds: [105, 115], points })
    for (let i = 0; i < hits.length; i += 2) {
      expect(hits[i]).toEqual({ slabId: 105n, top: 0, underside: -0.5 })
      expect(hits[i + 1]?.slabId).toBe(115n)
      expect(hits[i + 1]?.underside).toBeCloseTo(next / 2 - offset - 0.125, 14)
    }
  }
})

it.each([[2, 0], [0.5, 3 * 2 ** -22]])('prefers actual intersections across internal seams at slope %s', async (slope, lift) => {
  const mesh = await meshFactory([0, 0, 0], 1, 0, 1)
  const slab = (id: bigint, width: number, top: number, depth: number) => {
    const rise = slope * width
    const vertices = [0, 0, 0, 10, 0, 0, 10, width, rise, 0, width, rise]
    // Opposite diagonals on the two faces, split across preparations.
    return [
      mesh(id, top, vertices, [1, 2, 3, 1, 3, 4]),
      mesh(id, top - depth, vertices, [1, 4, 2, 2, 4, 3]),
    ]
  }
  const broad = slab(8n, 4, 0, 0.5), narrow = slab(18n, 0.125, lift, 0.125)
  const points = [-2, -1, 0, 1, 2].map(i => [5, 1 / 16 + i * 2 ** -20] as const)
  for (const renderData of [[...broad, ...narrow], [...broad, ...narrow].reverse()]) {
    expect(roofAtGeometry({ renderData, productIds: [18], points })).toEqual(
      points.map(([, y]) => ({ slabId: 18n, top: slope * y + lift, underside: slope * y + lift - 0.125 })),
    )
    expect(roofAtGeometry({ renderData, productIds: [8, 18], points })).toEqual(
      points.map(([, y]) => ({ slabId: 8n, top: slope * y, underside: slope * y - 0.5 })),
    )
  }
})

it('keeps both faces on a rim even if the two faces use different triangle orders', async () => {
  const mesh = await meshFactory([0, 0, 0], 1, 0, 1)
  const top = mesh(7n, 1, [0, 1, 2, 0, 0, 0, 10, 0, 0], [1, 2, 3])
  const bottom = mesh(7n, 0, [0, 0, 0, 10, 0, 0, 10, 1, 2], [1, 2, 3])
  const points = [[1, 0], [1, -9e-7], [1, -1.1e-6]] as const
  const hit = { slabId: 7n, top: 1, underside: 0 }
  expect(roofAtGeometry({ renderData: [top, bottom], productIds: [7], points })).toEqual([hit, hit, null])
})

it('includes the one micrometre limit along an edge and at its endpoints', async () => {
  const mesh = await meshFactory([0, 0, 0], 1, 0, 1)
  const vertices = [0, 0, 0, 10, 0, 5, 0, 4, 0]
  const ulp = 2 ** -72
  const points = [
    [0.04, -1e-6], [0.04, -1e-6 + ulp], [0.04, -1e-6 - ulp],
    [0, -1e-6], [-6e-7, -8e-7], [-1e-6, -(2 ** -85)],
  ] as const
  for (const indices of [[1, 2, 3], [3, 2, 1]]) {
    const renderData = [mesh(8n, 0, vertices, indices), mesh(8n, -0.5, vertices, indices)]
    const hits = roofAtGeometry({ renderData, productIds: [8], points })
    for (const i of [0, 1, 3, 4]) {
      const top = Math.max(0, points[i]![0] / 2)
      expect(hits[i]?.top).toBeCloseTo(top, 12)
      expect(hits[i]?.underside).toBeCloseTo(top - 0.5, 12)
    }
    expect(hits[2]).toBeNull()
    // The small Y component disappears in a floating-point sum of squares.
    expect(hits[5]).toBeNull()
  }
})

it('classifies a slanted rim consistently across subdivisions and winding orders', async () => {
  const mesh = await meshFactory([0, 0, 0], 1, 0, 1)
  const edge = (z: number, splits: number[], reverse: boolean) => {
    const vertices = [-1, 3, z], indices: number[] = []
    for (const y of splits) {
      vertices.push(3 * y, y, z)
      const n = vertices.length / 3
      if (n > 2) indices.push(1, n - 1, n)
    }
    return mesh(105n, 0, vertices, reverse ? indices.reverse() : indices)
  }
  const rim = [0.059, 0.062, 0.5, 1, 1.25, 2.375].map(y => [3 * y, y] as const)
  for (const [x, y] of rim) expect(x - 2 * y).toBe(y)
  const points = rim.flatMap(([x, y]) => [[x, y], [x, y - 5e-7], [x, y + 5e-7], [x, y - 2e-6]] as const)
  // (x - 3y)^2 <= 10 * (1e-6)^2 holds for the first X in each pair,
  // but not its next binary64 neighbour.
  const limit = [[0.027003162277660163, 0.009], [0.030003162277660166, 0.01]] as const
  const nearLimit = limit.flatMap(([x, y]) => [[x, y], [x + 2 ** -58, y]] as const)
  const hit = { slabId: 105n, top: 0.25, underside: 0 }
  for (const reverse of [false, true]) {
    for (const splits of [[0, 1, 3], [0, 0.125, 0.5, 1.5, 2.75, 3]]) {
      const renderData = [edge(0.25, [0, 3], reverse), edge(0, splits, !reverse)]
      expect(roofAtGeometry({ renderData, productIds: [105], points })).toEqual(rim.flatMap(() => [hit, hit, hit, null]))
      expect(roofAtGeometry({ renderData, productIds: [105], points: nearLimit })).toEqual([hit, null, hit, null])
    }
  }
})

it('distinguishes the two sides of a rim one representable step away', async () => {
  const mesh = await meshFactory([0, 0, 0], 1, 0, 1)
  // Two surfaces of one product. Only actual intersections contribute
  // when a point is inside one face and within tolerance of the other.
  const above = mesh(7n, 1, [0, 0, 0, 9, 3, 0, -1, 3, 0], [1, 2, 3])
  const below = mesh(7n, 0, [0, 0, 0, 3, 1, 0, 1, -3, 0], [3, 2, 1])
  const step = 2 ** -57
  const points = [0.059, 0.062].flatMap(y => [-step, 0, step].map(d => [3 * y, y + d] as const))
  const hits = roofAtGeometry({ renderData: [above, below], productIds: [7], points })
  expect(hits.map(h => [h?.underside, h?.top])).toEqual([[0, 0], [0, 1], [1, 1], [0, 0], [0, 1], [1, 1]])
  // z = 9y - 3x also checks the magnitude of the small interior weight.
  const slope = mesh(7n, 0, [0, 0, 0, 9, 3, 0, -1, 3, 30], [1, 2, 3])
  const heights = roofAtGeometry({ renderData: slope, productIds: [7], points })
  expect(heights.map(h => h?.top)).toEqual([0, 0, 9 * step, 0, 0, 9 * step])
})

it('preserves the plane z=x on both sides of a thin shared seam', async () => {
  const mesh = await meshFactory([0, 0, 0], 1, 0, 1)
  const points = [[5, 0], [5, -9e-7], [5, 9e-7], [5, -2e-6], [5, 2e-6], [0, 0], [10, 0]] as const
  for (const width of [0.5, 0.05, 0.01, 0.001]) {
    const renderData = mesh(7n, 0, [0, 0, 0, 10, 0, 10, 10, width, 10, 0, -width, 0], [1, 2, 3, 2, 1, 4])
    const hits = roofAtGeometry({ renderData, productIds: [7], points })
    for (const [i, [x]] of points.entries()) {
      expect(hits[i]?.top).toBeCloseTo(x, 12)
      expect(hits[i]?.underside).toBeCloseTo(x, 12)
    }
  }
})

it('preserves interior heights and limits snapping to a micrometre from the finite triangle', async () => {
  const mesh = await meshFactory([0, 0, 0], 1, 0, 1)
  // The acute corner at the origin lies between y=0 and y=x. A point
  // beyond both segments can pass the individual edge and box tests.
  const renderData = mesh(7n, 0, [0, 0, 1, 1, 0, 2, 1, 1, 4], [1, 2, 3])
  const points = [
    [0.5, 9e-7], [0.5, -9e-7], [0.5, -1.1e-6], [-6e-7, -6e-7], [-8e-7, -8e-7],
    [0.5, 0.500001], [0.5, 0.5000015],
  ] as const
  const hits = roofAtGeometry({ renderData, productIds: [7], points })
  expect(hits[0]?.top).toBeCloseTo(1.5 + 1.8e-6, 12)
  expect(hits[1]?.top).toBe(1.5)
  expect(hits[2]).toBeNull()
  expect(hits[3]?.top).toBe(1)
  expect(hits[4]).toBeNull()
  expect(hits[5]?.top).toBeCloseTo(1 + 3 * 0.5000005, 12)
  expect(hits[6]).toBeNull()
})

it('includes shared edges and vertices under scaled rotation and ignores vertical faces', async () => {
  const origin = [500000, 5000000, 10] as const
  const angle = 0.43, u = Math.cos(angle) * 3, v = Math.sin(angle) * 3
  const at = (x: number, y: number) => [origin[0] + u * x - v * y, origin[1] + v * x + u * y] as const
  const mesh = await meshFactory(origin, u, v, 2)
  const a = [0, 0, 0, 1, 0, 0, 1, 1, 1], b = [0, 0, 0, 1, 1, 1, 0, 1, 1]
  const vertical = mesh(1n, 50, [0, 0, 0, 1, 1, 0, 0.37, 0.37, 1], [1, 2, 3])
  const points = [at(0, 0), at(0.5, 0.5), at(1, 1), at(0.75, 0.25), at(0.25, 0.75), at(1.01, 1)]
  const productIds = [1, 2, 3, 4]
  expect(roofAtGeometry({ renderData: vertical, productIds, points })).toEqual(points.map(() => null))
  const data = [
    mesh(3n, 4, a, [1, 2, 3]), mesh(2n, 4, b, [3, 2, 1]), mesh(2n, 3, b, [1, 2, 3]),
    mesh(4n, -4, b, [1, 2, 3]), vertical,
  ]
  for (const renderData of [data, data.slice().reverse()]) {
    const hits = roofAtGeometry({ renderData, productIds, points })
    expect(hits.map(hit => hit?.slabId)).toEqual([2n, 2n, 2n, 3n, 2n, undefined])
    for (const [i, z] of [14, 15, 16, 14.5, 15.5].entries()) {
      expect(hits[i]?.top).toBeCloseTo(z, 5)
      expect(hits[i]?.underside).toBeCloseTo(i === 3 ? z : z - 1, 5)
    }
  }
})

it('uses historical worker geometry after deletion', () => {
  execFileSync('bun', [fileURLToPath(new URL('fixtures/roof-at-worker.mjs', import.meta.url))], { timeout: 30000 })
}, 35000)
