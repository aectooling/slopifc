import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { expect, it } from 'vitest'
import { readFileSync } from 'node:fs'
import { createSlopIfc, IfcAbiError } from '../src/index.js'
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
