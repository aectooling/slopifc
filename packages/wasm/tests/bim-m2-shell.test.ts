import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { expect, it } from 'vitest'
import { readFileSync } from 'node:fs'
import { createSlopIfc, IfcAbiError, IfcProfileKind, IfcSweepKind } from '../src/index.js'
import { createWasmConversionBridge, createWasmRawApi } from '../src/abi/raw-api.js'
import { SLOPIFC_WASM_ABI_VERSION } from '../src/abi/constants.js'

it.each(['local', 'worker'])(
  'round trips shell authoring and spatial snapshots in a %s session',
  (mode) => {
    execFileSync('bun', [fileURLToPath(new URL('fixtures/bim-m2-session.mjs', import.meta.url)), mode], {
      timeout: 60000,
    })
  },
  65000,
)

const seed = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url), 'utf8')
const runtime = createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })
function withRows(rows: string) {
  return new TextEncoder().encode(seed.replace(/ENDSEC;\s*END-ISO/, rows + '\nENDSEC;\nEND-ISO'))
}

it('keeps externally referenced grid axes and rolls the entire grid edit back', async () => {
  const model = await (
    await runtime
  ).open(
    withRows(`#21=IFCCARTESIANPOINT((0.,0.));
#22=IFCCARTESIANPOINT((1000.,0.));
#23=IFCPOLYLINE((#21,#22));
#24=IFCGRIDAXIS('A',#23,.T.);
#25=IFCGRIDAXIS('B',#23,.T.);
#26=IFCGRIDAXIS('1',#23,.T.);
#27=IFCGRID('0U0oF1wNT4JAc2nDVNnrpA',$,'Grid',$,$,#16,$,(#24,#25),(#26),$,$);
#28=IFCRELCONTAINEDINSPATIALSTRUCTURE('1U0oF1wNT4JAc2nDVNnrpA',$,$,$,(#27),#17);
#29=IFCVIRTUALGRIDINTERSECTION((#24,#26),(0.,0.));`),
  )
  try {
    const before = model.edit.save()
    expect(() =>
      model.edit.updateGrid({
        gridId: 27,
        name: 'Changed',
        uAxes: [{ axisId: 25, tag: 'B', start: [0, 0], end: [1000, 0] }],
      }),
    ).toThrowError(expect.objectContaining({ code: 'unsupported_grid_axis' }))
    expect(model.edit.save()).toEqual(before)
  } finally {
    model.close()
  }
})

it('normalizes a downward foreign indexed polygon slab before resizing', async () => {
  const model = await (
    await runtime
  ).open(
    withRows(`#21=IFCCARTESIANPOINTLIST2D(((0.,0.),(3000.,0.),(3000.,2000.),(0.,2000.),(0.,0.)));
#22=IFCINDEXEDPOLYCURVE(#21,$,$);
#23=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#22);
#24=IFCDIRECTION((0.,0.,-1.));
#25=IFCEXTRUDEDAREASOLID(#23,#7,#24,200.);
#26=IFCSHAPEREPRESENTATION(#9,'Body','SweptSolid',(#25));
#27=IFCPRODUCTDEFINITIONSHAPE($,$,(#26));
#28=IFCLOCALPLACEMENT(#16,#7);
#29=IFCSLAB('0U0oF1wNT4JAc2nDVNnrpA',$,'Imported',$,$,#28,#27,$,.FLOOR.);
#30=IFCRELCONTAINEDINSPATIALSTRUCTURE('1U0oF1wNT4JAc2nDVNnrpA',$,$,$,(#29),#17);`),
  )
  try {
    expect(model.edit.recognizeSlab(29)).toMatchObject({ baseZ: -200, thickness: 200 })
    model.edit.updateSlab({ slabId: 29, thickness: 250 })
    expect(model.edit.recognizeSlab(29)).toMatchObject({ baseZ: -200, thickness: 250 })
  } finally {
    model.close()
  }
})

it('forks a shared storey placement and refuses a child branch shared across levels', async () => {
  const rows = `#21=IFCBUILDINGSTOREY('0U0oF1wNT4JAc2nDVNnrpA',$,'Other',$,$,#16,$,$,.ELEMENT.,0.);
#22=IFCRELAGGREGATES('1U0oF1wNT4JAc2nDVNnrpA',$,$,$,#15,(#21));
#23=IFCLOCALPLACEMENT(#16,#7);
#24=IFCWALL('2U0oF1wNT4JAc2nDVNnrpA',$,'Wall',$,$,#23,$,$,$);
#25=IFCRELCONTAINEDINSPATIALSTRUCTURE('3U0oF1wNT4JAc2nDVNnrpA',$,$,$,(#24),#17);`
  const rt = await runtime
  for (const crossing of [false, true]) {
    const model = await rt.open(
      withRows(
        rows +
          (crossing
            ? `
#26=IFCWALL('0U0oF1wNT4JAc2nDVNnrpB',$,'Sibling',$,$,#23,$,$,$);
#27=IFCRELCONTAINEDINSPATIALSTRUCTURE('1U0oF1wNT4JAc2nDVNnrpB',$,$,$,(#26),#21);`
            : ''),
      ),
    )
    try {
      const before = model.edit.save()
      if (crossing) {
        expect(() => model.edit.updateStorey({ storeyId: 17, elevation: 3600 })).toThrowError(
          expect.objectContaining({ code: 'unsupported_placement' }),
        )
        expect(model.edit.save()).toEqual(before)
      } else {
        model.edit.updateStorey({ storeyId: 17, elevation: 3600 })
        const placement = model.getEntities().get(17)!.getRef('ObjectPlacement')!.getExpressID()
        expect(placement).not.toBe(16n)
        expect(model.getEntities().get(23)!.getRef(0)!.getExpressID()).toBe(placement)
        expect(model.edit.recognizeStorey(21).elevation).toBe(0)
      }
    } finally {
      model.close()
    }
  }
})

it('keeps a foreign storey product stationary below an indirectly shared placement', async () => {
  const model = await (await runtime).open(withRows(`#21=IFCLOCALPLACEMENT(#14,#7);
#22=IFCBUILDINGSTOREY('0U0oF1wNT4JAc2nDVNnrpA',$,'Other',$,$,#21,$,$,.ELEMENT.,0.);
#23=IFCRELAGGREGATES('1U0oF1wNT4JAc2nDVNnrpA',$,$,$,#15,(#22));
#24=IFCLOCALPLACEMENT(#16,#7);
#25=IFCLOCALPLACEMENT(#24,#7);
#26=IFCWALL('2U0oF1wNT4JAc2nDVNnrpA',$,'Other wall',$,$,#25,$,$,$);
#27=IFCRELCONTAINEDINSPATIALSTRUCTURE('3U0oF1wNT4JAc2nDVNnrpA',$,$,$,(#26),#22);`))
  try {
    expect(model.edit.recognizeStorey(17).sharedPlacement).toBe(true)
    const placements = () => [16, 24, 25].map(id => model.getEntities().get(id)!.rawLine().slice())
    const before = placements()
    model.edit.updateStorey({ storeyId: 17, elevation: 3600 })
    expect(model.getEntities().get(17)!.getRef(5)!.getExpressID()).not.toBe(16n)
    expect(placements()).toEqual(before)
  } finally { model.close() }
})

it.each([true, false])('classifies a structural analysis model sharing a storey placement (owned=%s)', async owned => {
  const analysis = "#21=IFCSTRUCTURALANALYSISMODEL('0U0oF1wNT4JAc2nDVNnrpA',$,'Analysis',$,$,.LOADING_3D.,$,$,$,#16);"
  const aggregate = "#22=IFCRELAGGREGATES('1U0oF1wNT4JAc2nDVNnrpA',$,$,$,#17,(#21));"
  const model = await (await runtime).open(withRows(owned ? analysis + '\n' + aggregate : analysis))
  try {
    expect(model.edit.recognizeStorey(17).sharedPlacement).toBe(!owned)
    model.edit.updateStorey({ storeyId: 17, elevation: 3600 })
    expect(model.getEntities().get(21)!.getRef(9)!.getExpressID()).toBe(16n)
    expect(model.getEntities().get(17)!.getRef(5)!.getExpressID() === 16n).toBe(owned)
    expect(model.getEntities().get(16)!.getRef(1)!.getExpressID() === 7n).toBe(!owned)
  } finally { model.close() }
})

it('refuses resizing a door with a non-parametric frame', async () => {
  const rt = await runtime
  const seedModel = await rt.open(new TextEncoder().encode(seed))
  let source: string
  let doorId: bigint
  try {
    const { wallId } = seedModel.edit.createWall({ storeyId: 17, start: [0, 0], end: [4000, 0], height: 3000, thickness: 200, baseZ: 0, name: 'Wall' })
    ;({ doorId } = seedModel.edit.placeHostedDoor({ wallId, offsetAlongWall: 400, height: 2000, width: 900, frameDepth: 80, frameWidth: 50, name: 'Door' }))
    source = new TextDecoder().decode(seedModel.edit.save()).replace(/(IFCSHAPEREPRESENTATION\([^\n]*?'Body','SweptSolid',\(#\d+,#\d+,#\d+),#\d+\)\);/, '$1));')
  } finally { seedModel.close() }
  const model = await rt.open(new TextEncoder().encode(source))
  try {
    expect(() => model.edit.updateHostedDoor({ doorId, width: 1000 })).toThrowError(expect.objectContaining({ code: 'unsupported_door_frame' }))
  } finally { model.close() }
})

it('does not rerun large BIM commands or skip entity numbers when answer exceeds 1,024 bytes (#206)', async () => {
  const rt = await runtime
  for (const [columns, rows] of [[1, 1], [7, 6], [7, 7], [12, 12]] as const) {
    const model = await rt.createModel({ schema: 'IFC4' })
    try {
      const storeyId = model.edit.bootstrap({
        projectName: 'P',
        lengthPrefix: 'milli',
        spatial: { site: 'S', building: 'B', storey: 'G' },
      }).spatial!.storey
      const numbers = () => [...new TextDecoder().decode(model.edit.save()).matchAll(/^#(\d+)=/gm)].map(m => Number(m[1]))
      const last = Math.max(...numbers())
      const { memberIds, plateIds } = model.edit.createCurtainWall({
        storeyId,
        name: 'C',
        start: [0, 0],
        end: [4000, 0],
        baseZ: 0,
        height: 3000,
        columns,
        rows,
        mullionWidth: 50,
        mullionDepth: 100,
        transomHeight: 50,
        panelThickness: 20,
      })
      const made = numbers().filter(n => n > last)
      expect(memberIds.length).toBe((columns + 1) + columns * (rows + 1))
      expect(plateIds.length).toBe(columns * rows)
      expect(Math.min(...made) - last - 1).toBe(0)
      expect(Math.max(...made) - last).toBe(made.length)
    } finally {
      model.close()
    }
  }
})

it('previewProductDelete and removeProducts accept more than 500 products in one call (#243)', async () => {
  const rt = await runtime
  const model = await rt.createModel({ schema: 'IFC4' })
  try {
    model.edit.bootstrap({ projectName: 'P' })
    const count = 505
    const ids = model.edit.transaction(tx =>
      Array.from({ length: count }, () =>
        tx.createTyped('IfcFurniture', { GlobalId: { kind: 'string', value: model.edit.generateGlobalId() } }),
      ),
    )
    const plan = model.edit.previewProductDelete(ids)
    expect(plan.products).toHaveLength(count)
    expect(plan.removed.count).toBe(count)

    const revBefore = model.edit.getRevision()
    const revAfter = model.edit.removeProducts(ids)
    expect(revAfter).toBe(revBefore + 1n)
    expect([...model.getEntities().byType('IFCFURNITURE')]).toHaveLength(0)

    // Removing all 505 products was one undoable revision
    model.edit.undo()
    expect([...model.getEntities().byType('IFCFURNITURE')]).toHaveLength(count)
  } finally {
    model.close()
  }
})

it('legacy BIM fallback never retries mutating commands but still retries read-only queries (#206)', () => {
  const memory = new WebAssembly.Memory({ initial: 4 })
  let cursor = 4096
  let commandCalls = 0
  let queryCalls = 0
  const fakeInstance = {
    exports: {
      memory,
      slopifc_wasm_abi_version: () => SLOPIFC_WASM_ABI_VERSION,
      slopifc_wasm_scratch_ptr: () => 64,
      slopifc_wasm_scratch_len: () => 1024,
      slopifc_wasm_edit_input_alloc: (count: number, outPtr: number) => {
        const ptr = cursor
        cursor += count * 8
        new DataView(memory.buffer).setUint32(outPtr, ptr, true)
        return 0
      },
      slopifc_wasm_ids_free: () => 0,
      slopifc_wasm_edit_bim_command: (_h: number, _v: number, _p: number, _l: number, _out: number, _cap: number, neededPtr: number) => {
        commandCalls += 1
        new DataView(memory.buffer).setUint32(neededPtr, 70000, true)
        return 0
      },
      slopifc_wasm_edit_bim_query: (_h: number, _v: number, _p: number, _l: number, outPtr: number, cap: number, neededPtr: number) => {
        queryCalls += 1
        const view = new DataView(memory.buffer)
        if (cap < 70000) {
          view.setUint32(neededPtr, 70000, true)
          return 0
        }
        // Encode a 1-element tuple [42n]: tag 12, count 1, tag 10, u64 42n (14 bytes).
        view.setUint8(outPtr, 12)
        view.setUint32(outPtr + 1, 1, true)
        view.setUint8(outPtr + 5, 10)
        view.setBigUint64(outPtr + 6, 42n, true)
        view.setUint32(neededPtr, 14, true)
        return 0
      },
    },
  } as unknown as WebAssembly.Instance

  const raw = createWasmRawApi(fakeInstance, memory, createWasmConversionBridge(memory))
  const dummyInput = { kind: 'list' as const, values: [{ kind: 'integer' as const, value: 1n }, { kind: 'ref' as const, expressID: 1n }] }

  expect(() => raw.editBim(1, true, dummyInput)).toThrowError(IfcAbiError)
  expect(() => raw.editBim(1, true, dummyInput)).toThrow(/slopifc_wasm_edit_bim_exec/)
  expect(commandCalls).toBe(2) // once per explicit call above, NEVER retried internally

  const queryResult = raw.editBim(1, false, dummyInput)
  expect(queryCalls).toBe(2)
  expect(queryResult).toEqual([42n])
})

it('addSweptSolids accepts thin walls, far offsets, and short tile edges while rejecting touching voids (#244)', async () => {
  const rt = await runtime
  for (const [size, wall, milli] of [
    [0.1, 0.001, true],
    [0.1, 0.0006, false],
    [0.02, 0.0005, true],
    [10, 0.001, true],
  ] as const) {
    const model = await rt.createModel({ schema: 'IFC4' })
    const k = milli ? 1000 : 1
    const sq = (a: number, b: number) => [a, a, b, a, b, b, a, b].map(v => v * k)
    try {
      model.edit.bootstrap({ projectName: 'P', ...(milli ? { lengthPrefix: 'milli' as const } : {}) })
      const res = model.edit.addSweptSolids({
        profileKinds: Uint8Array.of(IfcProfileKind.polyline),
        profileParameters: new Float64Array(4),
        placements: { positions: new Float64Array(3) },
        kinds: Uint8Array.of(IfcSweepKind.extrusion),
        directions: Float64Array.of(0, 0, 1),
        depthsOrAngles: Float64Array.of(k),
        ringPoints: Float64Array.from([...sq(0, size), ...sq(wall, size - wall)]),
        ringOffsets: BigUint64Array.of(0n, 4n, 8n),
        profileRingOffsets: BigUint64Array.of(0n, 2n),
      })
      expect(res.solidIDs).toHaveLength(1)
    } finally {
      model.close()
    }
  }

  // Far-offset frame (150 m) and short corner cuts (5 mm at 150 m, 0.5 mm at origin) + negative touching-void control
  const sq = (a: number, b: number) => [a, a, b, a, b, b, a, b]
  const model = await rt.createModel({ schema: 'IFC4' })
  try {
    model.edit.bootstrap({ projectName: 'P' })
    const at = 150
    const wall = 0.005
    expect(
      model.edit.addSweptSolids({
        profileKinds: Uint8Array.of(IfcProfileKind.polyline, IfcProfileKind.polyline, IfcProfileKind.polyline),
        profileParameters: new Float64Array(12),
        placements: { positions: new Float64Array(9) },
        kinds: Uint8Array.of(IfcSweepKind.extrusion, IfcSweepKind.extrusion, IfcSweepKind.extrusion),
        directions: Float64Array.of(0, 0, 1, 0, 0, 1, 0, 0, 1),
        depthsOrAngles: Float64Array.of(0.01, 0.01, 0.01),
        ringPoints: Float64Array.from([
          ...sq(at, at + 1),
          ...sq(at + wall, at + 1 - wall),
          at, 0, at + 1, 0, at + 1, 1, at + 0.005, 1, at, 1 - 0.005,
          0, 0, 1, 0, 1, 1, 0.0005, 1, 0, 1 - 0.0005,
        ]),
        ringOffsets: BigUint64Array.of(0n, 4n, 8n, 13n, 18n),
        profileRingOffsets: BigUint64Array.of(0n, 2n, 3n, 4n),
      }).solidIDs,
    ).toHaveLength(3)

    expect(() =>
      model.edit.addSweptSolids({
        profileKinds: Uint8Array.of(IfcProfileKind.polyline),
        profileParameters: new Float64Array(4),
        placements: { positions: new Float64Array(3) },
        kinds: Uint8Array.of(IfcSweepKind.extrusion),
        directions: Float64Array.of(0, 0, 1),
        depthsOrAngles: Float64Array.of(1),
        ringPoints: Float64Array.from([...sq(0, 1), 0, 0.2, 0.8, 0.2, 0.8, 0.8, 0, 0.8]),
        ringOffsets: BigUint64Array.of(0n, 4n, 8n),
        profileRingOffsets: BigUint64Array.of(0n, 2n),
      }),
    ).toThrowError(expect.objectContaining({ code: 'invalid_profile' }))

    // Unrenderable ultra-thin walls (0.002 mm on 1 m, 1 m @ 150 m, 100 m) are rejected at authoring time.
    for (const [size, offset] of [[1, 0], [1, 150], [100, 0]] as const) {
      expect(() =>
        model.edit.addSweptSolids({
          profileKinds: Uint8Array.of(IfcProfileKind.polyline),
          profileParameters: new Float64Array(4),
          placements: { positions: new Float64Array(3) },
          kinds: Uint8Array.of(IfcSweepKind.extrusion),
          directions: Float64Array.of(0, 0, 1),
          depthsOrAngles: Float64Array.of(1),
          ringPoints: Float64Array.from([...sq(offset, offset + size), ...sq(offset + 2e-6, offset + size - 2e-6)]),
          ringOffsets: BigUint64Array.of(0n, 4n, 8n),
          profileRingOffsets: BigUint64Array.of(0n, 2n),
        }),
      ).toThrowError(expect.objectContaining({ code: 'invalid_profile' }))
    }
  } finally {
    model.close()
  }

  // Site-offset profiles in mm units (5 mm @ 300 m, 0.025 mm @ 150.1 m) remain accepted,
  // while 0.002 mm slivers are rejected cleanly at authoring time.
  const mmModel = await rt.createModel({ schema: 'IFC4' })
  try {
    mmModel.edit.bootstrap({ projectName: 'P', lengthPrefix: 'milli' })
    expect(
      mmModel.edit.addSweptSolids({
        profileKinds: Uint8Array.of(IfcProfileKind.polyline, IfcProfileKind.polyline),
        profileParameters: new Float64Array(8),
        placements: { positions: new Float64Array(6) },
        kinds: Uint8Array.of(IfcSweepKind.extrusion, IfcSweepKind.extrusion),
        directions: Float64Array.of(0, 0, 1, 0, 0, 1),
        depthsOrAngles: Float64Array.of(1000, 1000),
        ringPoints: Float64Array.from([
          ...sq(300000, 301000),
          ...sq(300005, 300995),
          ...sq(150100, 151100),
          ...sq(150100.025, 151099.975),
        ]),
        ringOffsets: BigUint64Array.of(0n, 4n, 8n, 12n, 16n),
        profileRingOffsets: BigUint64Array.of(0n, 2n, 4n),
      }).solidIDs,
    ).toHaveLength(2)
    expect(() =>
      mmModel.edit.addSweptSolids({
        profileKinds: Uint8Array.of(IfcProfileKind.polyline),
        profileParameters: new Float64Array(4),
        placements: { positions: new Float64Array(3) },
        kinds: Uint8Array.of(IfcSweepKind.extrusion),
        directions: Float64Array.of(0, 0, 1),
        depthsOrAngles: Float64Array.of(1000),
        ringPoints: Float64Array.from([...sq(0, 1000), ...sq(0.002, 999.998)]),
        ringOffsets: BigUint64Array.of(0n, 4n, 8n),
        profileRingOffsets: BigUint64Array.of(0n, 2n),
      }),
    ).toThrowError(expect.objectContaining({ code: 'invalid_profile' }))
  } finally {
    mmModel.close()
  }

  // Room boundary detection still rejects nonadjacent 0.5 mm indentations.
  const roomModel = await rt.createModel({ schema: 'IFC4' })
  try {
    const storeyId = roomModel.edit.bootstrap({
      projectName: 'P',
      lengthPrefix: 'milli',
      spatial: { site: 'S', building: 'B', storey: 'G' },
    }).spatial!.storey
    expect(() =>
      roomModel.edit.detectRoomBoundary({
        storeyId,
        point: [500, 1500],
        extraLines: [
          [[0, 0], [4000, 0]],
          [[4000, 0], [4000, 3000]],
          [[4000, 3000], [2100, 3000]],
          [[2100, 3000], [2000, 0.5]],
          [[2000, 0.5], [1900, 3000]],
          [[1900, 3000], [0, 3000]],
          [[0, 3000], [0, 0]],
        ],
      }),
    ).toThrowError(expect.objectContaining({ code: 'degenerate_room_boundary' }))
  } finally {
    roomModel.close()
  }
})

it('removing a hole before its door leaves zero orphaned placements (#247)', async () => {
  const rt = await runtime
  for (const order of [['door', 'hole'], ['hole', 'door']] as const) {
    const model = await rt.createModel({ schema: 'IFC4' })
    try {
      model.edit.bootstrap({ projectName: 'P' })
      const text = (value: string) => ({ kind: 'string', value }) as const
      const ref = (expressID: bigint) => ({ kind: 'ref', expressID }) as const
      const none = { kind: 'omitted' } as const
      const list = (values: readonly number[]) => ({ kind: 'list', values: values.map(v => ({ kind: 'real64' as const, value: v })) }) as const
      const ids = model.edit.transaction(tx => {
        const makeProduct = (ifc: string, parent?: bigint) => {
          const pt = tx.createTyped('IfcCartesianPoint', { Coordinates: list([0, 0, 0]) })
          const ax = tx.createTyped('IfcAxis2Placement3D', { Location: ref(pt) })
          const place = tx.createTyped('IfcLocalPlacement', {
            PlacementRelTo: parent !== undefined ? ref(parent) : none,
            RelativePlacement: ref(ax),
          })
          const prod = tx.createTyped(ifc, {
            GlobalId: text(model.edit.generateGlobalId()),
            ObjectPlacement: ref(place),
          })
          return { prod, place }
        }
        const slab = makeProduct('IfcSlab')
        const hole = makeProduct('IfcOpeningElement', slab.place)
        const door = makeProduct('IfcDoor', hole.place)
        tx.createTyped('IfcRelVoidsElement', {
          GlobalId: text(model.edit.generateGlobalId()),
          RelatingBuildingElement: ref(slab.prod),
          RelatedOpeningElement: ref(hole.prod),
        })
        tx.createTyped('IfcRelFillsElement', {
          GlobalId: text(model.edit.generateGlobalId()),
          RelatingOpeningElement: ref(hole.prod),
          RelatedBuildingElement: ref(door.prod),
        })
        return { slab: slab.prod, hole: hole.prod, door: door.prod }
      })
      for (const name of order) model.edit.removeProducts([ids[name]])
      expect([...model.getEntities().byType('IFCLOCALPLACEMENT')]).toHaveLength(1)
    } finally {
      model.close()
    }
  }
})

it('two fillings in one opening allow all wall and door commands while rejecting one door in two openings (#241)', async () => {
  const rt = await runtime
  const text = (value: string) => ({ kind: 'string', value }) as const
  const ref = (expressID: bigint) => ({ kind: 'ref', expressID }) as const
  const none = { kind: 'omitted' } as const

  async function build() {
    const model = await rt.createModel({ schema: 'IFC4' })
    const edit = model.edit
    const storeyId = edit.bootstrap({
      projectName: 'P',
      lengthPrefix: 'milli',
      spatial: { site: 'S', building: 'B', storey: 'G' },
    }).spatial!.storey
    const { wallId } = edit.createWall({
      storeyId,
      start: [0, 0],
      end: [5000, 0],
      baseZ: 0,
      thickness: 200,
      height: 3000,
      name: 'Wall',
    })
    const door = edit.placeHostedDoor({
      wallId,
      offsetAlongWall: 1000,
      width: 900,
      height: 2100,
      frameWidth: 50,
      frameDepth: 100,
      name: 'Door',
    })
    const place = model.getEntities().get(door.doorId)!.get('ObjectPlacement')
    edit.transaction(tx => {
      const plug = tx.createTyped('IfcWall', {
        GlobalId: text(edit.generateGlobalId()),
        Name: text('Closed'),
        ObjectPlacement: place.kind === 'ref' ? ref(place.expressID) : none,
      })
      tx.createTyped('IfcRelFillsElement', {
        GlobalId: text(edit.generateGlobalId()),
        RelatingOpeningElement: ref(door.openingId),
        RelatedBuildingElement: ref(plug),
      })
    })
    return { model, edit, storeyId, ...door }
  }

  const actions: Array<(b: Awaited<ReturnType<typeof build>>) => unknown> = [
    b => expect(b.edit.recognizeWall(b.wallId).openingIds).toEqual([b.openingId]),
    b => b.edit.updateWall({ wallId: b.wallId, height: 3100 }),
    b => b.edit.updateWall({ wallId: b.wallId, thickness: 250 }),
    b => b.edit.updateWall({ wallId: b.wallId, start: [0, 100], end: [5000, 100] }),
    b =>
      b.edit.joinWalls({
        wallAId: b.edit.createWall({
          storeyId: b.storeyId,
          start: [5000, 0],
          end: [5000, 4000],
          baseZ: 0,
          thickness: 200,
          height: 3000,
          name: 'Other',
        }).wallId,
        wallBId: b.wallId,
      }),
    b =>
      b.edit.placeHostedDoor({
        wallId: b.wallId,
        offsetAlongWall: 3000,
        width: 900,
        height: 2100,
        frameWidth: 50,
        frameDepth: 100,
        name: 'Door 2',
      }),
    b => expect(b.edit.recognizeHostedDoor(b.doorId).width).toBe(900),
    b => {
      // Position move updates the shared opening and all fillings together cleanly.
      b.edit.updateHostedDoor({ doorId: b.doorId, offsetAlongWall: 1400, sillHeight: 100 })
      expect(b.edit.recognizeHostedDoor(b.doorId)).toMatchObject({
        offsetAlongWall: 1400,
        sillHeight: 100,
        width: 900,
        height: 2100,
      })
      // Resizing a shared opening refuses cleanly with ambiguous_host.
      expect(() => b.edit.updateHostedDoor({ doorId: b.doorId, width: 1000 })).toThrowError(
        expect.objectContaining({ code: 'ambiguous_host' }),
      )
      expect(b.edit.recognizeHostedDoor(b.doorId).width).toBe(900)
    },
  ]
  for (const run of actions) {
    const built = await build()
    try {
      run(built)
    } finally {
      built.model.close()
    }
  }

  // Negative control: one door filling TWO openings simultaneously must still throw ambiguous_host.
  const neg = await build()
  try {
    const door2 = neg.edit.placeHostedDoor({
      wallId: neg.wallId,
      offsetAlongWall: 3000,
      width: 900,
      height: 2100,
      frameWidth: 50,
      frameDepth: 100,
      name: 'Door 2',
    })
    neg.edit.transaction(tx => {
      tx.createTyped('IfcRelFillsElement', {
        GlobalId: text(neg.edit.generateGlobalId()),
        RelatingOpeningElement: ref(door2.openingId),
        RelatedBuildingElement: ref(neg.doorId),
      })
    })
    expect(() => neg.edit.recognizeHostedDoor(neg.doorId)).toThrowError(
      expect.objectContaining({ code: 'ambiguous_host' }),
    )
    expect(() => neg.edit.updateHostedDoor({ doorId: neg.doorId, width: 1000 })).toThrowError(
      expect.objectContaining({ code: 'ambiguous_host' }),
    )
  } finally {
    neg.model.close()
  }
})

it('reports nested ports and protects shared parts across the whole selection', async () => {
  const model = await (await runtime).open(withRows(`#21=IFCPIPESEGMENT('0U0oF1wNT4JAc2nDVNnrpA',$,'A',$,$,$,$,$,.RIGIDSEGMENT.);
#22=IFCPIPESEGMENT('1U0oF1wNT4JAc2nDVNnrpA',$,'B',$,$,$,$,$,.RIGIDSEGMENT.);
#23=IFCDISTRIBUTIONPORT('2U0oF1wNT4JAc2nDVNnrpA',$,'Shared',$,$,$,$,.SINK.,.PIPE.,.CHEMICAL.);
#24=IFCDISTRIBUTIONPORT('3U0oF1wNT4JAc2nDVNnrpA',$,'Private',$,$,$,$,.SINK.,.PIPE.,.CHEMICAL.);
#25=IFCRELNESTS('0U0oF1wNT4JAc2nDVNnrpB',$,$,$,#21,(#24,#23));
#26=IFCRELNESTS('1U0oF1wNT4JAc2nDVNnrpB',$,$,$,#22,(#23));`))
  try {
    const e = model.edit
    const before = e.save()
    const revision = e.getRevision()
    expect(e.previewProductDelete([21]).survivingPartIds).toEqual([23n, 24n])
    expect(e.removeProductsWithResult([21]).survivingPartIds).toEqual([23n, 24n])
    e.undo()
    expect(e.save()).toEqual(before)
    expect(() => e.removeProductsWithResult([21], { expectedRevision: revision, cascadeParts: true }))
      .toThrowError(expect.objectContaining({ code: 'stale_revision' }))
    const stale = { expectedRevision: revision, cascadeParts: true }
    const targets = [21]
    Object.defineProperty(targets, 0, { get() { stale.expectedRevision = e.getRevision(); return 21 } })
    expect(() => e.removeProducts(targets, stale)).toThrowError(expect.objectContaining({ code: 'stale_revision' }))
    expect(() => e.removeProductsWithResult([21], {
      expectedRevision: revision,
      get cascadeParts() { this.expectedRevision = e.getRevision(); return true },
    })).toThrowError(expect.objectContaining({ code: 'stale_revision' }))
    expect(e.save()).toEqual(before)
    for (const cascadeParts of [1, 'false', null] as unknown as boolean[]) {
      expect(() => e.removeProducts([21], { cascadeParts })).toThrow(/cascadeParts/)
    }
    const plan = e.previewProductDelete([21], { cascadeParts: true })
    expect(plan.survivingPartIds).toEqual([23n])
    let flags = 0, revisions = 0
    const result = e.removeProductsWithResult([21], {
      get cascadeParts() { flags++; return true },
      get expectedRevision() { revisions++; return plan.revision },
    })
    expect([flags, revisions]).toEqual([1, 1])
    expect(result).toEqual({ revision: plan.revision + 1n, survivingPartIds: [23n] })
    expect(model.getEntities().get(23n)).toBeTruthy()
    expect(model.getEntities().get(24n)).toBeFalsy()
    e.undo()
    expect(e.save()).toEqual(before)
    expect(e.previewProductDelete([21, 22], { cascadeParts: true }).survivingPartIds).toEqual([])
    expect(e.removeProducts([21, 22], { cascadeParts: true })).toBe(plan.revision + 3n)
    expect([...model.getEntities().byType('IFCDISTRIBUTIONPORT')]).toHaveLength(0)
  } finally { model.close() }
})

it('uses the legacy deletion ABI only for operations it can fulfill', () => {
  const memory = new WebAssembly.Memory({ initial: 4 })
  let cursor = 4096
  const calls: number[] = []
  const instance = { exports: {
    memory,
    slopifc_wasm_abi_version: () => SLOPIFC_WASM_ABI_VERSION,
    slopifc_wasm_scratch_ptr: () => 64,
    slopifc_wasm_scratch_len: () => 1024,
    slopifc_wasm_edit_input_alloc(count: number, out: number) {
      new DataView(memory.buffer).setUint32(out, cursor, true)
      cursor += count * 8
      return 0
    },
    slopifc_wasm_ids_free: () => 0,
    slopifc_wasm_edit_remove_products(_h: number, _ptr: number, _len: number, preview: number) {
      calls.push(preview)
      return 0
    },
  } } as unknown as WebAssembly.Instance
  const raw = createWasmRawApi(instance, memory, createWasmConversionBridge(memory))
  expect(raw.editRemoveProducts(1, [1n], true, false).survivingPartIds).toBeUndefined()
  raw.editRemoveProducts(1, [1n], false, false)
  expect(() => raw.editRemoveProducts(1, [1n], true, true)).toThrow(IfcAbiError)
  expect(() => raw.editRemoveProducts(1, [1n], false, true)).toThrow(IfcAbiError)
  expect(() => raw.editRemoveProducts(1, [1n], false, false, true)).toThrow(IfcAbiError)
  expect(calls).toEqual([1, 0])
})

it('previews and removes a generated 4 by 2 curtain wall in one revision', async () => {
  const model = await (await runtime).createModel({ schema: 'IFC4' })
  try {
    const e = model.edit
    const storeyId = e.bootstrap({
      projectName: 'P', lengthPrefix: 'milli', spatial: { site: 'S', building: 'B', storey: 'G' },
    }).spatial!.storey
    const wall = e.createCurtainWall({
      storeyId, name: 'C', start: [0, 0], end: [4000, 0], baseZ: 0, height: 3000,
      columns: 4, rows: 2, mullionWidth: 50, mullionDepth: 100, transomHeight: 50, panelThickness: 20,
    })
    const parts = [...wall.memberIds, ...wall.plateIds].sort((a, b) => Number(a - b))
    expect(parts).toHaveLength(25)
    const ids = [wall.curtainWallId]
    for (const cascadeParts of [false, true]) {
      const plan = e.previewProductDelete(ids, { cascadeParts })
      expect(plan.survivingPartIds).toEqual(cascadeParts ? [] : parts)
      const result = e.removeProductsWithResult(ids, { cascadeParts, expectedRevision: plan.revision })
      expect(result).toEqual({ revision: plan.revision + 1n, survivingPartIds: plan.survivingPartIds })
      expect(parts.filter(id => model.getEntities().get(id))).toEqual(plan.survivingPartIds)
      e.undo()
      expect([...ids, ...parts].every(id => model.getEntities().get(id))).toBe(true)
    }
  } finally { model.close() }
})
