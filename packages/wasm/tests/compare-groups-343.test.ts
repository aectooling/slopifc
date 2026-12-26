import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

import {
  createSlopIfc,
  IfcCompareError,
  IfcInvalidArgumentError,
  type IfcCompareGroup,
} from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

function guid(n: number): string {
  return `0Grp${String(n).padStart(18, '0')}`
}

/** Build the 20-home kitchen remodel from issue #343 (optional ID shift & shared/unshared shapes). */
function buildHomesIfc(options: {
  homes?: number
  after: boolean
  shift?: number
  unsharedShapes?: boolean
  extraHeightForLast?: number
}): Uint8Array {
  const homes = options.homes ?? 20
  const shift = options.shift ?? 0
  const lines: string[] = [
    'ISO-10303-21;',
    'HEADER;',
    "FILE_DESCRIPTION((''),'2;1');",
    "FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');",
    "FILE_SCHEMA(('IFC4'));",
    'ENDSEC;',
    'DATA;',
    `#${1 + shift}=IFCPROJECT('${guid(1)}',$,'P',$,$,$,$,(#${2 + shift}),#${3 + shift});`,
    `#${2 + shift}=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#${4 + shift},$);`,
    `#${3 + shift}=IFCUNITASSIGNMENT((#${5 + shift}));`,
    `#${4 + shift}=IFCAXIS2PLACEMENT3D(#${6 + shift},$,$);`,
    `#${5 + shift}=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);`,
    `#${6 + shift}=IFCCARTESIANPOINT((0.,0.,0.));`,
    `#${7 + shift}=IFCDIRECTION((0.,0.,1.));`,
    `#${8 + shift}=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,0.6);`,
    `#${10 + shift}=IFCEXTRUDEDAREASOLID(#${8 + shift},$,#${7 + shift},0.84);`,
    `#${11 + shift}=IFCSHAPEREPRESENTATION(#${2 + shift},'Body','SweptSolid',(#${10 + shift}));`,
    `#${12 + shift}=IFCPRODUCTDEFINITIONSHAPE($,$,(#${11 + shift}));`,
    `#${13 + shift}=IFCEXTRUDEDAREASOLID(#${8 + shift},$,#${7 + shift},0.9);`,
    `#${14 + shift}=IFCSHAPEREPRESENTATION(#${2 + shift},'Body','SweptSolid',(#${13 + shift}));`,
    `#${15 + shift}=IFCPRODUCTDEFINITIONSHAPE($,$,(#${14 + shift}));`,
  ]
  for (let n = 0; n < homes; n++) {
    const changed = options.after && n % 2 === 0
    const base = 100 + 20 * n + shift
    const room = base
    const counter = base + 1
    const wall = base + 2
    const rel = base + 3
    let shapeId = changed ? 15 + shift : 12 + shift
    if (options.unsharedShapes) {
      const h = changed
        ? (options.extraHeightForLast !== undefined && n === homes - 2 ? options.extraHeightForLast : 0.9)
        : 0.84
      lines.push(
        `#${base + 10}=IFCEXTRUDEDAREASOLID(#${8 + shift},$,#${7 + shift},${h});`,
        `#${base + 11}=IFCSHAPEREPRESENTATION(#${2 + shift},'Body','SweptSolid',(#${base + 10}));`,
        `#${base + 12}=IFCPRODUCTDEFINITIONSHAPE($,$,(#${base + 11}));`,
      )
      shapeId = base + 12
    }
    lines.push(
      `#${room}=IFCSPACE('${guid(1000 + n * 10)}',$,'Kitchen',$,$,$,$,$,$,$,$);`,
      `#${counter}=IFCFURNITURE('${guid(1000 + n * 10 + 1)}',$,'${changed ? 'Counter of oak' : 'Counter'}',$,$,$,#${shapeId},$,$);`,
    )
    if (!changed) {
      lines.push(
        `#${wall}=IFCWALL('${guid(1000 + n * 10 + 2)}',$,'Wall',$,$,$,#${12 + shift},$,$);`,
        `#${rel}=IFCRELCONTAINEDINSPATIALSTRUCTURE('${guid(1000 + n * 10 + 3)}',$,$,$,(#${counter},#${wall}),#${room});`,
      )
    } else {
      lines.push(
        `#${rel}=IFCRELCONTAINEDINSPATIALSTRUCTURE('${guid(1000 + n * 10 + 3)}',$,$,$,(#${counter}),#${room});`,
      )
    }
  }
  lines.push('ENDSEC;', 'END-ISO-10303-21;', '')
  return new TextEncoder().encode(lines.join('\n'))
}

describe('compare change grouping (#343)', () => {
  it('collapses the 20-home / 40-entry kitchen remodel into 4 groups with list delta and shape signature', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const before = buildHomesIfc({ after: false })
    const after = buildHomesIfc({ after: true, shift: 10_000 })

    // Default ungrouped compare remains backwards-compatible (no groups field or summary.group).
    const ungrouped = await runtime.compare({ from: before, to: after })
    try {
      expect(ungrouped.groups).toBeUndefined()
      expect(ungrouped.summary.group).toBeUndefined()
      expect((ungrouped.summary.counts as Record<string, unknown>).groups).toBeUndefined()
      await expect(ungrouped.page('groups')).rejects.toThrow(IfcCompareError)
    } finally {
      await ungrouped.release()
    }

    const report = await runtime.compare({ from: before, to: after, group: 'same_change' })
    try {
      expect(report.summary.status).toBe('complete')
      expect(report.summary.group).toBe('same_change')
      const counts = report.summary.counts as Record<string, unknown>
      expect(counts.groups).toBe(4)
      expect(counts.products).toEqual({ added: 0, removed: 10, changed: 10, unresolved: 0 })

      const groups = report.groups as readonly IfcCompareGroup[]
      expect(groups).toHaveLength(4)
      for (const g of groups) {
        expect(g.count).toBe(10)
        expect(g.products).toHaveLength(10)
      }

      const nameGroup = groups.find(g => g.category === 'entity' && g.attribute?.name === 'Name')
      expect(nameGroup).toBeDefined()
      expect(nameGroup?.type).toBe('IFCFURNITURE')
      expect(nameGroup?.kind).toBe('attribute_changed')
      expect(nameGroup?.before?.value).toBe('Counter')
      expect(nameGroup?.after?.value).toBe('Counter of oak')

      const relGroup = groups.find(g => g.category === 'entity' && g.attribute?.name === 'RelatedElements')
      expect(relGroup).toBeDefined()
      expect(relGroup?.type).toBe('IFCRELCONTAINEDINSPATIALSTRUCTURE')
      expect(relGroup?.kind).toBe('attribute_changed')
      expect(relGroup?.before?.value).toBe('1 IFCWALL')
      expect(relGroup?.after).toBeNull()
      expect(relGroup?.delta).toEqual({ removed: [{ item: 'IFCWALL', count: 1 }], added: [] })

      const wallGroup = groups.find(g => g.category === 'entity' && g.kind === 'removed')
      expect(wallGroup).toBeDefined()
      expect(wallGroup?.type).toBe('IFCWALL')
      expect(wallGroup?.before).toBeNull()
      expect(wallGroup?.after).toBeNull()

      const shapeGroup = groups.find(g => g.category === 'representation' && g.kind === 'representation_changed')
      expect(shapeGroup).toBeDefined()
      expect(shapeGroup?.type).toBe('IFCFURNITURE')
      expect(String(shapeGroup?.before?.value)).toMatch(/^sha256:[0-9a-f]{64}$/)
      expect(String(shapeGroup?.after?.value)).toMatch(/^sha256:[0-9a-f]{64}$/)
      expect(shapeGroup?.before?.value).not.toBe(shapeGroup?.after?.value)

      // Paging and filtering on 'groups' page kind
      const paged: Record<string, unknown>[] = []
      for await (const p of report.pages('groups', { rows: 2 })) {
        expect(p.kind).toBe('groups')
        expect(p.total).toBe(4)
        paged.push(...p.rows)
      }
      expect(paged).toEqual(groups)

      const repOnly = await report.page('groups', { filter: { section: 'representation' } })
      expect(repOnly.total).toBe(1)
      expect(repOnly.rows).toHaveLength(1)
    } finally {
      await report.release()
    }
  })

  it('collapses unshared identical shapes and splits distinct shapes sorted by count descending', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const before = buildHomesIfc({ homes: 10, after: false, unsharedShapes: true })
    const after = buildHomesIfc({ homes: 10, after: true, unsharedShapes: true, extraHeightForLast: 1.25 })

    const report = await runtime.compare({ from: before, to: after, categories: ['representation'], group: 'same_change' })
    try {
      const groups = report.groups!
      // 5 removed walls (identity always runs) + 4 counters (0.84 -> 0.90) + 1 counter (0.84 -> 1.25), sorted count DESC
      expect(groups.map(g => g.count)).toEqual([5, 4, 1])
      const repGroups = groups.filter(g => g.category === 'representation')
      expect(repGroups).toHaveLength(2)
      expect(repGroups[0]?.count).toBe(4)
      expect(repGroups[0]?.products).toHaveLength(4)
      expect(repGroups[1]?.count).toBe(1)
      expect(repGroups[1]?.products).toHaveLength(1)
      expect(repGroups[0]?.after?.value).not.toBe(repGroups[1]?.after?.value)
    } finally {
      await report.release()
    }
  })

  it('matches between same-base fast path and full path inside a session', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const before = buildHomesIfc({ homes: 12, after: false })
    const session = await runtime.openSession(before)
    try {
      // Rename 6 furniture counters in the session (IDs 101, 121, 141, 161, 181, 201)
      for (let n = 0; n < 6; n++) {
        await session.setAttribute(100 + 20 * n + 1, 'Name', 'Counter of oak')
      }

      const fast = await session.compare({ from: 'original', to: 'current', group: 'same_change' })
      const full = await session.compare({ from: 'original', to: 'current', group: 'same_change', fastPath: 'off' })
      try {
        expect(await fast.content()).toBe(await full.content())
        expect(fast.groups).toHaveLength(1)
        expect(fast.groups?.[0]?.count).toBe(6)
        expect(fast.groups?.[0]?.products).toHaveLength(6)
      } finally {
        await fast.release()
        await full.release()
      }
    } finally {
      await session.dispose()
    }
  })

  it('rejects unknown group option values', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const file = buildHomesIfc({ homes: 2, after: false })
    await expect(
      runtime.compare({ from: file, to: file, group: 'bogus' as 'same_change' }),
    ).rejects.toThrow(IfcInvalidArgumentError)
  })

  it('handles preview truncation, bounded/list properties, provenance subjects, duplicate GUIDs, and work exhaustion', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const header = [
      'ISO-10303-21;',
      'HEADER;',
      "FILE_DESCRIPTION((''),'2;1');",
      "FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');",
      "FILE_SCHEMA(('IFC4'));",
      'ENDSEC;',
      'DATA;',
      `#1=IFCPROJECT('${guid(1)}',$,'P',$,$,$,$,(#2),#3);`,
      "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);",
      '#3=IFCUNITASSIGNMENT((#5));',
      '#4=IFCAXIS2PLACEMENT3D(#6,$,$);',
      '#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);',
      '#6=IFCCARTESIANPOINT((0.,0.,0.));',
    ].join('\n')
    const wrap = (body: string) => new TextEncoder().encode(`${header}\n${body}\nENDSEC;\nEND-ISO-10303-21;\n`)

    // 1. Truncated preview_bytes=1 must not merge distinct property or placement changes.
    const propFile = (v1: string, v2: string) => wrap([
      `#10=IFCWALL('${guid(10)}',$,'W',$,$,$,$,$,$);`,
      `#11=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('${v1}'),$);`,
      `#12=IFCPROPERTYSET('${guid(12)}',$,'Pset_WallCommon',$,(#11));`,
      `#13=IFCRELDEFINESBYPROPERTIES('${guid(13)}',$,$,$,(#10),#12);`,
      `#20=IFCWALL('${guid(20)}',$,'W',$,$,$,$,$,$);`,
      `#21=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('${v2}'),$);`,
      `#22=IFCPROPERTYSET('${guid(22)}',$,'Pset_WallCommon',$,(#21));`,
      `#23=IFCRELDEFINESBYPROPERTIES('${guid(23)}',$,$,$,(#20),#22);`,
    ].join('\n'))
    const ratingReport = await runtime.compare({
      from: propFile('F30', 'F30'),
      to: propFile('F60', 'F90'),
      categories: ['properties'],
      limits: { previewBytes: 1 },
      group: 'same_change',
    })
    try {
      expect(ratingReport.groups).toHaveLength(2)
      expect(ratingReport.groups?.every(g => g.count === 1)).toBe(true)
    } finally {
      await ratingReport.release()
    }

    // 2. IfcPropertyBoundedValue lower-bound changes stay separate with readable bounds.
    const boundedFile = (l1: string, l2: string) => wrap([
      `#10=IFCWALL('${guid(10)}',$,'W',$,$,$,$,$,$);`,
      `#11=IFCPROPERTYBOUNDEDVALUE('Data',$,IFCREAL(100.),IFCREAL(${l1}),$,$);`,
      `#12=IFCPROPERTYSET('${guid(12)}',$,'Pset_Test',$,(#11));`,
      `#13=IFCRELDEFINESBYPROPERTIES('${guid(13)}',$,$,$,(#10),#12);`,
      `#20=IFCWALL('${guid(20)}',$,'W',$,$,$,$,$,$);`,
      `#21=IFCPROPERTYBOUNDEDVALUE('Data',$,IFCREAL(100.),IFCREAL(${l2}),$,$);`,
      `#22=IFCPROPERTYSET('${guid(22)}',$,'Pset_Test',$,(#21));`,
      `#23=IFCRELDEFINESBYPROPERTIES('${guid(23)}',$,$,$,(#20),#22);`,
    ].join('\n'))
    const boundedReport = await runtime.compare({
      from: boundedFile('1.', '1.'),
      to: boundedFile('2.', '3.'),
      categories: ['properties'],
      group: 'same_change',
    })
    try {
      expect(boundedReport.groups).toHaveLength(2)
      const steps = boundedReport.groups!.map(g => String(g.after?.step ?? ''))
      expect(steps.some(s => s.includes('LowerBoundValue=IFCREAL(2.)'))).toBe(true)
      expect(steps.some(s => s.includes('LowerBoundValue=IFCREAL(3.)'))).toBe(true)
    } finally {
      await boundedReport.release()
    }

    // 3. IfcPropertyListValue multiset delta collapses [A, X]->[A] and [B, X]->[B].
    const listFile = (l1: string, l2: string) => wrap([
      `#10=IFCWALL('${guid(10)}',$,'W',$,$,$,$,$,$);`,
      `#11=IFCPROPERTYLISTVALUE('Data',$,(${l1}),$);`,
      `#12=IFCPROPERTYSET('${guid(12)}',$,'Pset_Test',$,(#11));`,
      `#13=IFCRELDEFINESBYPROPERTIES('${guid(13)}',$,$,$,(#10),#12);`,
      `#20=IFCWALL('${guid(20)}',$,'W',$,$,$,$,$,$);`,
      `#21=IFCPROPERTYLISTVALUE('Data',$,(${l2}),$);`,
      `#22=IFCPROPERTYSET('${guid(22)}',$,'Pset_Test',$,(#21));`,
      `#23=IFCRELDEFINESBYPROPERTIES('${guid(23)}',$,$,$,(#20),#22);`,
    ].join('\n'))
    const listReport = await runtime.compare({
      from: listFile("IFCLABEL('A'),IFCLABEL('X')", "IFCLABEL('B'),IFCLABEL('X')"),
      to: listFile("IFCLABEL('A')", "IFCLABEL('B')"),
      categories: ['properties'],
      group: 'same_change',
    })
    try {
      expect(listReport.groups).toHaveLength(1)
      expect(listReport.groups?.[0]?.count).toBe(2)
      expect(listReport.groups?.[0]?.products).toEqual(['10', '20'])
      expect(listReport.groups?.[0]?.delta).toEqual({ removed: [{ item: "IFCLABEL('X')", count: 1 }], added: [] })
    } finally {
      await listReport.release()
    }

    // 4. Provenance subjects & duplicate-GUID incidents preserve classes and count == products.length.
    const ownerFile = (ts: number) => wrap([
      "#40=IFCPERSON($,'Boss',$,$,$,$,$,$);",
      "#41=IFCORGANIZATION($,'Org',$,$,$);",
      '#42=IFCPERSONANDORGANIZATION(#40,#41,$);',
      "#43=IFCAPPLICATION(#41,'1','MyApp','app');",
      `#44=IFCOWNERHISTORY(#42,#43,$,.MODIFIED.,${ts},#42,#43,100);`,
      `#10=IFCWALL('${guid(10)}',#44,'W',$,$,$,$,$,$);`,
      `#20=IFCWALL('${guid(20)}',#44,'W',$,$,$,$,$,$);`,
      `#30=IFCSLAB('${guid(30)}',#44,'S',$,$,$,$,$,$);`,
    ].join('\n'))
    const provReport = await runtime.compare({
      from: ownerFile(123),
      to: ownerFile(456),
      categories: ['provenance'],
      group: 'same_change',
    })
    try {
      expect(provReport.groups).toHaveLength(2)
      const walls = provReport.groups!.find(g => g.type === 'IFCWALL')
      const slabs = provReport.groups!.find(g => g.type === 'IFCSLAB')
      expect(walls?.count).toBe(2)
      expect(walls?.products).toEqual(['10', '20'])
      expect(slabs?.count).toBe(1)
      expect(slabs?.products).toEqual(['30'])
    } finally {
      await provReport.release()
    }

    const dupReport = await runtime.compare({
      from: wrap([
        `#10=IFCWALL('${guid(10)}',$,'W',$,$,$,$,$,$);`,
        `#20=IFCWALL('${guid(10)}',$,'W',$,$,$,$,$,$);`,
        `#30=IFCSLAB('${guid(30)}',$,'S',$,$,$,$,$,$);`,
        `#40=IFCSLAB('${guid(30)}',$,'S',$,$,$,$,$,$);`,
      ].join('\n')),
      to: wrap(''),
      categories: ['attributes'],
      group: 'same_change',
    })
    try {
      expect(dupReport.groups).toHaveLength(2)
      for (const g of dupReport.groups!) {
        expect(g.kind).toBe('duplicate_guid')
        expect(g.count).toBe(2)
        expect(g.products).toHaveLength(2)
        expect(g.type).not.toBeNull()
      }
    } finally {
      await dupReport.release()
    }

    // 5. Work exhaustion never emits a malformed raw-ID attribute_changed group without delta.
    const workReport = await runtime.compare({
      from: wrap([
        "#100=IFCPROPERTYSINGLEVALUE('A100',$,IFCLABEL('Foo'),$);",
        "#101=IFCPROPERTYSINGLEVALUE('A101',$,IFCLABEL('Foo'),$);",
        `#10=IFCPROPERTYSET('${guid(10)}',$,'P',$,(#100,#101));`,
      ].join('\n')),
      to: wrap([
        "#100=IFCPROPERTYSINGLEVALUE('A100',$,IFCLABEL('Foo'),$);",
        "#101=IFCPROPERTYSINGLEVALUE('A101',$,IFCLABEL('Foo'),$);",
        `#10=IFCPROPERTYSET('${guid(10)}',$,'P',$,(#100));`,
      ].join('\n')),
      categories: ['attributes'],
      limits: { work: 16 },
      group: 'same_change',
    })
    try {
      expect(workReport.summary.status).toBe('partial')
      expect(workReport.groups!.some(g => g.kind === 'attribute_changed' && g.attribute?.name === 'HasProperties' && g.delta === undefined)).toBe(false)
    } finally {
      await workReport.release()
    }
  })
})
