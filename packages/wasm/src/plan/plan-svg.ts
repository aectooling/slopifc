import { writeXml, type XmlElement } from '../bcf/xml-tree.js'
import type { PlanPoint, PlanSegment } from './plan-loops.js'
import { planSheet, type PlanSheetOptions } from './plan-sheet.js'
import { pens, type PlanCutResult } from './plan-slicer.js'

export function emitPlanSvg(plan: PlanCutResult, options: PlanSheetOptions = {}): string {
  const sheet = planSheet(plan, options), mm = (n: number) => n.toFixed(4)
  const node = (name: string, attrs: Record<string, string | number>, children: XmlElement['children'] = []): XmlElement =>
    ({ name, namespace: '', attributes: Object.fromEntries(Object.entries(attrs).map(([k, v]) => [k, String(v)])), children })
  const content: XmlElement[] = []
  const map = (p: PlanPoint) => {
    const [x, y] = sheet.toPaper(p)
    return [mm(x), mm(sheet.height - y)]
  }
  function line([a, b]: PlanSegment, paper = false) {
    const point = (p: PlanPoint) => paper ? [mm(p[0]), mm(sheet.height - p[1])] : map(p)
    const start = point(a), end = point(b)
    return node('line', { x1: start[0]!, y1: start[1]!, x2: end[0]!, y2: end[1]! })
  }
  for (const element of plan.elements) {
    const [weight, fill] = pens[element.layer]
    const identity = { 'data-express-id': element.expressID, 'data-global-id': element.globalId, 'data-ifc-class': element.ifcClass }
    const children: XmlElement[] = []
    if (element.polygons.length) {
      const d = element.polygons.flatMap(p => [p.outer, ...p.holes]).map(ring =>
        'M ' + ring.map(p => map(p).join(' ')).join(' L ') + ' Z').join(' ')
      children.push(node('path', { d, fill, 'fill-rule': 'evenodd', ...identity }))
    }
    for (const edge of element.segments) children.push(line(edge))
    content.push(node('g', { ...identity, 'data-layer': element.layer, stroke: '#282828', 'stroke-width': weight,
      ...(element.layer === 'A-OPEN-CUT' ? { 'stroke-dasharray': '2 1' } : {}) }, children))
  }
  for (const grid of plan.grids) {
    const children = grid.segments.map(edge => line(edge))
    const group = node('g', { stroke: '#555', 'stroke-width': 0.13, 'stroke-dasharray': '4 1 0.5 1' }, children)
    const axes = [group]
    for (const p of [grid.segments[0]![0], grid.segments.at(-1)![1]]) {
      const [x, y] = map(p)
      axes.push(node('circle', { cx: x!, cy: y!, r: 3, fill: 'white', stroke: '#555', 'stroke-width': 0.13 }),
        node('text', { x: x!, y: y!, 'dominant-baseline': 'central', 'text-anchor': 'middle', 'font-size': 2.5 }, [grid.tag]))
    }
    content.push(node('g', { 'data-layer': 'A-GRID', 'data-axis-id': grid.axisExpressID }, axes))
  }
  content.push(node('g', { 'data-layer': 'A-ANNO-SYMB', stroke: '#222', 'stroke-width': 0.25 }, sheet.lines.map(s => line(s, true))))
  content.push(node('g', { 'data-layer': 'A-ANNO-TEXT', 'font-size': 3 }, sheet.labels.map(({ at, text }) =>
    node('text', { x: mm(at[0]), y: mm(sheet.height - at[1]) }, [text]))))
  const w = mm(sheet.width), h = mm(sheet.height)
  return writeXml(node('svg', { xmlns: 'http://www.w3.org/2000/svg', width: w + 'mm', height: h + 'mm', viewBox: '0 0 ' + w + ' ' + h,
    'data-slopifc-plan': 1, 'data-scale': plan.scaleDenominator, 'data-cut-elevation-m': plan.cutElevationMetres,
    'data-origin-x-m': plan.bounds[0], 'data-origin-y-m': plan.bounds[1], 'data-max-y-m': plan.bounds[3], 'data-margin-mm': sheet.margin }, content))
}
