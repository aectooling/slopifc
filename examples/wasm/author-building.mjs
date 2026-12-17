// Author a one-room building from TypeScript-friendly columns, save it, then
// reopen and validate it. Usage: node author-building.mjs [output.ifc] [IFC4|IFC2X3|IFC4X3_ADD2]
import { writeFile } from 'node:fs/promises'
import { createSlopIfc, IfcProductKind, IfcProfileKind, IfcSweepKind } from '../../packages/wasm/dist/index.js'

const [output = 'building.ifc', schema = 'IFC4'] = process.argv.slice(2)
const runtime = await createSlopIfc()
const model = await runtime.createModel({ schema })
let saved
try {
  const { bodyContext, ownerHistory, spatial } = model.edit.bootstrap({
    projectName: 'Studio',
    spatial: { site: 'Site', building: 'Studio', storey: 'Ground floor' },
    // IFC2X3 requires an OwnerHistory on every rooted entity.
    ...(schema === 'IFC2X3' ? {
      owner: {
        person: 'Example author', organization: 'Example studio', application: 'Building example',
        applicationIdentifier: 'example-building', applicationVersion: '1.0', timestamp: 1_700_000_000n,
      },
    } : {}),
  })

  // Profiles are centered on their solid's placement. Row order: four walls,
  // the slab, a chair seat and back, and a planter wall section.
  const { rectangle } = IfcProfileKind
  const { extrusion, revolution } = IfcSweepKind
  const up = [0, 0, 1], x = [1, 0, 0]
  const { solidIDs } = model.edit.addSweptSolids({
    profileKinds: Uint8Array.of(rectangle, rectangle, rectangle, rectangle, rectangle, rectangle, rectangle, rectangle),
    profileParameters: Float64Array.of(
      8, 0.2, 0, 0, 8, 0.2, 0, 0, 0.2, 5.6, 0, 0, 0.2, 5.6, 0, 0, // walls: length, thickness
      8, 6, 0, 0, // slab
      0.5, 0.5, 0, 0, 0.5, 0.05, 0, 0, // chair seat and back
      0.05, 0.4, 0, 0, // planter wall: thickness, height
    ),
    placements: {
      positions: Float64Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, -0.2, 0, 0, 0, 0, 0.225, 0.45, 0, 0, 0),
      // The planter's profile stands upright (local Y is world Z), so its
      // revolution axis below is vertical. The other solids keep the identity.
      axes: Float64Array.of(...up, ...up, ...up, ...up, ...up, ...up, ...up, 0, -1, 0),
      refDirections: Float64Array.of(...x, ...x, ...x, ...x, ...x, ...x, ...x, ...x),
    },
    kinds: Uint8Array.of(extrusion, extrusion, extrusion, extrusion, extrusion, extrusion, extrusion, revolution),
    directions: Float64Array.of(0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 1, 0),
    // Only revolutions read their axis origin: 0.3 m from the profile center.
    axisOrigins: Float64Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, -0.3, 0, 0),
    depthsOrAngles: Float64Array.of(3, 3, 3, 3, 0.2, 0.45, 0.45, 2 * Math.PI),
  })
  const [south, north, west, east, slab, seat, back, planter] = solidIDs

  // An L-shaped terrace slab with a square opening, from a polyline outline
  // and one void. Rings are X, Y pairs in the profile plane, in either winding.
  const { solidIDs: [terrace] } = model.edit.addSweptSolids({
    profileKinds: Uint8Array.of(IfcProfileKind.polyline),
    profileParameters: new Float64Array(4),
    placements: { positions: new Float64Array(3) },
    kinds: Uint8Array.of(extrusion),
    directions: Float64Array.of(0, 0, 1),
    depthsOrAngles: Float64Array.of(0.2),
    ringPoints: Float64Array.of(
      0, 0, 6, 0, 6, 3, 3, 3, 3, 6, 0, 6, // outline
      1, 1, 2, 1, 2, 2, 1, 2, // opening
    ),
    ringOffsets: BigUint64Array.of(0n, 6n, 10n),
    profileRingOffsets: BigUint64Array.of(0n, 2n),
  })

  // One chair definition, mapped four times; the two far chairs face the near ones.
  const chairs = 4
  const turn = i => i < 2 ? [1, 0, 0] : [-1, 0, 0]
  const { mappedItemIDs } = model.edit.addMappedItems({
    bodyContext,
    items: BigUint64Array.of(seat, back),
    transforms: {
      positions: Float64Array.from({ length: chairs * 3 }, (_, k) => [[3, 2, 0], [5, 2, 0], [3.5, 4, 0], [5.5, 4, 0]][Math.floor(k / 3)][k % 3]),
      axes: Float64Array.from({ length: chairs * 3 }, (_, k) => k % 3 === 2 ? 1 : 0),
      refDirections: Float64Array.from({ length: chairs * 3 }, (_, k) => turn(Math.floor(k / 3))[k % 3]),
    },
  })

  // A closed tetrahedron for a sculpture.
  const { meshIDs } = model.edit.addTriangleMeshes({
    positions: Float64Array.of(0, 0, 0, 0.6, 0, 0, 0, 0.6, 0, 0, 0, 1.2),
    indices: Uint32Array.of(0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3),
    offsets: Uint32Array.of(0, 0),
    closed: Uint8Array.of(1),
  })

  const rows = [
    ['South wall', IfcProductKind.wall, [4, 0.1, 0], [south]],
    ['North wall', IfcProductKind.wall, [4, 5.9, 0], [north]],
    ['West wall', IfcProductKind.wall, [0.1, 3, 0], [west]],
    ['East wall', IfcProductKind.wall, [7.9, 3, 0], [east]],
    ['Floor slab', IfcProductKind.slab, [4, 3, 0], [slab]],
    ['Terrace slab', IfcProductKind.slab, [8.5, 0, -0.2], [terrace]],
    ...Array.from(mappedItemIDs, (item, i) => [`Chair ${i + 1}`, IfcProductKind.furniture, [0, 0, 0], [item]]),
    ['Planter', IfcProductKind.buildingElementProxy, [1.5, 4.5, 0.2], [planter]],
    ['Sculpture', IfcProductKind.buildingElementProxy, [6.5, 1, 0], [meshIDs[0]]],
  ]
  const { productIDs } = model.edit.addProducts({
    kinds: Uint8Array.from(rows, row => row[1]),
    placements: { positions: Float64Array.from(rows.flatMap(row => row[2])) },
    containers: BigUint64Array.from(rows, () => spatial.storey),
    bodyContext,
    ...(ownerHistory === undefined ? {} : { ownerHistory }),
    items: BigUint64Array.from(rows.flatMap(row => row[3])),
    itemOffsets: BigUint64Array.from({ length: rows.length + 1 }, (_, i) => BigInt(rows.slice(0, i).reduce((n, row) => n + row[3].length, 0))),
    names: rows.map(row => row[0]),
  })

  const { bytes, token } = model.edit.saveBuffered()
  try {
    await writeFile(output, bytes)
    model.edit.markSaved(token)
  } finally {
    model.edit.releaseSave(token)
  }
  saved = bytes
  console.log(`Wrote ${output} (${schema}) with ${productIDs.length} products at revision ${model.edit.getRevision()}.`)
} finally {
  model.close()
}

// Reopen the saved file and check it against the schema rules slopifc covers.
const reopened = await runtime.open(saved)
try {
  const report = await reopened.validate()
  const issues = report.diagnostics.filter(diagnostic => diagnostic.instance_id !== null)
  if (issues.length !== 0) throw new Error(`validation issues:\n${JSON.stringify(issues, null, 2)}`)
  const entities = reopened.getEntities()
  const furniture = schema === 'IFC2X3' ? 'IFCFURNISHINGELEMENT' : 'IFCFURNITURE'
  console.log(`Validated: ${entities.byType('IFCWALL').getCount()} walls, ${entities.byType(furniture).getCount()} chairs, ` +
    `${entities.byType('IFCMAPPEDITEM').getCount()} mapped items, ` +
    `${entities.byType('IFCARBITRARYPROFILEDEFWITHVOIDS').getCount()} voided profile, no instance diagnostics.`)
} finally {
  reopened.close()
}
