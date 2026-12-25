import { spawnSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc, engineeringToViewer, viewerToEngineering, INSTANCE_FLAG_TRANSPARENT } from '../src/index.js'
import { parseXml, type XmlElement } from '../src/bcf/xml-tree.js'
import { chainSegments, cropContours, ringEdges, signedArea } from '../src/plan/plan-loops.js'
import { emitPlanDxf, emitPlanSvg, readPlanTrueNorth, slicePlanCut, type PlanCutResult, type PlanPoint } from '../src/plan/index.js'

const box = (x: number, y: number, w: number, h: number): PlanPoint[] => [[x, y], [x + w, y], [x + w, y + h], [x, y + h]]
it('welds across cell boundaries, merges collinear edges and nests holes and islands independently of edge order', () => {
  const edges = [...ringEdges(box(0, 0, 8, 8)), ...ringEdges(box(1, 1, 6, 6)), ...ringEdges(box(2, 2, 2, 2))]
  edges.push(edges[0]!, [[10, 0], [11.0000008, 0]], [[11.0000011, 0], [12, 0]])
  edges.push([[10.5, 0], [11.5, 0]])
  const shape = chainSegments(edges)
  expect(chainSegments(edges.reverse().map(([a, b]) => [b, a]))).toEqual(shape)
  expect(shape.segments).toEqual([[[10, 0], [12, 0]]])
  expect(shape.polygons.map(p => [signedArea(p.outer), ...p.holes.map(signedArea)])).toEqual([[64, -36], [4]])
  const cropped = cropContours(shape, [3, -1, 6, 9])
  expect(cropped.polygons.map(p => signedArea(p.outer)).sort()).toEqual([2, 3, 3])
})

// Millimetre project. The host, fills, voids and grid inherit the rotated building
// placement, while the storey contributes its own vertical translation.
function source() {
  const seed = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url), 'utf8')
  const rows = [
    '#21=IFCCARTESIANPOINT((500000000.,5000000000.,10000.));',
    '#22=IFCDIRECTION((0.8,0.6,0.));', '#23=IFCAXIS2PLACEMENT3D(#21,#26,#22);',
    '#24=IFCCARTESIANPOINT((0.,0.,3200.));', '#25=IFCAXIS2PLACEMENT3D(#24,$,$);',
    '#26=IFCDIRECTION((0.,0.,1.));', '#27=IFCDIRECTION((0.6,0.8));',
  ]
  let id = 50
  const add = (type: string, args: string) => {
    const ref = '#' + id++
    rows.push(ref + '=' + type + '(' + args + ');')
    return ref
  }
  const guid = () => "'" + String(id).padStart(22, '0') + "'"
  function product(type: string, x: number, z: number, width: number, depth: number, height: number) {
    const pt = add('IFCCARTESIANPOINT', '(' + [x, 0, z].map(n => n + '.').join(',') + ')')
    const axes = add('IFCAXIS2PLACEMENT3D', pt + ',$,$')
    const placement = add('IFCLOCALPLACEMENT', '#16,' + axes)
    const profile = add('IFCRECTANGLEPROFILEDEF', ".AREA.,$,$," + width + '.,' + depth + '.')
    const solid = add('IFCEXTRUDEDAREASOLID', profile + ',#7,#26,' + height + '.')
    const rep = add('IFCSHAPEREPRESENTATION', "#9,'Body','SweptSolid',(" + solid + ')')
    const shape = add('IFCPRODUCTDEFINITIONSHAPE', '$,$,(' + rep + ')')
    const tail = type === 'IFCDOOR' || type === 'IFCWINDOW' ? ',$,$,$,$,$,$' : ',$,$'
    return add(type, guid() + ",$,'Fixture',$,$," + placement + ',' + shape + tail)
  }
  const wall = product('IFCWALL', 4000, 0, 8000, 220, 3000)
  const products = [wall]
  for (const [type, center, sill, width, height] of [
    ['IFCWINDOW', 2200, 700, 1200, 1400], ['IFCDOOR', 5700, 0, 900, 2200],
  ] as const) {
    const opening = product('IFCOPENINGELEMENT', center, sill, width, 260, height)
    const fill = product(type, center, sill, width, 60, height)
    add('IFCRELVOIDSELEMENT', guid() + ',$,$,$,' + wall + ',' + opening)
    add('IFCRELFILLSELEMENT', guid() + ',$,$,$,' + opening + ',' + fill)
    products.push(fill)
  }
  products.push(product('IFCSLAB', 4000, 0, 9000, 1500, 180))
  const axes = [1000, 5000].map((x, i) => {
    const a = add('IFCCARTESIANPOINT', '(' + x + '.,-10.)'), b = add('IFCCARTESIANPOINT', '(' + x + '.,10.)')
    const line = add('IFCPOLYLINE', '(' + a + ',' + b + ')')
    return add('IFCGRIDAXIS', "'" + ['A', 'B'][i] + "'," + line + ',.T.')
  })
  products.push(add('IFCGRID', guid() + ",$,'Grid',$,$,#16,$,(" + axes[0] + '),(' + axes[1] + '),$,$'))
  add('IFCRELCONTAINEDINSPATIALSTRUCTURE', guid() + ',$,$,$,(' + products.join(',') + '),#17')
  return new TextEncoder().encode(seed.replace('0.01,#7,$', '0.01,#7,#27').replace('#14=IFCLOCALPLACEMENT(#12,#7)', '#14=IFCLOCALPLACEMENT(#12,#23)')
    .replace('#16=IFCLOCALPLACEMENT(#14,#7)', '#16=IFCLOCALPLACEMENT(#14,#25)').replace(/ENDSEC;\s*END-ISO/, rows.join('\n') + '\nENDSEC;\nEND-ISO'))
}

async function snapshots() {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const runtime = await createSlopIfc({ wasmBinary }), bytes = source()
  const options = { worker: false, includeLevels: true, includeGridAxes: true,
    metadata: { attributes: ['GlobalId'] }, render: { scopes: ['building', 'void'] as const } }
  const before = await runtime.prepareSnapshot(bytes, options)
  const editable = await runtime.open(bytes)
  try {
    expect(readPlanTrueNorth(editable)).toEqual([0.6, 0.8])
    editable.edit.setAttribute(17, 'Name', 'Reopened level')
    return [before, await runtime.prepareSnapshot(editable.edit.save(), options)]
  } finally { editable.close() }
}

function descendants(node: XmlElement): XmlElement[] {
  return [node, ...node.children.flatMap(child => typeof child === 'string' ? [] : descendants(child))]
}
function readSvg(svg: string) {
  const root = parseXml(svg), attrs = root.attributes
  const scale = Number(attrs['data-scale']), margin = Number(attrs['data-margin-mm'])
  const eng = (x: number, y: number): PlanPoint => [Number(attrs['data-origin-x-m']) + (x - margin) * scale / 1000,
    Number(attrs['data-max-y-m']) - (y - margin) * scale / 1000]
  const groups = descendants(root).filter(n => n.name === 'g')
  const walls = groups.filter(g => g.attributes['data-layer'] === 'A-WALL-CUT').flatMap(g => descendants(g)
    .filter(n => n.name === 'path').flatMap(n => n.attributes.d!.split('Z').filter(r => r.trim()).map(r =>
      [...r.matchAll(/[ML]\s+([-\d.]+)\s+([-\d.]+)/g)].map(m => eng(Number(m[1]), Number(m[2]))))))
  const grids = groups.filter(g => g.attributes['data-layer'] === 'A-GRID').flatMap(g => descendants(g)
    .filter(n => n.name === 'line').map(({ attributes: a }) => [eng(+a.x1!, +a.y1!), eng(+a.x2!, +a.y2!)]))
  return { walls, grids }
}

function readDxf(dxf: string) {
  const data = dxf.trimEnd().split('\n')
  const records: { type: string; tags: Map<number, string[]> }[] = []
  for (let i = 0; i < data.length; i += 2) {
    const code = +data[i]!, value = data[i + 1]!
    if (code === 0) records.push({ type: value, tags: new Map() })
    const tags = records.at(-1)!.tags
    if (!tags.has(code)) tags.set(code, [])
    tags.get(code)!.push(value)
  }
  const walls: PlanPoint[][] = [], grids: PlanPoint[][] = []
  for (const { type, tags } of records) {
    const point = (code: number, i: number): PlanPoint => [+tags.get(code)![i]!, +tags.get(code + 10)![i]!]
    if (type === 'LWPOLYLINE' && tags.get(8)![0] === 'A-WALL-CUT') walls.push(tags.get(10)!.map((_, i) => point(10, i)))
    if (type === 'LINE' && tags.get(8)![0] === 'A-GRID') grids.push([point(10, 0), point(11, 0)])
  }
  return { walls, grids }
}

function measure({ walls, grids }: ReturnType<typeof readSvg>) {
  const errors: number[] = []
  const distance = (a: PlanPoint, b: PlanPoint) => Math.hypot(a[0] - b[0], a[1] - b[1])
  const world = (x: number, y: number): PlanPoint => [500000 + 0.8 * x - 0.6 * y, 5000000 + 0.6 * x + 0.8 * y]
  const station = ([x, y]: PlanPoint) => (x - 500000) * 0.8 + (y - 5000000) * 0.6
  const corners = walls.flat()
  expect(walls.map(r => r.length)).toEqual([4, 4, 4])
  const nearest = (p: PlanPoint) => corners.reduce((best, q) => distance(p, q) < distance(p, best) ? q : best)
  for (const x of [0, 1.6, 2.8, 5.25, 6.15, 8]) {
    for (const y of [-0.11, 0.11]) {
      const p = world(x, y)
      const viewer = engineeringToViewer([...p, 14.4], [-499990, -13, 4999995])
      const eng = viewerToEngineering(viewer, [-499990, -13, 4999995])
      errors.push(distance(nearest(p), [eng[0], eng[1]]))
    }
    errors.push(Math.abs(distance(nearest(world(x, -0.11)), nearest(world(x, 0.11))) - 0.22))
  }
  for (const [x, width] of [[1.6, 1.2], [5.25, 0.9]] as const) {
    errors.push(Math.abs(distance(nearest(world(x, 0.11)), nearest(world(x + width, 0.11))) - width))
  }
  expect(grids).toHaveLength(2)
  grids.forEach((line, i) => line.forEach(p => errors.push(Math.abs(station(p) - [1, 5][i]!))))
  errors.push(Math.abs(station(grids[1]![0]!) - station(grids[0]![0]!) - 4))
  const max = Math.max(...errors)
  expect(max).toBeLessThan(1e-4)
  return max
}

it('recovers rotated engineering dimensions from saved and reopened IFC at 1:50 and 1:100', async () => {
  const models = await snapshots()
  let svgError = 0, dxfError = 0
  for (const scaleDenominator of [50, 100]) {
    const outputs = models.map(snapshot => {
      const input = { ...snapshot, storeyId: 17, scaleDenominator, trueNorth: [0.6, 0.8] as const }
      const plan = slicePlanCut(input)
      expect(plan.cutElevationMetres).toBeCloseTo(14.4)
      expect(plan.elements.some(e => e.layer === 'A-GLAZ-CUT' && e.globalId)).toBe(true)
      expect(plan.elements.some(e => e.layer === 'A-DOOR-CUT')).toBe(true)
      expect(plan.elements.filter(e => e.layer === 'A-OPEN-CUT')).toHaveLength(2)
      const svg = emitPlanSvg(plan), dxf = emitPlanDxf(plan)
      const again = slicePlanCut(input)
      expect(emitPlanSvg(again)).toBe(svg)
      expect(emitPlanDxf(again)).toBe(dxf)
      svgError = Math.max(svgError, measure(readSvg(svg)))
      dxfError = Math.max(dxfError, measure(readDxf(dxf)))
      return [svg, dxf]
    })
    expect(outputs[0]).toEqual(outputs[1])
  }
  const snapshot = models[0]!, plan = slicePlanCut({ ...snapshot, storeyId: 17, includeBelowCut: true })
  expect(plan.elements.find(e => e.ifcClass === 'IfcSlab')?.segments.length).toBe(4)
  const filtered = slicePlanCut({ ...snapshot, absoluteElevationMetres: 14.4, includeOpenings: false, includeGrids: false })
  expect(filtered.elements.some(e => e.layer === 'A-OPEN-CUT')).toBe(false)
  expect(filtered.grids).toEqual([])
  console.log('Maximum coordinate/dimension error (m): SVG', svgError, 'DXF', dxfError)
})

it('pulls a tilted engineering plane through a transparent instance and clips in engineering XY', async () => {
  const [snapshot] = await snapshots()
  const data = snapshot!.renderData!
  const i = Array.from(data.instances.entityIndices).findIndex(e => snapshot!.typeNames.get(data.entities.typeIDs[e]!)?.toUpperCase() === 'IFCWINDOW')
  const id = Number(data.entities.expressIDs[data.instances.entityIndices[i]!]!)
  // Engineering Z is local Y. Translation in the instance (2, 3, 4)
  // must be composed before the rotation and the large world translation.
  const matrices = data.instances.matrices.slice(), flags = data.instances.flags.slice()
  matrices.set([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 2, 3, 4, 1], i * 16)
  flags[i] = INSTANCE_FLAG_TRANSPARENT
  const input = {
    ...snapshot!, absoluteElevationMetres: 16.02, visibleExpressIDs: new Set([id]),
    renderData: { ...data, instances: { ...data.instances, matrices, flags },
      worldFromModel: Float64Array.of(1, 0, 0, 0, 0, 0, 1, 0, 0, -1, 0, 0, 500000, 5000000, 13, 1) },
    cropEngineeringXY: [500002, 4999990, 500010, 5000000] as const,
  }
  const plan = slicePlanCut(input)
  expect(plan.grids).toEqual([])
  expect(plan.elements.map(e => e.expressID)).toEqual([id])
  const ring = plan.elements[0]!.polygons[0]!.outer
  expect(ring).toHaveLength(4)
  const expected = box(500002, 4999994.6, 0.6, 1.4)
  ring.forEach((p, k) => expect(Math.hypot(p[0] - expected[k]![0], p[1] - expected[k]![1])).toBeLessThan(1e-6))
  expect(slicePlanCut({ ...input, absoluteElevationMetres: 16.1 }).elements).toEqual([])
})

it.runIf(process.env.PLAN_DXF_PYTHON)('audits R2000 exports in both unit modes with independent hatch and grid toggles', async () => {
  const [snapshot] = await snapshots()
  const jobs: { text: string; units: number; hatches: boolean; grids: boolean }[] = []
  for (const units of ['engineering_m', 'paper_mm'] as const) for (const includeHatches of [false, true]) for (const grids of [false, true]) {
    const plan: PlanCutResult = slicePlanCut({ ...snapshot!, storeyId: 17, includeGrids: grids })
    jobs.push({ text: emitPlanDxf(plan, { units, includeHatches }), units: units === 'paper_mm' ? 4 : 6, hatches: includeHatches, grids })
  }
  const script = [
    'import io, json, sys, ezdxf',
    'for job in json.load(sys.stdin):',
    '    doc = ezdxf.read(io.StringIO(job["text"]))',
    '    assert doc.dxfversion == "AC1015" and doc.units == job["units"]',
    '    assert bool(doc.modelspace().query("HATCH")) == job["hatches"]',
    '    assert bool(doc.modelspace().query("CIRCLE")) == job["grids"]',
    '    audit = doc.audit()',
    '    assert not (audit.errors or audit.fixes), [f.message for f in audit.errors + audit.fixes]',
    'print("8 AC1015 drawings audited: 0 errors, 0 fixes")',
  ].join('\n')
  const audit = spawnSync(process.env.PLAN_DXF_PYTHON!, ['-c', script], { input: JSON.stringify(jobs), encoding: 'utf8' })
  expect(audit.status, audit.error?.message ?? audit.stderr).toBe(0)
  console.log(audit.stdout.trim())
})

it('handles negative cut offsets with includeBelowCut, control chars in DXF text, and boundary-touching holes', async () => {
  const [snapshot] = await snapshots()
  // P1-1: storey.elevation > cut with includeBelowCut must not drop cut-plane slabs.
  const negCut = slicePlanCut({
    ...snapshot!,
    storey: { expressID: 17, name: 'Above', elevation: 14.0 },
    absoluteElevationMetres: 13.29,
    includeBelowCut: true,
  })
  expect(negCut.elements.some(e => e.ifcClass === 'IfcSlab')).toBe(true)

  // P1-2: control chars in grid tags must collapse to spaces, never emit \U+000A or \U+000D.
  const dirtyGridPlan: PlanCutResult = {
    ...slicePlanCut({ ...snapshot!, storeyId: 17 }),
    grids: [{ axisExpressID: 1, gridExpressID: 2, tag: 'A\r\n1\tB', segments: [[[0, 0], [1, 0]]] }],
  }
  const dxf = emitPlanDxf(dirtyGridPlan)
  expect(dxf).not.toMatch(/\\U\+000[AD09]/i)
  expect(dxf).toContain('A 1 B')

  // P1-3: a hole sharing a vertex with the outer boundary on the right edge stays a hole.
  const outer = box(0, 0, 10, 10)
  const holeTouchingRight: [number, number][] = [[10, 5], [7, 7], [7, 3]]
  const chained = chainSegments([...ringEdges(outer), ...ringEdges(holeTouchingRight)])
  expect(chained.polygons).toHaveLength(1)
  expect(chained.polygons[0]!.holes).toHaveLength(1)
})

// Multi-body product fixture for #261: build one product whose Body representation
// contains the requested extruded rectangular solids (and optional hollow box).
function multiBodySource(
  type: 'IFCDOOR' | 'IFCWALL',
  solids: readonly { x: number; y: number; w: number; d: number; hole?: { w: number; d: number } }[],
): Uint8Array {
  const seed = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url), 'utf8')
  const rows = ['#26=IFCDIRECTION((0.,0.,1.));']
  let id = 50
  const add = (entity: string, args: string) => {
    const ref = '#' + id++
    rows.push(ref + '=' + entity + '(' + args + ');')
    return ref
  }
  const guid = () => "'" + String(id).padStart(22, '0') + "'"
  const poly = (pts: readonly (readonly [number, number])[]) => {
    const refs = pts.map(([px, py]) => add('IFCCARTESIANPOINT', `(${px}.,${py}.)`))
    return add('IFCPOLYLINE', `(${[...refs, refs[0]!].join(',')})`)
  }
  const itemRefs = solids.map(s => {
    const pt = add('IFCCARTESIANPOINT', `(${s.x}.,${s.y}.,0.)`)
    const axes = add('IFCAXIS2PLACEMENT3D', `${pt},$,$`)
    let profile: string
    if (s.hole) {
      const hw = s.w / 2, hd = s.d / 2, ihw = s.hole.w / 2, ihd = s.hole.d / 2
      const outer = poly([[-hw, -hd], [hw, -hd], [hw, hd], [-hw, hd]])
      const inner = poly([[-ihw, -ihd], [ihw, -ihd], [ihw, ihd], [-ihw, ihd]])
      profile = add('IFCARBITRARYPROFILEDEFWITHVOIDS', `.AREA.,$,${outer},(${inner})`)
    } else {
      profile = add('IFCRECTANGLEPROFILEDEF', `.AREA.,$,$,${s.w}.,${s.d}.`)
    }
    return add('IFCEXTRUDEDAREASOLID', `${profile},${axes},#26,2200.`)
  })
  const placement = add('IFCLOCALPLACEMENT', '#16,#7')
  const rep = add('IFCSHAPEREPRESENTATION', `#9,'Body','SweptSolid',(${itemRefs.join(',')})`)
  const shape = add('IFCPRODUCTDEFINITIONSHAPE', `$,$,(${rep})`)
  const tail = type === 'IFCDOOR' ? ',$,$,$,$,$,$' : ',$,$'
  const product = add(type, `${guid()},$,'MultiBody',$,$,${placement},${shape}${tail}`)
  add('IFCRELCONTAINEDINSPATIALSTRUCTURE', `${guid()},$,$,$,(${product}),#17`)
  return new TextEncoder().encode(seed.replace(/ENDSEC;\s*END-ISO/, rows.join('\n') + '\nENDSEC;\nEND-ISO'))
}

it('chains touching multi-body products into closed outlines without loose lines (#261)', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const runtime = await createSlopIfc({ wasmBinary })

  // All 5 cases from #261 (millimetre project):
  const cases = [
    {
      name: 'one box',
      solids: [{ x: 450, y: 0, w: 900, d: 50 }],
      expectedPolygons: 1,
    },
    {
      name: 'two boxes apart',
      solids: [{ x: 50, y: 0, w: 100, d: 50 }, { x: 850, y: 0, w: 100, d: 50 }],
      expectedPolygons: 2,
    },
    {
      name: 'panel between two stiles, same thickness',
      solids: [
        { x: 50, y: 0, w: 100, d: 50 },
        { x: 450, y: 0, w: 700, d: 50 },
        { x: 850, y: 0, w: 100, d: 50 },
      ],
      expectedPolygons: 3,
    },
    {
      name: 'thinner panel between two stiles',
      solids: [
        { x: 50, y: 0, w: 100, d: 50 },
        { x: 450, y: 0, w: 700, d: 30 },
        { x: 850, y: 0, w: 100, d: 50 },
      ],
      expectedPolygons: 3,
    },
    {
      name: 'panel 5 mm let into stiles',
      solids: [
        { x: 50, y: 0, w: 100, d: 50 },
        { x: 450, y: 0, w: 710, d: 30 },
        { x: 850, y: 0, w: 100, d: 50 },
      ],
      expectedPolygons: 3,
    },
  ] as const

  for (const c of cases) {
    const snapshot = await runtime.prepareSnapshot(multiBodySource('IFCDOOR', c.solids), {
      worker: false,
      includeLevels: true,
      metadata: { attributes: ['GlobalId'] },
    })
    const plan = slicePlanCut({ ...snapshot, absoluteElevationMetres: 1.0 })
    expect(plan.elements, c.name).toHaveLength(1)
    const door = plan.elements[0]!
    expect(door.polygons, `${c.name} outlines`).toHaveLength(c.expectedPolygons)
    expect(door.segments, `${c.name} loose lines`).toHaveLength(0)

    // Cropping across touching bodies also keeps closed polygons with 0 loose lines.
    if (c.expectedPolygons === 3) {
      const cropped = slicePlanCut({ ...snapshot, absoluteElevationMetres: 1.0, cropEngineeringXY: [0.05, -0.1, 0.85, 0.1] })
      expect(cropped.elements).toHaveLength(1)
      expect(cropped.elements[0]!.polygons, `${c.name} cropped outlines`).toHaveLength(3)
      expect(cropped.elements[0]!.segments, `${c.name} cropped loose lines`).toHaveLength(0)

      // SVG emits one closed <path> per polygon (3 paths, 1 subpath each) and no loose <line> elements.
      const svg = emitPlanSvg(plan)
      const root = parseXml(svg)
      const doorGroup = descendants(root).find(n => n.name === 'g' && n.attributes['data-layer'] === 'A-DOOR-CUT')!
      expect(descendants(doorGroup).filter(n => n.name === 'line')).toHaveLength(0)
      const paths = descendants(doorGroup).filter(n => n.name === 'path')
      expect(paths).toHaveLength(3)
      for (const path of paths) {
        expect(path.attributes.d!.split('Z').filter(s => s.trim())).toHaveLength(1)
      }
    }
  }

  // Hollow body (outer + interior hole) touching a solid sibling body in one product,
  // plus DXF hatch emission on A-WALL-CUT.
  const hollowSnapshot = await runtime.prepareSnapshot(multiBodySource('IFCWALL', [
    { x: 200, y: 0, w: 400, d: 400, hole: { w: 200, d: 200 } },
    { x: 500, y: 0, w: 200, d: 400 },
  ]), {
    worker: false,
    includeLevels: true,
    metadata: { attributes: ['GlobalId'] },
  })
  const hollowPlan = slicePlanCut({ ...hollowSnapshot, absoluteElevationMetres: 1.0 })
  expect(hollowPlan.elements).toHaveLength(1)
  const wall = hollowPlan.elements[0]!
  expect(wall.polygons).toHaveLength(2)
  expect(wall.segments).toHaveLength(0)
  expect(wall.polygons.map(p => p.holes.length).sort()).toEqual([0, 1])

  const dxf = emitPlanDxf(hollowPlan, { includeHatches: true })
  expect(dxf.match(/\nLWPOLYLINE\n/g)?.length).toBe(3) // 1 outer + 1 hole + 1 touching box
  expect(dxf.match(/\nHATCH\n/g)?.length).toBe(2)
  // No loose LINE entities on A-WALL-CUT.
  const dxfLines = dxf.split('\n')
  for (let i = 0; i < dxfLines.length - 6; i++) {
    if (dxfLines[i] === 'LINE' && dxfLines[i + 6] === 'A-WALL-CUT') {
      throw new Error('Unexpected loose LINE on A-WALL-CUT for hollow touching body')
    }
  }
})

it('nests cross-instance stitched holes, keeps overlapping wall SVG fills solid, and handles 130k cut segments without stack overflow', async () => {
  const identityMatrix = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
  const wallTypeNames = new Map<number, string>([[1, 'IFCWALL']])
  const makeWallRenderData = (meshes: readonly { vertices: Float32Array; indices: Uint32Array }[]) => {
    const count = meshes.length
    const vertexOffsets = new Uint32Array(count)
    const vertexCounts = new Uint32Array(count)
    const indexOffsets = new Uint32Array(count)
    const indexCounts = new Uint32Array(count)
    const vertexChunkIndices = new Uint32Array(count)
    const indexChunkIndices = new Uint32Array(count)
    const geometryIndices = new Uint32Array(count)
    const entityIndices = new Uint32Array(count)
    const matrices = new Float32Array(count * 16)
    const flags = new Uint8Array(count)
    for (let i = 0; i < count; i++) {
      vertexCounts[i] = meshes[i]!.vertices.length / 3
      indexCounts[i] = meshes[i]!.indices.length
      vertexChunkIndices[i] = i
      indexChunkIndices[i] = i
      geometryIndices[i] = i
      entityIndices[i] = 0
      matrices.set(identityMatrix, i * 16)
    }
    return {
      vertexStride: 3 as const,
      vertexChunks: meshes.map(m => m.vertices),
      indexChunks: meshes.map(m => m.indices),
      geometries: { count, vertexOffsets, vertexCounts, indexOffsets, indexCounts, vertexChunkIndices, indexChunkIndices, representationItemIDs: new BigUint64Array(count) },
      instances: { count, geometryIndices, materialIndices: new Uint32Array(count), entityIndices, matrices, flags },
      batches: { count: 0, geometryIndices: new Uint32Array(0), materialIndices: new Uint32Array(0), instanceOffsets: new Uint32Array(0), instanceCounts: new Uint32Array(0), flags: new Uint8Array(0) },
      materials: { count: 0, rgba: new Float32Array(0), nameData: new Uint8Array(0), nameOffsets: Uint32Array.of(0), name: () => undefined },
      entities: { expressIDs: BigUint64Array.of(100n), typeIDs: Uint16Array.of(1) },
      modelOrigin: Float64Array.of(0, 0, 0),
      worldFromModel: Float64Array.of(...identityMatrix),
      modelBounds: Float32Array.of(0, 0, 0, 0, 0, 0),
    }
  }
  const verticalRibbonMesh = (segments: readonly (readonly [PlanPoint, PlanPoint])[]) => {
    const vertices = new Float32Array(segments.length * 4 * 3)
    const indices = new Uint32Array(segments.length * 6)
    for (let i = 0; i < segments.length; i++) {
      const [[x0, y0], [x1, y1]] = segments[i]!
      const vBase = i * 12
      vertices.set([x0, y0, 0, x1, y1, 0, x1, y1, 2, x0, y0, 2], vBase)
      const pBase = i * 4
      indices.set([pBase, pBase + 1, pBase + 2, pBase, pBase + 2, pBase + 3], i * 6)
    }
    return { vertices, indices }
  }

  // 1. Wall with 3 open triangle meshes: 4x4 m outer perimeter + 2 open halves of a 2x2 m interior hole.
  const outerMesh = verticalRibbonMesh([
    [[0, 0], [4, 0]], [[4, 0], [4, 4]], [[4, 4], [0, 4]], [[0, 4], [0, 0]],
  ])
  const holeHalfA = verticalRibbonMesh([[[1, 1], [1, 3]], [[1, 3], [3, 3]]])
  const holeHalfB = verticalRibbonMesh([[[3, 3], [3, 1]], [[3, 1], [1, 1]]])
  const openHoleData = makeWallRenderData([outerMesh, holeHalfA, holeHalfB])
  const openHolePlan = slicePlanCut({ renderData: openHoleData, typeNames: wallTypeNames, absoluteElevationMetres: 1.0 })
  expect(openHolePlan.elements).toHaveLength(1)
  const hollowWall = openHolePlan.elements[0]!
  expect(hollowWall.polygons).toHaveLength(1)
  expect(hollowWall.polygons[0]!.holes).toHaveLength(1)
  expect(hollowWall.segments).toHaveLength(0)
  const netArea = signedArea(hollowWall.polygons[0]!.outer) + signedArea(hollowWall.polygons[0]!.holes[0]!)
  expect(netArea).toBeCloseTo(12, 6)

  // Cropping strictly inside the 2x2 void returns 0 elements.
  const voidCrop = slicePlanCut({
    renderData: openHoleData,
    typeNames: wallTypeNames,
    absoluteElevationMetres: 1.0,
    cropEngineeringXY: [1.2, 1.2, 2.8, 2.8],
  })
  expect(voidCrop.elements).toHaveLength(0)

  // DXF emits 1 HATCH entity (outer + hole) and 2 closed LWPOLYLINE rings.
  const openHoleDxf = emitPlanDxf(openHolePlan, { includeHatches: true })
  expect(openHoleDxf.match(/\nHATCH\n/g)?.length).toBe(1)
  expect(openHoleDxf.match(/\nLWPOLYLINE\n/g)?.length).toBe(2)

  // 1b. Nested 1x1 island inside the stitched 2x2 hole remains a standalone solid polygon.
  const islandHalfA = verticalRibbonMesh([[[1.5, 1.5], [2.5, 1.5]], [[2.5, 1.5], [2.5, 2.5]]])
  const islandHalfB = verticalRibbonMesh([[[2.5, 2.5], [1.5, 2.5]], [[1.5, 2.5], [1.5, 1.5]]])
  const nestedIslandPlan = slicePlanCut({
    renderData: makeWallRenderData([outerMesh, holeHalfA, holeHalfB, islandHalfA, islandHalfB]),
    typeNames: wallTypeNames,
    absoluteElevationMetres: 1.0,
  })
  expect(nestedIslandPlan.elements).toHaveLength(1)
  expect(nestedIslandPlan.elements[0]!.polygons).toHaveLength(2)
  expect(nestedIslandPlan.elements[0]!.polygons.map(p => [signedArea(p.outer), ...p.holes.map(signedArea)])).toEqual([[16, -4], [1]])

  // 1b2. Concentric mixed 4x4, 2x2, 1x1, 0.5x0.5 rings: outer 4x4 + inner 0.5x0.5 in one
  //      closed mesh, middle 2x2 + 1x1 stitched from open halves (both instance orders).
  const outerWithTinyHole = verticalRibbonMesh([
    [[0, 0], [4, 0]], [[4, 0], [4, 4]], [[4, 4], [0, 4]], [[0, 4], [0, 0]],
    [[1.75, 1.75], [1.75, 2.25]], [[1.75, 2.25], [2.25, 2.25]], [[2.25, 2.25], [2.25, 1.75]], [[2.25, 1.75], [1.75, 1.75]],
  ])
  for (const order of [
    [outerWithTinyHole, holeHalfA, holeHalfB, islandHalfA, islandHalfB],
    [islandHalfB, islandHalfA, holeHalfB, holeHalfA, outerWithTinyHole],
  ]) {
    const mixedData = makeWallRenderData(order)
    const mixedPlan = slicePlanCut({
      renderData: mixedData,
      typeNames: wallTypeNames,
      absoluteElevationMetres: 1.0,
    })
    expect(mixedPlan.elements).toHaveLength(1)
    expect(mixedPlan.elements[0]!.segments).toHaveLength(0)
    expect(mixedPlan.elements[0]!.polygons.map(p => [signedArea(p.outer), ...p.holes.map(signedArea)])).toEqual([
      [16, -4],
      [1, -0.25],
    ])
    // Cropping strictly inside the smallest 0.5x0.5 void must return 0 elements.
    const tinyVoidCrop = slicePlanCut({
      renderData: mixedData,
      typeNames: wallTypeNames,
      absoluteElevationMetres: 1.0,
      cropEngineeringXY: [1.85, 1.85, 2.15, 2.15],
    })
    expect(tinyVoidCrop.elements).toHaveLength(0)
  }

  // 1b3. Variant A: 4m, 1m, and 0.5m in one closed mesh + stitched 2m ring (both orders).
  //      Variant B: 4m and 0.5m in one closed mesh + separate closed 1m island + stitched 2m ring (both orders).
  const ringOf = (lo: number, hi: number): readonly (readonly [PlanPoint, PlanPoint])[] => [
    [[lo, lo], [hi, lo]], [[hi, lo], [hi, hi]], [[hi, hi], [lo, hi]], [[lo, hi], [lo, lo]],
  ]
  const closed4And1And05 = verticalRibbonMesh([...ringOf(0, 4), ...ringOf(1.5, 2.5), ...ringOf(1.75, 2.25)])
  const closed1Island = verticalRibbonMesh(ringOf(1.5, 2.5))
  for (const order of [
    [closed4And1And05, holeHalfA, holeHalfB],
    [holeHalfB, holeHalfA, closed4And1And05],
    [outerWithTinyHole, closed1Island, holeHalfA, holeHalfB],
    [holeHalfB, holeHalfA, closed1Island, outerWithTinyHole],
  ]) {
    const data = makeWallRenderData(order)
    const plan = slicePlanCut({ renderData: data, typeNames: wallTypeNames, absoluteElevationMetres: 1.0 })
    expect(plan.elements).toHaveLength(1)
    expect(plan.elements[0]!.segments).toHaveLength(0)
    expect(plan.elements[0]!.polygons.map(p => [signedArea(p.outer), ...p.holes.map(signedArea)])).toEqual([
      [16, -4],
      [1, -0.25],
    ])
    const voidCropMixed = slicePlanCut({
      renderData: data,
      typeNames: wallTypeNames,
      absoluteElevationMetres: 1.0,
      cropEngineeringXY: [1.85, 1.85, 2.15, 2.15],
    })
    expect(voidCropMixed.elements).toHaveLength(0)
  }

  // 1b4. 5-level concentric (8m, 4m, 2m, 1m, 0.5m): closed [8m, 2m, 0.5m] + stitched [4m, 1m].
  const closed8And2And05 = verticalRibbonMesh([...ringOf(-2, 6), ...ringOf(1, 3), ...ringOf(1.75, 2.25)])
  const ring4HalfA = verticalRibbonMesh([[[0, 0], [4, 0]], [[4, 0], [4, 4]]])
  const ring4HalfB = verticalRibbonMesh([[[4, 4], [0, 4]], [[0, 4], [0, 0]]])
  const fiveLevelPlan = slicePlanCut({
    renderData: makeWallRenderData([closed8And2And05, ring4HalfA, ring4HalfB, islandHalfA, islandHalfB]),
    typeNames: wallTypeNames,
    absoluteElevationMetres: 1.0,
  })
  expect(fiveLevelPlan.elements).toHaveLength(1)
  expect(fiveLevelPlan.elements[0]!.polygons.map(p => [signedArea(p.outer), ...p.holes.map(signedArea)])).toEqual([
    [64, -16],
    [4, -1],
    [0.25],
  ])

  // 1b5. Variant E: overlapping solids where BoxA has an existing hole inside the overlap
  //      and BoxB has a separate stitched cutout; BoxA's existing hole must NOT carve BoxB.
  const boxAWithOverlapHole = verticalRibbonMesh([...ringOf(0, 4), ...ringOf(2, 2.5)])
  const boxBPlain = verticalRibbonMesh([[[1, 0], [5, 0]], [[5, 0], [5, 4]], [[5, 4], [1, 4]], [[1, 4], [1, 0]]])
  const cutB1Only = verticalRibbonMesh([[[4.25, 1.75], [4.75, 1.75]], [[4.75, 1.75], [4.75, 2.25]]])
  const cutB2Only = verticalRibbonMesh([[[4.75, 2.25], [4.25, 2.25]], [[4.25, 2.25], [4.25, 1.75]]])
  for (const order of [
    [boxAWithOverlapHole, boxBPlain, cutB1Only, cutB2Only],
    [boxBPlain, boxAWithOverlapHole, cutB2Only, cutB1Only],
  ]) {
    const data = makeWallRenderData(order)
    const plan = slicePlanCut({ renderData: data, typeNames: wallTypeNames, absoluteElevationMetres: 1.0 })
    expect(plan.elements).toHaveLength(1)
    expect(plan.elements[0]!.polygons).toHaveLength(2)
    expect(plan.elements[0]!.polygons.map(p => [signedArea(p.outer), ...p.holes.map(signedArea)])).toEqual([
      [16, -0.25],
      [16, -0.25],
    ])
    // Cropping inside BoxA's existing hole (which lies inside solid BoxB) still yields BoxB's 1 solid polygon.
    const holeCrop = slicePlanCut({
      renderData: data,
      typeNames: wallTypeNames,
      absoluteElevationMetres: 1.0,
      cropEngineeringXY: [2.1, 2.1, 2.4, 2.4],
    })
    expect(holeCrop.elements).toHaveLength(1)
    expect(holeCrop.elements[0]!.polygons).toHaveLength(1)
  }

  // 1b6. Coincident holes reparenting onto the same receiving polygon are deduplicated:
  //      closed [4m, 0.5m] + closed [1m, 0.5m] + stitched 2m ring (in both orders).
  const closed1WithTinyHole = verticalRibbonMesh([...ringOf(1.5, 2.5), ...ringOf(1.75, 2.25)])
  for (const order of [
    [outerWithTinyHole, closed1WithTinyHole, holeHalfA, holeHalfB],
    [holeHalfB, holeHalfA, closed1WithTinyHole, outerWithTinyHole],
  ]) {
    const data = makeWallRenderData(order)
    const plan = slicePlanCut({ renderData: data, typeNames: wallTypeNames, absoluteElevationMetres: 1.0 })
    expect(plan.elements).toHaveLength(1)
    expect(plan.elements[0]!.segments).toHaveLength(0)
    expect(plan.elements[0]!.polygons.map(p => [signedArea(p.outer), ...p.holes.map(signedArea)])).toEqual([
      [16, -4],
      [1, -0.25],
    ])
    const voidCropDedup = slicePlanCut({
      renderData: data,
      typeNames: wallTypeNames,
      absoluteElevationMetres: 1.0,
      cropEngineeringXY: [1.85, 1.85, 2.15, 2.15],
    })
    expect(voidCropDedup.elements).toHaveLength(0)
    const dedupDxf = emitPlanDxf(plan, { includeHatches: true })
    expect(dedupDxf.match(/\nLWPOLYLINE\n/g)?.length).toBe(4) // 2 outers + 2 unique holes (not 3)
  }

  // 1b6b. Float32-jittered coincident holes (1m mesh translated by (+0.1, +0.1) with (-0.1, -0.1)
  //       local vertices) must not nest one copy inside the other as a spurious island.
  const shifted1WithTinyHole = verticalRibbonMesh([
    ...ringOf(1.5, 2.5),
    ...ringOf(1.75, 2.25),
  ].map(([[x0, y0], [x1, y1]]) => [[x0 - 0.1, y0 - 0.1] as const, [x1 - 0.1, y1 - 0.1] as const]))
  for (const [order, shiftedIndex] of [
    [[outerWithTinyHole, shifted1WithTinyHole, holeHalfA, holeHalfB], 1],
    [[holeHalfB, holeHalfA, shifted1WithTinyHole, outerWithTinyHole], 2],
  ] as const) {
    const data = makeWallRenderData(order)
    data.instances.matrices[shiftedIndex * 16 + 12] = 0.1
    data.instances.matrices[shiftedIndex * 16 + 13] = 0.1
    const plan = slicePlanCut({ renderData: data, typeNames: wallTypeNames, absoluteElevationMetres: 1.0 })
    expect(plan.elements).toHaveLength(1)
    expect(plan.elements[0]!.segments).toHaveLength(0)
    const areas = plan.elements[0]!.polygons.map(p => [signedArea(p.outer), ...p.holes.map(signedArea)])
    expect(areas).toHaveLength(2)
    expect(areas[0]![0]).toBeCloseTo(16, 5)
    expect(areas[0]![1]).toBeCloseTo(-4, 5)
    expect(areas[0]!).toHaveLength(2)
    expect(areas[1]![0]).toBeCloseTo(1, 5)
    expect(areas[1]![1]).toBeCloseTo(-0.25, 5)
    expect(areas[1]!).toHaveLength(2)
    const voidCropJitter = slicePlanCut({
      renderData: data,
      typeNames: wallTypeNames,
      absoluteElevationMetres: 1.0,
      cropEngineeringXY: [1.85, 1.85, 2.15, 2.15],
    })
    expect(voidCropJitter.elements).toHaveLength(0)
    const jitterDxf = emitPlanDxf(plan, { includeHatches: true })
    expect(jitterDxf.match(/\nLWPOLYLINE\n/g)?.length).toBe(4)
  }

  // 1b7. Depth-30 overlapping-nested DAG stays fast (O(1) ancestor lookup, no exponential recursion).
  const deepMeshes: { vertices: Float32Array; indices: Uint32Array }[] = []
  for (let d = 0; d < 30; d++) {
    const r = 100 - d * 2
    // Two overlapping squares at each depth level sharing a stitched inner hole at the next depth.
    // Put a tiny existing hole inside the outermost mesh (d=0) so existing_hole ancestorSources lookup runs at full depth 30.
    const leftOuter: (readonly [PlanPoint, PlanPoint])[] = [
      [[-r - 0.5, -r], [r - 0.5, -r]], [[r - 0.5, -r], [r - 0.5, r]],
      [[r - 0.5, r], [-r - 0.5, r]], [[-r - 0.5, r], [-r - 0.5, -r]],
    ]
    if (d === 0) leftOuter.push(...ringOf(-1, 1))
    deepMeshes.push(verticalRibbonMesh(leftOuter))
    deepMeshes.push(verticalRibbonMesh([
      [[-r + 0.5, -r], [r + 0.5, -r]], [[r + 0.5, -r], [r + 0.5, r]],
      [[r + 0.5, r], [-r + 0.5, r]], [[-r + 0.5, r], [-r + 0.5, -r]],
    ]))
    const h = r - 1
    deepMeshes.push(verticalRibbonMesh([[[-h, -h], [h, -h]], [[h, -h], [h, h]]]))
    deepMeshes.push(verticalRibbonMesh([[[h, h], [-h, h]], [[-h, h], [-h, -h]]]))
  }
  const deepT0 = performance.now()
  const deepPlan = slicePlanCut({
    renderData: makeWallRenderData(deepMeshes),
    typeNames: wallTypeNames,
    absoluteElevationMetres: 1.0,
  })
  const deepMs = performance.now() - deepT0
  expect(deepPlan.elements).toHaveLength(1)
  expect(deepPlan.elements[0]!.polygons.length).toBe(61) // 60 overlapping squares + innermost 2x2 solid inside depth-29 hole
  expect(deepMs).toBeLessThan(1000)

  // 1c. Two overlapping 4x4 watertight boxes offset by 1 m, each with its own stitched 0.5x0.5 cutout,
  //     must never nest one box into the other (in either instance order).
  const boxA = verticalRibbonMesh([[[0, 0], [4, 0]], [[4, 0], [4, 4]], [[4, 4], [0, 4]], [[0, 4], [0, 0]]])
  const boxB = verticalRibbonMesh([[[1, 0], [5, 0]], [[5, 0], [5, 4]], [[5, 4], [1, 4]], [[1, 4], [1, 0]]])
  const cutA1 = verticalRibbonMesh([[[0.25, 1.75], [0.75, 1.75]], [[0.75, 1.75], [0.75, 2.25]]])
  const cutA2 = verticalRibbonMesh([[[0.75, 2.25], [0.25, 2.25]], [[0.25, 2.25], [0.25, 1.75]]])
  const cutB1 = verticalRibbonMesh([[[4.25, 1.75], [4.75, 1.75]], [[4.75, 1.75], [4.75, 2.25]]])
  const cutB2 = verticalRibbonMesh([[[4.75, 2.25], [4.25, 2.25]], [[4.25, 2.25], [4.25, 1.75]]])
  for (const order of [
    [boxA, boxB, cutA1, cutA2, cutB1, cutB2],
    [boxB, boxA, cutB2, cutB1, cutA2, cutA1],
  ]) {
    const overlapCutData = makeWallRenderData(order)
    const overlapCutPlan = slicePlanCut({
      renderData: overlapCutData,
      typeNames: wallTypeNames,
      absoluteElevationMetres: 1.0,
    })
    expect(overlapCutPlan.elements).toHaveLength(1)
    expect(overlapCutPlan.elements[0]!.polygons).toHaveLength(2)
    expect(overlapCutPlan.elements[0]!.segments).toHaveLength(0)
    expect(overlapCutPlan.elements[0]!.polygons.map(p => [signedArea(p.outer), ...p.holes.map(signedArea)])).toEqual([
      [16, -0.25],
      [16, -0.25],
    ])

    // Cropping inside their overlap outside both cutouts must return 2 solid polygons, not 0.
    const overlapCrop = slicePlanCut({
      renderData: overlapCutData,
      typeNames: wallTypeNames,
      absoluteElevationMetres: 1.0,
      cropEngineeringXY: [1.5, 0.5, 3.5, 1.5],
    })
    expect(overlapCrop.elements).toHaveLength(1)
    expect(overlapCrop.elements[0]!.polygons).toHaveLength(2)
    expect(overlapCrop.elements[0]!.segments).toHaveLength(0)
  }

  // 2. Overlapping walls in one product emit separate filled <path> elements in SVG (never cancelling overlap).
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const runtime = await createSlopIfc({ wasmBinary })
  const overlapSnapshot = await runtime.prepareSnapshot(multiBodySource('IFCWALL', [
    { x: 1000, y: 0, w: 2000, d: 200 },
    { x: 2000, y: 0, w: 2000, d: 200 },
  ]), { worker: false, includeLevels: true, metadata: { attributes: ['GlobalId'] } })
  const overlapPlan = slicePlanCut({ ...overlapSnapshot, absoluteElevationMetres: 1.0 })
  expect(overlapPlan.elements).toHaveLength(1)
  expect(overlapPlan.elements[0]!.polygons).toHaveLength(2)
  const overlapSvg = parseXml(emitPlanSvg(overlapPlan))
  const wallGroup = descendants(overlapSvg).find(n => n.name === 'g' && n.attributes['data-layer'] === 'A-WALL-CUT')!
  const overlapPaths = descendants(wallGroup).filter(n => n.name === 'path')
  expect(overlapPaths).toHaveLength(2)
  for (const p of overlapPaths) expect(p.attributes.fill).toBe('#444444')

  // Cropping strictly inside the overlap region keeps two separately filled <path> elements.
  const croppedOverlap = slicePlanCut({
    ...overlapSnapshot,
    absoluteElevationMetres: 1.0,
    cropEngineeringXY: [1.2, -0.05, 1.8, 0.05],
  })
  expect(croppedOverlap.elements).toHaveLength(1)
  expect(croppedOverlap.elements[0]!.polygons).toHaveLength(2)
  const croppedSvg = parseXml(emitPlanSvg(croppedOverlap))
  const croppedGroup = descendants(croppedSvg).find(n => n.name === 'g' && n.attributes['data-layer'] === 'A-WALL-CUT')!
  const croppedPaths = descendants(croppedGroup).filter(n => n.name === 'path')
  expect(croppedPaths).toHaveLength(2)
  for (const p of croppedPaths) expect(p.attributes.fill).toBe('#444444')

  // 3. 130,000 disconnected cut segments in a single instance must not overflow the JS call stack.
  const segCount = 130_000
  const hugeVertices = new Float32Array(segCount * 3 * 3)
  const hugeIndices = new Uint32Array(segCount * 3)
  for (let i = 0; i < segCount; i++) {
    const x = i * 2
    const vBase = i * 9
    hugeVertices[vBase] = x; hugeVertices[vBase + 1] = 0; hugeVertices[vBase + 2] = 0
    hugeVertices[vBase + 3] = x + 1; hugeVertices[vBase + 4] = 0; hugeVertices[vBase + 5] = 0
    hugeVertices[vBase + 6] = x + 0.5; hugeVertices[vBase + 7] = 0; hugeVertices[vBase + 8] = 2
    const pBase = i * 3
    hugeIndices[pBase] = pBase; hugeIndices[pBase + 1] = pBase + 1; hugeIndices[pBase + 2] = pBase + 2
  }
  const hugePlan = slicePlanCut({
    renderData: makeWallRenderData([{ vertices: hugeVertices, indices: hugeIndices }]),
    typeNames: wallTypeNames,
    absoluteElevationMetres: 1.0,
  })
  expect(hugePlan.elements).toHaveLength(1)
  expect(hugePlan.elements[0]!.polygons).toHaveLength(0)
  expect(hugePlan.elements[0]!.segments).toHaveLength(segCount)
}, 20_000)
