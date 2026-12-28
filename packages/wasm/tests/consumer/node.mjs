import * as slopIfc from '@aectooling/slopifc-wasm'
import { parseGlb, parseStl, parseObj } from '@aectooling/slopifc-wasm/importers'
import { readBcfArchive, writeBcfArchive } from '@aectooling/slopifc-wasm/bcf'
import { slicePlanCut, emitPlanSvg, emitPlanDxf } from '@aectooling/slopifc-wasm/plan'
import { ifcAttributeIndex, ifcAttributes, ifcEntityInfo } from '@aectooling/slopifc-wasm/schema'
import assert from 'node:assert/strict'
import packageMetadata from '@aectooling/slopifc-wasm/package.json' with { type: 'json' }

for (const parser of [parseGlb, parseObj, parseStl]) assert.equal(typeof parser, 'function')

const expectedRootExports = [
  'COMPARE_CONTRACT_VERSION',
  'COMPARE_INGEST_CHUNK_BYTES',
  'COMPARE_MAX_PAGE_ROWS',
  'COMPARE_MAX_VALUE_BYTES',
  'COMPARE_OPEN_PEAK_FACTOR',
  'DEFAULT_RENDER_OPTIONS',
  'INSTANCE_FLAG_HIDDEN',
  'INSTANCE_FLAG_MIRRORED',
  'INSTANCE_FLAG_NO_INSTANCING',
  'INSTANCE_FLAG_TRANSPARENT',
  'IfcAbiError',
  'IfcAbiVersionError',
  'IfcBrepCurveKind',
  'IfcBrepEncoding',
  'IfcBrepItemKind',
  'IfcBrepSurfaceKind',
  'IfcClosedModelError',
  'IfcCompareAdmission',
  'IfcCompareError',
  'IfcConversionError',
  'IfcEnvironmentError',
  'IfcError',
  'IfcGeometryError',
  'IfcIntegerRangeError',
  'IfcInvalidArgumentError',
  'IfcInvalidStateError',
  'IfcOutOfMemoryError',
  'IfcParseError',
  'IfcProductKind',
  'IfcProfileKind',
  'IfcReadViewError',
  'IfcStaleRevisionError',
  'IfcSweepKind',
  'IfcTransformError',
  'IfcUnsupportedProjectionError',
  'IfcUnsupportedSchemaError',
  'READ_VIEW_MAX_PAGE_BYTES',
  'READ_VIEW_MIN_PAGE_BYTES',
  'SLOPIFC_WASM_ABI_VERSION',
  'UNRESOLVED_ENTITY_INDEX',
  'compareScratchEstimate',
  'createCompareAdmission',
  'createElementDataResolver',
  'createOwnedSnapshot',
  'createSlopIfc',
  'decodeReadViewPage',
  'engineeringDirectionToViewer',
  'engineeringToProject',
  'engineeringToViewer',
  'geometryAdmissionCompatible',
  'ifcClassName',
  'ifcScalarKind',
  'importLoss',
  'normalizeGeometryAsset',
  'parentLocalToProject',
  'prepareSnapshot',
  'projectToEngineering',
  'projectToParentLocal',
  'resolvePrepareOptions',
  'roofAtGeometry',
  'toEditValue',
  'toExpressID',
  'toSafeNumber',
  'viewerDirectionToEngineering',
  'viewerToEngineering',
]

const actualRootExports = Object.keys(slopIfc).sort()
if (JSON.stringify(actualRootExports) !== JSON.stringify(expectedRootExports)) {
  throw new Error(
    `unexpected package root exports:\n${actualRootExports.join('\n')}`,
  )
}
assert.equal(slopIfc.IfcBrepEncoding.advanced, 1)
assert.equal(slopIfc.IfcBrepItemKind.surface, 1)
assert.equal(slopIfc.IfcBrepSurfaceKind.bspline, 4)
assert.equal(slopIfc.IfcBrepCurveKind.polyline, 3)
assert.equal(ifcAttributeIndex('IfcWall', 'Tag', 'IFC4'), 7)
assert.equal(ifcAttributes('IfcMaterial', 'IFC4')[2].typeName, 'IfcLabel')
assert.equal(ifcEntityInfo('IfcRoot').abstract, true)
assert.equal(ifcEntityInfo('IfcRoad', 'IFC2X3'), undefined)

const archive = { version: '2.1', topics: [], extraEntries: new Map() }
for (const fn of [slicePlanCut, emitPlanSvg, emitPlanDxf]) assert.equal(typeof fn, 'function')
assert.deepEqual(await readBcfArchive((await writeBcfArchive(archive)).bytes), archive)

const source = new TextEncoder().encode(`ISO-10303-21;
HEADER;
FILE_DESCRIPTION(('consumer'),'2;1');
FILE_NAME('consumer.ifc','2026-01-01',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCPERSON($,$,'Consumer',$,$,$,$,$);
#2=IFCCARTESIANPOINT((0.,0.));
#3=IFCPOLYLINE((#2,#2));
ENDSEC;
END-ISO-10303-21;`)

const runtime = await slopIfc.createSlopIfc()
const model = await runtime.open(source)
const expectedVersion = process.env.SLOPIFC_EXPECTED_VERSION ?? packageMetadata.version
if (runtime.version !== expectedVersion || model.getSchema() !== 'IFC4') {
  throw new Error(`unexpected package result: ${runtime.version}, ${model.getSchema()}`)
}
try {
  const before = await model.validate()
  const strip = await model.planTransform({ kind: 'strip', profiles: ['properties'] })
  try {
    const chunks = []
    const receipt = await model.writeTransform(strip, bytes => { chunks.push(bytes) })
    assert.equal(receipt.digestAlgorithm, 'blake2s-256')
    assert.deepEqual(Buffer.concat(chunks), Buffer.from(source))
  } finally { await strip.release() }
  assert.deepEqual(model.edit.save(), source)
  assert.throws(() => model.edit.deleteEntities(2n), error => {
    assert.ok(error instanceof slopIfc.IfcError)
    assert.equal(error.code, 'entity_referenced')
    assert.deepEqual(error.referrers, [{ entityId: 3n, entityType: 'IFCPOLYLINE', referencedId: 2n, attributeIndex: 0 }])
    return true
  })
  const retained = model.getEntities().get(3)
  assert.ok(retained)
  assert.equal(model.edit.deleteEntities([2n, 3], { expectedRevision: 0n }), 1n)
  assert.throws(() => retained.getTypeName(), slopIfc.IfcStaleRevisionError)
  assert.equal(model.edit.undo(), 2n)
  assert.deepEqual(model.edit.save(), source)
  assert.equal(model.edit.redo(), 3n)
  const reopened = await runtime.open(model.edit.save())
  try {
    assert.equal(reopened.getEntityCount(), 1)
    assert.deepEqual((await reopened.validate()).diagnostics, before.diagnostics)
  } finally { reopened.close() }
} finally { model.close() }

const building = await runtime.createModel({ schema: 'IFC4X3_ADD2' })
try {
  const { bodyContext, spatial } = building.edit.bootstrap({ projectName: 'Consumer building', spatial: { site: 'S', building: 'B', storey: 'G' } })
  const { solidIDs } = building.edit.addSweptSolids({
    profileKinds: Uint8Array.of(slopIfc.IfcProfileKind.circle), profileParameters: Float64Array.of(0.5, 0, 0, 0),
    placements: { positions: new Float64Array(3) }, kinds: Uint8Array.of(slopIfc.IfcSweepKind.extrusion),
    directions: Float64Array.of(0, 0, 1), depthsOrAngles: Float64Array.of(2),
  })
  const { productIDs } = building.edit.addProducts({
    kinds: Uint8Array.of(slopIfc.IfcProductKind.column), placements: { positions: new Float64Array(3) },
    containers: BigUint64Array.of(spatial.storey), bodyContext, items: solidIDs, itemOffsets: BigUint64Array.of(0n, 1n), names: ['Column'],
  })
  assert.throws(() => building.edit.addProducts({
    kinds: Uint8Array.of(0), placements: { positions: new Float64Array(3) }, containers: BigUint64Array.of(bodyContext),
    bodyContext, items: solidIDs, itemOffsets: BigUint64Array.of(0n, 1n),
  }), error => error instanceof slopIfc.IfcError && error.code === 'invalid_container' && error.column === 'containers' && error.requestIndex === 0)
  const reopened = await runtime.open(building.edit.save())
  try {
    assert.equal(reopened.getEntities().get(productIDs[0])?.getString('Name'), 'Column')
    assert.deepEqual((await reopened.validate()).diagnostics.filter(diagnostic => diagnostic.instance_id !== null), [])
  } finally { reopened.close() }
} finally { building.close() }

const empty = await runtime.createModel()
try {
  const { project } = empty.edit.bootstrap({ projectName: 'Consumer project' })
  const saved = await runtime.open(empty.edit.save())
  try {
    if (saved.getEntities().get(project)?.getString('Name') !== 'Consumer project') {
      throw new Error('authored project did not round-trip through the packed package')
    }
  } finally {
    saved.close()
  }
} finally {
  empty.close()
}
