import { describe, expect, test } from 'bun:test'
import {
  AUTHOR_MESH_TRIANGLES,
  AUTHOR_MESH_VERTICES,
  AuthorCollector,
  aggregateAuthorRuns,
  assessAuthorComparison,
  assertIdentityAxis2d,
  authorExtrusion,
  authorMeshData,
  authorPosition,
  authorProductName,
  verifySavedAuthorStep,
  type AuthorSuccess,
  type VerifiedAuthorScaffold,
} from '../src/bench/author'
import { assessComparisons } from '../src/bench/comparison'
import { buildSyntheticIfc } from '../src/bench/fixtures'
import {
  ENGINE_IDS,
  type BenchSuccess,
  type EngineId,
  type WriteOutcome,
} from '../src/bench/protocol'
import { MEASURED_RUNS, SCHEDULE, aggregateRuns } from '../src/bench/stats'
import {
  BENCH_PSET_PROPERTIES,
  EDIT_PSET_COUNT,
  EDIT_RENAME_COUNT,
  EditCollector,
  POINT_QUERY_COUNT,
  ProductCollector,
  QueryCollector,
  TYPE_QUERY_CLASS_COUNT,
  TYPE_QUERY_COMMON_COUNT,
  containsStepStringLiteral,
  decodeStepString,
  encodeIfcGuid,
  extractStepFileSchema,
  measureQueryCycles,
  normalizePropertyScalar,
} from '../src/bench/workload'

const PRODUCTS = [
  [42, 'IFCWALL', 'wall-guid', 'Wall'],
  [7, 'IFCDOOR', 'door-guid', 'Door'],
  [103, 'IFCWALL', 'other-wall-guid', 'Other wall'],
] as const

const VALID_AUTHOR_STEP = new TextEncoder().encode(
  [
    'ISO-10303-21;',
    'HEADER;',
    "FILE_SCHEMA(('IFC4'));",
    'ENDSEC;',
    'DATA;',
    '#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);',
    '#2=IFCSIUNIT(*,.AREAUNIT.,$,.SQUARE_METRE.);',
    '#3=IFCSIUNIT(*,.VOLUMEUNIT.,$,.CUBIC_METRE.);',
    '#4=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);',
    "#10=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#9,$,.MODEL_VIEW.,$);",
    'ENDSEC;',
    'END-ISO-10303-21;',
  ].join('\n'),
)

function products(rows: readonly (readonly [number, string, string, string])[]) {
  const collector = new ProductCollector(2)
  for (const row of rows) collector.add(...row)
  return collector
}

function validScaffold(productIds: number[]): VerifiedAuthorScaffold {
  return {
    schema: 'IFC4',
    projectId: 10,
    siteId: 11,
    buildingId: 12,
    storeyId: 13,
    storeyPlacementId: 23,
    spatialOriginOk: true,
    aggregates: [
      [10, 11],
      [11, 12],
      [12, 13],
    ],
    containments: [{ relId: 90, structureId: 13, productIds }],
    siUnitCount: 4,
    hasBodySubcontext: true,
  }
}

describe('deterministic query workload', () => {
  test('builds the same plan independent of traversal order', () => {
    const forward = products(PRODUCTS).queryPlan()
    const reverse = products([...PRODUCTS].reverse()).queryPlan()

    expect(forward).toEqual(reverse)
    expect(forward.points).toHaveLength(POINT_QUERY_COUNT)
    expect(new Set(forward.types.map((query) => query.type))).toEqual(
      new Set(['IFCWALL', 'IFCDOOR']),
    )
    expect(forward.types.every((query) => !query.includeSubtypes)).toBe(true)
  })

  test('selects a deterministic sample from product classes beyond the common set', () => {
    const rows = Array.from({ length: TYPE_QUERY_COMMON_COUNT + 5 }, (_, index) =>
      [
        100 + index,
        `IFCTYPE${String(index).padStart(2, '0')}`,
        `guid-${index}`,
        `Product ${index}`,
      ] as const,
    )
    const forward = products(rows).queryPlan()
    const reverse = products([...rows].reverse()).queryPlan()
    const rankedTypes = rows.map((row) => row[1]).sort()

    expect(forward).toEqual(reverse)
    expect(forward.types).toHaveLength(TYPE_QUERY_CLASS_COUNT)
    expect(
      forward.types.slice(0, TYPE_QUERY_COMMON_COUNT).map(({ type }) => type),
    ).toEqual(rankedTypes.slice(0, TYPE_QUERY_COMMON_COUNT))
    expect(
      forward.types.slice(TYPE_QUERY_COMMON_COUNT).map(({ type }) => type),
    ).toEqual(['IFCTYPE10', 'IFCTYPE11', 'IFCTYPE09', 'IFCTYPE12'])
  })

  test('normalizes type-result order before hashing', async () => {
    const left = new QueryCollector()
    const right = new QueryCollector()
    const query = { type: 'IFCWALL', includeSubtypes: false }

    left.addPoint(42, 'IFCWALL', 'wall-guid', 'Wall')
    right.addPoint(42, 'IFCWALL', 'wall-guid', 'Wall')
    left.addType(query, [103, 42])
    right.addType(query, [42, 103])

    expect(await left.digest()).toBe(await right.digest())
    expect(left.totals()).toEqual({
      pointLookups: 1,
      typeQueries: 1,
      typeMatches: 2,
    })
  })

  test('runs at least one complete measurement cycle', () => {
    const totals = measureQueryCycles(
      () => ({
        pointLookups: 10,
        typeQueries: 2,
        typeMatches: 30,
        checksum: 42,
      }),
      0,
    )

    expect(totals).toEqual({
      pointLookups: 10,
      typeQueries: 2,
      typeMatches: 30,
    })
  })
})

describe('deterministic edit and write workload', () => {
  test('builds the same edit plan independent of traversal order and reserves one shared control', () => {
    const forward = products(PRODUCTS).editPlan(50)
    const reverse = products([...PRODUCTS].reverse()).editPlan(50)

    expect(forward).toEqual(reverse)
    expect(forward.controlId).toBe(103)
    expect(forward.renames).toHaveLength(PRODUCTS.length - 1)
    expect(forward.renames.some((edit) => edit.expressId === 103)).toBe(false)
    expect(forward.psetTargets).toEqual([7, 42])
    expect(forward.psetTargets).not.toContain(103)
    expect(forward.psetGuid).toHaveLength(22)
    expect(forward.relGuid).toHaveLength(22)
    expect(forward.psetGuid).not.toBe(forward.relGuid)
    expect(encodeIfcGuid(forward.psetRandomBytes.subarray(0, 16))).toBe(
      forward.psetGuid,
    )
    expect(encodeIfcGuid(forward.psetRandomBytes.subarray(16, 32))).toBe(
      forward.relGuid,
    )
  })

  test('keeps a shared untouched control even on a two-wall model', () => {
    const twoWalls = products([
      [1, 'IFCWALL', '0000000000000000000001', 'Wall 1'],
      [2, 'IFCWALL', '0000000000000000000002', 'Wall 2'],
    ])
    const plan = twoWalls.editPlan(10)
    expect(plan.controlId).toBe(2)
    expect(plan.renames.map((edit) => edit.expressId)).toEqual([1])
    expect(plan.psetTargets).toEqual([1])
  })

  test('derives fresh pset identity when saved benchmark output is re-used or collides with non-product IfcRoot', () => {
    const first = products(PRODUCTS).editPlan(50)
    const second = products(PRODUCTS).editPlan(57)
    expect(second.psetName).not.toBe(first.psetName)
    expect(second.psetGuid).not.toBe(first.psetGuid)
    expect(second.relGuid).not.toBe(first.relGuid)

    // Assigning the planned psetGuid to an IfcProject in raw STEP bytes forces a fresh non-colliding GUID.
    const collidingSource = new TextEncoder().encode(
      `ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4X3_ADD2'));\nENDSEC;\nDATA;\n#1=IFCPROJECT('${first.psetGuid}',$,'P',$,$,$,$,$,$);\nENDSEC;\nEND-ISO-10303-21;`,
    )
    const avoided = products(PRODUCTS).editPlan(50, collidingSource)
    expect(avoided.psetGuid).not.toBe(first.psetGuid)
    expect(avoided.relGuid).not.toBe(first.psetGuid)
    expect(extractStepFileSchema(collidingSource)).toBe('IFC4X3_ADD2')

    // Escaping the first character of IfcProject's GUID as \X\HH or \X2\...\X0\, or embedding ISO 10303-21 \N\ / \F\ print directives, must still be detected as a collision.
    const firstHex = first.psetGuid.charCodeAt(0).toString(16).toUpperCase().padStart(2, '0')
    const escapedHexGuid = `\\X\\${firstHex}${first.psetGuid.slice(1)}`
    const escapedUcs2Guid = `\\X2\\00${firstHex}\\X0\\${first.psetGuid.slice(1)}`
    const directiveGuid = `${first.psetGuid.slice(0, 4)}\\N\\${first.psetGuid.slice(4, 10)}\\F\\${first.psetGuid.slice(10)}`
    const escapedSource = new TextEncoder().encode(
      `ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4X3_ADD2'));\nENDSEC;\nDATA;\n/* don't desync '${first.relGuid}' */\n#1=IFCPROJECT('${escapedHexGuid}',$,'P',$,$,$,$,$,$);\nENDSEC;\nEND-ISO-10303-21;`,
    )
    const directiveSource = new TextEncoder().encode(
      `ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n#1=IFCPROJECT('${directiveGuid}',$,'P',$,$,$,$,$,$);\nENDSEC;\nEND-ISO-10303-21;`,
    )
    expect(decodeStepString(escapedHexGuid)).toBe(first.psetGuid)
    expect(decodeStepString(escapedUcs2Guid)).toBe(first.psetGuid)
    expect(decodeStepString(directiveGuid)).toBe(first.psetGuid)
    expect(decodeStepString('a\\\\N\\b')).toBe('a\\N\\b')
    expect(containsStepStringLiteral(escapedSource, first.psetGuid)).toBe(true)
    expect(containsStepStringLiteral(escapedSource, first.relGuid)).toBe(false)
    expect(containsStepStringLiteral(directiveSource, first.psetGuid)).toBe(true)
    const avoidedEscaped = products(PRODUCTS).editPlan(50, escapedSource)
    expect(avoidedEscaped.psetGuid).not.toBe(first.psetGuid)
    expect(avoidedEscaped.relGuid).not.toBe(first.psetGuid)
    const avoidedDirective = products(PRODUCTS).editPlan(50, directiveSource)
    expect(avoidedDirective.psetGuid).not.toBe(first.psetGuid)
    expect(avoidedDirective.relGuid).not.toBe(first.psetGuid)
  })

  test('parses STEP FILE_SCHEMA while honoring quoted strings, comments, escapes, and header ENDSEC termination', () => {
    const quotedEndsec = new TextEncoder().encode(
      [
        'ISO-10303-21;',
        'HEADER;',
        "FILE_DESCRIPTION(('note with ENDSEC; inside quotes'),'2;1');",
        "FILE_SCHEMA(('IFC4X3_ADD2'));",
        'ENDSEC;',
        'DATA;',
        'ENDSEC;',
        'END-ISO-10303-21;',
      ].join('\n'),
    )
    expect(extractStepFileSchema(quotedEndsec)).toBe('IFC4X3_ADD2')

    const commentedFake = new TextEncoder().encode(
      [
        'ISO-10303-21;',
        'HEADER;',
        "/* FILE_SCHEMA(('IFC4')); */",
        "FILE_SCHEMA /* comment */ ( ( 'IFC4X3_ADD2' ) ) ;",
        'ENDSEC;',
        'DATA;',
        'ENDSEC;',
        'END-ISO-10303-21;',
      ].join('\n'),
    )
    expect(extractStepFileSchema(commentedFake)).toBe('IFC4X3_ADD2')

    const escapedSchema = new TextEncoder().encode(
      "ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('\\X\\49FC\\N\\4'));\nENDSEC;\nDATA;\nENDSEC;\nEND-ISO-10303-21;",
    )
    expect(extractStepFileSchema(escapedSchema)).toBe('IFC4')

    const onlyCommented = new TextEncoder().encode(
      "ISO-10303-21;\nHEADER;\n/* FILE_SCHEMA(('IFC4')); */\nENDSEC;\nDATA;\nENDSEC;\nEND-ISO-10303-21;",
    )
    expect(extractStepFileSchema(onlyCommented)).toBe('')

    // A HEADER section missing its terminating ENDSEC; before DATA; or EOF must be rejected.
    const missingHeaderEndsec = new TextEncoder().encode(
      "ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4'));\nDATA;\n#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\nENDSEC;\nEND-ISO-10303-21;",
    )
    expect(extractStepFileSchema(missingHeaderEndsec)).toBe('')
    expect(() => verifySavedAuthorStep(missingHeaderEndsec)).toThrow(/FILE_SCHEMA/)

    const missingAllEndsec = new TextEncoder().encode(
      "ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4'));\n",
    )
    expect(extractStepFileSchema(missingAllEndsec)).toBe('')
  })

  test('caps rename and pset target counts on large product lists', () => {
    const rows = Array.from({ length: EDIT_PSET_COUNT + 50 }, (_, index) =>
      [100 + index, 'IFCWALL', `guid-${index}`, `Wall ${index}`] as const,
    )
    const plan = products(rows).editPlan(10_000)
    expect(plan.renames).toHaveLength(EDIT_RENAME_COUNT)
    expect(plan.psetTargets).toHaveLength(EDIT_PSET_COUNT)
    expect(plan.controlId).toBe(100 + EDIT_PSET_COUNT + 49)
    expect(plan.renames.some((edit) => edit.expressId === plan.controlId)).toBe(false)
    expect(plan.psetTargets).not.toContain(plan.controlId!)
  })

  test('verifies round-trip edits, untouched descriptions, schema, entity count, identity and OwnerHistory', async () => {
    const source = products(PRODUCTS)
    const plan = source.editPlan(50)
    const renamedMap = new Map(
      plan.renames.map((edit) => [edit.expressId, edit.newName]),
    )
    const descriptions = new Map<number, string | null>([
      [42, "O'Brien"],
      [7, null],
      [103, "O'Brien"],
    ])
    const baseline = {
      schema: 'IFC4',
      entityCount: 50,
      ownerHistoryId: 5,
      productDescriptions: descriptions,
    }

    const left = new EditCollector()
    const right = new EditCollector()
    left.setBaseline(baseline)
    right.setBaseline(baseline)
    left.setSavedMeta('IFC4', 57)
    right.setSavedMeta('IFC4', 57)

    for (const [id, type, guid, name] of PRODUCTS) {
      left.addProduct(
        id,
        type,
        guid,
        renamedMap.get(id) ?? name,
        descriptions.get(id) ?? null,
      )
    }
    for (const [id, type, guid, name] of [...PRODUCTS].reverse()) {
      right.addProduct(
        id,
        type,
        guid,
        renamedMap.get(id) ?? name,
        descriptions.get(id) ?? null,
      )
    }

    const leftProps = BENCH_PSET_PROPERTIES.map((prop) => ({
      name: prop.name,
      ifcType: prop.ifcType.toUpperCase(),
      value: normalizePropertyScalar(prop.ifcType, prop.value),
    }))
    const rightProps = [...BENCH_PSET_PROPERTIES].reverse().map((prop) => ({
      name: prop.name,
      ifcType: prop.ifcType,
      value: normalizePropertyScalar(
        prop.ifcType,
        prop.ifcType === 'IfcBoolean'
          ? '.T.'
          : prop.ifcType === 'IfcInteger'
            ? 7n
            : prop.value,
      ),
    }))

    left.setPropertySet({
      expressId: 56,
      globalId: plan.psetGuid,
      name: plan.psetName,
      ownerHistoryId: 5,
      properties: leftProps,
      relExpressId: 57,
      relGlobalId: plan.relGuid,
      relOwnerHistoryId: 5,
      relatedIds: plan.psetTargets,
    })
    right.setPropertySet({
      expressId: 56,
      globalId: plan.psetGuid,
      name: plan.psetName,
      ownerHistoryId: 5,
      properties: rightProps,
      relExpressId: 57,
      relGlobalId: plan.relGuid,
      relOwnerHistoryId: 5,
      relatedIds: [...plan.psetTargets].reverse(),
    })

    left.verify(plan, source)
    right.verify(plan, source)
    expect(await left.digest()).toBe(await right.digest())

    // Mutating an untouched apostrophe description (`O'Brien` -> `O''Brien`) must fail verification.
    const corruptedDesc = new EditCollector()
    corruptedDesc.setBaseline(baseline)
    corruptedDesc.setSavedMeta('IFC4', 57)
    for (const [id, type, guid, name] of PRODUCTS) {
      corruptedDesc.addProduct(
        id,
        type,
        guid,
        renamedMap.get(id) ?? name,
        id === 103 ? "O''Brien" : (descriptions.get(id) ?? null),
      )
    }
    corruptedDesc.setPropertySet({
      expressId: 56,
      globalId: plan.psetGuid,
      name: plan.psetName,
      ownerHistoryId: 5,
      properties: leftProps,
      relExpressId: 57,
      relGlobalId: plan.relGuid,
      relOwnerHistoryId: 5,
      relatedIds: plan.psetTargets,
    })
    expect(() => corruptedDesc.verify(plan, source)).toThrow(/Description/)

    // Turning an omitted `$` (`null`) description into an empty string `''` must fail verification.
    const nullToEmpty = new EditCollector()
    nullToEmpty.setBaseline(baseline)
    nullToEmpty.setSavedMeta('IFC4', 57)
    for (const [id, type, guid, name] of PRODUCTS) {
      nullToEmpty.addProduct(
        id,
        type,
        guid,
        renamedMap.get(id) ?? name,
        id === 7 ? '' : (descriptions.get(id) ?? null),
      )
    }
    nullToEmpty.setPropertySet({
      expressId: 56,
      globalId: plan.psetGuid,
      name: plan.psetName,
      ownerHistoryId: 5,
      properties: leftProps,
      relExpressId: 57,
      relGlobalId: plan.relGuid,
      relOwnerHistoryId: 5,
      relatedIds: plan.psetTargets,
    })
    expect(() => nullToEmpty.verify(plan, source)).toThrow(/Description/)

    // Dropping a non-product record must fail verification.
    const droppedRecord = new EditCollector()
    droppedRecord.setBaseline(baseline)
    droppedRecord.setSavedMeta('IFC4', 56)
    expect(() => droppedRecord.verify(plan, source)).toThrow(/entity count/)

    // Changing the schema must fail verification.
    const changedSchema = new EditCollector()
    changedSchema.setBaseline({ ...baseline, schema: 'IFC2X3' })
    changedSchema.setSavedMeta('IFC4', 57)
    expect(() => changedSchema.verify(plan, source)).toThrow(/schema/)

    // Substituting an existing pset with wrong GlobalId or OwnerHistory must fail.
    const wrongOwner = new EditCollector()
    wrongOwner.setBaseline(baseline)
    wrongOwner.setSavedMeta('IFC4', 57)
    for (const [id, type, guid, name] of PRODUCTS) {
      wrongOwner.addProduct(
        id,
        type,
        guid,
        renamedMap.get(id) ?? name,
        descriptions.get(id) ?? null,
      )
    }
    wrongOwner.setPropertySet({
      expressId: 56,
      globalId: plan.psetGuid,
      name: plan.psetName,
      ownerHistoryId: 99,
      properties: leftProps,
      relExpressId: 57,
      relGlobalId: plan.relGuid,
      relOwnerHistoryId: 5,
      relatedIds: plan.psetTargets,
    })
    expect(() => wrongOwner.verify(plan, source)).toThrow(/OwnerHistory/)
  })

  test('assesses startup, query and write independently — including write failures and unstable editDigests', () => {
    const makeRun = (engine: EngineId, write: WriteOutcome): BenchSuccess => ({
      ok: true,
      engine,
      engineVersion: '1.0.0',
      schema: 'IFC4',
      byteLength: 1000,
      timings: {
        init: 5,
        parse: 10,
        extract: 15,
        point: 250,
        typeQuery: 250,
        total: 30,
      },
      totals: { entities: 100, products: 10, namedProducts: 10 },
      histogram: [{ type: 'IFCWALL', count: 10 }],
      samples: [],
      recordDigest: 'rec-digest',
      queryDigest: 'qry-digest',
      queryTotals: { pointLookups: 2048, typeQueries: 12, typeMatches: 50 },
      write,
      notes: [],
    })

    const okWrite = (editDigest: string): WriteOutcome => ({
      ok: true,
      timings: {
        editPrepare: 3,
        editRename: 2,
        editPset: 1,
        save: 8,
        writeTotal: 11,
        editWorkflowTotal: 14,
      },
      totals: {
        renamedProducts: 9,
        psetTargets: 9,
        psetProperties: 5,
        savedByteLength: 1200,
      },
      editDigest,
    })

    const warmed = { slopifc: true, 'ifc-lite': true, 'web-ifc': true }
    const matchedSamples = Object.fromEntries(
      ENGINE_IDS.map((engine) => [
        engine,
        Array.from({ length: MEASURED_RUNS }, () =>
          makeRun(engine, okWrite('edit-same')),
        ),
      ]),
    ) as Record<EngineId, BenchSuccess[]>
    const matchedSummaries = ENGINE_IDS.map((engine) =>
      aggregateRuns(matchedSamples[engine]),
    )

    expect(
      assessComparisons(
        { cursor: SCHEDULE.length, samples: matchedSamples, warmed, errors: {} },
        matchedSummaries,
      ),
    ).toEqual({ startup: 'matched', query: 'matched', write: 'matched' })

    // Cross-engine write digest mismatch withholds only write.
    const mismatchSamples = {
      ...matchedSamples,
      'web-ifc': Array.from({ length: MEASURED_RUNS }, () =>
        makeRun('web-ifc', okWrite('edit-diff')),
      ),
    }
    const mismatchSummaries = ENGINE_IDS.map((engine) =>
      aggregateRuns(mismatchSamples[engine]),
    )
    expect(
      assessComparisons(
        { cursor: SCHEDULE.length, samples: mismatchSamples, warmed, errors: {} },
        mismatchSummaries,
      ),
    ).toEqual({ startup: 'matched', query: 'matched', write: 'mismatch' })

    // A write failure preserves valid startup & query summaries.
    const failedWriteSamples = {
      ...matchedSamples,
      'web-ifc': Array.from({ length: MEASURED_RUNS }, () =>
        makeRun('web-ifc', { ok: false, message: 'mutated Description on #2' }),
      ),
    }
    const failedWriteSummaries = ENGINE_IDS.map((engine) =>
      aggregateRuns(failedWriteSamples[engine]),
    )
    expect(failedWriteSummaries[2].write.ok).toBe(false)
    expect(
      assessComparisons(
        { cursor: SCHEDULE.length, samples: failedWriteSamples, warmed, errors: {} },
        failedWriteSummaries,
      ),
    ).toEqual({ startup: 'matched', query: 'matched', write: 'failed' })

    // An unstable editDigest across repetitions marks only write inconsistent.
    const unstableWriteSamples = {
      ...matchedSamples,
      'web-ifc': [
        makeRun('web-ifc', okWrite('edit-1')),
        makeRun('web-ifc', okWrite('edit-2')),
        makeRun('web-ifc', okWrite('edit-1')),
      ],
    }
    const unstableWriteSummaries = ENGINE_IDS.map((engine) =>
      aggregateRuns(unstableWriteSamples[engine]),
    )
    expect(unstableWriteSummaries[2].write.ok).toBe(false)
    expect(
      assessComparisons(
        { cursor: SCHEDULE.length, samples: unstableWriteSamples, warmed, errors: {} },
        unstableWriteSummaries,
      ),
    ).toEqual({ startup: 'matched', query: 'matched', write: 'inconsistent' })
  })

  test('generates a well-formed synthetic IFC4 fixture', () => {
    const fixture = buildSyntheticIfc(25)
    const text = new TextDecoder().decode(fixture.bytes)
    expect(fixture.name).toBe('synthetic-25.ifc')
    expect(text).toContain("FILE_SCHEMA(('IFC4'));")
    expect(text).toContain('IFCBUILDINGSTOREY')
    expect(text).toContain('IFCARBITRARYCLOSEDPROFILEDEF')
    expect(text).toContain('IFCPROPERTYSET')
    expect(text).toContain('IFCPROPERTYSINGLEVALUE')
    expect(text).toContain('IFCRELDEFINESBYPROPERTIES')
    expect(text).toContain('IFCRELDEFINESBYTYPE')
    expect(text).toContain('IFCMATERIAL')
    expect(text).toContain('IFCRELASSOCIATESMATERIAL')
    expect(text).toContain('IFCRELCONTAINEDINSPATIALSTRUCTURE')
    expect(text).toContain("'Element 0'")
    expect(text).toContain("'Element 24'")
  })
})

describe('author-from-scratch workload', () => {
  test('generates deterministic closed meshes with expected counts', () => {
    const mesh = authorMeshData(3)
    expect(mesh.positions).toHaveLength(AUTHOR_MESH_VERTICES * 3)
    expect(mesh.indices).toHaveLength(AUTHOR_MESH_TRIANGLES * 3)
  })

  test('rejects malformed derived-attribute STEP tokens in authored output', () => {
    expect(() => verifySavedAuthorStep(VALID_AUTHOR_STEP)).not.toThrow()
    const badDerived = new TextEncoder().encode(
      "ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n#1=IFCSIUNIT(.*.,.LENGTHUNIT.,$,.METRE.);\nENDSEC;\nEND-ISO-10303-21;",
    )
    expect(() => verifySavedAuthorStep(badDerived)).toThrow(/malformed derived/)
  })

  test('hashes authored extrusions independent of insertion order and rejects bad geometry/hierarchy', async () => {
    const left = new AuthorCollector()
    const right = new AuthorCollector()
    left.checkSavedStep(VALID_AUTHOR_STEP)
    right.checkSavedStep(VALID_AUTHOR_STEP)
    left.setScaffold(validScaffold([100, 101, 102, 103]))
    right.setScaffold(validScaffold([103, 102, 101, 100]))
    for (let i = 0; i < 4; i += 1) {
      const [w, h, d] = authorExtrusion(i)
      left.addExtrusion(
        100 + i,
        authorProductName(i),
        authorPosition(i),
        23,
        [0, 0, 1],
        [0, 0, 0],
        [0, 0],
        w,
        h,
        d,
      )
    }
    for (let i = 3; i >= 0; i -= 1) {
      const [w, h, d] = authorExtrusion(i)
      right.addExtrusion(
        100 + i,
        authorProductName(i),
        authorPosition(i),
        23,
        [0, 0, 1],
        [0, 0, 0],
        [0, 0],
        w,
        h,
        d,
      )
    }
    left.verify('extrusion', 4)
    right.verify('extrusion', 4)
    expect(await left.digest()).toBe(await right.digest())

    // Bad placement, reversed direction, shifted solid/profile origin, rotated 2D profile, negative width, or NaN depth must be rejected.
    const badPlacement = new AuthorCollector()
    const [w0, h0, d0] = authorExtrusion(0)
    expect(() =>
      badPlacement.addExtrusion(
        100,
        authorProductName(0),
        [999, 999, 999],
        23,
        [0, 0, 1],
        [0, 0, 0],
        [0, 0],
        w0,
        h0,
        d0,
      ),
    ).toThrow(/placement/)
    expect(() =>
      badPlacement.addExtrusion(
        100,
        authorProductName(0),
        authorPosition(0),
        23,
        [0, 0, -1],
        [0, 0, 0],
        [0, 0],
        w0,
        h0,
        d0,
      ),
    ).toThrow(/extrusionDirection/)
    expect(() =>
      badPlacement.addExtrusion(
        100,
        authorProductName(0),
        authorPosition(0),
        23,
        [0, 0, 1],
        [0, 0, 5],
        [0, 0],
        w0,
        h0,
        d0,
      ),
    ).toThrow(/solidOrigin/)
    expect(() =>
      badPlacement.addExtrusion(
        100,
        authorProductName(0),
        authorPosition(0),
        23,
        [0, 0, 1],
        [0, 0, 0],
        [2, 0],
        w0,
        h0,
        d0,
      ),
    ).toThrow(/profileOrigin/)
    expect(() =>
      assertIdentityAxis2d('profile', [0, 0], [0, 1]),
    ).toThrow(/refDirection/)
    expect(() =>
      badPlacement.addExtrusion(
        100,
        authorProductName(0),
        authorPosition(0),
        23,
        [0, 0, 1],
        [0, 0, 0],
        [0, 0],
        -1,
        h0,
        d0,
      ),
    ).toThrow(/invalid dimensions/)
    expect(() =>
      badPlacement.addExtrusion(
        100,
        authorProductName(0),
        authorPosition(0),
        23,
        [0, 0, 1],
        [0, 0, 0],
        [0, 0],
        w0,
        h0,
        Number.NaN,
      ),
    ).toThrow(/invalid dimensions/)

    // Putting one proxy in Building (#12) and another in Storey (#13) must fail even when Storey is last.
    const wrongContainer = new AuthorCollector()
    wrongContainer.checkSavedStep(VALID_AUTHOR_STEP)
    wrongContainer.setScaffold({
      ...validScaffold([100, 101]),
      containments: [
        { relId: 90, structureId: 12, productIds: [100] },
        { relId: 91, structureId: 13, productIds: [101] },
      ],
    })
    const [w1, h1, d1] = authorExtrusion(1)
    wrongContainer.addExtrusion(100, authorProductName(0), authorPosition(0), 23, [0, 0, 1], [0, 0, 0], [0, 0], w0, h0, d0)
    wrongContainer.addExtrusion(101, authorProductName(1), authorPosition(1), 23, [0, 0, 1], [0, 0, 0], [0, 0], w1, h1, d1)
    expect(() => wrongContainer.verify('extrusion', 2)).toThrow(/container #12/)

    // Malformed containment with missing RelatingStructure must fail even if another relationship contains all products.
    const malformedContainment = new AuthorCollector()
    malformedContainment.checkSavedStep(VALID_AUTHOR_STEP)
    malformedContainment.setScaffold({
      ...validScaffold([100]),
      containments: [
        { relId: 90, structureId: 13, productIds: [100] },
        { relId: 91, structureId: null, productIds: [100] },
      ],
    })
    malformedContainment.addExtrusion(100, authorProductName(0), authorPosition(0), 23, [0, 0, 1], [0, 0, 0], [0, 0], w0, h0, d0)
    expect(() => malformedContainment.verify('extrusion', 1)).toThrow(/malformed IfcRelContainedInSpatialStructure #91/)

    // Malformed or extraneous IfcRelAggregates must fail.
    const malformedAgg = new AuthorCollector()
    malformedAgg.checkSavedStep(VALID_AUTHOR_STEP)
    malformedAgg.setScaffold({
      ...validScaffold([100]),
      malformedAggregates: true,
    })
    malformedAgg.addExtrusion(100, authorProductName(0), authorPosition(0), 23, [0, 0, 1], [0, 0, 0], [0, 0], w0, h0, d0)
    expect(() => malformedAgg.verify('extrusion', 1)).toThrow(/malformed IfcRelAggregates/)

    const extraAgg = new AuthorCollector()
    extraAgg.checkSavedStep(VALID_AUTHOR_STEP)
    extraAgg.setScaffold({
      ...validScaffold([100]),
      aggregates: [
        [10, 11],
        [11, 12],
        [12, 13],
        [13, 100],
      ],
    })
    extraAgg.addExtrusion(100, authorProductName(0), authorPosition(0), 23, [0, 0, 1], [0, 0, 0], [0, 0], w0, h0, d0)
    expect(() => extraAgg.verify('extrusion', 1)).toThrow(/IfcRelAggregates/)

    // Wrong PlacementRelTo parent must fail.
    const wrongParent = new AuthorCollector()
    wrongParent.checkSavedStep(VALID_AUTHOR_STEP)
    wrongParent.setScaffold(validScaffold([100]))
    wrongParent.addExtrusion(100, authorProductName(0), authorPosition(0), 999, [0, 0, 1], [0, 0, 0], [0, 0], w0, h0, d0)
    expect(() => wrongParent.verify('extrusion', 1)).toThrow(/PlacementRelTo/)
  })

  test('verifies full closed mesh topology and rejects flipped Closed, altered triangles, or remapped PnIndex', async () => {
    const buildMeshArrays = (index: number) => {
      const data = authorMeshData(index)
      const vertices: [number, number, number][] = []
      for (let v = 0; v < AUTHOR_MESH_VERTICES; v += 1) {
        vertices.push([
          data.positions[v * 3],
          data.positions[v * 3 + 1],
          data.positions[v * 3 + 2],
        ])
      }
      const triangles: [number, number, number][] = []
      for (let t = 0; t < AUTHOR_MESH_TRIANGLES; t += 1) {
        triangles.push([
          data.indices[t * 3] + 1,
          data.indices[t * 3 + 1] + 1,
          data.indices[t * 3 + 2] + 1,
        ])
      }
      return { vertices, triangles }
    }

    const { vertices, triangles } = buildMeshArrays(0)
    const ok = new AuthorCollector()
    ok.checkSavedStep(VALID_AUTHOR_STEP)
    ok.setScaffold(validScaffold([200]))
    ok.addMesh(200, authorProductName(0), authorPosition(0), 23, true, vertices, triangles, null)
    ok.verify('mesh', 1)
    const cleanDigest = await ok.digest()
    expect(cleanDigest).toHaveLength(64)

    // Identity PnIndex produces the same digest.
    const identityPn = Array.from({ length: AUTHOR_MESH_VERTICES }, (_, i) => i + 1)
    const okWithPn = new AuthorCollector()
    okWithPn.checkSavedStep(VALID_AUTHOR_STEP)
    okWithPn.setScaffold(validScaffold([200]))
    okWithPn.addMesh(200, authorProductName(0), authorPosition(0), 23, true, vertices, triangles, identityPn)
    okWithPn.verify('mesh', 1)
    expect(await okWithPn.digest()).toBe(cleanDigest)

    // Remapping PnIndex that swaps two vertices must fail.
    const remappedPn = [...identityPn]
    ;[remappedPn[0], remappedPn[1]] = [remappedPn[1], remappedPn[0]]
    const badPn = new AuthorCollector()
    expect(() =>
      badPn.addMesh(
        200,
        authorProductName(0),
        authorPosition(0),
        23,
        true,
        vertices,
        triangles,
        remappedPn,
      ),
    ).toThrow(/triangle\[0\]/)

    // Flipped Closed = false must fail.
    const badClosed = new AuthorCollector()
    expect(() =>
      badClosed.addMesh(
        200,
        authorProductName(0),
        authorPosition(0),
        23,
        false,
        vertices,
        triangles,
        null,
      ),
    ).toThrow(/Closed/)

    // Mutated interior triangle index must fail.
    const badTris = triangles.map((tri) => [...tri] as [number, number, number])
    badTris[500][1] = 1
    const badMesh = new AuthorCollector()
    expect(() =>
      badMesh.addMesh(
        200,
        authorProductName(0),
        authorPosition(0),
        23,
        true,
        vertices,
        badTris,
        null,
      ),
    ).toThrow(/triangle\[500\]/)
  })

  test('assesses author-mode comparison cleanly', () => {
    const makeAuthor = (engine: EngineId, digest: string): AuthorSuccess => ({
      ok: true,
      engine,
      engineVersion: '1.0.0',
      schema: 'IFC4',
      kind: 'extrusion',
      count: 500,
      timings: {
        init: 4,
        author: 12,
        save: 8,
        writeTotal: 20,
        total: 24,
      },
      totals: {
        products: 500,
        geometryItems: 500,
        entities: 3500,
        savedByteLength: 250_000,
      },
      authorDigest: digest,
      notes: [],
    })

    const samples = Object.fromEntries(
      ENGINE_IDS.map((engine) => [
        engine,
        Array.from({ length: MEASURED_RUNS }, () => makeAuthor(engine, 'auth-ok')),
      ]),
    ) as Record<EngineId, AuthorSuccess[]>
    const summaries = ENGINE_IDS.map((engine) =>
      aggregateAuthorRuns(samples[engine]),
    )
    const warmed = { slopifc: true, 'ifc-lite': true, 'web-ifc': true }
    expect(
      assessAuthorComparison(
        { cursor: SCHEDULE.length, samples, warmed, errors: {} },
        summaries,
      ),
    ).toBe('matched')
  })
})
