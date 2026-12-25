import { readFileSync } from 'node:fs'
import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { expect, it } from 'vitest'
import {
  createSlopIfc,
  engineeringToProject,
  engineeringToViewer,
  parentLocalToProject,
  projectToEngineering,
  projectToParentLocal,
  viewerToEngineering,
  type IfcPlacementFrame,
} from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const seed = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url), 'utf8')
const add = (rows: string) => new TextEncoder().encode(seed.replace(/ENDSEC;\s*END-ISO/, rows + '\nENDSEC;\nEND-ISO'))

it('inverts the full rotated elevated millimetre placement and viewer workspace transform', () => {
  const frame: IfcPlacementFrame = {
    origin: [27000, -13000, 6730],
    axes: [
      [0, 1, 0],
      [-1, 0, 0],
      [0, 0, 1],
    ],
  }
  const local = [456, 780, 125] as const,
    offset = [100, -23, 75] as const
  const absolute = parentLocalToProject(local, frame)
  expect(absolute).toEqual([26220, -12544, 6855])
  const viewer = engineeringToViewer(projectToEngineering(absolute, 0.001), offset)
  expect(viewer).toEqual([126.22, -16.145, 87.544])
  const result = projectToParentLocal(engineeringToProject(viewerToEngineering(viewer, offset), 0.001), frame)
  result.forEach((n, i) => expect(n).toBeCloseTo(local[i]!, 8))
})

it('edits a foreign rectangle independently of a sibling sharing its placement and product shape', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(
    add(`#21=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4000.,220.);
#22=IFCDIRECTION((0.,0.,1.));
#23=IFCEXTRUDEDAREASOLID(#21,#7,#22,3200.);
#24=IFCSHAPEREPRESENTATION(#9,'Body','SweptSolid',(#23));
#25=IFCPRODUCTDEFINITIONSHAPE($,$,(#24));
#26=IFCLOCALPLACEMENT(#16,#7);
#27=IFCWALL('0U0oF1wNT4JAc2nDVNnrpA',$,'First',$,$,#26,#25,$,$);
#28=IFCWALL('1U0oF1wNT4JAc2nDVNnrpA',$,'Second',$,$,#26,#25,$,$);
#29=IFCRELCONTAINEDINSPATIALSTRUCTURE('2U0oF1wNT4JAc2nDVNnrpA',$,$,$,(#27,#28),#17);`),
  )
  try {
    expect(model.edit.recognizeWall(27)).toMatchObject({
      startLocal: [-2000, 0],
      endLocal: [2000, 0],
      sharedPlacement: true,
      sharedRepresentation: true,
    })
    model.edit.updateWall({ wallId: 27, start: [300, 0], end: [6300, 0], height: 3500 }, { expectedRevision: 0 })
    expect(model.edit.recognizeWall(28)).toMatchObject({ startLocal: [-2000, 0], endLocal: [2000, 0], height: 3200 })
    expect(model.edit.recognizeWall(27)).toMatchObject({
      length: 6000,
      height: 3500,
      sharedPlacement: false,
      sharedRepresentation: false,
    })
    expect(() => model.edit.updateWall({ wallId: 27, height: 1 }, { expectedRevision: 0 })).toThrow(/revision/i)
  } finally {
    model.close()
  }
})

it('resolves only the project reached through aggregation and refuses missing scale', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const rows = `#51=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.001,#7,$);
#52=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#51,$,.MODEL_VIEW.,$);
#53=IFCPROJECT('0U0oF1wNT4JAc2nDVNnrpA',$,'Other',$,$,$,$,(#51),#5);
#54=IFCBUILDINGSTOREY('1U0oF1wNT4JAc2nDVNnrpA',$,'Upper',$,$,#16,$,$,.ELEMENT.,$);
#55=IFCRELAGGREGATES('2U0oF1wNT4JAc2nDVNnrpA',$,$,$,#53,(#54));`
  const model = await runtime.open(add(rows))
  try {
    expect(model.edit.resolveAuthoringContext(54)).toMatchObject({
      project: 53n,
      bodyContext: 52n,
      metresPerUnit: 0.001,
    })
    expect(model.edit.resolveAuthoringContext(54).axisContext).toBeUndefined()
  } finally {
    model.close()
  }
  const missing = await runtime.open(add(rows.replace('(#51),#5', '(#51),$')))
  try {
    expect(() => missing.edit.resolveAuthoringContext(54)).toThrow(/length unit|UnresolvedLengthUnit/i)
  } finally {
    missing.close()
  }
})

it('round trips commands and typed refusals through the packaged browser worker', () => {
  execFileSync('bun', [fileURLToPath(new URL('fixtures/bim-worker.mjs', import.meta.url))], { timeout: 30000 })
})
it('refuses a tessellated host before creating an opening or consuming a revision', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(
    add(`#21=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1000.,0.,0.),(0.,0.,1000.)));
#22=IFCTRIANGULATEDFACESET(#21,$,.F.,((1,2,3)),$);
#23=IFCSHAPEREPRESENTATION(#9,'Body','Tessellation',(#22));
#24=IFCPRODUCTDEFINITIONSHAPE($,$,(#23));
#25=IFCLOCALPLACEMENT(#16,#7);
#26=IFCWALL('0U0oF1wNT4JAc2nDVNnrpA',$,'Mesh',$,$,#25,#24,$,$);
#27=IFCRELCONTAINEDINSPATIALSTRUCTURE('1U0oF1wNT4JAc2nDVNnrpA',$,$,$,(#26),#17);`),
  )
  try {
    expect(() =>
      model.edit.placeHostedWindow({
        wallId: 26,
        offsetAlongWall: 0,
        sillHeight: 0,
        width: 100,
        height: 100,
        frameWidth: 5,
        frameDepth: 20,
        name: 'Refused',
      }),
    ).toThrowError(expect.objectContaining({ code: 'mesh_host' }))
    expect(model.edit.getRevision()).toBe(0n)
    expect(model.getEntities().byType('IfcOpeningElement').getCount()).toBe(0)
  } finally {
    model.close()
  }
})

const foreign = `#21=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4000.,200.);
#22=IFCDIRECTION((0.,0.,1.));
#23=IFCEXTRUDEDAREASOLID(#21,#7,#22,3000.);
#24=IFCSHAPEREPRESENTATION(#9,'Body','SweptSolid',(#23));
#25=IFCPRODUCTDEFINITIONSHAPE($,$,(#24));
#26=IFCLOCALPLACEMENT(#16,#7);
#27=IFCWALL('0U0oF1wNT4JAc2nDVNnrpA',$,'Host',$,$,#26,#25,$,$);
#28=IFCRELCONTAINEDINSPATIALSTRUCTURE('1U0oF1wNT4JAc2nDVNnrpA',$,$,$,(#27),#17);`

it.each([
  [
    'clipped_solid',
    foreign.replace('IFCEXTRUDEDAREASOLID(#21,#7,#22,3000.)', 'IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#21,#22)'),
  ],
  ['mapped_representation', foreign.replace('IFCEXTRUDEDAREASOLID(#21,#7,#22,3000.)', 'IFCMAPPEDITEM(#21,#22)')],
  [
    'non_rectangular_profile',
    foreign.replace('IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4000.,200.)', 'IFCCIRCLEPROFILEDEF(.AREA.,$,$,200.)'),
  ],
  ['non_vertical_extrusion', foreign.replace('((0.,0.,1.))', '((1.,0.,0.))')],
  ['missing_body', foreign.replace('#26,#25,$,$', '#26,$,$,$')],
  [
    'unsupported_body',
    foreign.replace('(#24));', '(#24,#49));') + "\n#49=IFCSHAPEREPRESENTATION(#9,'Box','BoundingBox',(#23));",
  ],
])('returns an argument refusal for %s', async (code, rows) => {
  const model = await (await createSlopIfc({ wasmBinary })).open(add(rows!))
  try {
    expect(() => model.edit.recognizeWall(27)).toThrowError(
      expect.objectContaining({ code, name: 'IfcInvalidArgumentError' }),
    )
  } finally {
    model.close()
  }
})

it('carries the fill of an offset foreign opening without moving unrelated placement branches', async () => {
  const graph =
    foreign +
    `
#30=IFCCARTESIANPOINT((500.,0.));
#31=IFCAXIS2PLACEMENT2D(#30,$);
#32=IFCRECTANGLEPROFILEDEF(.AREA.,$,#31,1000.,204.);
#33=IFCEXTRUDEDAREASOLID(#32,#7,#22,1100.);
#34=IFCSHAPEREPRESENTATION(#9,'Body','SweptSolid',(#33));
#35=IFCPRODUCTDEFINITIONSHAPE($,$,(#34));
#36=IFCCARTESIANPOINT((-1500.,0.,700.));
#37=IFCAXIS2PLACEMENT3D(#36,$,$);
#38=IFCLOCALPLACEMENT(#26,#37);
#39=IFCOPENINGSTANDARDCASE('2U0oF1wNT4JAc2nDVNnrpA',$,$,$,$,#38,#35,$,$);
#40=IFCRELVOIDSELEMENT('3U0oF1wNT4JAc2nDVNnrpA',$,$,$,#27,#39);
#41=IFCLOCALPLACEMENT(#38,#7);
#42=IFCWINDOWSTANDARDCASE('0U0oF1wNT4JAc2nDVNnrpB',$,$,$,$,#41,#25,$,1100.,1000.,$,$,$);
#43=IFCRELFILLSELEMENT('1U0oF1wNT4JAc2nDVNnrpB',$,$,$,#39,#42);
#44=IFCLOCALPLACEMENT(#26,#7);
#45=IFCWALL('2U0oF1wNT4JAc2nDVNnrpB',$,$,$,$,#44,#25,$,$);`
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(add(graph))
  try {
    model.edit.prepareReferenceIndex()
    expect(model.edit.recognizeWall(27).sharedPlacement).toBe(true)
    model.edit.updateWall({ wallId: 27, start: [0, 0], end: [4000, 0] })
    const placement = () => model.getEntities().get(39)!.getRef('ObjectPlacement')!
    const origin = () => placement().getRef('RelativePlacement')!.getRef('Location')!.get('Coordinates')
    const xyz = (x: number) => ({ kind: 'list', values: [x, 0, 700].map((value) => ({ kind: 'real', value })) })
    expect(origin()).toMatchObject(xyz(-1500))
    expect(model.getEntities().get(44)!.getRef(0)!.getExpressID()).toBe(26n)
    expect(model.edit.recognizeHostedWindow(42)).toMatchObject({ offsetAlongWall: 500, sillHeight: 700 })
    model.edit.updateWall({ wallId: 27, thickness: 250 })
    expect(origin()).toMatchObject(xyz(500))
    expect(model.getEntities().get(41)!.getRef(0)!.getExpressID()).toBe(placement().getExpressID())
    expect(model.edit.recognizeHostedWindow(42)).toMatchObject({ offsetAlongWall: 500, sillHeight: 700 })
    expect(() => model.edit.updateHostedWindow({ windowId: 42, width: 800 })).toThrowError(
      expect.objectContaining({ code: 'unsupported_window_frame' }),
    )
  } finally {
    model.close()
  }
  const stranded = await runtime.open(add(graph.split('#44=')[0]!.replace('#41=IFCLOCALPLACEMENT(#38', '#41=IFCLOCALPLACEMENT(#16')))
  try {
    expect(stranded.edit.recognizeWall(27).sharedPlacement).toBe(false)
    stranded.edit.updateWall({ wallId: 27, baseZ: 200 })
    expect(stranded.edit.getRevision()).toBe(1n)
    expect(stranded.edit.recognizeWall(27).baseZ).toBe(200)
    expect(stranded.getEntities().get(41)!.getRef(0)!.getExpressID()).toBe(38n)
  } finally {
    stranded.close()
  }
})

it('resolves imperial units and rejects cyclic project or placement chains', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const [factor, metres] of [
    [304.8, 0.3048],
    [25.4, 0.0254],
  ] as const) {
    const data = seed.replace('((#1,#2,#3,#4))', '((#53,#2,#3,#4))').replace(
      'ENDSEC;\nEND-ISO',
      `#51=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);
#52=IFCMEASUREWITHUNIT(IFCREAL(${factor}),#1);
#53=IFCCONVERSIONBASEDUNIT(#51,.LENGTHUNIT.,'Imperial',#52);
ENDSEC;\nEND-ISO`,
    )
    const model = await runtime.open(new TextEncoder().encode(data))
    try {
      expect(model.edit.resolveAuthoringContext(17).metresPerUnit).toBeCloseTo(metres, 12)
    } finally {
      model.close()
    }
  }
  for (const [data, code] of [
    [seed.replace('#15,(#17)', '#17,(#17)'), 'cyclic_aggregation'],
    [seed.replace('#16=IFCLOCALPLACEMENT(#14', '#16=IFCLOCALPLACEMENT(#16'), 'unsupported_placement'],
    [seed.replace("FILE_SCHEMA(('IFC4'))", "FILE_SCHEMA(('IFC2X3'))"), 'owner_history_required'],
  ] as const) {
    const model = await runtime.open(new TextEncoder().encode(data))
    try {
      expect(() => model.edit.resolveAuthoringContext(17)).toThrowError(expect.objectContaining({ code }))
    } finally {
      model.close()
    }
  }
})

it('uses reference-line justification, invalidates GUID lookups and reports entropy requirements', async () => {
  const model = await (await createSlopIfc({ wasmBinary })).open(add(''))
  try {
    const entities = model.getEntities()
    for (const side of ['left', 'right'] as const) {
      entities.byGuid('missing')
      entities.byGuid('missing')
      const input = {
        storeyId: 17,
        start: [0, 0] as const,
        end: [4000, 0] as const,
        baseZ: 0,
        thickness: 200,
        height: 3000,
        name: 'Wall',
        justification: side,
        bodyRgba: [0.1, 0.2, 0.3, 0.4] as const,
      }
      expect(() => model.edit.createWall({ ...input, randomBytes: new Uint8Array(16) })).toThrowError(
        expect.objectContaining({ code: 'insufficient_entropy', requiredRandomBytes: 32 }),
      )
      const { wallId } = model.edit.createWall(input)
      const guid = entities.get(wallId)!.getString('GlobalId')!
      expect(entities.byGuid(guid)!.getExpressID()).toBe(wallId)
      expect(model.edit.recognizeWall(wallId).startLocal).toEqual([0, side === 'left' ? 100 : -100])
    }
    expect(model.getEntities().byType('IfcStyledItem').getCount()).toBe(2)
    expect(entities.byType('IfcSurfaceStyle').getCount()).toBe(1)
    const [rendering] = entities.byType('IfcSurfaceStyleRendering')
    expect(rendering!.getRef('DiffuseColour')).toBeFalsy()
    const rgb = rendering!.getRef('SurfaceColour')!
    model.edit.commit([{ expressID: rgb.getExpressID(), attribute: 1, value: { kind: 'real64', value: 0.9 } }])
    model.edit.createWall({
      storeyId: 17, start: [0, 2000], end: [4000, 2000], baseZ: 0,
      thickness: 200, height: 3000, name: 'Third', bodyRgba: [0.1, 0.2, 0.3, 0.4],
    })
    expect(entities.byType('IfcSurfaceStyle').getCount()).toBe(2)
  } finally {
    model.close()
  }
})

it('shares named body styles across creation commands without merging different names', async () => {
  const model = await (await createSlopIfc({ wasmBinary })).open(add(''))
  try {
    const body = { bodyStyleName: 'Brick red', bodyRgba: [0.63, 0.29, 0.21, 1] as const }
    const wall = {
      storeyId: 17, start: [0, 0] as const, end: [4000, 0] as const,
      baseZ: 0, thickness: 200, height: 3000, name: 'Wall',
    }
    expect(() => model.edit.createWall({ ...wall, bodyStyleName: 'Missing colour' })).toThrow()
    model.edit.createWall({ ...wall, ...body })
    model.edit.createSlab({
      ...body, storeyId: 17, outline: [[0, 0], [4000, 0], [4000, 3000], [0, 3000]],
      baseZ: -200, thickness: 200, name: 'Floor',
    })
    model.edit.createWall({ ...wall, ...body, bodyStyleName: 'Paint' })
    const styles = [...model.getEntities().byType('IfcSurfaceStyle')]
    expect(styles.map(style => style.getString('Name')).sort()).toEqual(['Brick red', 'Paint'])
    expect(model.getEntities().byType('IfcStyledItem').getCount()).toBe(3)
  } finally {
    model.close()
  }
})

it('inverts a non-orthonormal frame and rejects singular transforms', () => {
  const skew: IfcPlacementFrame = {
    origin: [4, 1, -8],
    axes: [
      [2, 0, 0],
      [1, 3, 0],
      [0, 1, 2],
    ],
  }
  const p = [3, -4, 7] as const
  expect(projectToParentLocal(parentLocalToProject(p, skew), skew)).toEqual(p)
  expect(() =>
    projectToParentLocal(p, {
      ...skew,
      axes: [
        [0, 0, 0],
        [1, 0, 0],
        [0, 0, 1],
      ],
    }),
  ).toThrow(RangeError)
})

it('recognizes and edits a foreign wall that already hosts a door alongside a new window', async () => {
  const doorWall =
    foreign +
    `
#30=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,900.,204.);
#31=IFCEXTRUDEDAREASOLID(#30,#7,#22,2100.);
#32=IFCSHAPEREPRESENTATION(#9,'Body','SweptSolid',(#31));
#33=IFCPRODUCTDEFINITIONSHAPE($,$,(#32));
#34=IFCCARTESIANPOINT((-1200.,0.,0.));
#35=IFCAXIS2PLACEMENT3D(#34,$,$);
#36=IFCLOCALPLACEMENT(#26,#35);
#37=IFCOPENINGELEMENT('2U0oF1wNT4JAc2nDVNnrpC',$,'DoorOpening',$,$,#36,#33,$);
#38=IFCRELVOIDSELEMENT('3U0oF1wNT4JAc2nDVNnrpC',$,$,$,#27,#37);
#39=IFCLOCALPLACEMENT(#36,#7);
#40=IFCDOOR('4U0oF1wNT4JAc2nDVNnrpC',$,'EntryDoor',$,$,#39,#33,$,2100.,900.,$,$,$);
#41=IFCRELFILLSELEMENT('5U0oF1wNT4JAc2nDVNnrpC',$,$,$,#37,#40);`
  const model = await (await createSlopIfc({ wasmBinary })).open(add(doorWall))
  try {
    expect(model.edit.recognizeWall(27)).toMatchObject({
      length: 4000,
      openingIds: [37n],
      sharedPlacement: false,
    })
    const { windowId } = model.edit.placeHostedWindow({
      wallId: 27,
      offsetAlongWall: 2000,
      sillHeight: 900,
      width: 1200,
      height: 1200,
      frameWidth: 50,
      frameDepth: 90,
      name: 'SideWindow',
    })
    model.edit.updateWall({ wallId: 27, start: [100, 200], end: [4100, 200], thickness: 250 })
    expect(model.edit.recognizeWall(27).openingIds).toHaveLength(2)
    expect(model.edit.recognizeHostedWindow(windowId!)).toMatchObject({
      offsetAlongWall: 2000,
      sillHeight: 900,
      width: 1200,
      height: 1200,
    })
    expect(model.getEntities().get(39)!.getRef(0)!.getExpressID()).toBe(36n)
  } finally {
    model.close()
  }
})
