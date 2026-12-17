import type { PlanPoint } from './plan-loops.js'
import { planSheet, type PlanSheetOptions } from './plan-sheet.js'
import { pens, type PlanCutResult, type PlanLayer } from './plan-slicer.js'

export interface PlanDxfOptions extends PlanSheetOptions {
  units?: 'engineering_m' | 'paper_mm'
  includeHatches?: boolean
}

// AC1015 strings use the legacy drawing code page with UTF-16 escapes.
function ascii(s: string) {
  return s.replace(/[\x00-\x1f\x7f]+/g, ' ').trim()
    .replace(/[^\x20-\x7e]|\\/g, c => '\\U+' + c.charCodeAt(0).toString(16).toUpperCase().padStart(4, '0'))
}

export function emitPlanDxf(plan: PlanCutResult, options: PlanDxfOptions = {}): string {
  const sheet = planSheet(plan, options), paper = options.units === 'paper_mm'
  const modelPoint = (p: PlanPoint) => paper ? sheet.toPaper(p) : p
  const paperPoint = (p: PlanPoint) => paper ? p : sheet.toWorld(p)
  const unit = paper ? 1 : 1 / sheet.factor
  const elevation = paper ? 0 : plan.cutElevationMetres
  const fixed = (v: number) => v.toFixed(6)
  type Tag = string | number | (() => string)
  const tags: Tag[] = []
  const put = (...pairs: Tag[]) => { tags.push(...pairs) }
  const section = (s: string) => put(0, 'SECTION', 2, s)
  const finish = () => put(0, 'ENDSEC')
  let next = 1
  const hex = (v: number) => v.toString(16).toUpperCase()
  function record(type: string, owner: string) {
    const h = hex(next++)
    put(0, type, 5, h, 330, owner)
    return h
  }
  const point = (code: number, [x, y]: PlanPoint) => put(code, fixed(x), code + 10, fixed(y))
  section('HEADER')
  put(9, '$ACADVER', 1, 'AC1015', 9, '$HANDSEED', 5, () => hex(next), 9, '$INSUNITS', 70, paper ? 4 : 6,
    9, '$MEASUREMENT', 70, 1, 9, '$DIMSCALE', 40, plan.scaleDenominator, 9, '$ELEVATION', 40, fixed(plan.cutElevationMetres))
  put(9, '$EXTMIN')
  point(10, paperPoint([0, 0]))
  put(30, fixed(elevation), 9, '$EXTMAX')
  point(10, paperPoint([sheet.width, sheet.height]))
  put(30, fixed(elevation))
  finish()

  section('TABLES')
  function table(name: string, count: number, entries: (row: (subclass: string) => string) => void) {
    const owner = hex(next++)
    put(0, 'TABLE', 2, name, 5, owner, 330, '0', 100, 'AcDbSymbolTable', 70, count)
    entries(subclass => {
      const h = record(name, owner)
      put(100, 'AcDbSymbolTableRecord', 100, subclass)
      return h
    })
    put(0, 'ENDTAB')
  }
  table('VPORT', 1, row => {
    row('AcDbViewportTableRecord')
    put(2, '*Active', 70, 0, 10, 0, 20, 0, 11, 1, 21, 1)
    point(12, paperPoint([sheet.width / 2, sheet.height / 2]))
    put(16, 0, 26, 0, 36, 1, 40, fixed(sheet.height * unit), 41, sheet.width / sheet.height)
  })
  const patterns: Record<string, number[]> = { BYBLOCK: [], BYLAYER: [], CONTINUOUS: [], DASHED: [2, -1], DASHDOT: [4, -1, 0.5, -1] }
  table('LTYPE', 5, row => {
    for (const [name, lengths] of Object.entries(patterns)) {
      row('AcDbLinetypeTableRecord')
      put(2, name, 70, 0, 3, name, 72, 65, 73, lengths.length, 40, fixed(lengths.reduce((n, v) => n + Math.abs(v), 0) * unit))
      for (const v of lengths) put(49, fixed(v * unit), 74, 0)
    }
  })
  const layers = Object.keys(pens) as PlanLayer[]
  table('LAYER', layers.length + 1, row => {
    for (const name of ['0' as const, ...layers]) {
      row('AcDbLayerTableRecord')
      const [weight, , color] = name === '0' ? [0.25, '', 7] as const : pens[name]
      const lineType = name === 'A-GRID' ? 'DASHDOT' : name === 'A-OPEN-CUT' ? 'DASHED' : 'CONTINUOUS'
      put(2, name, 70, 0, 62, color, 6, lineType, 370, Math.round(weight * 100), 390, () => normalStyle)
    }
  })
  table('STYLE', 1, row => {
    row('AcDbTextStyleTableRecord')
    put(2, 'STANDARD', 70, 0, 40, 0, 41, 1, 50, 0, 71, 0, 42, 2.5, 3, 'txt', 4, '')
  })
  const spaces = ['Model', 'Layout1'].map((name, i) => ({
    name, block: i === 0 ? '*Model_Space' : '*Paper_Space', record: '', layout: '',
  }))
  table('BLOCK_RECORD', 2, row => {
    for (const space of spaces) {
      space.record = row('AcDbBlockTableRecord')
      put(2, space.block, 340, () => space.layout)
    }
  })
  finish()
  section('BLOCKS')
  for (const space of spaces) {
    record('BLOCK', space.record)
    put(100, 'AcDbEntity', 8, '0', 100, 'AcDbBlockBegin', 2, space.block, 70, 0, 10, 0, 20, 0, 30, 0, 3, space.block, 1, '')
    record('ENDBLK', space.record)
    put(100, 'AcDbEntity', 8, '0', 100, 'AcDbBlockEnd')
  }
  finish()
  section('ENTITIES')
  function entity(type: string, layer: PlanLayer, subclass: string, linetype?: string) {
    record(type, spaces[0]!.record)
    put(100, 'AcDbEntity', 8, layer)
    if (linetype) put(6, linetype)
    put(100, subclass)
  }
  function line(a: PlanPoint, b: PlanPoint, layer: PlanLayer) {
    entity('LINE', layer, 'AcDbLine')
    point(10, a)
    put(30, fixed(elevation))
    point(11, b)
    put(31, fixed(elevation))
  }
  function label(p: PlanPoint, text: string, layer: PlanLayer, height: number, center = false) {
    entity('TEXT', layer, 'AcDbText')
    point(10, p)
    put(30, fixed(elevation), 40, fixed(height * unit), 1, ascii(text))
    if (center) {
      put(72, 1)
      point(11, p)
      put(31, fixed(elevation))
    }
    put(100, 'AcDbText', 73, center ? 2 : 0)
  }
  for (const element of plan.elements) {
    for (const polygon of element.polygons) {
      const rings = [polygon.outer, ...polygon.holes].map(r => r.map(modelPoint))
      for (const ring of rings) {
        entity('LWPOLYLINE', element.layer, 'AcDbPolyline')
        put(90, ring.length, 70, 1, 38, fixed(elevation))
        for (const p of ring) point(10, p)
      }
      if (options.includeHatches && ['A-WALL-CUT', 'A-COLS-CUT'].includes(element.layer)) {
        entity('HATCH', element.layer, 'AcDbHatch')
        put(10, 0, 20, 0, 30, fixed(elevation), 210, 0, 220, 0, 230, 1, 2, 'SOLID', 70, 1, 71, 0, 91, rings.length)
        for (const [i, ring] of rings.entries()) {
          put(92, i === 0 ? 3 : 2, 72, 0, 73, 1, 93, ring.length)
          for (const p of ring) point(10, p)
          put(97, 0)
        }
        put(75, 0, 76, 1, 98, 0)
      }
    }
    for (const [a, b] of element.segments) line(modelPoint(a), modelPoint(b), element.layer)
  }
  for (const grid of plan.grids) {
    for (const [a, b] of grid.segments) line(modelPoint(a), modelPoint(b), 'A-GRID')
    for (const p of [grid.segments[0]![0], grid.segments.at(-1)![1]].map(modelPoint)) {
      entity('CIRCLE', 'A-GRID', 'AcDbCircle', 'CONTINUOUS')
      point(10, p)
      put(30, fixed(elevation), 40, fixed(3 * unit))
      label(p, grid.tag, 'A-GRID', 2.5, true)
    }
  }
  for (const [a, b] of sheet.lines) line(paperPoint(a), paperPoint(b), 'A-ANNO-SYMB')
  for (const { at, text } of sheet.labels) label(paperPoint(at), text, 'A-ANNO-TEXT', 3)
  finish()
  section('OBJECTS')
  const root = record('DICTIONARY', '0')
  put(100, 'AcDbDictionary', 281, 1, 3, 'ACAD_GROUP', 350, () => group, 3, 'ACAD_LAYOUT', 350, () => layouts)
  put(3, 'ACAD_PLOTSTYLENAME', 350, () => plotStyles)
  const group = record('DICTIONARY', root)
  put(100, 'AcDbDictionary', 281, 1)
  const layouts = record('DICTIONARY', root)
  put(100, 'AcDbDictionary', 281, 1)
  for (const space of spaces) put(3, space.name, 350, () => space.layout)
  for (const [i, space] of spaces.entries()) {
    space.layout = record('LAYOUT', layouts)
    put(100, 'AcDbPlotSettings', 70, i === 0 ? 1024 : 0, 100, 'AcDbLayout', 1, space.name, 70, 1, 71, i, 330, space.record)
  }
  const plotStyles = record('ACDBDICTIONARYWDFLT', root)
  put(100, 'AcDbDictionary', 281, 1, 3, 'Normal', 350, () => normalStyle, 100, 'AcDbDictionaryWithDefault', 340, () => normalStyle)
  const normalStyle = record('ACDBPLACEHOLDER', plotStyles)
  finish()
  put(0, 'EOF')
  return tags.map(v => typeof v === 'function' ? v() : v).join('\n') + '\n'
}
