import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createSlopIfc } from '../../dist/index.js'
import { patchRenderData } from '../../../../examples/ifc-viewer/src/lib/patch-render-data.ts'

const wasmBinary = await readFile(new URL('../../dist/slopifc.wasm', import.meta.url))
const runtime = await createSlopIfc({ wasmBinary })
const ids = data => Array.from(data.instances.entityIndices, i => data.entities.expressIDs[i])
const source = await readFile(new URL('../../../../examples/ifc-viewer/tests/fixtures/viewer-simple.ifc.txt', import.meta.url))
const point = x => ({ expressID: 60n, attribute: 0, value: {
  kind: 'list', values: [x, -2.9, 0.25].map(value => ({ kind: 'real64', value })),
} })
// The test runner shares its STEP fixtures with the packaged worker.
const slots = process.argv.slice(2).map(arg => JSON.parse(arg))
for (const worker of [false, true]) {
  for (const { input, expressID, coordinates, rows, stationary } of slots) {
    const slotted = await runtime.openSession(Buffer.from(input, 'base64'), { worker })
    try {
      const { renderData } = await slotted.prepareSnapshot()
      assert.deepEqual(ids(renderData).sort(), [90n, ...rows.map(BigInt)].sort())
      await slotted.enterEditing()
      const options = { modelOrigin: renderData.modelOrigin }
      const scene = await slotted.openGeometryRefreshScene({ ...options, sceneProducts: new Set(rows).size + 1, cacheState: 'snapshot' })
      await slotted.commit([{ expressID: BigInt(expressID), attribute: 0, value: {
        kind: 'list', values: coordinates.map(value => ({ kind: 'real64', value })),
      } }])
      const result = await slotted.refreshGeometry(scene, { fullRefresh: 'capped' })
      if (stationary === 'georef') {
        assert.equal(result.kind, 'full')
        assert.equal(result.reason, 'frame')
        const full = result.geometry.renderData
        const tx = (data, id) => data.instances.matrices[16 * ids(data).indexOf(id) + 12]
        assert.equal(Math.fround(tx(full, 100n) - 0.5) - Math.fround(tx(full, 101n) + 0.5), 2 ** -15)
        const streamed = await slotted.refreshGeometry(scene, { fullRefresh: 'stream', windowBytes: 1 })
        assert.equal(streamed.kind, 'full_stream')
        const seen = []
        for await (const batch of streamed.stream) {
          for (const id of ids(batch)) {
            assert.equal(tx(batch, id), tx(full, id))
            seen.push(id)
          }
        }
        assert.deepEqual(seen.sort(), ids(full).sort())
        const published = await slotted.publishGeometryRefresh(scene, streamed)
        assert.deepEqual(published.frame.reference, [0, 0, 0])
        assert.equal(published.frame.referenceProduct, 0n)
        assert.deepEqual(published.frame.origin, scene.frame.origin)
        await slotted.closeGeometryRefreshScene(published)
        continue
      }
      if (stationary === 'plate') {
        assert.equal(result.kind, 'moves')
        assert.deepEqual(Array.from(result.rows, row => ids(renderData)[row]), [101n])
        assert.equal(result.matrices[13], Math.fround(511.950007 + 0.050025))
        const fresh = (await slotted.prepareEditedGeometry(options)).renderData
        const offset = ids(fresh).indexOf(101n) * 16
        assert.deepEqual(result.matrices, fresh.instances.matrices.slice(offset, offset + 16))
        await slotted.discardGeometryRefresh(result)
        await slotted.closeGeometryRefreshScene(scene)
        continue
      }
      // A mapped snapshot can require full preparation for cache admission.
      assert.ok(result.kind === 'patch' || result.kind === 'full')
      const shown = result.kind === 'patch' ? result.renderData : result.geometry.renderData
      const row = ids(shown).indexOf(100n)
      assert.ok(row >= 0)
      if (result.kind === 'patch') await slotted.publishGeometryRefresh(scene, result)
      const fresh = (await slotted.prepareEditedGeometry(options)).renderData
      // Snapshot and edited preparations can group mapped products differently.
      const matrices = (data, id) => ids(data).flatMap((product, i) =>
        product === id ? [data.instances.matrices.slice(16 * i, 16 * i + 16)] : [])
      if (stationary === 'block') {
        const tx = shown.instances.matrices[16 * row + 12]
        assert.equal(tx, Math.fround(0.00002))
        assert.ok(tx > Math.fround(matrices(fresh, 101n)[0][12] + 0.5))
      }
      for (const id of new Set(stationary === 'block' ? [100n] : rows.map(BigInt))) {
        assert.deepEqual(matrices(shown, id), matrices(fresh, id))
      }
      if (rows.length === 1) {
        const y = shown.instances.matrices[16 * row + 13]
        assert.equal(Math.fround(y + Math.fround(0.000025)) - y, 2 ** -15)
      }
      await slotted.closeGeometryRefreshScene(scene)
    } finally { slotted.dispose() }
  }

  const session = await runtime.openSession(source, { worker })
  try {
    const { renderData: data } = await session.prepareSnapshot()
    await session.enterEditing()
    let scene = await session.openGeometryRefreshScene({
      modelOrigin: data.modelOrigin, sceneProducts: data.entities.expressIDs.length, cacheState: 'snapshot',
    })
    const original = data.instances.matrices.slice()
    await session.commit([{ expressID: 60n, attribute: 0, value: {
      kind: 'list', values: [1, -2, 3].map(value => ({ kind: 'real64', value })),
    } }])
    const first = await session.refreshGeometry(scene)
    assert.equal(first.kind, 'moves')
    await session.discardGeometryRefresh(first)
    await assert.rejects(session.publishGeometryRefresh(scene, first))
    for (let step = 0; step < 2; step++) {
      if (step) await session.undo()
      const result = await session.refreshGeometry(scene)
      assert.equal(result.kind, 'moves')
      assert.ok(result.rows instanceof Uint32Array && result.matrices instanceof Float32Array)
      assert.equal(result.rows.length, 1)
      assert.equal(result.matrices.length, 16)
      assert.equal('renderData' in result, false)
      const [row] = result.rows
      assert.equal(data.entities.expressIDs[data.instances.entityIndices[row]], 67n)
      scene = await session.publishGeometryRefresh(scene, result)
      data.instances.matrices.set(result.matrices, 16 * row)
      const oracle = await session.prepareEditedGeometry({ modelOrigin: data.modelOrigin })
      for (const [i, value] of oracle.renderData.instances.matrices.entries()) {
        assert.ok(Math.abs(data.instances.matrices[i] - value) < 1e-6)
      }
    }
    assert.deepEqual(data.instances.matrices, original)
    await session.closeGeometryRefreshScene(scene)
  } finally { session.dispose() }

  // Tilt two walls together. Only the circular section crosses the 32-chord
  // cap. Re-register without that wall and check it returns on undo.
  const round = source.toString('utf8')
    .replace('#61=IFCAXIS2PLACEMENT3D(#60,#21,#22);', '#59=IFCDIRECTION((0.,0.,1.));\n#61=IFCAXIS2PLACEMENT3D(#60,#59,#22);')
    .replace('(#70,#21,#22)', '(#70,#59,#22)')
    .replace(/^#63=.*$/m, '#63=IFCCIRCLEPROFILEDEF(.AREA.,$,$,0.2);')
  const curveQuality = { chordErrorMetres: 0.0009630546655606228, maxAngleRadians: 0.35, maxSegments: 32 }
  const curves = await runtime.openSession(new TextEncoder().encode(round), { worker })
  try {
    const { renderData: data } = await curves.prepareSnapshot({ render: { curveQuality } })
    assert.ok(ids(data).includes(67n))
    await curves.enterEditing()
    const options = { curveQuality, modelOrigin: data.modelOrigin }
    let scene = await curves.openGeometryRefreshScene({ ...options, cacheState: 'snapshot', sceneProducts: 4 })
    await curves.commit([{ expressID: 59n, attribute: 0, value: {
      kind: 'list', values: [1, 1, 3].map(value => ({ kind: 'real64', value })),
    } }])
    const patch = await curves.refreshGeometry(scene, { scenePercent: 100 })
    assert.equal(patch.kind, 'patch')
    assert.deepEqual(patch.removed, [67n])
    assert.deepEqual(ids(patch.renderData), [77n])
    scene = await curves.publishGeometryRefresh(scene, patch)
    await curves.closeGeometryRefreshScene(scene)
    const fresh = (await curves.prepareEditedGeometry(options)).renderData
    assert.deepEqual(ids(fresh), ids(data).filter(id => id !== 67n))
    scene = await curves.openGeometryRefreshScene({ ...options, modelOrigin: fresh.modelOrigin, sceneProducts: ids(fresh).length })
    await curves.undo()
    const restored = await curves.refreshGeometry(scene, { scenePercent: 100 })
    assert.equal(restored.kind, 'patch')
    assert.deepEqual(ids(restored.renderData), [67n, 77n])
    scene = await curves.publishGeometryRefresh(scene, restored)
    await curves.closeGeometryRefreshScene(scene)
  } finally { curves.dispose() }

  // The floor fixes the frame. Either side of 512 m the same 50 μm
  // plate has two distinct rendered X positions or only one.
  const foil = source.toString('utf8')
    .replace('8.,6.);', '1100.,6.);')
    .replace('#67=IFCWALL(', '#67=IFCPLATE(').replace('#62,#66,$);', '#62,#66,$,.SHEET.);')
    .replace("'Wall profile',$,8.,0.2", "'Wall profile',$,0.00005,0.2")
    .replace('#60=IFCCARTESIANPOINT((0.,', '#60=IFCCARTESIANPOINT((511.875,')
    .replace(/^#11[0-4]=.*$/gm, '')
  const plates = await runtime.openSession(new TextEncoder().encode(foil), { worker })
  try {
    const { renderData: data } = await plates.prepareSnapshot()
    assert.ok(ids(data).includes(67n))
    await plates.enterEditing()
    const options = { modelOrigin: data.modelOrigin }
    let scene = await plates.openGeometryRefreshScene({ ...options, cacheState: 'snapshot', sceneProducts: 4 })
    for (const x of [512.125, 511.875]) {
      await plates.commit([point(x)])
      const patch = await plates.refreshGeometry(scene)
      assert.equal(patch.kind, 'patch')
      const present = x < 512
      assert.deepEqual(patch.removed, present ? [] : [67n])
      assert.deepEqual(ids(patch.renderData), present ? [67n] : [])
      scene = await plates.publishGeometryRefresh(scene, patch)
      await plates.closeGeometryRefreshScene(scene)
      const fresh = (await plates.prepareEditedGeometry()).renderData
      const fixed = (await plates.prepareEditedGeometry(options)).renderData
      assert.equal(ids(fixed).includes(67n), present)
      assert.deepEqual(ids(fixed), ids(fresh))
      // Re-register even when the product has no rows. Moving back must
      // retry its representation rather than ignoring a missing product.
      scene = await plates.openGeometryRefreshScene({ ...options, modelOrigin: fixed.modelOrigin, sceneProducts: ids(fixed).length })
    }
    await plates.closeGeometryRefreshScene(scene)
  } finally { plates.dispose() }
}

// The full preparation groups mapped walls #77 and #83 together. Single
// product windows emit #78 between them, even in the very same frame.
const walls = new TextEncoder().encode(source.toString('utf8')
  .replace('#80=IFCCARTESIANPOINT', "#78=IFCWALL('3t0PFb5fT24xHq4hB8b0C4',#5,'Extra wall',$,$,#62,#66,$);\n#80=IFCCARTESIANPOINT")
  .replace('#76=IFCPRODUCTDEFINITIONSHAPE($,$,(#75));', `#200=IFCREPRESENTATIONMAP(#23,#75);
#201=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#20,1.,$);
#202=IFCMAPPEDITEM(#200,#201);
#203=IFCSHAPEREPRESENTATION(#26,'Body','MappedRepresentation',(#202));
#76=IFCPRODUCTDEFINITIONSHAPE($,$,(#203));`))
const route = { windowBytes: 1, maxVisits: 1, fullRefresh: 'stream' }
const moveEastWall = { expressID: 80n, attribute: 0, value: {
  kind: 'list', values: [66, 1, 0].map(value => ({ kind: 'real64', value })),
} }
for (const mode of ['direct', 'local', 'worker']) {
  // Reopening a fixed frame must not reconstruct the automatic reference
  // from #100. They share an origin but place #101 on opposite sides of #100.
  const geo = Buffer.from(slots.find(s => s.stationary === 'georef').input, 'base64')
  const session = mode === 'direct' ? await runtime.open(geo) : await runtime.openSession(geo, { worker: mode === 'worker' })
  try {
    const move = (expressID, x) => ({ expressID, attribute: 0, value: {
      kind: 'list', values: [x, 0, 0].map(value => ({ kind: 'real64', value })),
    } })
    const open = modelOrigin => session.openGeometryRefreshScene({ modelOrigin, sceneProducts: 3 })
    const first = (await session.prepareEditedGeometry()).renderData
    const scene = await open(first.modelOrigin)
    await (session.edit ?? session).commit([move(17n, 6000511000.081553), move(21n, 6000514000)])
    const fallback = await session.refreshGeometry(scene, { maxVisits: 1, fullRefresh: 'capped' })
    assert.equal(fallback.kind, 'full')
    const capped = fallback.geometry.renderData
    const exact = await open(capped.modelOrigin)
    const copy = await open(capped.modelOrigin.slice())
    const stream = await session.refreshGeometry(scene, route)
    assert.equal(stream.kind, 'full_stream')
    const initial = stream.stream.getFrame()
    for await (const _ of stream.stream) { /* drain */ }
    const summary = stream.stream.getSummary()
    const published = await session.publishGeometryRefresh(scene, stream)
    const automatic = (await session.prepareEditedGeometry()).renderData
    if (mode !== 'direct') await session.detectClashes()
    const natural = await open(automatic.modelOrigin)
    assert.equal(natural.frame.referenceProduct, 100n)
    await session.closeGeometryRefreshScene(natural)
    const fixed = [published, exact]
    for (const origin of [initial.origin, summary.frame.origin, published.frame.origin, capped.modelOrigin]) {
      const active = await open(origin)
      assert.equal(active.frame.referenceProduct, 0n)
      assert.deepEqual(active.frame.reference, [0, 0, 0])
      fixed.push(active)
    }
    // A caller-supplied nonzero stream reference also survives close.
    const frame = { origin: published.frame.origin, reference: [6000001000, 0, 0] }
    const custom = await session.streamEditedGeometry({ frame })
    await custom.close()
    const retained = await open(custom.getSummary().frame.origin)
    assert.deepEqual(retained.frame.reference, frame.reference)
    await (session.edit ?? session).commit([move(21n, 6000512000.091553)])
    const x = (data, id) => data.instances.matrices[16 * ids(data).indexOf(id) + 12]
    for (const active of fixed) {
      const result = await session.refreshGeometry(active, { scenePercent: 100 })
      assert.equal(result.kind, active === exact ? 'moves' : 'patch')
      const right = result.kind === 'moves' ? result.matrices[12] : x(result.renderData, 101n)
      assert.equal(Math.fround(right - 0.5) - Math.fround(x(capped, 100n) + 0.5), 2 ** -15)
      await session.closeGeometryRefreshScene(await session.publishGeometryRefresh(active, result))
    }
    const replacement = await session.refreshGeometry(retained, { scenePercent: 100 })
    assert.equal(replacement.kind, 'patch')
    const next = await session.publishGeometryRefresh(retained, replacement)
    assert.deepEqual(next.frame.reference, frame.reference)
    await session.closeGeometryRefreshScene(next)
    const full = await session.refreshGeometry(copy, { scenePercent: 100, fullRefresh: 'capped' })
    assert.equal(full.kind, 'full')
    assert.equal(full.reason, 'frame')
    const data = full.geometry.renderData
    assert.equal(Math.fround(x(data, 101n) - 0.5) - Math.fround(x(data, 100n) + 0.5), 2 ** -15)
    await session.closeGeometryRefreshScene(copy)
  } finally { if (mode === 'direct') session.close(); else session.dispose() }

  // The automatic and zero references agree with each other but disagree
  // with a stream that retains the first product's previous reference.
  const input = geo.toString().replace('#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1000.,1000.);', `#80=IFCCARTESIANPOINT((-300000.015,0.));
#81=IFCAXIS2PLACEMENT2D(#80,$);
#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,#81,999.97,1000.);`)
    .replace('6000512000.153553', '6000512000.030518').replace('6000511000.081553', '6000514000.')
    .replace('#100=IFCPLATE', `#51=IFCCARTESIANPOINT((6000510000.00002,2000.,0.));
#52=IFCAXIS2PLACEMENT3D(#51,$,$);
#53=IFCLOCALPLACEMENT($,#52);
#99=IFCPLATE('0YvctVUKr0kugbFTf53O9Q',$,'First',$,$,#53,#16,$,$);
#100=IFCPLATE`)
  const openPlates = text => mode === 'direct' ? runtime.open(Buffer.from(text)) : runtime.openSession(Buffer.from(text), { worker: mode === 'worker' })
  const closePlates = model => mode === 'direct' ? model.close() : model.dispose()
  const editPoint = (expressID, x, y, z = 0) => ({ expressID, attribute: 0, value: {
    kind: 'list', values: [x, y, z].map(value => ({ kind: 'real64', value })),
  } })
  const edge = (data, id) => {
    const row = ids(data).indexOf(id)
    const g = data.instances.geometryIndices[row]
    return Math.fround(data.instances.matrices[16 * row + 12] + data.geometries.bounds[6 * g + (id === 100n ? 3 : 0)])
  }
  // An all-row move and the viewer's replacement merge both keep the
  // original array after the displayed reference changes to zero.
  for (const all of [true, false]) {
    const text = all ? input.replace('-300000.015', '-10000.015')
      .replace('6000512000.030518', '6000510000.00002').replace('6000514000.', '6000513000.0001')
      .replace('1400000,400000', '1000.,1000.').replace('6000000000,0,-2000.', '5999480000.,0.,-2000.')
      .replace('ENDSEC;\nEND-ISO', `#54=IFCCARTESIANPOINT((6000520000.,0.,-2000.));
#55=IFCAXIS2PLACEMENT3D(#54,$,$);
#56=IFCLOCALPLACEMENT($,#55);
#91=IFCPLATE('0YvctVUKr0kugbFTf53O9R',$,'Anchor',$,$,#56,#43,$,$);
ENDSEC;\nEND-ISO`)
      : input.replace('6000510000.00002', '6000510000.').replace('6000512000.030518', '6000512000.091553')
    const model = await openPlates(text)
    try {
      const edit = model.edit ?? model
      const snapshot = !all && mode !== 'direct'
      const start = snapshot ? await model.prepareSnapshot() : await model.prepareEditedGeometry()
      const data = start.renderData
      if (snapshot) await model.enterEditing()
      const open = (modelOrigin, cacheState) => model.openGeometryRefreshScene({ modelOrigin, cacheState })
      const scene = await open(data.modelOrigin, snapshot ? 'snapshot' : undefined)
      assert.equal(scene.frame.referenceProduct, 99n)
      await edit.commit(all ? [
        editPoint(51n, 6000511000.081553, 2000), editPoint(17n, 6000512000.091553, 0),
        editPoint(21n, 6000514000, 0), editPoint(44n, 5999480000, 100, -2000), editPoint(54n, 6000520000, 100, -2000),
      ] : [editPoint(51n, 6000510000.000001, 2000)])
      const change = await model.refreshGeometry(scene, { scenePercent: 100 })
      assert.equal(change.kind, all ? 'moves' : 'patch')
      const shown = all ? data : patchRenderData(data, change)
      if (all) {
        assert.equal(change.rows.length, 5)
        for (const [i, row] of change.rows.entries()) data.instances.matrices.set(change.matrices.subarray(i * 16, i * 16 + 16), row * 16)
      }
      assert.equal(shown.modelOrigin, data.modelOrigin)
      // A different preparation at the target revision remains automatic.
      const other = (await model.prepareEditedGeometry()).renderData
      const published = await model.publishGeometryRefresh(scene, change)
      assert.equal(published.frame.referenceProduct, 0n)
      await model.closeGeometryRefreshScene(published)
      const independent = await open(other.modelOrigin)
      assert.equal(independent.frame.referenceProduct, 99n)
      await model.closeGeometryRefreshScene(independent)
      const control = await open(published.frame.origin)
      const retained = await open(shown.modelOrigin)
      assert.equal(retained.frame.unverified, true)
      await edit.commit([editPoint(21n, 6000513000.091553, 0)])
      for (const active of [control, retained]) {
        const next = await model.refreshGeometry(active, { scenePercent: 100, fullRefresh: 'capped' })
        assert.equal(next.kind, active === control ? 'patch' : 'full')
        if (next.kind === 'full') assert.equal(next.reason, 'frame')
        const updated = next.kind === 'patch' ? patchRenderData(shown, next) : next.geometry.renderData
        assert.equal(edge(updated, 101n) - edge(updated, 100n), 2 ** -15)
        await model.discardGeometryRefresh(next)
        await model.closeGeometryRefreshScene(active)
      }
      await edit.undo()
      const restored = await open(other.modelOrigin)
      assert.equal(restored.frame.unverified, true)
      await model.closeGeometryRefreshScene(restored)
    } finally { closePlates(model) }
  }

  const prior = await openPlates(input)
  let frame, batch, base, oldOrigin
  try {
    const first = await prior.prepareEditedGeometry()
    oldOrigin = first.renderData.modelOrigin
    base = await prior.openGeometryRefreshScene({ modelOrigin: oldOrigin })
    const different = await prior.openGeometryRefreshScene({ modelOrigin: oldOrigin, includeBounds: false })
    assert.equal(different.frame.unverified, true)
    await prior.closeGeometryRefreshScene(different)
    await (prior.edit ?? prior).commit([editPoint(51n, 6000510000, 2000)])
    const stream = await prior.streamEditedGeometry({ frame: base.frame })
    const batches = await Array.fromAsync(stream)
    assert.equal(batches.length, 1)
    batch = batches[0]
    frame = stream.getFrame()
  } finally { closePlates(prior) }

  const plates = await openPlates(input.replace('6000510000.00002', '6000510000.'))
  try {
    const open = modelOrigin => plates.openGeometryRefreshScene({ modelOrigin })
    // Both models start at revision zero, with different first products.
    const foreign = await open(oldOrigin)
    assert.equal(foreign.frame.unverified, true)
    await plates.closeGeometryRefreshScene(foreign)
    let unknown = await open(frame.origin.slice())
    const untrusted = []
    for (const label of [false, true]) {
      if (label) await (plates.edit ?? plates).commit([{ expressID: 101n, attribute: 2, value: { kind: 'string', value: 'Changed' } }])
      const patch = await plates.refreshGeometry(unknown)
      assert.equal(patch.kind, 'patch')
      if (label) assert.equal(patch.metadataOnly, true)
      unknown = await plates.publishGeometryRefresh(unknown, patch)
      untrusted.push(unknown.frame.origin)
    }
    const copied = await open(untrusted[0])
    const relabeled = await open(untrusted[1])
    const trusted = []
    for (const origin of [base.frame.origin, frame.origin, batch.modelOrigin]) {
      const scene = await open(origin)
      assert.deepEqual(scene.frame.reference, frame.reference)
      trusted.push(scene)
    }
    await (plates.edit ?? plates).commit([editPoint(21n, 6000513000.030518, 0)])
    for (const scene of trusted) {
      const patch = await plates.refreshGeometry(scene)
      assert.equal(patch.kind, 'patch')
      assert.equal(edge(patch.renderData, 101n) - edge(batch, 100n), 2 ** -15)
      await plates.closeGeometryRefreshScene(await plates.publishGeometryRefresh(scene, patch))
    }
    for (const scene of [copied, relabeled]) {
      const full = await plates.refreshGeometry(scene, { fullRefresh: 'capped' })
      assert.equal(full.kind, 'full')
      assert.equal(full.reason, 'frame')
      const data = full.geometry.renderData
      assert.equal(edge(data, 101n) - edge(data, 100n), 2 ** -15)
      await plates.closeGeometryRefreshScene(scene)
    }
    const redraw = await plates.refreshGeometry(unknown, { fullRefresh: 'stream', windowBytes: 1 })
    assert.equal(redraw.kind, 'full_stream')
    const windows = await Array.fromAsync(redraw.stream)
    const at = id => edge(windows.find(data => ids(data).includes(id)), id)
    assert.equal(at(101n) - at(100n), 2 ** -15)
    const published = await plates.publishGeometryRefresh(unknown, redraw)
    assert.ok(!published.frame.unverified)
    await plates.closeGeometryRefreshScene(published)
  } finally { closePlates(plates) }

  // A reopened model starts with no history of the table still on screen.
  // Worker-local numeric IDs can repeat in a new worker.
  const openWalls = () => mode === 'direct' ? runtime.open(walls) : runtime.openSession(walls, { worker: mode === 'worker' })
  const closeWalls = m => mode === 'direct' ? m.close() : m.dispose()
  const previous = await openWalls()
  let summary, priorFull, priorSnapshot
  try {
    const stream = await previous.streamEditedGeometry({ windowBytes: 1 })
    const shown = []
    for await (const batch of stream) shown.push(...ids(batch))
    assert.deepEqual(shown, [54n, 67n, 77n, 78n, 83n])
    summary = stream.getSummary()
    priorFull = (await previous.prepareEditedGeometry({ modelOrigin: summary.frame.origin })).renderData.modelOrigin
    if (mode !== 'direct') priorSnapshot = (await previous.prepareSnapshot()).renderData.modelOrigin
  } finally { closeWalls(previous) }
  for (const type of mode === 'direct' ? ['edited'] : ['edited', 'snapshot', 'clashes']) {
    const current = await openWalls()
    try {
      let exact
      if (type === 'snapshot') {
        exact = (await current.prepareSnapshot()).renderData
        // A live preparation can grow memory and detach the borrowed
        // views. Rebinding the same sealed descriptor preserves its ID.
        await current.prepareEditedGeometry()
        await current.enterEditing()
      } else if (type === 'clashes') await current.detectClashes()
      else exact = (await current.prepareEditedGeometry({ modelOrigin: summary.frame.origin })).renderData
      const register = modelOrigin => current.openGeometryRefreshScene({
        modelOrigin, sceneProducts: summary.renderedProducts,
        ...type === 'snapshot' ? { cacheState: 'snapshot' } : {
          cacheState: summary.cache.enabled ? 'enabled' : 'disabled', cacheBailedOut: summary.cache.bailedOut,
        },
      })
      const unknown = [summary.frame.origin, priorFull]
      if (exact) unknown.push(exact.modelOrigin.slice())
      if (priorSnapshot) unknown.push(priorSnapshot)
      const scenes = []
      for (const origin of unknown) scenes.push(await register(origin))
      const own = exact && await register(exact.modelOrigin)
      await (current.edit ?? current).commit([moveEastWall])
      for (const scene of scenes) {
        const result = await current.refreshGeometry(scene, { scenePercent: 100 })
        assert.notEqual(result.kind, 'moves')
        await current.discardGeometryRefresh(result)
        await current.closeGeometryRefreshScene(scene)
      }
      if (own) {
        const result = await current.refreshGeometry(own)
        assert.equal(result.kind, 'moves')
        assert.deepEqual(Array.from(result.rows, row => ids(exact)[row]), [83n])
        await current.discardGeometryRefresh(result)
        await current.closeGeometryRefreshScene(own)
      }
    } finally { closeWalls(current) }
  }

  if (mode !== 'direct') {
    // A larger snapshot forces clash detection to grow Wasm memory.
    const extra = Array.from({ length: 4000 }, (_, i) => {
      const n = 300 + 4 * i
      return `#${n}=IFCCARTESIANPOINT((${i % 50 * 10}.,${100 + Math.floor(i / 50) * 2}.,0.));
#${n + 1}=IFCAXIS2PLACEMENT3D(#${n},#21,#22);
#${n + 2}=IFCLOCALPLACEMENT(#40,#${n + 1});
#${n + 3}=IFCWALL('${String(i + 1).padStart(22, '0')}',#5,'Wall',$,$,#${n + 2},#66,$);
`
    }).join('')
    const grid = new TextDecoder().decode(walls).replace('#90=IFCRELCONTAINED', extra + '#90=IFCRELCONTAINED')
    const large = await runtime.openSession(new TextEncoder().encode(grid), { worker: mode === 'worker' })
    try {
      const { renderData } = await large.prepareSnapshot()
      assert.equal(renderData.entities.expressIDs.length, 4005)
      await large.detectClashes()
      await large.enterEditing()
      const scene = await large.openGeometryRefreshScene({ cacheState: 'snapshot', modelOrigin: renderData.modelOrigin, sceneProducts: 4005 })
      await large.commit([moveEastWall])
      const result = await large.refreshGeometry(scene)
      assert.equal(result.kind, 'moves')
      assert.deepEqual(Array.from(result.rows, row => ids(renderData)[row]), [83n])
      await large.discardGeometryRefresh(result)
      await large.closeGeometryRefreshScene(scene)
    } finally { large.dispose() }
  }

  // Start each competing preparation with a clean model. Otherwise a
  // previously detected layout can mask a missing registration guard.
  const paths = ['iterGeometry', 'iterEditedGeometry', 'selected', 'selectedSnapshot']
  if (mode !== 'direct') paths.push('original', 'pinned')
  for (const path of paths) for (const order of ['initial', 'undo-first', 'undo-last', 'undo-sealed', 'retained']) {
    if (order === 'undo-sealed' && path !== 'selectedSnapshot') continue
    if (order !== 'initial' && order !== 'retained' && !['iterGeometry', 'selectedSnapshot', 'original', 'pinned'].includes(path)) continue
    const model = mode === 'direct' ? await runtime.open(walls) : await runtime.openSession(walls, { worker: mode === 'worker' })
    try {
      const view = path === 'pinned' ? await model.acquireReadView() : undefined
      const afterUndo = order !== 'initial'
      const editAndUndo = async () => {
        if (mode === 'direct') { model.edit.commit([moveEastWall]); model.edit.undo() }
        else { await model.commit([moveEastWall]); await model.undo() }
      }
      if (afterUndo && order !== 'retained') await editAndUndo()
      const batches = path.startsWith('iter')
      const options = { coordinateToOrigin: !afterUndo && !batches && path !== 'selectedSnapshot' }
      let full = order === 'initial' || order === 'undo-first' ? await model.prepareEditedGeometry(options) : undefined
      const shown = []
      let origin
      const append = data => {
        origin ??= data.modelOrigin
        shown.push(...ids(data))
      }
      if (batches) {
        for await (const batch of await model[path]({ ...options, targetBytes: 1 })) append(batch)
      } else if (path === 'selectedSnapshot') {
        const render = { ...options, expressIDs: [54, 67, 77, 78] }
        const prepared = mode === 'direct' ? await model.prepare({ render }) : await model.prepareSnapshot({ render })
        // Keep the last wall from the one-shot and replace the other four.
        append(prepared.renderData)
        if (mode === 'direct') origin = origin.slice() // enterEditing detaches this borrowed table
        // A full preparation while sealed can detach the borrowed index,
        // and cannot allocate an ID transfer buffer for its precision check.
        if (order === 'undo-sealed') full = await model.prepareEditedGeometry(options)
        await model.enterEditing()
      } else {
        try {
          for (const expressIDs of [[54, 67, 77, 78], [83]]) {
            const selection = options.coordinateToOrigin ? { expressIDs, modelOrigin: full.renderData.modelOrigin } : { ...options, expressIDs }
            const result = path === 'selected' ? await model.prepareEditedGeometry(selection)
              : await model.prepareViewGeometry(view ?? 'original', selection)
            assert.equal(result.revision, 0n)
            append(result.renderData)
          }
        } finally { await view?.release() }
      }
      // The host can still display these batches after undo restores the
      // same content at a later revision. No intervening render is needed.
      if (order === 'retained') await editAndUndo()
      const { renderData: other, stats, revision } = full ?? await model.prepareEditedGeometry(options)
      assert.equal(revision, afterUndo ? 2n : 0n)
      assert.deepEqual(ids(other), [54n, 67n, 77n, 83n, 78n])
      assert.deepEqual(origin, other.modelOrigin)
      if (path === 'selectedSnapshot') shown.push(...ids(other).filter(id => !shown.includes(id)))
      assert.deepEqual(shown, [54n, 67n, 77n, 78n, 83n])
      const sceneOptions = {
        ...options, sceneProducts: shown.length, expectedRevision: revision,
        cacheState: stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: stats.cacheBailedOut,
      }
      const competing = []
      for (const modelOrigin of options.coordinateToOrigin ? [origin] : [origin, [...origin], undefined]) {
        competing.push(await model.openGeometryRefreshScene({ ...sceneOptions, modelOrigin }))
      }
      const exact = await model.openGeometryRefreshScene({ ...sceneOptions, modelOrigin: other.modelOrigin })
      if (mode === 'direct') model.edit.commit([moveEastWall])
      else await model.commit([moveEastWall])
      for (const scene of competing) {
        const routed = await model.refreshGeometry(scene, { scenePercent: 100 })
        assert.equal(routed.kind, 'patch', mode + '/' + path + '/' + order)
        assert.deepEqual(ids(routed.renderData), [77n, 83n])
        await model.discardGeometryRefresh(routed)
        await model.closeGeometryRefreshScene(scene)
      }
      const result = await model.refreshGeometry(exact)
      assert.equal(result.kind, 'moves')
      assert.deepEqual(Array.from(result.rows, row => ids(other)[row]), [83n])
      assert.equal(shown[result.rows[0]], 78n)
      await model.publishGeometryRefresh(exact, result)
      await model.closeGeometryRefreshScene(exact)
    } finally { if (mode === 'direct') model.close(); else model.dispose() }
  }

  // A prior one-shot origin survives undo and redo, but cannot identify
  // the newly prepared table even when both have the same values.
  const replay = mode === 'direct' ? await runtime.open(walls) : await runtime.openSession(walls, { worker: mode === 'worker' })
  try {
    const edit = mode === 'direct' ? replay.edit : replay
    await edit.commit([{ expressID: 50n, attribute: 3, value: { kind: 'real64', value: 9 } }])
    const options = { coordinateToOrigin: false }
    const prior = await replay.prepareEditedGeometry(options)
    await edit.undo()
    await edit.redo()
    const current = await replay.prepareEditedGeometry(options)
    assert.equal(current.revision, 3n)
    assert.deepEqual(prior.renderData.modelOrigin, current.renderData.modelOrigin)
    const open = data => replay.openGeometryRefreshScene({
      ...options, modelOrigin: data.modelOrigin, sceneProducts: 5,
      cacheState: current.stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: current.stats.cacheBailedOut,
    })
    const retained = await open(prior.renderData)
    const exact = await open(current.renderData)
    await edit.commit([moveEastWall])
    for (const scene of [retained, exact]) {
      const result = await replay.refreshGeometry(scene, { scenePercent: 100 })
      assert.equal(result.kind, scene === exact ? 'moves' : 'patch')
      if (result.kind === 'moves') assert.deepEqual(Array.from(result.rows, row => ids(current.renderData)[row]), [83n])
      await replay.discardGeometryRefresh(result)
      await replay.closeGeometryRefreshScene(scene)
    }
  } finally { if (mode === 'direct') replay.close(); else replay.dispose() }

  // Stage a replacement table before publication. Appending the patch
  // puts #78 in the row that the concurrent one-shot uses for #83.
  const replacement = mode === 'direct' ? await runtime.open(walls) : await runtime.openSession(walls, { worker: mode === 'worker' })
  try {
    const commit = edits => mode === 'direct' ? replacement.edit.commit(edits) : replacement.commit(edits)
    const { renderData } = await replacement.prepareEditedGeometry()
    const prior = await replacement.openGeometryRefreshScene({ modelOrigin: renderData.modelOrigin, sceneProducts: 5 })
    await commit([{ expressID: 50n, attribute: 3, value: { kind: 'real64', value: 9 } }])
    const other = await replacement.prepareEditedGeometry({ modelOrigin: prior.frame.origin })
    const patch = await replacement.refreshGeometry(prior, { scenePercent: 100 })
    assert.equal(patch.kind, 'patch')
    const shown = [...ids(renderData).filter(id => !patch.products.includes(id)), ...ids(patch.renderData)]
    assert.deepEqual(shown, [67n, 77n, 83n, 78n, 54n])
    const options = {
      expectedRevision: patch.contentRevision, sceneProducts: shown.length,
      cacheState: other.stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: other.stats.cacheBailedOut,
    }
    const staged = await replacement.openGeometryRefreshScene({ ...options, modelOrigin: patch.renderData.modelOrigin })
    const exact = await replacement.openGeometryRefreshScene({ ...options, modelOrigin: other.renderData.modelOrigin })
    await replacement.closeGeometryRefreshScene(await replacement.publishGeometryRefresh(prior, patch))
    await commit([moveEastWall])
    const routed = await replacement.refreshGeometry(staged, { scenePercent: 100 })
    assert.equal(routed.kind, 'patch')
    assert.deepEqual(ids(routed.renderData), [77n, 83n])
    await replacement.discardGeometryRefresh(routed)
    await replacement.closeGeometryRefreshScene(staged)
    const move = await replacement.refreshGeometry(exact)
    assert.equal(move.kind, 'moves')
    assert.deepEqual(Array.from(move.rows, row => ids(other.renderData)[row]), [83n])
    assert.equal(shown[move.rows[0]], 78n)
    await replacement.discardGeometryRefresh(move)
    await replacement.closeGeometryRefreshScene(exact)
  } finally { if (mode === 'direct') replacement.close(); else replacement.dispose() }

  const model = mode === 'direct' ? await runtime.open(walls) : await runtime.openSession(walls, { worker: mode === 'worker' })
  const commit = edits => mode === 'direct' ? model.edit.commit(edits) : model.commit(edits)
  try {
    const initial = await model.prepareEditedGeometry()
    let scene = await model.openGeometryRefreshScene({ modelOrigin: initial.renderData.modelOrigin, sceneProducts: 5 })
    await commit([{ expressID: 50n, attribute: 3, value: { kind: 'real64', value: 9 } }])
    const frame = { modelOrigin: scene.frame.origin }
    const other = await model.prepareEditedGeometry(frame)
    assert.deepEqual(ids(other.renderData), [54n, 67n, 77n, 83n, 78n])

    // Refusal before draining and discard must leave the one-shot usable.
    const refused = await model.refreshGeometry(scene, route)
    assert.equal(refused.kind, 'full_stream')
    await assert.rejects(async () => model.publishGeometryRefresh(scene, refused), /drain/)
    await model.discardGeometryRefresh(refused)
    const independent = await model.openGeometryRefreshScene({ modelOrigin: other.renderData.modelOrigin })

    const stale = await model.refreshGeometry(scene, route)
    for await (const _ of stale.stream) { /* drain but do not publish yet */ }
    const patch = await model.refreshGeometry(scene, route)
    assert.equal(patch.kind, 'full_stream')
    const shown = []
    for await (const batch of patch.stream) shown.push(...ids(batch))
    const summary = patch.stream.getSummary()
    assert.equal(summary.finished, true)
    assert.equal(summary.resourceExclusions, 0)
    assert.deepEqual(shown, [54n, 67n, 77n, 78n, 83n])
    const options = {
      expectedRevision: summary.revision, modelOrigin: summary.frame.origin, sceneProducts: summary.renderedProducts,
      cacheState: summary.cache.enabled ? 'enabled' : 'disabled', cacheBailedOut: summary.cache.bailedOut,
    }
    const staged = await model.openGeometryRefreshScene(options)
    scene = await model.publishGeometryRefresh(scene, patch)
    const reopened = await model.openGeometryRefreshScene(options)
    const reused = await model.openGeometryRefreshScene({ ...options, modelOrigin: other.renderData.modelOrigin })
    // A later one-shot can register its own table without re-enabling row
    // inference for the stream. Both registrations outlive that preparation.
    const fresh = await model.prepareEditedGeometry(frame)
    await assert.rejects(async () => model.publishGeometryRefresh(scene, stale), error => error.code === 'stale_revision')
    await model.closeGeometryRefreshScene(scene)
    const oneShot = await model.openGeometryRefreshScene({ ...options, modelOrigin: fresh.renderData.modelOrigin })
    const again = await model.openGeometryRefreshScene({ ...options, modelOrigin: [...options.modelOrigin] })
    await commit([moveEastWall])
    const copied = await model.refreshGeometry(again, { scenePercent: 100 })
    assert.equal(copied.kind, 'full_refresh_required')
    assert.equal(copied.reason, 'frame')
    await model.discardGeometryRefresh(copied)
    await model.closeGeometryRefreshScene(again)
    for (const active of [staged, reopened, reused]) {
      const result = await model.refreshGeometry(active, { scenePercent: 100 })
      assert.equal(result.kind, 'patch')
      assert.deepEqual(ids(result.renderData), [77n, 83n])
      await model.discardGeometryRefresh(result)
      await model.closeGeometryRefreshScene(active)
    }
    for (const [active, data] of [[independent, other.renderData], [oneShot, fresh.renderData]]) {
      const result = await model.refreshGeometry(active)
      assert.equal(result.kind, 'moves')
      assert.deepEqual(Array.from(result.rows, row => ids(data)[row]), [83n])
      await model.publishGeometryRefresh(active, result)
      await model.closeGeometryRefreshScene(active)
    }

    // No origin is required for an unrebased stream. Equal flags and
    // revision alone cannot identify the order in that case either.
    const unrebased = { coordinateToOrigin: false }
    await model.prepareEditedGeometry(unrebased)
    const stream = await model.streamEditedGeometry({ ...unrebased, windowBytes: 1 })
    const streamed = []
    for await (const batch of stream) streamed.push(...ids(batch))
    assert.deepEqual(streamed, shown)
    const { cache } = stream.getSummary()
    const streamedScene = await model.openGeometryRefreshScene({
      ...unrebased, sceneProducts: 5, cacheState: cache.enabled ? 'enabled' : 'disabled', cacheBailedOut: cache.bailedOut,
    })
    await commit([{ expressID: 80n, attribute: 0, value: {
      kind: 'list', values: [12, 1, 0].map(value => ({ kind: 'real64', value })),
    } }])
    const result = await model.refreshGeometry(streamedScene)
    assert.equal(result.kind, 'full_refresh_required')
    assert.equal(result.reason, 'product_ceiling')
    await model.discardGeometryRefresh(result)
    await model.closeGeometryRefreshScene(streamedScene)
  } finally { if (mode === 'direct') model.close(); else model.dispose() }
}
