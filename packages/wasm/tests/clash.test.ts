import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { describe, it, expect } from 'vitest'
import { createSlopIfc, IfcProductKind, IfcProfileKind, IfcSweepKind, type IfcClashFinding, type IfcClashModel, type IfcClashOptions, type IfcModelSession } from '../src/index.js'
import { exportClashesToBcf } from '../src/bcf/index.js'

import { modelReadViewAccess } from '../src/core/model-access.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const source = readFileSync(new URL('../../../testdata/wall_with_opening.ifc', import.meta.url), 'utf8')
const wall = source.replace(
  "#60=IFCRELVOIDSELEMENT('GV',$,$,$,#20,#50);",
  "#21=IFCWALL('0123456789ABCDEFGHIJKL',$,'Second wall',$,$,#5,#13,$);",
)
const fills = source.replace(
  '#60=IFCRELVOIDSELEMENT',
  [
    "#21=IFCWINDOW('F1',$,'Fill A',$,$,#5,#13,$,$,$,$,$,$);",
    "#22=IFCWINDOW('F2',$,'Fill B',$,$,#5,#13,$,$,$,$,$,$);",
    "#61=IFCRELFILLSELEMENT('RF1',$,$,$,#50,#21);",
    "#62=IFCRELFILLSELEMENT('RF2',$,$,$,#50,#22);",
    '#60=IFCRELVOIDSELEMENT',
  ].join('\n'),
)
const ids = (rows: IfcClashFinding[]) => rows.map((r) => [r.a.express_id, r.b.express_id])
const sets = (a?: readonly (number | bigint)[], b?: readonly (number | bigint)[]): IfcClashOptions => ({
  ...(a ? { setA: [{ expressIDs: a }] } : {}),
  ...(b ? { setB: [{ expressIDs: b }] } : {}),
})
/** Element sets on the two-wall fixture: 20 and 21 overlap. */
async function expectWallSets(session: IfcModelSession) {
  const rows = async (options: IfcClashOptions) => ids((await session.detectClashes(options)).rows)
  expect(await rows(sets([20]))).toEqual([[20, 21]])
  expect(await rows(sets(undefined, [21]))).toEqual([[20, 21]])
  expect(await rows(sets([20], [21]))).toEqual([[20, 21]])
  expect(await rows(sets([21], [20]))).toEqual([[20, 21]])
  expect(await rows(sets([20, 21], [20, 21]))).toEqual([[20, 21]])
  expect(await rows(sets([21], [21]))).toEqual([])
  expect(await rows(sets([]))).toEqual([])
  expect(await rows(sets([], []))).toEqual([])
  expect(await rows(sets([999], [20, 21]))).toEqual([])
  expect(await rows(sets([20n], [21n]))).toEqual([[20, 21]])
  expect(await rows({ setA: [{ modelId: 0 }], setB: [{ expressIDs: new Uint32Array([21]) }] })).toEqual([[20, 21]])
  await expect(session.detectClashes({ setA: [{ modelId: 3 }] })).rejects.toThrow(RangeError)
  await expect(session.detectClashes(sets([0]))).rejects.toThrow(RangeError)
}
describe('clash coordination', () => {
  it('keeps a six-colour shell closed for sealed and uploaded containment tests', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const faces = '((1,3,2),(1,4,3),(5,6,7),(5,7,8),(1,2,6),(1,6,5),(2,3,7),(2,7,6),(3,4,8),(3,8,7),(4,1,5),(4,5,8))'
    const cubes = `ISO-10303-21;
HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('cubes.ifc','2026-01-01',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCCARTESIANPOINT((0.,0.,0.));
#2=IFCAXIS2PLACEMENT3D(#1,$,$);
#3=IFCLOCALPLACEMENT($,#2);
#4=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(3.,0.,0.),(3.,3.,0.),(0.,3.,0.),(0.,0.,3.),(3.,0.,3.),(3.,3.,3.),(0.,3.,3.)));
#5=IFCTRIANGULATEDFACESET(#4,$,.T.,${faces},$);
#6=IFCSHAPEREPRESENTATION($,'Body','Tessellation',(#5));
#7=IFCPRODUCTDEFINITIONSHAPE($,$,(#6));
#8=IFCPLATE('0000000000000000000000',$,'Outer',$,$,#3,#7,$,$);
#9=IFCCOLOURRGBLIST(((1.,0.,0.),(0.,0.,1.),(0.,1.,0.),(1.,1.,0.),(1.,0.,1.),(0.,1.,1.)));
#10=IFCINDEXEDCOLOURMAP(#5,$,#9,(1,1,2,2,3,3,4,4,5,5,6,6));
#14=IFCCARTESIANPOINTLIST3D(((1.,1.,1.),(2.,1.,1.),(2.,2.,1.),(1.,2.,1.),(1.,1.,2.),(2.,1.,2.),(2.,2.,2.),(1.,2.,2.)));
#15=IFCTRIANGULATEDFACESET(#14,$,.T.,${faces},$);
#16=IFCSHAPEREPRESENTATION($,'Body','Tessellation',(#15));
#17=IFCPRODUCTDEFINITIONSHAPE($,$,(#16));
#18=IFCPLATE('0000000000000000000001',$,'Inner',$,$,#3,#17,$,$);
ENDSEC;END-ISO-10303-21;`
    const session = await runtime.openSession(new TextEncoder().encode(cubes), { worker: false })
    try {
      const { renderData } = await session.prepareSnapshot()
      expect(renderData!.instances.count).toBe(7)
      expect((await session.detectClashes()).rows).toMatchObject([{ containment: true }])
      const uploaded = await runtime.detectClashes([{ modelId: 0, renderData: renderData! }])
      expect(uploaded.rows).toMatchObject([{ containment: true }])
    } finally {
      session.dispose()
    }
  })

  it('measures the overlap at the inside face of an L-shaped slab', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    // The long leg reaches y=8, but the wall only spans the short leg at y=6.6.
    // Their bounding boxes overlap by 150 mm even when the faces barely meet.
    for (const overlap of [0, 0.000001, 0.001, 0.01]) {
      const model = await runtime.createModel()
      try {
        const { bodyContext, spatial } = model.edit.bootstrap({
          projectName: 'P', spatial: { site: 'S', building: 'B', storey: 'G' },
        })
        const { solidIDs } = model.edit.addSweptSolids({
          profileKinds: Uint8Array.of(IfcProfileKind.polyline, IfcProfileKind.rectangle),
          profileParameters: Float64Array.of(0, 0, 0, 0, 3, 0.215, 0, 0),
          placements: { positions: Float64Array.of(0, 0, 0, 2, 0, -0.5) },
          kinds: new Uint8Array(2).fill(IfcSweepKind.extrusion),
          directions: Float64Array.of(0, 0, 1, 0, 0, 1),
          depthsOrAngles: Float64Array.of(0.15, 1),
          ringPoints: Float64Array.of(0, 0, 6, 0, 6, 8, 4, 8, 4, 6.6, 0, 6.6),
          ringOffsets: BigUint64Array.of(0n, 6n),
          profileRingOffsets: BigUint64Array.of(0n, 1n, 1n),
        })
        model.edit.addProducts({
          kinds: Uint8Array.of(IfcProductKind.slab, IfcProductKind.wall),
          placements: { positions: Float64Array.of(0, 0, 0, 0, 6.7075 - overlap, 0) },
          containers: new BigUint64Array(2).fill(spatial!.storey),
          bodyContext, items: solidIDs, itemOffsets: BigUint64Array.of(0n, 1n, 2n),
        })
        const session = await runtime.openSession(model.edit.save(), { worker: false })
        try {
          await session.prepareSnapshot()
          for (const hardToleranceM of [0.002, 0.05]) {
            const { rows } = await session.detectClashes({ mode: 'hard', hardToleranceM })
            expect(rows, 'overlap ' + overlap).toHaveLength(overlap > hardToleranceM ? 1 : 0)
            if (rows.length) expect(rows[0]!.penetration_depth_m).toBeCloseTo(overlap, 5)
          }
        } finally {
          session.dispose()
        }
      } finally {
        model.close()
      }
    }
  })

  it('refuses exclusion endpoints that would wrap or lose precision', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const { renderData } = await runtime.prepareSnapshot(new TextEncoder().encode(wall), { worker: false })
    const run = (a: number | bigint, b: number | bigint) =>
      runtime.detectClashes([{ modelId: 0, renderData: renderData!, exclusions: [{ a, b, flags: 1 }] }])
    for (const id of [0, -1n, 2n ** 64n + 20n, 21n - 2n ** 64n, Number.MAX_SAFE_INTEGER + 1, 20.1]) {
      await expect(run(id, 21)).rejects.toThrow(RangeError)
      await expect(run(20, id)).rejects.toThrow(RangeError)
    }
    expect((await run(20n, 21)).rows).toHaveLength(0)
    expect((await run(0xffffffffffffffffn, 21)).rows).toHaveLength(1)
  })

  it('releases run storage on success and refusal and preserves sealed reads and editing', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const session = await runtime.openSession(new TextEncoder().encode(wall), { worker: false })
    try {
      await session.prepareSnapshot()
      const report = await session.detectClashes()
      expect(report.rows).toHaveLength(1)
      expect(report.rows[0]).toMatchObject({
        kind: 'hard',
        a: { express_id: 20, name: 'Wall' },
        b: { express_id: 21, name: 'Second wall' },
      })
      await expect(session.detectClashes({ workBudget: 2 })).rejects.toThrow(/WorkBudget.*workBudget.*2/)
      await expect(session.detectClashes({ cancelAtWork: 5 })).rejects.toThrow(/Cancelled/)
      await expect(session.detectClashes({ memoryLimitBytes: 32 })).rejects.toThrow(/OutOfMemory.*memoryLimitBytes.*32/)
      expect((await session.detectClashes({ maxFindings: 0 })).summary.partial).toBe(true)
      await expect(session.detectClashes({ maxFindings: 0, strictComplete: true })).rejects.toThrow(/FindingsLimit.*maxFindings.*0/)
      await session.getElementData(20)
      await session.enterEditing()
      await session.setAttribute(20, 'Name', 'Renamed wall')
      await expect(session.detectClashes({ memoryLimitBytes: 32 })).rejects.toThrow(/memoryLimitBytes.*32/)
      const live = await session.detectClashes()
      expect(live.rows[0]?.a.name).toBe('Renamed wall')
      expect(live.rows[0]?.clash_id).toBe(report.rows[0]?.clash_id)
    } finally {
      session.dispose()
    }
  })
  it('selects Set A and Set B by element on sealed and live sessions', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const session = await runtime.openSession(new TextEncoder().encode(wall), { worker: false })
    try {
      await session.prepareSnapshot()
      await expectWallSets(session)
      await session.enterEditing()
      await session.setAttribute(20, 'Name', 'Renamed wall')
      await expectWallSets(session)
    } finally {
      session.dispose()
    }
  })
  it('charges duplicate set members once against a small memory limit', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const session = await runtime.openSession(new TextEncoder().encode(wall), { worker: false })
    try {
      await session.prepareSnapshot()
      const report = await session.detectClashes({
        setA: [{ expressIDs: new Array(10_000).fill(20) }],
        setB: [{ expressIDs: [21] }],
        memoryLimitBytes: 262_144,
      })
      expect(ids(report.rows)).toEqual([[20, 21]])
    } finally {
      session.dispose()
    }
  })
  it('keeps fill exclusions under sets and scopes live geometry to A and B', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const session = await runtime.openSession(new TextEncoder().encode(fills), { worker: false })
    try {
      await session.prepareSnapshot()
      for (const live of [false, true]) {
        if (live) {
          await session.enterEditing()
          await session.setAttribute(21, 'Name', 'Edited fill')
        }
        // Sets never bring back a pair that 0x17 excludes.
        for (const [a, b] of [[[20], [21, 22]], [[21], [22]], [[20, 21, 22], [20, 21, 22]]] as const) {
          expect((await session.detectClashes(sets(a, b))).rows).toHaveLength(0)
        }
        const full = (await session.detectClashes({ exclusionFlags: 0x16 })).rows
        expect(ids(full)).toEqual([[20, 21], [20, 22], [21, 22]])
        // Each scoped run equals the full run filtered by membership.
        const cases: [number[], number[]][] = [
          [[20], [21, 22]], [[21], [22]], [[22], [20]], [[20, 21], [20, 21]], [[21], [21, 22]], [[20], []], [[999], [21]],
        ]
        for (const [a, b] of cases) {
          const scoped = await session.detectClashes({ exclusionFlags: 0x16, ...sets(a, b) })
          const expected = full.filter(({ a: x, b: y }) =>
            (a.includes(Number(x.express_id)) && b.includes(Number(y.express_id))) ||
            (b.includes(Number(x.express_id)) && a.includes(Number(y.express_id))))
          expect(scoped.rows, `A=${a} B=${b} live=${live}`).toEqual(expected)
        }
      }
    } finally {
      session.dispose()
    }
  })
  it('applies path-connection and non-spatial aggregate rules independently', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    for (const [flag, line] of [
      [2, "#77=IFCRELCONNECTSPATHELEMENTS('P',$,$,$,$,#20,#21,(),(),.ATEND.,.ATSTART.);"],
      [8, "#77=IFCRELCONNECTSELEMENTS('P',$,$,$,$,#20,#21);"],
      [4, "#77=IFCRELAGGREGATES('A',$,$,$,#20,(#21));"],
    ] as const) {
      const session = await runtime.openSession(
        new TextEncoder().encode(wall.replace('#21=IFCWALL', line + '\n#21=IFCWALL')),
        { worker: false },
      )
      try {
        await session.prepareSnapshot()
        expect((await session.detectClashes({ exclusionFlags: 0x17 | flag })).rows).toHaveLength(0)
        expect((await session.detectClashes({ exclusionFlags: 0x17 & ~flag })).rows).toHaveLength(1)
      } finally {
        session.dispose()
      }
    }
  })
  it('excludes hosts and sibling fills that share an opening', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const records = [
      "#21=IFCWINDOW('F1',$,'Fill A',$,$,#5,#13,$,$,$,$,$,$);",
      "#22=IFCWINDOW('F2',$,'Fill B',$,$,#5,#13,$,$,$,$,$,$);",
      "#61=IFCRELFILLSELEMENT('RF1',$,$,$,#50,#21);",
      "#62=IFCRELFILLSELEMENT('RF2',$,$,$,#50,#22);",
      '#60=IFCRELVOIDSELEMENT',
    ]
    const session = await runtime.openSession(
      new TextEncoder().encode(source.replace('#60=IFCRELVOIDSELEMENT', records.join('\n'))),
      { worker: false },
    )
    try {
      await session.prepareSnapshot()
      expect((await session.detectClashes()).rows).toHaveLength(0)
      const all = await session.detectClashes({ exclusionFlags: 0x16 })
      expect(all.rows.map((r) => [r.a.express_id, r.b.express_id]).sort()).toEqual([
        [20, 21],
        [20, 22],
        [21, 22],
      ])
    } finally {
      session.dispose()
    }
  })
  it('measures federated clearance in absolute engineering metres and preserves IDs on input reversal', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const prepared = await runtime.prepareSnapshot(new TextEncoder().encode(source), { worker: false })
    const rd = prepared.renderData!
    const a: IfcClashModel = {
      modelId: 4,
      renderData: rd,
      digest: 'arc-source',
      metadata: Array.from(rd.entities.expressIDs, () => ({
        ifc_class: 'IfcPipeSegment',
        storey: 'L1',
        storey_guid: 'storey-1',
        elevation_m: 3.25,
      })),
    }
    const org = new Float64Array(rd.modelOrigin)
    org[0]! += 4.025
    const b: IfcClashModel = {
      modelId: 9,
      renderData: { ...rd, modelOrigin: org },
      metadata: Array.from(rd.entities.expressIDs, () => ({ ifc_class: 'IfcBeam' })),
    }
    const options: IfcClashOptions = { clearanceM: 0.03, setA: [{ modelId: 4 }], setB: [{ modelId: 9 }] }
    const result = await runtime.detectClashes([a, b], options)
    expect(result.rows).toHaveLength(1)
    expect(result.rows[0]?.clearance_distance_m).toBeCloseTo(0.025, 8)
    expect(result.summary.by_discipline).toEqual([{ pair: 'MEP × STR', hard: 0, clearance: 1, total: 1 }])
    expect(result.summary.model_digests).toEqual([
      { model_id: 4, digest: 'arc-source' },
      { model_id: 9, digest: '' },
    ])
    expect(result.summary.by_storey).toContainEqual({
      storey_name: 'L1',
      storey_guid: 'storey-1',
      elevation_m: 3.25,
      hard: 0,
      clearance: 1,
      total: 1,
    })
    expect((await runtime.detectClashes([b, a], options)).rows).toEqual(result.rows)
    const swapped = { ...options, setA: options.setB!, setB: options.setA! }
    expect((await runtime.detectClashes([b, a], swapped)).rows).toEqual(result.rows)
    expect((await runtime.detectClashes([a, b], { ...options, setB: [{ modelId: 4 }] })).rows).toHaveLength(0)
    const [left, right] = [result.rows[0]!.a.express_id, result.rows[0]!.b.express_id].map(Number)
    const byId = { ...options, setA: [{ modelId: 4, expressIDs: [left!] }] }
    expect((await runtime.detectClashes([b, a], byId)).rows).toEqual(result.rows)
    expect((await runtime.detectClashes([a, b], { ...options, setA: [{ modelId: 9, expressIDs: [right!] }], setB: [{ modelId: 4 }] })).rows).toEqual(result.rows)
    expect((await runtime.detectClashes([a, b], { ...byId, setB: [{ modelId: 9, expressIDs: [999] }] })).rows).toHaveLength(0)
    await expect(runtime.detectClashes([a, b], { ...options, setB: [{ modelId: 5 }] })).rejects.toThrow(RangeError)
    const space = { ...a, metadata: Array.from(rd.entities.expressIDs, () => ({ ifc_class: 'IFCSPACE' })) }
    expect((await runtime.detectClashes([space, b], options)).rows).toHaveLength(0)
    expect((await runtime.detectClashes([space, b], { ...options, exclusionFlags: 0x07 })).rows).toHaveLength(1)
    const signal = AbortSignal.abort()
    await expect(runtime.detectClashes([a, b], { signal })).rejects.toThrow()
  })
  it('retains full 64-bit product IDs in rows and grouped results', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const { renderData } = await runtime.prepareSnapshot(new TextEncoder().encode(source), { worker: false })
    const rd = renderData!
    const ids = new BigUint64Array(rd.entities.expressIDs.length)
    for (let i = 0; i < ids.length; i++) ids[i] = (1n << 53n) + BigInt(i + 1)
    const data = { ...rd, entities: { ...rd.entities, expressIDs: ids } }
    const result = await runtime.detectClashes([
      { modelId: 1, renderData: data },
      { modelId: 2, renderData: data },
    ])
    expect(result.rows).toHaveLength(1)
    const id = String(ids[rd.instances.entityIndices[0]!]!)
    expect(result.rows[0]!.a.express_id).toBe(id)
    expect(result.summary.by_element.map((e) => e.express_id)).toEqual([id, id])
  })
  it('rejects bad raw pointers, invalidates released handles and frees staging buffers', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(new TextEncoder().encode(wall))
    try {
      const { raw } = modelReadViewAccess(model)
      const invoke = (name: string, ...args: (number | bigint)[]) =>
        (raw.exports['slopifc_wasm_edit_clash_' + name] as (...v: (number | bigint)[]) => number)(...args)
      const s = raw.scratchPtr
      const read = () => new DataView(raw.memory.buffer).getUint32(s, true)
      expect(invoke('scene_create', 0n, s + 1)).toBeLessThan(0)
      expect(invoke('scene_create', 0n, s)).toBe(0)
      const scene = read()
      expect(invoke('scene_alloc', scene, 128, s)).toBe(0)
      const block = read()
      expect(invoke('scene_free', scene, block)).toBe(0)
      expect(invoke('scene_free', scene, block)).toBeLessThan(0)
      expect(invoke('scene_alloc', scene, 32, s)).toBe(0)
      const members = read()
      const req = s + 64
      // A fresh view per write: an allocation may grow and detach memory.
      const words = (values: Record<number, number>) => Object.assign(new Uint32Array(raw.memory.buffer, req, 24), values)
      words({ ...new Array(24).fill(0), 0: 2, 1: 96, 2: 1, 17: 4 })
      const message = () => {
        invoke('last_error', s)
        const view = new DataView(raw.memory.buffer)
        return new TextDecoder().decode(new Uint8Array(raw.memory.buffer, view.getUint32(s, true), view.getUint32(s + 4, true)))
      }
      const member = (i: number, id: bigint, model: number, bits: number) => {
        const view = new DataView(raw.memory.buffer)
        view.setBigUint64(members + 16 * i, id, true)
        view.setUint32(members + 16 * i + 8, model, true)
        view.setUint32(members + 16 * i + 12, bits, true)
      }
      const refuse = (flags: number, ptr: number, len: number) => {
        words({ 2: flags, 4: ptr, 5: len })
        expect(invoke('run', scene, req, s)).toBeLessThan(0)
        return message()
      }
      member(0, 20n, 0, 1)
      member(1, 0n, 0, 2)
      // A v1 request carried set masks at 16/20; ABI v2 refuses it.
      words({ 0: 1 })
      expect(refuse(1, 0, 0)).toMatch(/InvalidRequest/)
      words({ 0: 2 })
      expect(refuse(1, members, 2)).toMatch(/InvalidRequest/)
      expect(refuse(5, members + 4, 1)).toMatch(/InvalidSpan/)
      expect(refuse(5, members, 0x10000000)).toMatch(/InvalidSpan/)
      for (const bits of [0, 4]) {
        member(1, 0n, 0, bits)
        expect(refuse(5, members, 2)).toMatch(/InvalidRequest/)
      }
      member(1, 0n, 0, 3)
      words({ 2: 5, 4: members, 5: 2 })
      expect(invoke('run', scene, req, s)).toBe(0)
      expect(invoke('job_release', read())).toBe(0)
      words({ 2: 1, 4: 0, 5: 0 })
      expect(invoke('run', scene, req, s)).toBe(0)
      const job = read()
      expect(invoke('job_info', job, s)).toBe(0)
      expect(invoke('job_release', job)).toBe(0)
      expect(invoke('job_info', job, s)).toBeLessThan(0)
      expect(invoke('reset')).toBe(0)
      expect(invoke('scene_close', scene)).toBeLessThan(0)
    } finally {
      model.close()
    }
  })
  it('executes the same sealed comparison in the parser worker', () => {
    execFileSync('bun', [fileURLToPath(new URL('fixtures/clash-worker.mjs', import.meta.url))], { timeout: 30000 })
  })
  it('deduplicates topic and viewpoint GUIDs in exportClashesToBcf when federated rows share clash_id', async () => {
    const baseRow = {
      clash_id: '11111111-1111-5111-8111-111111111111',
      kind: 'hard' as const,
      contact_point: [0.5, 0.5, 0.5] as [number, number, number],
      containment: false,
      penetration_depth_m: 0.1,
      clearance_distance_m: 0,
      clash_aabb: [
        [0, 0, 0],
        [1, 1, 1],
      ] as [[number, number, number], [number, number, number]],
      witness_a: [0.5, 0.5, 0.5] as [number, number, number],
      witness_b: [0.5, 0.5, 0.5] as [number, number, number],
      a: { model_id: 0, express_id: '10', guid: '0000000000000000000001', ifc_class: 'IfcWall', name: 'W1', storey: 'L1', elevation_m: 0 },
      b: { model_id: 1, express_id: '20', guid: '0000000000000000000002', ifc_class: 'IfcPipeSegment', name: 'P1', storey: 'L1', elevation_m: 0 },
    }
    const report = {
      summary: {
        version: 1 as const,
        hard: 2,
        clearance: 0,
        partial: false,
        by_storey: [],
        by_discipline: [],
        by_element: [],
        peak_bytes: 0,
      },
      rows: [
        baseRow,
        { ...baseRow, b: { ...baseRow.b, model_id: 2, express_id: '21' } },
      ],
    }
    for (const groupBy of ['clash', 'element'] as const) {
      const exported = await exportClashesToBcf(report, { groupBy, creationDate: '2026-01-01T00:00:00Z' })
      expect(exported.bytes.length).toBeGreaterThan(0)
      const again = await exportClashesToBcf(report, { groupBy, creationDate: '2026-01-01T00:00:00Z' })
      expect(again.bytes).toEqual(exported.bytes)
    }
  })
  it('exposes named ignore* switches, reports excluded_pairs and keeps bent-cable containment fast', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const asmSource = wall.replace('#21=IFCWALL', "#77=IFCRELAGGREGATES('A',$,$,$,#20,(#21));\n#21=IFCWALL")
    const session = await runtime.openSession(new TextEncoder().encode(asmSource), { worker: false })
    try {
      await session.prepareSnapshot()
      const def = await session.detectClashes({ mode: 'hard' })
      expect(def.rows).toHaveLength(0)
      expect(def.summary.excluded_pairs).toBe(1)
      const intra = await session.detectClashes({ mode: 'hard', ignoreSameAssembly: false })
      expect(intra.rows).toHaveLength(1)
      expect(intra.summary.excluded_pairs).toBe(0)
      await expect(session.detectClashes({ exclusionFlags: 23, ignoreSameAssembly: false })).rejects.toThrow(/Cannot combine exclusionFlags/)
    } finally {
      session.dispose()
    }

    // #108: parallel bent cables do not blow the work budget with checkContainment enabled.
    const model = await runtime.createModel({ schema: 'IFC4', timestamp: '2026-01-01T00:00:00' })
    const ids = model.edit.bootstrap({ projectName: 'P', spatial: { site: 'S', building: 'B', storey: 'G' } })
    const text = (value: string) => ({ kind: 'string' as const, value })
    const real = (value: number) => ({ kind: 'real64' as const, value })
    const list = (values: any[]) => ({ kind: 'list' as const, values })
    const ref = (expressID: bigint) => ({ kind: 'ref' as const, expressID })
    model.edit.transaction(tx => {
      const cables = Array.from({ length: 50 }, (_, i) => {
        const y = 0.014 * i
        const pts = [[0, y, 0], [20 - y, y, 0], [20 - y, 20, 0]]
        const line = tx.createTyped('IfcPolyline', { Points: list(pts.map(p => ref(tx.createTyped('IfcCartesianPoint', { Coordinates: list(p.map(real)) })))) })
        const disk = tx.createTyped('IfcSweptDiskSolid', { Directrix: ref(line), Radius: real(0.005) })
        const body = tx.createTyped('IfcShapeRepresentation', { ContextOfItems: ref(ids.bodyContext), RepresentationIdentifier: text('Body'), RepresentationType: text('AdvancedSweptSolid'), Items: list([ref(disk)]) })
        const shape = tx.createTyped('IfcProductDefinitionShape', { Representations: list([ref(body)]) })
        return ref(tx.createTyped('IfcCableSegment', { GlobalId: text(model.edit.generateGlobalId()), Name: text(`Cable ${i}`), Representation: ref(shape) }))
      })
      tx.createTyped('IfcRelContainedInSpatialStructure', { GlobalId: text(model.edit.generateGlobalId()), RelatedElements: list(cables), RelatingStructure: ref(ids.spatial!.storey) })
    })
    const cableSession = await runtime.openSession(model.edit.save(), { worker: false })
    model.close()
    try {
      await cableSession.prepareSnapshot({ render: { curveQuality: { chordErrorMetres: 0.0002, maxAngleRadians: 0.21, maxSegments: 64 } } })
      const res = await cableSession.detectClashes({ mode: 'hard', checkContainment: true, workBudget: 2_000_000 })
      expect(res.rows).toHaveLength(0)
    } finally {
      cableSession.dispose()
    }

    // Containment edge cases: sample vertex 1e-10 inside boundary + multi-component partial containment.
    const boxFaces = [0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7, 0, 1, 5, 0, 5, 4, 1, 2, 6, 1, 6, 5, 2, 3, 7, 2, 7, 6, 3, 0, 4, 3, 4, 7]
    const makeBox = (x0: number, x1: number, h: number, mid = false): [number[], number[]] => {
      const v = [x0, -h, -h, x1, -h, -h, x1, h, -h, x0, h, -h, x0, -h, h, x1, -h, h, x1, h, h, x0, h, h]
      const f = boxFaces.slice()
      if (mid) {
        v.push(x1, 0, 0)
        f.splice(18, 6, 1, 2, 8, 2, 6, 8, 6, 5, 8, 5, 1, 8)
      }
      return [v, f]
    }
    const combine = ([v1, f1]: [number[], number[]], [v2, f2]: [number[], number[]]): [number[], number[]] => [
      [...v1, ...v2],
      [...f1, ...f2.map(i => i + v1.length / 3)],
    ]
    const makeModel = (boxes: [number[], number[]][]): IfcClashModel => {
      const u = (fn: (b: [number[], number[]], i: number) => number) => Uint32Array.from(boxes, fn)
      return {
        modelId: 0,
        renderData: {
          vertexStride: 3,
          vertexChunks: boxes.map(([v]) => Float32Array.from(v)),
          indexChunks: boxes.map(([, f]) => Uint32Array.from(f)),
          geometries: {
            count: boxes.length,
            vertexOffsets: u(() => 0),
            vertexCounts: u(([v]) => v.length / 3),
            indexOffsets: u(() => 0),
            indexCounts: u(([, f]) => f.length),
            vertexChunkIndices: u((_, i) => i),
            indexChunkIndices: u((_, i) => i),
          },
          instances: {
            count: boxes.length,
            geometryIndices: u((_, i) => i),
            entityIndices: u((_, i) => i),
            matrices: Float32Array.from(boxes.flatMap(() => [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1])),
            flags: new Uint8Array(boxes.length),
          },
          entities: { expressIDs: BigUint64Array.from(boxes, (_, i) => BigInt(i + 1)) },
          modelOrigin: new Float64Array(3),
        } as any,
      }
    }
    const graze = await runtime.detectClashes([makeModel([makeBox(-3, 0, 3), makeBox(-1, -1e-10, 1, true)])])
    expect(graze.rows).toHaveLength(1)
    expect(graze.rows[0]!.containment).toBe(true)

    const outer = combine(makeBox(-5, -3, 3), makeBox(3, 5, 3))
    const inner = combine(makeBox(-4.1, -4, 0.05), makeBox(-1, 1, 1))
    const partialTight = await runtime.detectClashes([makeModel([outer, inner])], { hardToleranceM: 0.001 })
    expect(partialTight.rows).toHaveLength(1)
    expect(partialTight.rows[0]!.containment).toBe(false)
    expect(partialTight.rows[0]!.penetration_depth_m).toBeLessThan(0.2)
    const partialLoose = await runtime.detectClashes([makeModel([outer, inner])], { hardToleranceM: 1.5 })
    expect(partialLoose.rows).toHaveLength(0)

    // Rotated 45° thin (2 x 0.01 x 2) component inside a large box alongside a second disconnected component
    // must bound depth by its rotated local thickness (~0.01 m), not its world AABB (~1.42 m).
    const makeRect = (x0: number, x1: number, y0: number, y1: number, z0: number, z1: number): [number[], number[]] => [
      [x0, y0, z0, x1, y0, z0, x1, y1, z0, x0, y1, z0, x0, y0, z1, x1, y0, z1, x1, y1, z1, x0, y1, z1],
      boxFaces.slice(),
    ]
    const rotInner = combine(makeRect(-1, 1, -0.005, 0.005, -1, 1), makeRect(10, 12, 10, 12, -1, 1))
    const rotOuter = makeBox(-5, 5, 5)
    const rotModel = makeModel([rotOuter, rotInner])
    const s = Math.SQRT1_2
    rotModel.renderData.instances.matrices.set([s, s, 0, 0, -s, s, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1], 16)
    const rotTight = await runtime.detectClashes([rotModel], { hardToleranceM: 0.001 })
    expect(rotTight.rows).toHaveLength(1)
    expect(rotTight.rows[0]!.penetration_depth_m).toBeLessThan(0.02)
    const rotLoose = await runtime.detectClashes([rotModel], { hardToleranceM: 0.1 })
    expect(rotLoose.rows).toHaveLength(0)
  })
  it('excludes PROVISIONFORVOID by default and avoids flush open-surface and bend-edge grazing spikes (#118, #135, #251, #259)', async () => {
    const runtime = await createSlopIfc({ wasmBinary })

    // #118: PROVISIONFORVOID instance and type excluded when ignoreNonPhysical is on.
    const voidIfc = `ISO-10303-21;
HEADER;
FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');
FILE_NAME('p.ifc','2026-01-01T00:00:00',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
#3=IFCUNITASSIGNMENT((#5));
#4=IFCAXIS2PLACEMENT3D(#6,$,$);
#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#6=IFCCARTESIANPOINT((0.,0.,0.));
#7=IFCDIRECTION((0.,0.,1.));
#8=IFCLOCALPLACEMENT($,#4);
#9=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);
#10=IFCEXTRUDEDAREASOLID(#9,#4,#7,1.);
#11=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#10));
#12=IFCPRODUCTDEFINITIONSHAPE($,$,(#11));
#20=IFCPIPESEGMENT('0000000000000000000020',$,'Pipe',$,$,#8,#12,$,$);
#21=IFCBUILDINGELEMENTPROXY('0000000000000000000021',$,'Void',$,$,#8,#12,$,.PROVISIONFORVOID.);
#22=IFCBUILDINGELEMENTPROXYTYPE('0000000000000000000022',$,'VoidType',$,$,$,$,$,$,.PROVISIONFORVOID.);
#23=IFCBUILDINGELEMENTPROXY('0000000000000000000023',$,'TypedVoid',$,$,#8,#12,$,$);
#24=IFCRELDEFINESBYTYPE('0000000000000000000024',$,$,$,(#23),#22);
#25=IFCBUILDINGELEMENTPROXY('0000000000000000000025',$,'EscapedVoid',$,'PROVISIONFORV\\X2\\004F\\X0\\ID',#8,#12,$,.USERDEFINED.);
ENDSEC;
END-ISO-10303-21;
`
    const voidSession = await runtime.openSession(new TextEncoder().encode(voidIfc), { worker: false })
    try {
      await voidSession.prepareSnapshot()
      expect((await voidSession.detectClashes()).rows).toHaveLength(0)
      expect((await voidSession.detectClashes({ ignoreNonPhysical: false })).rows).toHaveLength(6)
    } finally {
      voidSession.dispose()
    }

    // #135: open sheet flush on bent closed block produces 0 hard clashes.
    for (const bend of [0, 1, -1, -3]) {
      const blockV = Float32Array.from([
        0, 0, 0, 1, 0, 0, 2, 0, 0, 0, 1, 0, 1, 1, 0, 2, 1, 0,
        0, 0, 1, 1, 0, 1 + bend, 2, 0, 1, 0, 1, 1, 1, 1, 1 + bend, 2, 1, 1,
      ])
      const blockI = Uint32Array.from([
        0, 4, 1, 0, 3, 4, 1, 5, 2, 1, 4, 5,
        6, 7, 10, 6, 10, 9, 7, 8, 11, 7, 11, 10,
        0, 1, 7, 0, 7, 6, 1, 2, 8, 1, 8, 7,
        4, 3, 9, 4, 9, 10, 5, 4, 10, 5, 10, 11,
        3, 0, 6, 3, 6, 9, 2, 5, 11, 2, 11, 8,
      ])
      const sheetV = Float32Array.from([0, 0, 1, 1, 0, 1 + bend, 2, 0, 1, 0, 1, 1, 1, 1, 1 + bend, 2, 1, 1])
      const sheetI = Uint32Array.from([0, 1, 4, 0, 4, 3, 1, 2, 5, 1, 5, 4])
      const rd = {
        vertexStride: 3,
        vertexChunks: [blockV, sheetV],
        indexChunks: [blockI, sheetI],
        geometries: { count: 2, vertexOffsets: Uint32Array.of(0, 0), vertexCounts: Uint32Array.of(12, 6), indexOffsets: Uint32Array.of(0, 0), indexCounts: Uint32Array.of(blockI.length, sheetI.length), vertexChunkIndices: Uint32Array.of(0, 1), indexChunkIndices: Uint32Array.of(0, 1) },
        instances: { count: 2, geometryIndices: Uint32Array.of(0, 1), entityIndices: Uint32Array.of(0, 1), matrices: Float32Array.from([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]), flags: new Uint8Array(2) },
        entities: { expressIDs: BigUint64Array.of(1n, 2n) },
        modelOrigin: new Float64Array(3),
      } as any
      const res = await runtime.detectClashes([{ modelId: 0, renderData: rd }], { mode: 'hard', hardToleranceM: 0 })
      expect(res.rows).toHaveLength(0)
    }

    // #259: 6 m house sunk 1 mm into level ground bounded by rising slopes reports 1.0 mm across slopes.
    for (const slope of [0.01, 0.05, 0.1, 0.2]) {
      const model = await runtime.createModel({ schema: 'IFC4', timestamp: '2026-01-01T00:00:00' })
      const { bodyContext, spatial } = model.edit.bootstrap({ projectName: 'P', spatial: { site: 'S', building: 'B', storey: 'G' } })
      const z = 5 * slope
      const { solidIDs } = model.edit.addSweptSolids({
        profileKinds: Uint8Array.of(IfcProfileKind.polyline, IfcProfileKind.rectangle),
        profileParameters: Float64Array.of(0, 0, 0, 0, 6, 7, 0, 0),
        placements: { positions: Float64Array.of(0, 9, 0, 3, 4.5, -0.001), axes: Float64Array.of(0, -1, 0, 0, 0, 1), refDirections: Float64Array.of(1, 0, 0, 1, 0, 0) },
        kinds: new Uint8Array(2).fill(IfcSweepKind.extrusion),
        directions: Float64Array.of(0, 0, 1, 0, 0, 1),
        depthsOrAngles: Float64Array.of(9, 3),
        ringPoints: Float64Array.of(-5, z - 0.15, 0, -0.15, 6, -0.15, 11, z - 0.15, 11, z, 6, 0, 0, 0, -5, z),
        ringOffsets: BigUint64Array.of(0n, 8n),
        profileRingOffsets: BigUint64Array.of(0n, 1n, 1n),
      })
      model.edit.addProducts({ kinds: Uint8Array.of(IfcProductKind.slab, IfcProductKind.wall), placements: { positions: new Float64Array(6) }, containers: new BigUint64Array(2).fill(spatial!.storey), bodyContext, items: solidIDs, itemOffsets: BigUint64Array.of(0n, 1n, 2n) })
      const s = await runtime.openSession(model.edit.save(), { worker: false })
      model.close()
      try {
        await s.prepareSnapshot()
        const { rows } = await s.detectClashes({ mode: 'hard', hardToleranceM: 0 })
        expect(rows).toHaveLength(1)
        expect(rows[0]!.penetration_depth_m).toBeCloseTo(0.001, 4)
      } finally {
        s.dispose()
      }
    }

    // #119: thin-walled circular and rectangular ducts passing through a solid beam survive 5 mm tolerance.
    const ductThroughBeamIfc = (profile: string) => `ISO-10303-21;
HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;
DATA;
#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);#3=IFCUNITASSIGNMENT((#5));
#4=IFCAXIS2PLACEMENT3D(#6,$,$);#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);#6=IFCCARTESIANPOINT((0.,0.,0.));#7=IFCLOCALPLACEMENT($,#4);#8=IFCDIRECTION((0.,0.,1.));
#9=${profile};#10=IFCEXTRUDEDAREASOLID(#9,$,#8,2.);#11=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#10));#12=IFCPRODUCTDEFINITIONSHAPE($,$,(#11));
#13=IFCDUCTSEGMENT('0000000000000000000013',$,'duct',$,$,#7,#12,$,.RIGIDSEGMENT.);
#19=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,3.,0.6);#18=IFCCARTESIANPOINT((0.,0.05,0.9));#17=IFCAXIS2PLACEMENT3D(#18,$,$);#20=IFCEXTRUDEDAREASOLID(#19,#17,#8,0.2);#21=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#20));#22=IFCPRODUCTDEFINITIONSHAPE($,$,(#21));
#23=IFCBEAM('0000000000000000000023',$,'beam',$,$,#7,#22,$,.BEAM.);
ENDSEC;END-ISO-10303-21;`
    for (const [profile, minDepth] of [
      ['IFCCIRCLEHOLLOWPROFILEDEF(.AREA.,$,$,0.08,0.003)', 0.15],
      ['IFCCIRCLEHOLLOWPROFILEDEF(.AREA.,$,$,0.08,0.0006)', 0.15],
      ['IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,0.5,0.2,0.0008,$,$)', 0.19],
    ] as const) {
      const ds = await runtime.openSession(new TextEncoder().encode(ductThroughBeamIfc(profile)), { worker: false })
      try {
        await ds.prepareSnapshot()
        for (const hardToleranceM of [0, 0.001, 0.005]) {
          const { rows } = await ds.detectClashes({ mode: 'hard', hardToleranceM })
          expect(rows).toHaveLength(1)
          expect(rows[0]!.penetration_depth_m).toBeGreaterThanOrEqual(minDepth)
        }
      } finally {
        ds.dispose()
      }
    }
  })

  it('keeps touching open split-edge tubes fast, cancels double slivers, and detects level/upright zero-thickness sheets (#290, #275)', async () => {
    const runtime = await createSlopIfc({ wasmBinary })

    // #290: touching tubes with one split edge (open) at 5 mm tolerance reject quickly with 0 clashes.
    const ring = (n: number, z: number, r: number) =>
      Array.from({ length: n }, (_, i) => [r * Math.cos((2 * Math.PI * i) / n), r * Math.sin((2 * Math.PI * i) / n), z])
    const makeTube = (n: number, r: number, s: number, wall: number, split: boolean) => {
      const h = 0.0413
      const points = [...ring(n, 0, r), ...ring(n, h, s), ...ring(n, 0, r - wall), ...ring(n, h, s - wall), [(r + s) / 2, 0, h / 2]]
      const faces = Array.from({ length: n }, (_, i) => {
        const j = (i + 1) % n
        return [
          [i, j, j + n],
          ...(split && !i ? [[i, j + n, 4 * n], [4 * n, j + n, i + n]] : [[i, j + n, i + n]]),
          [i + 2 * n, j + 3 * n, j + 2 * n],
          [i + 2 * n, i + 3 * n, j + 3 * n],
          [i, j + 2 * n, j],
          [i, i + 2 * n, j + 2 * n],
          [i + n, j + n, j + 3 * n],
          [i + n, j + 3 * n, i + 3 * n],
        ]
      }).flat()
      return { points, faces }
    }
    for (const n of [12, 48]) {
      const t0 = makeTube(n, 0.01685, 0.01685, 0.00325, true)
      const t1 = makeTube(n, 0.01685, 0.01065, 0.0026, false)
      const model = await runtime.createModel({ schema: 'IFC4', timestamp: '2026-01-01T00:00:00' })
      try {
        const { bodyContext } = model.edit.bootstrap({ projectName: 'P' })
        model.edit.transaction((tx) => {
          type Val = string | number | bigint | null | Val[] | { kind: 'omitted' } | { kind: 'string'; value: string } | { kind: 'real64'; value: number } | { kind: 'ref'; expressID: bigint } | { kind: 'list'; values: any[] }
          const enc = (v: Val): any =>
            v === null ? { kind: 'omitted' } : typeof v === 'string' ? { kind: 'string', value: v } : typeof v === 'number' ? { kind: 'real64', value: v } : typeof v === 'bigint' ? { kind: 'ref', expressID: v } : Array.isArray(v) ? { kind: 'list', values: v.map(enc) } : v
          const make = (type: string, ...values: Val[]) => tx.createTyped(type, values.map(enc))
          for (const [k, { points, faces }] of [t0, t0, t1].entries()) {
            const at = k ? [Math.round((42.57935 + (k - 1) * 0.0413) * 1e6) / 1e6, 8, 2.89] : [0, 0, 0]
            const { meshIDs } = tx.addTriangleMeshes({ positions: Float64Array.from(points.flat()), indices: Uint32Array.from(faces.flat()), offsets: Uint32Array.of(0, 0), closed: Uint8Array.of(0) })
            make('IfcPipeFitting', model.edit.generateGlobalId(), null, null, null, null, make('IfcLocalPlacement', null, make('IfcAxis2Placement3D', make('IfcCartesianPoint', at), make('IfcDirection', [1, 0, 0]), make('IfcDirection', [0, 1, 0]))), make('IfcProductDefinitionShape', null, null, [make('IfcShapeRepresentation', bodyContext, 'Body', 'Tessellation', [meshIDs[0]!])]), null, null)
          }
        })
        const session = await runtime.openSession(model.edit.save(), { worker: false })
        try {
          await session.prepareSnapshot({ render: {} })
          const { rows, summary } = await session.detectClashes({ mode: 'hard', hardToleranceM: 0.005, checkContainment: false })
          expect(rows).toHaveLength(0)
          expect(Number(summary.detect_ns) / 1e6).toBeLessThan(100)
        } finally {
          session.dispose()
        }
      } finally {
        model.close()
      }
    }

    // #275: level (XY) and upright (YZ) zero-thickness sheets piercing a 2x2x20 m column detect at every tolerance.
    for (const [upright, expectedDepth] of [[false, 1.0], [true, 0.7]] as const) {
      const model = await runtime.createModel({ schema: 'IFC4X3_ADD2', timestamp: '2026-01-01T00:00:00' })
      try {
        const { bodyContext } = model.edit.bootstrap({ projectName: 'P' })
        const [sheetId, colId] = model.edit.transaction((tx) => {
          type Val = string | number | bigint | null | Val[] | { kind: 'enumeration'; value: string }
          const enc = (v: Val): any =>
            v === null ? { kind: 'omitted' } : typeof v === 'string' ? { kind: 'string', value: v } : typeof v === 'number' ? { kind: 'real64', value: v } : typeof v === 'bigint' ? { kind: 'ref', expressID: v } : Array.isArray(v) ? { kind: 'list', values: v.map(enc) } : v
          const make = (type: string, ...values: Val[]) => tx.createTyped(type, values.map(enc))
          const at = (p: number[]) => make('IfcLocalPlacement', null, make('IfcAxis2Placement3D', make('IfcCartesianPoint', p), null, null))
          const prod = (type: string, kind: string, item: bigint, p: number[]) =>
            make(type, model.edit.generateGlobalId(), null, null, null, null, at(p), make('IfcProductDefinitionShape', null, null, [make('IfcShapeRepresentation', bodyContext, 'Body', kind, [item])]), null, null)
          const corners = [[-50, -50], [50, -50], [50, 50], [-50, 50]].map(([a, b]) => (upright ? [0, a!, b!] : [a!, b!, 10]))
          const { meshIDs } = tx.addTriangleMeshes({ positions: Float64Array.from(corners.flat()), indices: Uint32Array.of(0, 1, 2, 0, 2, 3), offsets: Uint32Array.of(0, 0), closed: Uint8Array.of(0) })
          const box = make('IfcExtrudedAreaSolid', make('IfcRectangleProfileDef', { kind: 'enumeration', value: 'AREA' }, null, null, 2, 2), null, make('IfcDirection', [0, 0, 1]), 20)
          return [prod('IfcBuildingElementProxy', 'Tessellation', meshIDs[0]!, [0, 0, 0]), prod('IfcColumn', 'SweptSolid', box, [0.3, 12, 0])]
        })
        const session = await runtime.openSession(model.edit.save(), { worker: false })
        try {
          await session.prepareSnapshot({ render: {} })
          for (const hardToleranceM of [0, 0.001, 0.01, 0.1]) {
            const { rows } = await session.detectClashes({
              mode: 'hard',
              hardToleranceM,
              setA: [{ expressIDs: [Number(sheetId)] }],
              setB: [{ expressIDs: [Number(colId)] }],
            })
            expect(rows).toHaveLength(1)
            expect(rows[0]!.penetration_depth_m).toBeCloseTo(expectedDepth, 3)
          }
        } finally {
          session.dispose()
        }
      } finally {
        model.close()
      }
    }
  })

  it('measures outer-envelope depth for crossing and overlapping hollow pipes while excluding touching pipes and sleeves (#300)', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const real = (v: number) => (Number.isInteger(v) ? `${v}.` : String(v))
    const pipe = (id: number, name: string, radius: number, wall: number, axes: string) =>
      `#${id}=IFCCIRCLEHOLLOWPROFILEDEF(.AREA.,$,$,${real(radius)},${real(wall)});#${id + 1}=IFCEXTRUDEDAREASOLID(#${id},${axes},#8,2.);#${id + 2}=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#${id + 1}));#${id + 3}=IFCPRODUCTDEFINITIONSHAPE($,$,(#${id + 2}));#${id + 4}=IFCPIPESEGMENT('00000000000000000000${id}',$,'${name}',$,$,#7,#${id + 3},$,.RIGIDSEGMENT.);`
    const makeIfc = (a: [number, number], b: [number, number], off: number, across: boolean) => `ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);#3=IFCUNITASSIGNMENT((#5));
#4=IFCAXIS2PLACEMENT3D(#6,$,$);#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);#6=IFCCARTESIANPOINT((0.,0.,0.));#7=IFCLOCALPLACEMENT($,#4);#8=IFCDIRECTION((0.,0.,1.));
#30=IFCDIRECTION((1.,0.,0.));#31=IFCDIRECTION((0.,1.,0.));#32=IFCCARTESIANPOINT((${across ? '-1.' : '0.'},${real(off)},${across ? '1.' : '0.'}));#33=IFCAXIS2PLACEMENT3D(#32,${across ? '#30,#31' : '$,$'});
${pipe(10, 'A', a[0], a[1], '$')}${pipe(20, 'B', b[0], b[1], '#33')}ENDSEC;END-ISO-10303-21;`

    const cases: [string, [number, number], [number, number], number, boolean, number, number][] = [
      ['DN50 across DN150 through middle', [0.0841, 0.0045], [0.0302, 0.0029], 0, true, 0.058, 0.061],
      ['two DN100 across each other', [0.0572, 0.0036], [0.0572, 0.0036], 0, true, 0.111, 0.115],
      ['DN50 across 250 mm duct (0.6 mm sheet)', [0.125, 0.0006], [0.0302, 0.0029], 0, true, 0.058, 0.061],
      ['DN100 beside DN100, 19 mm too close', [0.0572, 0.0036], [0.0572, 0.0036], 0.0954, false, 0.0175, 0.0195],
      ['DN100 beside DN100, touching', [0.0572, 0.0036], [0.0572, 0.0036], 0.1144, false, 0, 0],
      ['DN50 lying on DN150, across', [0.0841, 0.0045], [0.0302, 0.0029], 0.1143, true, 0, 0],
      ['DN50 concentric inside DN150 sleeve', [0.0841, 0.0045], [0.0302, 0.0029], 0, false, 0, 0],
      ['DN50 offset inside DN150 sleeve', [0.0841, 0.0045], [0.0302, 0.0029], 0.04, false, 0, 0],
    ]
    for (const [label, a, b, off, across, minDepth, maxDepth] of cases) {
      const session = await runtime.openSession(new TextEncoder().encode(makeIfc(a, b, off, across)), { worker: false })
      try {
        await session.prepareSnapshot({})
        for (const hardToleranceM of [0, 0.001, 0.005]) {
          const { rows } = await session.detectClashes({ mode: 'hard', hardToleranceM })
          if (maxDepth === 0) {
            expect(rows, `${label} @ ${hardToleranceM}`).toHaveLength(0)
          } else {
            expect(rows, `${label} @ ${hardToleranceM}`).toHaveLength(1)
            expect(rows[0]!.penetration_depth_m, label).toBeGreaterThanOrEqual(minDepth)
            expect(rows[0]!.penetration_depth_m, label).toBeLessThanOrEqual(maxDepth)
          }
        }
      } finally {
        session.dispose()
      }
    }
  })

  it('handles interlocking combs cleanly across flush, separated, and clashing positions (#324)', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const runCombs = async (teeth: number, apartMm: number, pairs: number) => {
      const model = await runtime.createModel({ schema: 'IFC4' })
      try {
        const { bodyContext, spatial } = model.edit.bootstrap({
          projectName: 'P',
          lengthPrefix: 'milli',
          spatial: { site: 'S', building: 'B', storey: 'G' },
        })
        const edge = Array.from({ length: teeth }, (_, n) => [
          n * 100, 0, n * 100 + 50, 0, n * 100 + 50, 50, n * 100 + 100, 50,
        ]).flat()
        const long = teeth * 100
        const lower = [...edge, long, -50, 0, -50]
        const upper = [...edge, long, 100, 0, 100]
        const n = BigInt(lower.length / 2)
        const { solidIDs } = model.edit.addSweptSolids({
          profileKinds: new Uint8Array(2).fill(IfcProfileKind.polyline),
          profileParameters: new Float64Array(8),
          placements: { positions: new Float64Array(6) },
          kinds: new Uint8Array(2).fill(IfcSweepKind.extrusion),
          directions: Float64Array.of(0, 0, 1, 0, 0, 1),
          depthsOrAngles: Float64Array.of(50, 50),
          ringPoints: Float64Array.of(...lower, ...upper),
          ringOffsets: BigUint64Array.of(0n, n, 2n * n),
          profileRingOffsets: BigUint64Array.of(0n, 1n, 2n),
        })
        const every = Array.from({ length: 2 * pairs }, (_, q) => q)
        model.edit.addProducts({
          typeNames: every.map(() => 'IfcMember'),
          placements: {
            positions: Float64Array.from(every.flatMap((q) => [0, (q % 2) * apartMm, Math.floor(q / 2) * 200])),
          },
          containers: new BigUint64Array(2 * pairs).fill(spatial!.storey),
          bodyContext,
          items: BigUint64Array.from(every, (q) => solidIDs[q % 2]!),
          itemOffsets: BigUint64Array.from([...every, 2 * pairs], BigInt),
        })
        const session = await runtime.openSession(model.edit.save(), { worker: false })
        try {
          await session.prepareSnapshot()
          return await session.detectClashes({
            mode: 'hard',
            hardToleranceM: 0.0001,
            checkContainment: false,
          })
        } finally {
          session.dispose()
        }
      } finally {
        model.close()
      }
    }

    // Flush (0 mm) and separated (5 mm) combs report 0 hard clashes and stay well below the 50M budget.
    for (const apartMm of [0, 5]) {
      const r16 = await runCombs(16, apartMm, 10)
      expect(r16.rows, `16 teeth apart=${apartMm}mm`).toHaveLength(0)
      expect(r16.summary.partial).toBe(false)
    }
    // 100 pairs of 32-tooth flush combs previously exhausted the default 50M workBudget.
    const r32 = await runCombs(32, 0, 100)
    expect(r32.rows).toHaveLength(0)
    expect(r32.summary.partial).toBe(false)

    // Positive control: shifting the upper comb down by 1 mm detects the exact 1 mm clash.
    const overlap = await runCombs(16, -1, 1)
    expect(overlap.rows).toHaveLength(1)
    expect(overlap.rows[0]!.penetration_depth_m).toBeCloseTo(0.001, 4)

    // Point-length chord witness regression: [-1, 1]^3 cube vs 20-segment hollow pipe
    // (radius 1 m, wall 0.1 m, half-length 1 m) at (1.9998, 0, 0) in combined hard+clearance
    // mode must report a 0.192582 mm hard clash at 0.18 mm tolerance (not clearance).
    const model = await runtime.createModel({ schema: 'IFC4' })
    try {
      const { bodyContext, spatial } = model.edit.bootstrap({
        projectName: 'P',
        spatial: { site: 'S', building: 'B', storey: 'G' },
      })
      const sides = 20
      const pipePos: number[] = []
      const pipeIdx: number[] = []
      for (const [z, r] of [[-1, 1], [1, 1], [-1, 0.9], [1, 0.9]] as const) {
        for (let k = 0; k < sides; k++) {
          const ang = (2 * Math.PI * k) / sides
          pipePos.push(r * Math.cos(ang), r * Math.sin(ang), z)
        }
      }
      const quad = (a: number, b: number, c: number, d: number) => pipeIdx.push(a, b, c, a, c, d)
      for (let k = 0; k < sides; k++) {
        const j = (k + 1) % sides
        quad(k, j, j + sides, k + sides)
        quad(k + 2 * sides, k + 3 * sides, j + 3 * sides, j + 2 * sides)
        quad(k, k + 2 * sides, j + 2 * sides, j)
        quad(k + sides, j + sides, j + 3 * sides, k + 3 * sides)
      }
      const cubePos = [
        -1, -1, -1, 1, -1, -1, 1, 1, -1, -1, 1, -1,
        -1, -1, 1, 1, -1, 1, 1, 1, 1, -1, 1, 1,
      ]
      const cubeIdx = [
        0, 3, 2, 0, 2, 1, 4, 5, 6, 4, 6, 7,
        0, 1, 5, 0, 5, 4, 1, 2, 6, 1, 6, 5,
        2, 3, 7, 2, 7, 6, 3, 0, 4, 3, 4, 7,
      ]
      const { meshIDs } = model.edit.addTriangleMeshes({
        positions: Float64Array.from([...cubePos, ...pipePos]),
        indices: Uint32Array.from([...cubeIdx, ...pipeIdx]),
        offsets: Uint32Array.of(0, 0, cubePos.length / 3, cubeIdx.length / 3),
        closed: Uint8Array.of(1, 1),
      })
      model.edit.addProducts({
        typeNames: ['IfcMember', 'IfcPipeSegment'],
        placements: { positions: Float64Array.of(0, 0, 0, 1.9998, 0, 0) },
        containers: new BigUint64Array(2).fill(spatial!.storey),
        bodyContext,
        items: meshIDs,
        itemOffsets: BigUint64Array.of(0n, 1n, 2n),
      })
      const session = await runtime.openSession(model.edit.save(), { worker: false })
      try {
        await session.prepareSnapshot()
        const { rows } = await session.detectClashes({
          mode: 'both',
          hardToleranceM: 0.00018,
          clearanceM: 0.01,
        })
        expect(rows).toHaveLength(1)
        expect(rows[0]!.kind).toBe('hard')
        expect(rows[0]!.penetration_depth_m).toBeCloseTo(0.000192582, 6)
      } finally {
        session.dispose()
      }
    } finally {
      model.close()
    }
  })

  it('keeps curved open sheets fast and exact on curved vaults and cladding rails (#332)', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    type Mesh = { points: number[][]; faces: number[][] }
    const vault = (n: number, rise: number, lift: number, thick: number): Mesh => {
      const points: number[][] = []
      const faces: number[][] = []
      const at = (i: number, j: number) => i * (n + 1) + j + 1
      const k = (n + 1) ** 2
      const range = [...Array(n).keys()]
      for (const low of thick ? [0, thick] : [0]) {
        for (let i = 0; i <= n; i++) {
          for (let j = 0; j <= n; j++) {
            points.push([(10 * i) / n, (10 * j) / n, rise * Math.sin((Math.PI * i) / n) + lift - low])
          }
        }
      }
      for (const i of range) {
        for (const j of range) {
          faces.push([at(i, j), at(i + 1, j), at(i + 1, j + 1)], [at(i, j), at(i + 1, j + 1), at(i, j + 1)])
        }
      }
      if (!thick) return { points, faces }
      const rim = [
        ...range.map((i) => at(i, 0)),
        ...range.map((j) => at(n, j)),
        ...range.map((i) => at(n - i, n)),
        ...range.map((j) => at(0, n - j)),
      ]
      faces.push(
        ...faces.map((f) => f.map((v) => v + k).reverse()),
        ...rim.flatMap((a, i) => {
          const b = rim[(i + 1) % rim.length]!
          return [[a, a + k, b + k], [a, b + k, b]]
        }),
      )
      return { points, faces }
    }
    const runPair = async (a: Mesh, b: Mesh, hardToleranceM: number) => {
      const lines = [
        "#1=IFCPROJECT('0YvctVUKr0kugbFTf53O9L',$,'P',$,$,$,$,(#2),#5);",
        "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#3,$);",
        '#3=IFCAXIS2PLACEMENT3D(#4,$,$);',
        '#4=IFCCARTESIANPOINT((0.,0.,0.));',
        '#5=IFCUNITASSIGNMENT((#6));',
        '#6=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);',
        '#7=IFCLOCALPLACEMENT($,#3);',
      ]
      for (const [i, { points, faces }] of [a, b].entries()) {
        const k = 10 * i + 10
        lines.push(
          `#${k}=IFCCARTESIANPOINTLIST3D((${points.map((p) => `(${p.map((v) => v.toFixed(6))})`)}));`,
          `#${k + 1}=IFCTRIANGULATEDFACESET(#${k},$,$,(${faces.map((f) => `(${f})`)}),$);`,
          `#${k + 2}=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#${k + 1}));`,
          `#${k + 3}=IFCPRODUCTDEFINITIONSHAPE($,$,(#${k + 2}));`,
          `#${k + 4}=IFCBUILDINGELEMENTPROXY('${i}YvctVUKr0kugbFTf53O9M',$,$,$,$,#7,#${k + 3},$,$);`,
        )
      }
      const ifc = `ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n${lines.join('\n')}\nENDSEC;\nEND-ISO-10303-21;\n`
      const session = await runtime.openSession(new TextEncoder().encode(ifc), { worker: false })
      try {
        await session.prepareSnapshot()
        return await session.detectClashes({ mode: 'hard', checkContainment: false, hardToleranceM })
      } finally {
        session.dispose()
      }
    }

    const slab = vault(7, 2, 0, 0.1)
    for (const [n, expect5mm, exactDepth] of [
      [10, 1, 0.0234703],
      [14, 0, 0.0039631],
      [20, 1, 0.0096894],
    ] as const) {
      const sheet = vault(n, 2, -0.004, 0)
      const r5 = await runPair(sheet, slab, 0.005)
      expect(r5.rows, `curved n=${n} @ 5mm`).toHaveLength(expect5mm)
      expect(Number(r5.summary.detect_ns) / 1e6, `curved n=${n} @ 5mm ms`).toBeLessThan(500)
      if (expect5mm === 1) expect(r5.rows[0]!.penetration_depth_m).toBeCloseTo(exactDepth, 4)

      const r0 = await runPair(sheet, slab, 0)
      expect(r0.rows, `curved n=${n} @ 0mm`).toHaveLength(1)
      expect(r0.rows[0]!.penetration_depth_m).toBeCloseTo(exactDepth, 4)
    }

    // Positive control & order symmetry: n=14 at 12 mm penetration detects cleanly in both orders.
    const deep = vault(14, 2, -0.012, 0)
    const fwd = await runPair(deep, slab, 0.005)
    const rev = await runPair(slab, deep, 0.005)
    expect(fwd.rows).toHaveLength(1)
    expect(rev.rows).toHaveLength(1)
    expect(fwd.rows[0]!.penetration_depth_m).toBeGreaterThan(0.0115)
    expect(fwd.rows[0]!.penetration_depth_m).toBeCloseTo(rev.rows[0]!.penetration_depth_m, 7)
    expect(fwd.rows[0]!.contact_point[0]).toBeCloseTo(rev.rows[0]!.contact_point[0], 7)
    expect(fwd.rows[0]!.contact_point[1]).toBeCloseTo(rev.rows[0]!.contact_point[1], 7)
    expect(fwd.rows[0]!.contact_point[2]).toBeCloseTo(rev.rows[0]!.contact_point[2], 7)

    // Cyclic vertex-order invariance on a single crossing triangle (PR #344 Finding 3).
    const cube: Mesh = {
      points: [
        [0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0],
        [0, 0, 1], [1, 0, 1], [1, 1, 1], [0, 1, 1],
      ],
      faces: [
        [1, 3, 2], [1, 4, 3], [5, 6, 7], [5, 7, 8],
        [1, 2, 6], [1, 6, 5], [2, 3, 7], [2, 7, 6],
        [3, 4, 8], [3, 8, 7], [4, 1, 5], [4, 5, 8],
      ],
    }
    for (const high of [0.03125, 0.031251]) {
      const hExact = Math.fround(high)
      let refDepth: number | null = null
      let refCp: number[] | null = null
      const basePts = [
        [0.25, 0.625, 0.03125],
        [0.5, 0.875, high],
        [-0.25, 0.625, 0.03125],
      ]
      for (let rotIdx = 0; rotIdx < 3; rotIdx++) {
        const triSheet: Mesh = {
          points: basePts.slice(rotIdx).concat(basePts.slice(0, rotIdx)),
          faces: [[1, 2, 3]],
        }
        const rLow = await runPair(triSheet, cube, 0.001)
        expect(rLow.rows).toHaveLength(1)
        expect(rLow.rows[0]!.penetration_depth_m).toBeCloseTo(hExact, 7)
        if (refDepth === null) {
          refDepth = rLow.rows[0]!.penetration_depth_m
          refCp = [...rLow.rows[0]!.contact_point]
        } else {
          expect(rLow.rows[0]!.penetration_depth_m).toBe(refDepth)
          expect(rLow.rows[0]!.contact_point).toEqual(refCp)
        }
        const rBelow = await runPair(triSheet, cube, hExact - 1e-12)
        expect(rBelow.rows).toHaveLength(1)
        const rAt = await runPair(triSheet, cube, hExact)
        expect(rAt.rows).toHaveLength(1)
        const rAbove = await runPair(triSheet, cube, hExact + 1e-12)
        expect(rAbove.rows).toHaveLength(0)
      }
    }

    // 64-triangle crossing strip with a 0.031251 vertex peak (standalone and paired
    // with an unrelated 64-triangle exterior strip) must preserve exact depth and
    // Contact X = 0.375 regardless of BVH path selection (PR #344 Round-2 P2).
    const peakExact = Math.fround(0.031251)
    for (const otherSteps of [0, 32, 33]) {
      const strip: Mesh = { points: [], faces: [] }
      for (const compIdx of [0, 1]) {
        const steps = compIdx === 0 ? 32 : otherSteps
        if (!steps) continue
        const start = strip.points.length + 1
        for (let j = 0; j <= steps; j++) {
          const x = compIdx === 0 ? -0.25 + j / steps : 2 + j / steps
          const z = compIdx === 1 ? 0.015625 : j === 16 ? 0.031251 : 0.03125
          strip.points.push([x, 0.375, z], [x, 0.625, z])
          const u = start + 2 * j
          if (j > 0) strip.faces.push([u - 2, u, u + 1], [u - 2, u + 1, u - 1])
        }
      }
      for (const tol of [0.001, peakExact]) {
        const res = await runPair(strip, cube, tol)
        expect(res.rows, `strip other=${otherSteps} tol=${tol}`).toHaveLength(1)
        expect(res.rows[0]!.penetration_depth_m).toBe(peakExact)
        expect(res.rows[0]!.contact_point[0]).toBeCloseTo(0.375, 12)
      }
      const resAbove = await runPair(strip, cube, peakExact + 1e-12)
      expect(resAbove.rows, `strip other=${otherSteps} above`).toHaveLength(0)
    }
  })
})
