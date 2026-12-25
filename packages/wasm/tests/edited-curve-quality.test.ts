import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'
import {
  DEFAULT_RENDER_OPTIONS,
  IfcInvalidArgumentError,
  createSlopIfc,
  type EditValue,
} from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

type V = string | number | bigint | null | V[] | EditValue
const encode = (v: V): EditValue =>
  v === null
    ? { kind: 'omitted' }
    : typeof v === 'string'
      ? { kind: 'string', value: v }
      : typeof v === 'number'
        ? { kind: 'real64', value: v }
        : typeof v === 'bigint'
          ? { kind: 'ref', expressID: v }
          : Array.isArray(v)
            ? { kind: 'list', values: v.map(encode) }
            : v

async function roundColumnIfc(runtime: Awaited<ReturnType<typeof createSlopIfc>>, radiusMetres: number): Promise<Uint8Array> {
  const model = await runtime.createModel({ schema: 'IFC4' })
  try {
    const { bodyContext, spatial } = model.edit.bootstrap({
      projectName: 'RoundColumn',
      spatial: { site: 'Site', building: 'Building', storey: 'Ground' },
    })
    model.edit.transaction(tx => {
      const make = (type: string, ...values: V[]) => tx.createTyped(type, values.map(encode))
      const origin = make('IfcCartesianPoint', [0, 0, 0])
      const axis = make('IfcAxis2Placement3D', origin, null, null)
      const placement = make('IfcLocalPlacement', null, axis)
      const zDir = make('IfcDirection', [0, 0, 1])
      const profile = make('IfcCircleProfileDef', { kind: 'enumeration', value: 'AREA' }, null, null, radiusMetres)
      const solid = make('IfcExtrudedAreaSolid', profile, axis, zDir, 3)
      const rep = make('IfcShapeRepresentation', bodyContext, 'Body', 'SweptSolid', [solid])
      const shape = make('IfcProductDefinitionShape', null, null, [rep])
      const col = make('IfcColumn', model.edit.generateGlobalId(), null, 'RoundCol', null, null, placement, shape, null, null)
      make('IfcRelContainedInSpatialStructure', model.edit.generateGlobalId(), null, null, null, [col], spatial!.storey)
    })
    return model.edit.save()
  } finally {
    model.close()
  }
}

function triangleCount(renderData: { geometries: { indexCounts: Uint32Array } }): number {
  let total = 0
  for (const count of renderData.geometries.indexCounts) total += count / 3
  return total
}

describe('edited geometry curveQuality (#328)', () => {
  it('matches prepare() across 0.05 m, 0.35 m and 5 m round columns and supports explicit and legacy overrides', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const radii = [0.05, 0.35, 5] as const
    const expectedAdaptive = [88, 232, 888] as const
    const expectedLegacy = [248, 248, 248] as const
    const coarse = { chordErrorMetres: 0.01, maxAngleRadians: 0.5, maxSegments: 4096 } as const

    const prepareCounts: number[] = []
    const editedFreshCounts: number[] = []
    const editedAfterPrepareCounts: number[] = []
    const editedAfterEnterEditingCounts: number[] = []
    const editedLegacyCounts: number[] = []
    const editedCoarseCounts: number[] = []
    const prepareCoarseCounts: number[] = []
    const iterEditedCounts: number[] = []
    const streamEditedCounts: number[] = []

    for (const radius of radii) {
      const bytes = await roundColumnIfc(runtime, radius)

      // 1. Fresh model: prepareEditedGeometry(), iterEditedGeometry(), streamEditedGeometry(),
      //    explicit coarse override, legacy null override, then default again (no sticky leak),
      //    and metadata-only prepare() still succeeds afterwards.
      const fresh = await runtime.open(bytes)
      try {
        editedFreshCounts.push(triangleCount(fresh.prepareEditedGeometry().renderData))
        editedLegacyCounts.push(triangleCount(fresh.prepareEditedGeometry({ curveQuality: null }).renderData))
        editedCoarseCounts.push(triangleCount(fresh.prepareEditedGeometry({ curveQuality: coarse }).renderData))
        // Default again after explicit overrides must still use default adaptive sampling.
        expect(triangleCount(fresh.prepareEditedGeometry().renderData)).toBe(editedFreshCounts.at(-1))

        let iterTris = 0
        for (const batch of fresh.iterEditedGeometry()) iterTris += triangleCount(batch)
        iterEditedCounts.push(iterTris)

        let iterLegacyTris = 0
        for (const batch of fresh.iterEditedGeometry({ curveQuality: null })) iterLegacyTris += triangleCount(batch)
        expect(iterLegacyTris).toBe(248)

        let streamTris = 0
        for (const batch of fresh.streamEditedGeometry()) streamTris += triangleCount(batch)
        streamEditedCounts.push(streamTris)

        // Calling prepareEditedGeometry() while open must not block a subsequent metadata-only prepare().
        const metaPrepared = await fresh.prepare({ render: false, metadata: { entityTypes: ['IfcColumn'], attributes: ['Name'] } })
        expect(metaPrepared.renderData).toBeUndefined()
        expect(metaPrepared.getMetadata()!.count).toBe(1)
        metaPrepared.dispose()
      } finally {
        fresh.close()
      }

      // 2. prepare() followed by prepareEditedGeometry() (sealed) and enterEditing() + prepareEditedGeometry().
      const preparedModel = await runtime.open(bytes)
      try {
        const prepared = await preparedModel.prepare()
        prepareCounts.push(triangleCount(prepared.renderData!))
        editedAfterPrepareCounts.push(triangleCount(preparedModel.prepareEditedGeometry().renderData))

        preparedModel.enterEditing()
        editedAfterEnterEditingCounts.push(triangleCount(preparedModel.prepareEditedGeometry().renderData))
        expect(triangleCount(preparedModel.prepareEditedGeometry({ curveQuality: null }).renderData)).toBe(248)
        expect(triangleCount(preparedModel.prepareEditedGeometry().renderData)).toBe(prepareCounts.at(-1))
      } finally {
        preparedModel.close()
      }

      // 3. Explicit coarse curveQuality matches between prepare() and prepareEditedGeometry().
      const coarseModel = await runtime.open(bytes)
      try {
        const prepared = await coarseModel.prepare({ render: { curveQuality: coarse } })
        prepareCoarseCounts.push(triangleCount(prepared.renderData!))
        // Omitting curveQuality after prepare() with custom quality retains that configured quality across enterEditing().
        coarseModel.enterEditing()
        expect(triangleCount(coarseModel.prepareEditedGeometry().renderData)).toBe(prepareCoarseCounts.at(-1))
      } finally {
        coarseModel.close()
      }
    }

    expect(prepareCounts).toEqual([...expectedAdaptive])
    expect(editedFreshCounts).toEqual([...expectedAdaptive])
    expect(editedAfterPrepareCounts).toEqual([...expectedAdaptive])
    expect(editedAfterEnterEditingCounts).toEqual([...expectedAdaptive])
    expect(iterEditedCounts).toEqual([...expectedAdaptive])
    expect(streamEditedCounts).toEqual([...expectedAdaptive])
    expect(editedLegacyCounts).toEqual([...expectedLegacy])
    expect(editedCoarseCounts).toEqual(prepareCoarseCounts)
    expect(editedCoarseCounts[2]).toBeLessThan(expectedAdaptive[2])
  })

  it('preserves curveQuality across refresh scenes, capped full refresh, read-view geometry, and validates options', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const bytes = await roundColumnIfc(runtime, 5)
    const model = await runtime.open(bytes)
    try {
      const initial = model.prepareEditedGeometry({ curveQuality: DEFAULT_RENDER_OPTIONS.curveQuality })
      expect(triangleCount(initial.renderData)).toBe(888)

      // Open a refresh scene with default adaptive curveQuality.
      const scene = model.openGeometryRefreshScene({ modelOrigin: initial.renderData.modelOrigin, sceneProducts: 1 })
      // Interleave a legacy edited-geometry call to ensure refresh doesn't inherit stale live override.
      expect(triangleCount(model.prepareEditedGeometry({ curveQuality: null }).renderData)).toBe(248)

      // Trigger an incremental geometry patch (uses scene.quality in Zig) after interleaving legacy prepareEditedGeometry.
      const circleId = model.getEntities().byType('IfcCircleProfileDef').at(0).getExpressID()
      model.edit.commit([{ expressID: circleId, attribute: 3, value: { kind: 'real64', value: 5.001 } }])
      const patched = model.refreshGeometry(scene)
      expect(patched.kind).toBe('patch')
      if (patched.kind === 'patch') {
        expect(patched.renderData).toBeDefined()
        expect(triangleCount(patched.renderData!)).toBe(888)
        model.discardGeometryRefresh(patched)
      }

      // Trigger a capped full refresh (geometry-refresh.ts fullRefresh: 'capped') after interleaving legacy prepareEditedGeometry.
      expect(triangleCount(model.prepareEditedGeometry({ curveQuality: null }).renderData)).toBe(248)
      const fullRefreshed = model.refreshGeometry(scene, { fullRefresh: 'capped', maxVisits: 1 })
      expect(fullRefreshed.kind).toBe('full')
      if (fullRefreshed.kind === 'full') {
        expect(triangleCount(fullRefreshed.geometry.renderData)).toBe(888)
      }
      model.closeGeometryRefreshScene(scene)

      // Refresh scene opened with explicit curveQuality: null keeps legacy sampling on capped full refresh too.
      const legacyInitial = model.prepareEditedGeometry({ curveQuality: null })
      expect(triangleCount(legacyInitial.renderData)).toBe(248)
      const legacyScene = model.openGeometryRefreshScene({
        modelOrigin: legacyInitial.renderData.modelOrigin,
        sceneProducts: 1,
        curveQuality: null,
      })
      expect(triangleCount(model.prepareEditedGeometry().renderData)).toBe(888)
      model.edit.commit([{ expressID: circleId, attribute: 3, value: { kind: 'real64', value: 5.002 } }])
      const legacyFull = model.refreshGeometry(legacyScene, { fullRefresh: 'capped', maxVisits: 1 })
      expect(legacyFull.kind).toBe('full')
      if (legacyFull.kind === 'full') {
        expect(triangleCount(legacyFull.geometry.renderData)).toBe(248)
      }
      model.closeGeometryRefreshScene(legacyScene)

      // Invalid curveQuality options are rejected cleanly.
      expect(() => model.prepareEditedGeometry({ curveQuality: { segments: 12 } as never })).toThrow(IfcInvalidArgumentError)
      expect(() => model.prepareEditedGeometry({ curveQuality: { chordErrorMetres: -1 } })).toThrow(IfcInvalidArgumentError)
      expect(() => model.prepareEditedGeometry({ curveQuality: 42 as never })).toThrow(IfcInvalidArgumentError)
      expect(() => model.openGeometryRefreshScene({ curveQuality: { segments: 12 } as never })).toThrow(IfcInvalidArgumentError)
    } finally {
      model.close()
    }

    // Session (prepareEditedGeometry + prepareViewGeometry) supports curveQuality and defaults to adaptive.
    const session = await runtime.openSession(bytes, { worker: false })
    try {
      const adaptive = await session.prepareEditedGeometry()
      const colId = adaptive.renderData.entities.expressIDs[0]!
      expect(triangleCount(adaptive.renderData)).toBe(888)
      const legacy = await session.prepareEditedGeometry({ curveQuality: null })
      expect(triangleCount(legacy.renderData)).toBe(248)
      const viewAdaptive = await session.prepareViewGeometry('original', { expressIDs: [colId] })
      expect(triangleCount(viewAdaptive.renderData)).toBe(888)
      const viewLegacy = await session.prepareViewGeometry('original', { expressIDs: [colId], curveQuality: null })
      expect(triangleCount(viewLegacy.renderData)).toBe(248)
    } finally {
      await session.dispose()
    }
  })

  it('preserves a refresh scene curveQuality when prepare() or iterGeometry() later configures another quality', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const bytes = await roundColumnIfc(runtime, 5)
    const coarse = { chordErrorMetres: 0.01, maxAngleRadians: 0.5, maxSegments: 4096 } as const

    // 1. Direct model: open default scene (888 tris) -> prepare({ curveQuality: coarse }) -> enterEditing() -> capped/stream/patch refresh all keep 888 tris.
    const model = await runtime.open(bytes)
    try {
      const initial = model.prepareEditedGeometry()
      expect(triangleCount(initial.renderData)).toBe(888)
      const scene = model.openGeometryRefreshScene({ modelOrigin: initial.renderData.modelOrigin, sceneProducts: 1 })

      const prepared = await model.prepare({ render: { curveQuality: coarse } })
      const coarseTris = triangleCount(prepared.renderData!)
      expect(coarseTris).toBeLessThan(888)
      model.enterEditing()

      const circleId = model.getEntities().byType('IfcCircleProfileDef').at(0).getExpressID()
      model.edit.commit([{ expressID: circleId, attribute: 3, value: { kind: 'real64', value: 5.001 } }])

      const patched = model.refreshGeometry(scene)
      expect(patched.kind).toBe('patch')
      if (patched.kind === 'patch') {
        expect(triangleCount(patched.renderData!)).toBe(888)
        model.discardGeometryRefresh(patched)
      }

      const streamed = model.refreshGeometry(scene, { fullRefresh: 'stream', maxVisits: 1 })
      expect(streamed.kind).toBe('full_stream')
      if (streamed.kind === 'full_stream') {
        let streamTris = 0
        for (const batch of streamed.stream) streamTris += triangleCount(batch)
        expect(streamTris).toBe(888)
        model.discardGeometryRefresh(streamed)
      }

      const capped = model.refreshGeometry(scene, { fullRefresh: 'capped', maxVisits: 1 })
      expect(capped.kind).toBe('full')
      if (capped.kind === 'full') {
        expect(triangleCount(capped.geometry.renderData)).toBe(888)
      }
      model.closeGeometryRefreshScene(scene)
    } finally {
      model.close()
    }

    // 2. Direct model: open default scene -> iterGeometry({ curveQuality: coarse }) -> capped refresh still keeps 888 tris.
    const iterModel = await runtime.open(bytes)
    try {
      const initial = iterModel.prepareEditedGeometry()
      expect(triangleCount(initial.renderData)).toBe(888)
      const scene = iterModel.openGeometryRefreshScene({ modelOrigin: initial.renderData.modelOrigin, sceneProducts: 1 })

      let iterTris = 0
      for (const batch of iterModel.iterGeometry({ curveQuality: coarse })) iterTris += triangleCount(batch)
      expect(iterTris).toBeLessThan(888)

      const circleId = iterModel.getEntities().byType('IfcCircleProfileDef').at(0).getExpressID()
      iterModel.edit.commit([{ expressID: circleId, attribute: 3, value: { kind: 'real64', value: 5.001 } }])

      const capped = iterModel.refreshGeometry(scene, { fullRefresh: 'capped', maxVisits: 1 })
      expect(capped.kind).toBe('full')
      if (capped.kind === 'full') {
        expect(triangleCount(capped.geometry.renderData)).toBe(888)
      }
      iterModel.closeGeometryRefreshScene(scene)
    } finally {
      iterModel.close()
    }

    // 3. Local session: open default scene -> iterGeometry({ curveQuality: coarse }) -> capped refresh keeps 888 tris.
    const session = await runtime.openSession(bytes, { worker: false })
    try {
      const initial = await session.prepareEditedGeometry()
      expect(triangleCount(initial.renderData)).toBe(888)
      const scene = await session.openGeometryRefreshScene({ modelOrigin: initial.renderData.modelOrigin, sceneProducts: 1 })

      let iterTris = 0
      for await (const batch of await session.iterGeometry({ curveQuality: coarse })) iterTris += triangleCount(batch)
      expect(iterTris).toBeLessThan(888)

      const view = await session.acquireReadView({ at: 'current' })
      let circleId = 0n
      for await (const row of view.rows({ type: 'IfcCircleProfileDef' })) circleId = row.id
      await view.release()
      expect(circleId).toBeGreaterThan(0n)

      await session.commit([{ expressID: circleId, attribute: 3, value: { kind: 'real64', value: 5.001 } }])

      const capped = await session.refreshGeometry(scene, { fullRefresh: 'capped', maxVisits: 1 })
      expect(capped.kind).toBe('full')
      if (capped.kind === 'full') {
        expect(triangleCount(capped.geometry.renderData)).toBe(888)
      }
      await session.closeGeometryRefreshScene(scene)
    } finally {
      await session.dispose()
    }
  })
})
