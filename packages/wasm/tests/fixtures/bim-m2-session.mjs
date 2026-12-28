import assert from 'node:assert/strict'
import { runInNewContext } from 'node:vm'
import { readFile } from 'node:fs/promises'
import { createSlopIfc, IfcError } from '../../dist/index.js'

const runtime = await createSlopIfc()
const source = await readFile(new URL('../../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url))
// Import a layered wall without relying on a benchmark checkout or the authoring API.
const rows = `#21=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4000.,220.);
#22=IFCDIRECTION((0.,0.,1.));
#23=IFCEXTRUDEDAREASOLID(#21,#7,#22,3200.);
#24=IFCSHAPEREPRESENTATION(#9,'Body','SweptSolid',(#23));
#25=IFCPRODUCTDEFINITIONSHAPE($,$,(#24));
#26=IFCLOCALPLACEMENT(#16,#7);
#27=IFCWALL('0U0oF1wNT4JAc2nDVNnrpA',$,'Imported',$,$,#26,#25,$,$);
#28=IFCRELCONTAINEDINSPATIALSTRUCTURE('1U0oF1wNT4JAc2nDVNnrpA',$,$,$,(#27),#17);
#29=IFCMATERIAL('Concrete',$,$);
#30=IFCMATERIALLAYER(#29,220.,$,$,$,$,$);
#31=IFCMATERIALLAYERSET((#30),'Core',$);
#32=IFCMATERIALLAYERSETUSAGE(#31,.AXIS2.,.POSITIVE.,-110.,$);
#33=IFCRELASSOCIATESMATERIAL('2U0oF1wNT4JAc2nDVNnrpA',$,$,$,(#27),#32);`
const imported = Buffer.from(source.toString().replace(/ENDSEC;\s*END-ISO/, rows + '\nENDSEC;\nEND-ISO'))
const layered = await runtime.openSession(imported, { worker: process.argv[2] === 'worker' })
try {
  const before = await layered.save()
  await assert.rejects(layered.updateWall({ wallId: 27, thickness: 250 }), {
    code: 'material_layer_set_thickness_locked',
  })
  assert.deepEqual(await layered.save(), before)
  await layered.updateWall({ wallId: 27, height: 3500 })
  assert.equal((await layered.recognizeWall(27)).height, 3500)
  assert.equal((await layered.recognizeWall(27)).thickness, 220)
} finally {
  layered.dispose()
}
const session = await runtime.openSession(source, { worker: process.argv[2] === 'worker' })
const outline = [
  [0, 0],
  [4000, 0],
  [4000, 3000],
  [0, 3000],
]
const hole = [
  [500, 500],
  [500, 900],
  [1300, 900],
  [1300, 500],
]
const rejects = (promise, code, extra = {}) =>
  assert.rejects(promise, (error) => {
    assert.equal(error.code, code, error.message)
    for (const [k, v] of Object.entries(extra)) assert.equal(error[k], v)
    return true
  })
try {
  const { id: storeyId } = await session.createStorey({ buildingId: 15, name: "L'étage", elevation: 3000 })
  assert.equal((await session.recognizeStorey(storeyId)).name, "L'étage")
  const placements = bytes => Buffer.from(bytes).toString().split('\n').filter(line => /=IFC(?:LOCALPLACEMENT|AXIS2PLACEMENT3D)\(/.test(line))
  const beforeRename = placements(await session.save())
  await session.updateStorey({ storeyId, name: 'Renamed' })
  assert.deepEqual(placements(await session.save()), beforeRename)
  const cyclic = []
  cyclic.push(cyclic)
  await assert.rejects(async () => session.createSpace({ storeyId, outline: cyclic, height: 3000, name: 'Cycle' }), e => e instanceof IfcError)
  const a = { tag: 'A', start: [0, 0], end: [0, 3000] },
    b = { tag: 'B', start: [1000, 0], end: [1000, 3000] }
  const entropy = Uint8Array.from({ length: 32 }, (_, i) => (i + 128))
  const grid = await session.createGrid({
    randomBytes: runInNewContext('Uint8Array.from(bytes)', { bytes: [...entropy] }),
    containerId: storeyId,
    name: 'Grid',
    uAxes: [a, b],
    vAxes: [{ tag: '1', start: [0, 0], end: [2000, 0] }],
  })
  const { gridId } = grid
  await rejects(session.updateGrid({ gridId, uAxes: [] }), 'empty_grid_axes')
  await rejects(session.updateGrid({ gridId, uAxes: [a, a] }), 'duplicate_grid_axis_tag')
  await rejects(
    session.updateGrid({
      gridId,
      uAxes: [
        { ...a, axisId: grid.uAxisIds[0] },
        { ...b, axisId: grid.uAxisIds[0] },
      ],
    }),
    'unsupported_grid_axis',
  )
  await rejects(session.updateGrid({ gridId, uAxes: [{ ...a, end: [1e-12, 0] }] }), 'unsupported_grid_axis')
  const updated = await session.updateGrid({
    gridId,
    uAxes: [{ ...b, tag: 'B2', axisId: grid.uAxisIds[1] }],
    elevation: 50,
  })
  assert.deepEqual(updated.uAxisIds, [grid.uAxisIds[1]])
  assert.equal((await session.recognizeGrid(gridId)).uAxes[0].tag, 'B2')
  const { id: slabId } = await session.createSlab({ storeyId, outline, baseZ: -200, thickness: 200, name: 'Slab' })
  await session.addSlabVoid({ slabId, voidRing: hole })
  await session.updateSlab({ slabId, thickness: 250 })
  assert.deepEqual((await session.recognizeSlab(slabId)).voids, [hole])
  await session.updateSlab({ slabId, voids: [] })
  assert.deepEqual((await session.recognizeSlab(slabId)).voids, [])
  const { id: spaceId } = await session.createSpace({ storeyId, outline, height: 2600, name: 'Office' })
  await session.updateSpace({ spaceId, longName: '\uFEFFOffice' })
  assert.equal((await session.recognizeSpace(spaceId)).longName, '\uFEFFOffice')
  await session.updateSpace({ spaceId, longName: 'East office', height: 2800 })
  assert.equal((await session.recognizeSpace(spaceId)).longName, 'East office')
  const { id: roofId } = await session.createRoof({ storeyId, outline, eaveZ: 3000, thickness: 200, pitchRadians: 75 * Math.PI / 180, name: 'Roof' })
  await session.updateRoof({ roofId, thickness: 220 })
  await rejects(session.updateRoof({ roofId, pitchRadians: 1.4 }), 'invalid_roof_pitch')
  await session.updateRoof({ roofId, pitchRadians: 0.4, slopeDirection: [0, 1] })
  assert(Math.abs((await session.recognizeRoof(roofId)).pitchRadians - 0.4) < 1e-9)
  const { wallId } = await session.createWall({
    storeyId,
    start: [0, 0],
    end: [4000, 0],
    baseZ: 0,
    height: 3000,
    thickness: 200,
    name: 'Wall',
  })
  const { doorId } = await session.placeHostedDoor({
    wallId,
    offsetAlongWall: 300,
    width: 950,
    height: 2100,
    frameWidth: 60,
    frameDepth: 100,
    name: 'Door',
  })
  await session.updateHostedDoor({ doorId, width: 1000 })
  assert.equal((await session.recognizeHostedDoor(doorId)).width, 1000)
  const bay = {
    storeyId,
    start: [0, 0],
    end: [4000, 0],
    baseZ: 0,
    height: 3000,
    columns: 2,
    rows: 2,
    mullionWidth: 60,
    mullionDepth: 100,
    transomHeight: 50,
    panelThickness: 20,
    name: 'Bay',
  }
  for (const field of ['columns', 'rows']) for (const value of [1.5, -1, NaN, Infinity]) {
    await assert.rejects(() => session.createCurtainWall({ ...bay, [field]: value }), e => e instanceof IfcError && e.code === 'invalid_dimensions')
  }
  const beforeLarge = await session.getRevision()
  const large = await session.createCurtainWall({ ...bay, columns: 10, rows: 6 })
  assert.equal(large.revision, beforeLarge + 1n)
  assert.equal(large.plateIds.length, 60)
  const resized = await session.updateCurtainWall({ curtainWallId: large.curtainWallId, height: 3100 })
  assert.equal(resized.revision, large.revision + 1n)
  assert.deepEqual(resized.memberIds, large.memberIds)
  const original = await session.save()
  const ids = [large.curtainWallId]
  const parts = [...large.memberIds, ...large.plateIds].sort((a, b) => Number(a - b))
  assert.equal(parts.length, 141)
  const preview = await session.previewProductDelete(ids)
  assert.deepEqual(preview.survivingPartIds, parts)
  assert.equal(preview.revision, resized.revision)
  const removed = await session.removeProductsWithResult(ids, { expectedRevision: preview.revision })
  assert.deepEqual(removed, { revision: preview.revision + 1n, survivingPartIds: parts })
  await session.undo()
  assert.deepEqual(await session.save(), original)
  await rejects(session.removeProductsWithResult(ids, { expectedRevision: preview.revision }), 'stale_revision')
    const current = await session.getRevision()
    const stale = { expectedRevision: preview.revision, cascadeParts: true }
    const targets = [...ids]
    Object.defineProperty(targets, 0, { get() { stale.expectedRevision = current; return ids[0] } })
    await rejects(session.removeProducts(targets, stale), 'stale_revision')
    await rejects(session.removeProductsWithResult(ids, {
      expectedRevision: preview.revision,
      get cascadeParts() { this.expectedRevision = current; return true },
    }), 'stale_revision')
    assert.equal(await session.getRevision(), current)
    assert.deepEqual(await session.save(), original)
  await assert.rejects(session.removeProducts(ids, { cascadeParts: 'true' }), /cascadeParts/)
  let reads = 0
  const cascade = await session.previewProductDelete(ids, { get cascadeParts() { reads++; return true } })
  assert.equal(reads, 1)
  assert.deepEqual(cascade.survivingPartIds, [])
  assert.equal(cascade.removed.rows.length, 64)
  assert.ok(cascade.removed.count > parts.length)
  const deletion = await session.removeProductsWithResult(ids, { cascadeParts: true, expectedRevision: cascade.revision })
  assert.deepEqual(deletion, { revision: cascade.revision + 1n, survivingPartIds: [] })
  await session.undo()
  assert.deepEqual(await session.save(), original)
  const curtain = await session.createCurtainWall(bay)
  const { curtainWallId } = curtain
  const saved = await session.save()
  await rejects(
    session.updateCurtainWall({ curtainWallId, columns: 3, randomBytes: new Uint8Array(16) }),
    'insufficient_entropy',
    { requiredRandomBytes: 96 },
  )
  assert.deepEqual(await session.save(), saved)
  await session.updateCurtainWall({ curtainWallId, columns: 3 })
  const grown = await session.save()
  const shrunk = await session.updateCurtainWall({ curtainWallId, columns: 2, rows: 1 })
  assert.equal((await session.recognizeCurtainWall(shrunk.plateIds[0])).rows, 1)
  const final = await session.save()
  await session.undo()
  assert.deepEqual(await session.save(), grown)
  await session.redo()
  assert.deepEqual(await session.save(), final)
  await session.updateStorey({ storeyId, elevation: 4000 })
  await rejects(session.updateStorey({ storeyId, elevation: 4300 }, { expectedRevision: 0 }), 'stale_revision')
  const structure = await session.readSceneStructure([])
  assert.equal(structure.levels.find((l) => l.expressID === Number(storeyId)).elevation, 4)
  assert.deepEqual(structure.rooms, [{ expressID: Number(spaceId), name: 'Office', longName: 'East office', levelExpressID: Number(storeyId) }])
  const compact = await runtime.openSession(await session.save(), { worker: process.argv[2] === 'worker' })
  try {
    const snapshot = await compact.prepareSnapshot({ includeProductStructure: true })
    for (const id of shrunk.plateIds) assert.equal(snapshot.productStructure.find(p => p.expressID === Number(id))?.levelExpressID ?? null, null)
    await compact.enterEditing()
    const live = await compact.readSceneStructure([])
    assert.deepEqual(live.rooms, structure.rooms)
    for (const id of shrunk.plateIds) assert.equal(live.productStructure.find(p => p.expressID === Number(id)).levelExpressID, Number(storeyId))
    snapshot.dispose()
  } finally { compact.dispose() }
  const reopened = await runtime.openSession(await session.save(), { worker: process.argv[2] === 'worker' })
  try {
    const snapshot = await reopened.prepareSnapshot({ includeProductStructure: 'inherited' })
    try {
      for (const id of [...shrunk.memberIds, ...shrunk.plateIds]) {
        assert.equal(snapshot.productStructure.find(p => p.expressID === Number(id)).levelExpressID, Number(storeyId))
      }
      assert.equal((await reopened.getElementIdentity(spaceId)).identity.LongName, 'East office')
      assert.equal(Object.hasOwn((await reopened.getElementData(spaceId)).identity, 'LongName'), false)
    } finally {
      snapshot.dispose()
    }
  } finally {
    reopened.dispose()
  }
  for (const id of [spaceId, ...shrunk.memberIds, ...shrunk.plateIds]) {
    assert.equal(structure.productStructure.find((p) => p.expressID === Number(id))?.levelExpressID, Number(storeyId))
  }
  for (const [kind, code] of [
    ['Storey', 'storey'],
    ['Grid', 'grid'],
    ['Slab', 'slab'],
    ['HostedDoor', 'door'],
    ['Space', 'space'],
    ['Roof', 'roof'],
    ['CurtainWall', 'curtain_wall'],
  ]) {
    await rejects(session['recognize' + kind](15), 'not_a_' + code)
  }
} finally {
  session.dispose()
}
