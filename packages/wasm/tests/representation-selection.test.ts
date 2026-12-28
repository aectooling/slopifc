import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'
import { createSlopIfc, IfcInvalidArgumentError, type IfcRenderData, type RenderOptions } from '../src/index.js'
import { modelReadViewAccess } from '../src/core/model-access.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const cupboard = readFileSync(new URL('../../../src/slopifc/testing/clearance.ifc.txt', import.meta.url))
const stages = readFileSync(new URL('../../../src/slopifc/testing/representation-contexts.ifc.txt', import.meta.url))

describe('representation selection', () => {
  it('selects mapped roots in whole, batched and live preparation', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    for (const [options, centre] of [
      [{ representation: 'stage 14' }, 6],
      [{ contextId: 23n }, 6],
      [{ representation: 'Body', targetScale: 0.05 }, 2],
      [{ representation: 'Body', contextId: 22, targetScale: 0.01 }, 4],
      [{ representation: 'Closed' }, 0],
    ] as const) {
      const model = await runtime.open(stages)
      const check = (data: IfcRenderData) => {
        expect([...data.entities.expressIDs]).toEqual([51n])
        expect(data.instances.count).toBe(1)
        expect(data.modelBounds[0]! + data.modelOrigin[0]!).toBeCloseTo(centre - 0.5)
      }
      try {
        const iterator = model.iterGeometry({ ...options, diagnostics: 'strict' })
        // The iterator must own its selector before the first pull.
        const { raw } = modelReadViewAccess(model)
        new Uint8Array(raw.memory.buffer, raw.scratchPtr, raw.scratchLen).fill(0)
        const batches = [...iterator]
        expect(batches).toHaveLength(1)
        check(batches[0]!)
        expect(iterator.getReport()!.counts.attempted_products).toBe(1)
        check(model.prepareEditedGeometry({ ...options, expressIDs: [51] }).renderData)
        check([...model.iterEditedGeometry(options)][0]!)
        const prepared = await model.prepare({ render: { ...options, diagnostics: 'strict' } })
        check(prepared.renderData!)
        expect(prepared.report!.counts.exported_products).toBe(1)
      } finally {
        model.close()
      }
    }
  })

  it('never falls back for absent or contradictory roots and keeps the default scales', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(stages)
    try {
      for (const options of [{ representation: 'Stage 1' }, { contextId: 21, targetScale: 0.01 },
        { representation: 'Stage 14', targetScale: 1 }, { representation: 'Body', expressIDs: [] }]) {
        const iterator = model.iterGeometry({ ...options, diagnostics: 'strict' })
        expect([...iterator]).toEqual([])
        expect(iterator.getReport()!.counts.attempted_products).toBe(0)
        expect(model.prepareEditedGeometry(options).renderData.instances.count).toBe(0)
      }
      expect(model.prepareEditedGeometry({ representation: '🔧'.repeat(255) }).renderData.instances.count).toBe(0)
      expect((await model.prepare()).renderData!.instances.count).toBe(4)
    } finally {
      model.close()
    }
  })

  it('rejects malformed values and out-of-bounds wire data before sealing', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(cupboard)
    try {
      for (const options of [{ representation: '' }, { representation: ' ' }, { representation: 'A\0B' },
        { representation: '\ud800' }, { representation: null }, { contextId: 0 }, { contextId: -1n },
        { contextId: 1n << 64n }, { contextId: 1.5 }, { contextId: 2 ** 53 }, { targetScale: 0 },
        { targetScale: NaN }, { targetScale: Infinity }, { targetScale: '1' }]) {
        await expect(model.prepare({ render: options as RenderOptions })).rejects.toBeInstanceOf(IfcInvalidArgumentError)
        expect(() => model.prepareEditedGeometry(options as never)).toThrow(IfcInvalidArgumentError)
      }
      const { raw, handle } = modelReadViewAccess(model)
      const end = raw.memory.buffer.byteLength
      const ptr = raw.scratchPtr + 128
      const run = (at: number, ids = 0, count = 0) => raw.exports.slopifc_wasm_prepare_representation(handle, 9, ids, count, at)
      for (const offset of [0, ptr + 1, end - 8, 0xfffffff8]) expect(run(offset)).toBeLessThan(0)
      const truncated = end - 32
      new Uint32Array(raw.memory.buffer, truncated, 7).set([2, 8, 64, 96, 160, 64, 0])
      expect(raw.exports.slopifc_wasm_begin_batches_v1!(handle, 8, 0, 0, truncated)).toBeLessThan(0)
      const wire = new Uint32Array(raw.memory.buffer, ptr, 8)
      for (const header of [[16, 2], [32, 8], [32, 1, end - 1, 2], [32, 1, ptr, 0xffffffff],
        [32, 1, 0, 4], [32, 2], [32, 4], [32, 2, ptr, 0, 1]]) {
        wire.fill(0)
        wire.set(header)
        expect(run(ptr)).toBeLessThan(0)
      }
      wire.set([32, 1, ptr + 32, 1])
      new Uint8Array(raw.memory.buffer, ptr + 32, 1)[0] = 0xff
      expect(run(ptr)).toBeLessThan(0)
      wire.set([32, 2, 0, 0, 2])
      expect(run(ptr, end - 8, 2)).toBeLessThan(0)
      expect((await model.prepare({ render: { representation: 'Clearance', expressIDs: [18] } })).renderData!.instances.count).toBe(1)
    } finally {
      model.close()
    }
  })

  it('requires a source and keeps both clash descriptors in their own upload block', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(cupboard)
    try {
      const { raw, handle } = modelReadViewAccess(model)
      const call = (name: string, ...args: (number | bigint)[]) =>
        (raw.exports['slopifc_wasm_edit_clash_' + name] as (...v: (number | bigint)[]) => number)(...args)
      const read = () => new DataView(raw.memory.buffer).getUint32(raw.scratchPtr, true)
      expect(call('scene_create', 0n, raw.scratchPtr)).toBe(0)
      const scene = read()
      const view = raw.viewAcquire(handle)
      try {
        expect(call('scene_alloc', scene, 608, raw.scratchPtr)).toBe(0)
        const block = read()
        const add = (second: number, source: number) => {
          new Uint32Array(raw.memory.buffer, block, 12).fill(0).set([2, 48, 0, second, block + 48, block])
          return call('scene_add_buffers', scene, block, source)
        }
        expect(add(block + 328, 0)).toBeLessThan(0)
        for (const ptr of [raw.scratchPtr, block + 329, block + 336, 0xfffffff8]) {
          expect(add(ptr, view)).toBeLessThan(0)
        }
        expect(add(block + 328, view)).toBe(0)
        expect(call('scene_free', scene, block)).toBeLessThan(0)
      } finally {
        raw.viewRelease(handle, view)
        expect(call('scene_close', scene)).toBe(0)
      }
    } finally {
      model.close()
    }
  })

  it('checks 400 mm against the bin on open, sealed and edited source sessions', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const session = await runtime.openSession(cupboard, { worker: false })
    const selected = { representationA: 'cLeArAnCe', setA: [{ expressIDs: [18, 18] }], setB: [{ expressIDs: [27n] }] }
    try {
      expect((await session.detectClashes()).rows).toHaveLength(0)
      const first = await session.detectClashes(selected)
      expect(first.rows).toMatchObject([{ a: { model_id: 0, express_id: 18, name: 'Cupboard' }, b: { model_id: 0, express_id: 27, name: 'Bin' } }])
      expect(first.rows[0]!.penetration_depth_m).toBeCloseTo(0.4)
      expect(first.summary.model_digests).toHaveLength(1)
      const snapshot = await session.prepareSnapshot()
      await expect(runtime.detectClashes([{ modelId: 0, renderData: snapshot.renderData! }], selected)).rejects.toThrow(/source session/)
      expect((await session.detectClashes(selected)).rows).toEqual(first.rows)
      // The unrestricted reverse pass has its own float32 render frame.
      const reverse = await session.detectClashes({ representationB: 'Clearance' })
      expect(reverse.rows.map(row => row.clash_id)).toEqual([first.rows[0]!.clash_id])
      expect(reverse.rows[0]!.penetration_depth_m).toBeCloseTo(0.4, 6)
      expect(reverse.rows[0]!.contact_point[1]).toBeCloseTo(-1, 6)
      for (const options of [{ setA: [] }, { setB: [] }, { setA: [{ expressIDs: [27] }] },
        { setB: [{ expressIDs: [18] }], ignoreSameAssembly: false }, { representationB: 'CLEARANCE' }]) {
        expect((await session.detectClashes({ ...selected, ...options })).rows).toHaveLength(0)
      }
      await expect(session.detectClashes({ contextIdA: 0n })).rejects.toThrow(/contextId/)
      await expect(session.detectClashes({ targetScaleB: Infinity })).rejects.toThrow(/targetScale/)
      await expect(session.detectClashes({ ...selected, memoryLimitBytes: 32 })).rejects.toThrow(/memoryLimitBytes/)
      expect((await session.detectClashes()).rows).toHaveLength(0)
      await session.enterEditing()
      await session.setAttribute(27, 'Name', '箱')
      const before = await session.getChangeSummary()
      expect((await session.detectClashes(selected)).rows[0]!.b.name).toBe('箱')
      expect(await session.getChangeSummary()).toEqual(before)
      await session.commit([{ expressID: 16, attribute: 1, value: { kind: 'string', value: 'Open' } }])
      expect((await session.detectClashes(selected)).rows).toHaveLength(0)
      expect((await session.detectClashes({ representationA: 'Open' })).rows).toHaveLength(1)
      const historical = await session.prepareViewGeometry('original', { expressIDs: [18], representation: 'Clearance', modelOrigin: [1, 2, 3] })
      expect(historical.renderData.instances.count).toBe(1)
      expect([...historical.renderData.modelOrigin]).toEqual([1, 2, 3])
      await session.undo()
      expect((await session.detectClashes(selected)).rows).toHaveLength(1)
    } finally {
      session.dispose()
    }
  })

  it('shares equal selections and applies relationship exclusions across distinct passes', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const source = cupboard.toString().replace(/ENDSEC;\s*END-ISO/, `#30=IFCFURNITURE('twin',$,'Twin',$,$,#7,#17,$,.SHELF.);
#31=IFCRELCONNECTSELEMENTS('edge',$,$,$,$,#18,#27);
#32=IFCRELAGGREGATES('assembly',$,$,$,#18,(#30));
ENDSEC;
END-ISO`)
    const session = await runtime.openSession(new TextEncoder().encode(source), { worker: false })
    try {
      const both = { representationA: 'Clearance', representationB: 'CLEARANCE' }
      const pair = { representationA: 'Clearance', setA: [{ expressIDs: [18] }], setB: [{ expressIDs: [27] }] }
      expect((await session.detectClashes(both)).rows).toHaveLength(0)
      expect((await session.detectClashes({ ...both, ignoreSameAssembly: false })).rows).toHaveLength(1)
      expect((await session.detectClashes(pair)).rows).toHaveLength(1)
      const hidden = await session.detectClashes({ ...pair, ignoreConnected: true })
      expect(hidden.rows).toHaveLength(0)
      expect(hidden.summary.excluded_pairs).toBe(1)
      // Both twins overlap on the same side. Neither matches the other side.
      expect((await session.detectClashes({ ...both, representationB: 'Missing', ignoreSameAssembly: false })).rows).toHaveLength(0)
    } finally {
      session.dispose()
    }
  })

  it('filters host openings and projections by the selected context or scale', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const openings = readFileSync(new URL('../../../src/slopifc/testing/representation-openings.ifc.txt', import.meta.url))
    const projections = readFileSync(new URL('../../../src/slopifc/testing/representation-projections.ifc.txt', import.meta.url))
    for (const [source, host, other, contextId, depth] of [
      [openings, 20, 87, 72, 0.1],
      [projections, 100, 102, 11, 0],
      [projections, 101, 102, 11, 1],
    ] as const) {
      const session = await runtime.openSession(source, { worker: false })
      try {
        const pair = { setA: [{ expressIDs: [host] }], setB: [{ expressIDs: [other] }] }
        await session.prepareSnapshot({ render: { expressIDs: [host], contextId, diagnostics: 'strict' } })
        for (const side of [{ contextIdA: contextId }, { targetScaleA: 0.05 }]) {
          const report = await session.detectClashes({ ...pair, ...side })
          expect(report.rows).toHaveLength(depth ? 1 : 0)
          if (depth) expect(report.rows[0]!.penetration_depth_m).toBeCloseTo(depth, 5)
        }
      } finally {
        session.dispose()
      }
    }
  })

  it('uses independent context frames and cross-set filtering even with omitted sets', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const session = await runtime.openSession(stages, { worker: false })
    try {
      const snapshot = await session.prepareSnapshot({ render: { representation: 'Stage 14' } })
      expect(snapshot.renderData!.instances.count).toBe(1)
      expect((await session.detectClashes({ contextIdA: 23, contextIdB: 20 })).rows).toHaveLength(1)
      expect((await session.detectClashes({ representationA: 'Stage 14', targetScaleB: 1 })).rows).toHaveLength(1)
      expect((await session.detectClashes({ representationA: 'Stage 14', targetScaleB: 0.05 })).rows).toHaveLength(0)
      expect((await session.detectClashes({ representationA: 'Closed', targetScaleB: 1, ignoreSameAssembly: false })).rows).toHaveLength(0)
    } finally {
      session.dispose()
    }
  })
})
