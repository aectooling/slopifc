// Regenerate with node scripts/generate-sample.mjs (or pass --check).
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readFileSync, writeFileSync } from 'node:fs'

const rows = []
const guids = new Set()
const list = values => '(' + values.join(',') + ')'
const quote = value => "'" + value.replaceAll("'", "''").replace(/[^\x20-\x7e]/g,
  c => '\\X2\\' + c.charCodeAt(0).toString(16).toUpperCase().padStart(4, '0') + '\\X0\\') + "'"
function real(value) {
  const rounded = Number(value.toFixed(6))
  return Number.isInteger(rounded) ? rounded + '.' : String(rounded)
}
function add(entity, ...args) {
  const ref = '#' + (rows.length + 1)
  rows.push(ref + '=IFC' + entity.toUpperCase() + list(args) + ';')
  return ref
}
// Reuse identical geometric values across mullions, panes, columns and roof seams.
const shared = new Map()
function sharedValue(entity, ...args) {
  const key = entity + list(args)
  if (!shared.has(key)) shared.set(key, add(entity, ...args))
  return shared.get(key)
}
function root(entity, key, name, ...args) {
  const bytes = createHash('sha256').update('slopifc/mill-studio/v1/' + key).digest()
  let n = BigInt('0x' + bytes.subarray(0, 16).toString('hex'))
  let guid = ''
  for (let i = 0; i < 22; i++, n >>= 6n) {
    guid = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$'[Number(n & 63n)] + guid
  }
  assert(!guids.has(guid), 'Duplicate root key ' + key)
  guids.add(guid)
  return add(entity, quote(guid), '$', name ? quote(name) : '$', '$', ...args)
}
const point = xyz => sharedValue('CartesianPoint', list(xyz.map(real)))
const direction = xyz => add('Direction', list(xyz.map(real)))
const up = direction([0, 0, 1]), east = direction([1, 0, 0])
const north = direction([0, 1, 0]), south = direction([0, -1, 0])
const origin = point([0, 0, 0])
const identity = sharedValue('Axis2Placement3D', origin, up, east)
function axis(xyz, normal = up, xAxis = east) {
  return sharedValue('Axis2Placement3D', point(xyz), normal, xAxis)
}
function place(parent, xyz, xAxis = east) {
  return add('LocalPlacement', parent, xyz ? axis(xyz, up, xAxis) : identity)
}
const context = add('GeometricRepresentationContext', '$', "'Model'", 3, '1.E-5', identity, direction([0, 1]))
const bodyContext = add('GeometricRepresentationSubContext', "'Body'", "'Model'", '*', '*', '*', '*', context, '$', '.MODEL_VIEW.', '$')
const units = add('UnitAssignment', list([
  ['LENGTHUNIT', 'METRE'], ['AREAUNIT', 'SQUARE_METRE'],
  ['VOLUMEUNIT', 'CUBIC_METRE'], ['PLANEANGLEUNIT', 'RADIAN'],
].map(([kind, unit]) => add('SIUnit', '*', '.' + kind + '.', '$', '.' + unit + '.'))))
const styles = {}
for (const [name, r, g, b, transparency] of [
  ['Wall concrete', .83, .83, .81, 0], ['Slab concrete', .75, .75, .73, 0],
  ['Frame concrete', .66, .66, .64, 0], ['Graphite steel', .17, .17, .16, 0],
  ['Clear glazing', .76, .83, .86, .78], ['Zinc', .65, .65, .63, 0],
  ['Galvanized steel', .49, .51, .51, 0],
]) {
  const rgb = add('ColourRgb', '$', real(r), real(g), real(b))
  const rendering = add('SurfaceStyleRendering', rgb, real(transparency), '$', '$', '$', '$', '$', '$', '.NOTDEFINED.')
  styles[name] = add('SurfaceStyle', quote(name), '.BOTH.', list([rendering]))
}
const solids = new Map()
function sweep(profile, frame, depth, style) {
  const key = [profile, frame, real(depth), style].join('/')
  if (solids.has(key)) return solids.get(key)
  const solid = add('ExtrudedAreaSolid', profile, frame, up, real(depth))
  solids.set(key, solid)
  if (style) add('StyledItem', solid, list([styles[style]]), '$')
  return solid
}
const rectangle = (width, height) => sharedValue('RectangleProfileDef', '.AREA.', '$', '$', real(width), real(height))
// All boxes are expressed by their face coordinates in the local product frame.
function box(x0, x1, y0, y1, z0, z1, style) {
  return sweep(rectangle(x1 - x0, y1 - y0), axis([(x0+x1)/2, (y0+y1)/2, z0]), z1-z0, style)
}
// In an elevation sweep the profile's Y axis is vertical and its normal points south.
function elevation(width, thickness, bottom, top, style) {
  return sweep(rectangle(width, top-bottom), axis([0, thickness/2, (top+bottom)/2], south), thickness, style)
}
function ring(vertices) {
  const refs = vertices.map(point)
  return add('Polyline', list([...refs, refs[0]]))
}
const rep = (items, kind) => sharedValue('ShapeRepresentation', bodyContext, "'Body'", quote(kind), list(items))
const body = (items, kind = 'SweptSolid') => sharedValue('ProductDefinitionShape', '$', '$', list([rep(items, kind)]))
const mapTarget = add('CartesianTransformationOperator3D', '$', '$', origin, '$', '$')

const project = root('Project', 'project', 'Mill Studio', '$', '$', '$', list([context]), units)
const sitePlace = place('$'), buildingPlace = place(sitePlace)
const site = root('Site', 'site', 'Studio site', '$', sitePlace, '$', '$', '.ELEMENT.', '$', '$', '$', '$', '$')
const building = root('Building', 'building', 'Mill Studio', '$', buildingPlace, '$', '$', '.ELEMENT.', '$', '$', '$')
const levels = [['Ground floor', 0], ['First floor', 4.2], ['Mezzanine', 7.8], ['Roof', 11.4]].map(([label, z]) => {
  const placement = place(buildingPlace, [0, 0, z])
  const level = root('BuildingStorey', 'level/' + label, label, '$', placement, '$', '$', '.ELEMENT.', real(z))
  return { label, z, level, placement, products: [], spaces: [] }
})
function aggregate(key, parent, children) {
  root('RelAggregates', 'aggregate/' + key, null, parent, list(children))
}
aggregate('project', project, [site])
aggregate('site', site, [building])
aggregate('building', building, levels.map(l => l.level))
function gridAxis(tag, start, end) {
  return add('GridAxis', quote(tag), add('Polyline', list([point(start), point(end)])), '.T.')
}
const gridX = [-11.9, -6, 0, 6, 11.9], gridY = [-5.85, 0, 5.85]
const uAxes = gridX.map((x, i) => gridAxis('ABCDE'[i], [x, -7.5], [x, 7.5]))
const vAxes = gridY.map((y, i) => gridAxis(String(i+1), [-13.5, y], [16.5, y]))
levels[0].products.push(root('Grid', 'grid', 'Studio grid', '$', place(levels[0].placement), '$', list(uAxes), list(vAxes), '$', '.RECTANGULAR.'))

const materials = {}
for (const name of ['Cast concrete', 'Graphite steel', 'Clear glazing', 'Zinc', 'Galvanized steel']) {
  materials[name] = add('Material', quote(name), '$', '$')
}
materials['Steel and glazing'] = add('MaterialConstituentSet', "'Steel and glazing'", '$', list([
  ['Frame', 'Graphite steel'], ['Glazing', 'Clear glazing'],
].map(([name, material]) => add('MaterialConstituent', quote(name), '$', materials[material], '$', '$'))))

function propertySet(key, setName, values) {
  const properties = Object.entries(values).map(([name, value]) => {
    let scalar
    if (typeof value === 'boolean') scalar = 'IFCBOOLEAN(' + (value ? '.T.' : '.F.') + ')'
    else if (typeof value === 'string') scalar = 'IFCLABEL(' + quote(value) + ')'
    else scalar = 'IFC' + value[0] + '(' + value[1] + ')'
    return add('PropertySingleValue', quote(name), '$', scalar, '$')
  })
  return root('PropertySet', 'pset/' + key, setName, list(properties))
}
const types = {}
const concrete = 'Cast concrete', steel = 'Graphite steel', glazing = 'Clear glazing'
const facadeProps = { IsExternal: true, LoadBearing: true, FireRating: 'REI 60' }
const structureProps = { LoadBearing: true, IsExternal: false, FireRating: 'R 90' }
const exterior = { IsExternal: true }

// Associate the nominal build-up with each wall/slab type so it can be inspected in IFC.
for (const mm of [250, 300]) {
  const name = mm + ' mm concrete'
  const layer = add('MaterialLayer', materials[concrete], real(mm/1000), '$', quote(concrete), '$', '$', '$')
  materials[name] = add('MaterialLayerSet', list([layer]), quote(name), '$')
}
function defineType(key, entity, name, predefined, material, props, map, tail = []) {
  const psetName = 'Pset_' + entity + (entity === 'UnitaryEquipment' ? 'TypeCommon' : 'Common')
  const sets = props ? list([propertySet('type/' + key, psetName, props)]) : '$'
  // A role outside the IFC4 enumeration is USERDEFINED, named by ElementType and ObjectType.
  const [, userDefined] = predefined.match(/^USERDEFINED:(.+)$/) ?? []
  const enumeration = userDefined ? '.USERDEFINED.' : '.' + predefined + '.'
  const objectType = userDefined ? quote(userDefined) : '$'
  const ref = root(entity + 'Type', 'type/' + key, name, '$', sets, map ? list([map]) : '$', '$', objectType, enumeration, ...tail)
  types[key] = { ref, entity, name, material, enumeration, objectType, members: [], map }
}
for (const args of [
  ['facade', 'Wall', 'W300 Concrete facade', 'STANDARD', '300 mm concrete', facadeProps],
  ['gable', 'Wall', 'W300 Concrete gable', 'STANDARD', '300 mm concrete', facadeProps],
  ['core', 'Wall', 'W250 Concrete core wall', 'STANDARD', '250 mm concrete', { ...facadeProps, FireRating: 'REI 120' }],
  ['parapet', 'Wall', 'P250 Concrete parapet', 'PARAPET', '250 mm concrete', { IsExternal: true, LoadBearing: false, FireRating: 'REI 30' }],
  ['floor', 'Slab', 'S300 Concrete floor', 'FLOOR', '300 mm concrete', { IsExternal: false, LoadBearing: true }],
  ['ground', 'Slab', 'S300 Ground slab', 'BASESLAB', '300 mm concrete', { IsExternal: true, LoadBearing: true }],
  ['landing', 'Slab', 'S250 Stair landing', 'LANDING', '250 mm concrete', { IsExternal: false, LoadBearing: true }],
  ['roofSlab', 'Slab', 'S300 Concrete roof slab', 'ROOF', '300 mm concrete', { IsExternal: true, LoadBearing: true }],
  ['coreLid', 'Slab', 'S250 Core roof slab', 'ROOF', '250 mm concrete', { IsExternal: true, LoadBearing: true }],
  ['column', 'Column', 'C400 Concrete column', 'COLUMN', concrete, structureProps],
  ['beam', 'Beam', 'B400x600 Concrete beam', 'BEAM', concrete, structureProps],
  ['edge', 'Beam', 'B300x850 Concrete edge beam', 'BEAM', concrete, structureProps],
  ['spine', 'Beam', 'B300x700 Concrete spine girder', 'BEAM', concrete, structureProps],
  ['valley', 'Beam', 'B300x500 Concrete valley beam', 'BEAM', concrete, structureProps],
  ['door', 'Door', 'D1000 Steel swing door', 'DOOR', steel, null, null, ['.SINGLE_SWING_LEFT.', '.F.', '$']],
  ['entrance', 'Door', 'D1100 Steel swing door', 'DOOR', steel, null, null, ['.SINGLE_SWING_LEFT.', '.F.', '$']],
  ['mullion', 'Member', 'Curtain wall mullion', 'MULLION', steel],
  ['transom', 'Member', 'Curtain wall transom', 'USERDEFINED:TRANSOM', steel],
  ['stair', 'Stair', 'ST1200 Dog-leg concrete stair', 'HALF_TURN_STAIR', concrete],
  ['flight', 'StairFlight', 'ST1200 Straight flight', 'STRAIGHT', concrete],
  ['guard', 'Railing', 'R1100 Glass balustrade', 'BALUSTRADE', 'Steel and glazing', { Height: ['POSITIVELENGTHMEASURE', '1.1'] }],
  ['shopfront', 'CurtainWall', 'CW Shopfront glazing', 'NOTDEFINED', 'Steel and glazing', exterior],
  ['studio', 'CurtainWall', 'CW Studio curtain wall', 'NOTDEFINED', 'Steel and glazing', exterior],
  ['stairGlazing', 'CurtainWall', 'CW Stair glazing', 'NOTDEFINED', 'Steel and glazing', exterior],
  ['rooflight', 'CurtainWall', 'CW Rooflight glazing', 'NOTDEFINED', 'Steel and glazing', exterior],
  ['pane', 'Plate', 'Insulating glass panel', 'CURTAIN_PANEL', glazing, exterior],
  ['roof', 'Roof', 'RF Zinc standing seam', 'SHED_ROOF', 'Zinc', exterior],
  ['ahu', 'UnitaryEquipment', 'Packaged air handling unit', 'AIRHANDLER', 'Galvanized steel', { Reference: ['IDENTIFIER', "'AHU-01'"] }],
]) defineType(...args)

const measurements = []
function occurrence(level, kind, name, placement, shape, quantities, extra, children) {
  const { entity, enumeration, objectType, members } = types[kind]
  const key = level.label + '/' + name
  const ref = root(entity, 'product/' + key, name, objectType, placement, shape, '$', ...(extra ?? [enumeration]))
  members.push(ref)
  const siblings = children ?? level.products
  siblings.push(ref)
  if (quantities) measurements.push({ entity, ref, quantities })
  return ref
}

function properties(ref, name, setName, values) {
  const set = propertySet(name, setName, values)
  root('RelDefinesByProperties', 'properties/' + name, null, list([ref]), set)
}
function opening(host, name, placement, solid) {
  const ref = root('OpeningElement', 'opening/' + name, name, '$', placement, body([solid]), '$', '.OPENING.')
  root('RelVoidsElement', 'void/' + name, null, host, ref)
  return ref
}

// Wall-local X follows the run. Openings and fills inherit the host orientation.
function windowType(width, height, lights) {
  const key = 'window/' + [width, height, lights].map(real).join('/')
  if (types[key]) return key
  const parts = [], left = -width/2, right = width/2, bar = .055
  for (let i = 0; i <= lights; i++) {
    const x = left + bar/2 + (width-bar)*i/lights
    parts.push(box(x-bar/2, x+bar/2, -.05, .05, 0, height, steel))
    if (i === lights) break
    const a = x+bar/2, b = x + (width-bar)/lights - bar/2
    for (const z of [0, height-bar]) parts.push(box(a, b, -.05, .05, z, z+bar, steel))
    parts.push(box(a, b, -.012, .012, bar, height-bar, glazing))
  }
  const map = add('RepresentationMap', identity, rep(parts, 'SweptSolid'))
  defineType(key, 'Window', 'WF' + lights + ' Fixed glazing ' + width + ' × ' + height + ' m',
    'WINDOW', 'Steel and glazing', exterior, map, ['.NOTDEFINED.', '.F.', '$'])
  return key
}
function wall(level, face, kind, side, fixed, a, b, bottom, top, fill) {
  const name = types[kind].name + ' · ' + face
  const thickness = kind === 'facade' ? .30 : .25
  const mid = (a+b)/2, width = b-a, height = top-bottom
  const frame = place(level.placement, side ? [fixed, mid, bottom] : [mid, fixed, bottom], side ? north : east)
  // Allow a 5 mm installation joint at each door jamb and above its head.
  const jamb = fill && !fill.lights ? .005 : 0
  const clearWidth = fill ? fill.width+2*jamb : 0, clearHeight = fill ? fill.height+jamb : 0
  const gross = width*height, area = clearWidth*clearHeight
  const host = occurrence(level, kind, name, frame, body([elevation(width, thickness, 0, height, 'Wall concrete')]), {
    Length: width, Width: thickness, Height: height, GrossSideArea: gross, NetSideArea: gross-area, GrossVolume: gross*thickness,
  })
  if (!fill) return
  const { width: w, height: h, center, sill, lights } = fill
  const key = level.label + '/' + name
  const fillName = (lights ? 'Fixed window · ' : 'Steel door · ') + face
  const voidPlace = place(frame, [center-mid, 0, sill])
  const cut = opening(host, key + ' opening', voidPlace, elevation(clearWidth, thickness+.04, lights ? 0 : -.02, clearHeight))
  const dims = { Width: w, Height: h, Area: w*h }
  let product
  if (lights) {
    const type = windowType(w, h, lights)
    product = occurrence(level, type, fillName, place(voidPlace),
      body([add('MappedItem', types[type].map, mapTarget)], 'MappedRepresentation'), dims,
      [real(h), real(w), '.WINDOW.', '.NOTDEFINED.', '$'])
  } else {
    const parts = [box(-w/2+.04, w/2-.04, -.027, .027, .01, h-.04, steel)]
    for (const x of [-w/2, w/2-.04]) parts.push(box(x, x+.04, -.06, .06, 0, h-.04, steel))
    parts.push(box(-w/2, w/2, -.06, .06, h-.04, h, steel))
    product = occurrence(level, w === 1.1 ? 'entrance' : 'door', fillName, place(voidPlace), body(parts), dims,
      [real(h), real(w), '.DOOR.', '.SINGLE_SWING_LEFT.', '$'])
    properties(product, key, 'Pset_DoorCommon', { IsExternal: fill.external, FireRating: 'EI 30' })
  }
  root('RelFillsElement', 'fills/' + key, null, cut, product)
}
const windowFill = (center, sill, width, height, lights) => ({ center, sill, width, height, lights })
const doorFill = (center, width = 1, height = 2.2, external = false) => ({ center, sill: 0, width, height, external })

// Continuous sill and head cap the mullions. Intermediate transoms fit between
// mullions. For rooflights the head's upper face follows the zinc underside.
function curtain(level, kind, name, side, fixed, a, b, bays, heights, rake = 0) {
  const frame = place(level.placement, side ? [fixed, a, 0] : [a, fixed, 0], side ? north : east)
  const width = b-a, bottom = heights[0], top = heights.at(-1)
  const bar = .07, halfDepth = .08, pitch = (width-bar)/bays, clear = pitch-bar
  const sillTop = bottom+bar, headBase = top-rake*halfDepth-bar
  const parent = occurrence(level, kind, name, frame, '$', { Length: width, Height: top-bottom, GrossSideArea: width*(top-bottom) })
  const children = []
  function part(kind, label, position, items) {
    occurrence(level, kind, name + ' · ' + label, position, body(items), null, null, children)
  }
  const atStart = place(frame)
  part('transom', 'Sill', atStart, [box(0, width, -halfDepth, halfDepth, bottom, sillTop, steel)])
  const head = rake ? sweep(profile([[-halfDepth, headBase], [halfDepth, headBase],
    [halfDepth, top-rake*halfDepth], [-halfDepth, top+rake*halfDepth]]),
    axis([0, 0, 0], east, north), width, steel) : box(0, width, -halfDepth, halfDepth, headBase, top, steel)
  part('transom', 'Head', atStart, [head])
  const middle = heights.slice(1, -1)
  for (let i = 0; i <= bays; i++) {
    const position = i === 0 ? atStart : place(frame, [pitch*i, 0, 0])
    part('mullion', 'M' + (i+1), position, [box(0, bar, -halfDepth, halfDepth, sillTop, headBase, steel)])
    if (i === bays) break
    const panes = []
    let low = sillTop
    for (const [j, z] of middle.entries()) {
      panes.push(box(bar, bar+clear, -.012, .012, low, z-bar/2, glazing))
      part('transom', 'T' + (i+1) + '.' + (j+1), position, [box(bar, bar+clear, -.06, .06, z-bar/2, z+bar/2, steel)])
      low = z+bar/2
    }
    panes.push(box(bar, bar+clear, -.012, .012, low, headBase, glazing))
    part('pane', 'Panel ' + (i+1), position, panes)
  }
  aggregate(level.label + '/' + name, parent, children)
}

function slab(level, kind, name, x0, x1, y0, y1, top, depth) {
  const area = (x1-x0)*(y1-y0)
  occurrence(level, kind, name, place(level.placement, [x0, y0, top-depth]),
    body([box(0, x1-x0, 0, y1-y0, 0, depth, 'Slab concrete')]),
    { Width: depth, GrossArea: area, NetArea: area, GrossVolume: area*depth, NetVolume: area*depth })
}
function beam(level, kind, name, x0, x1, y0, y1, z0, z1) {
  const length = Math.max(x1-x0, y1-y0), area = Math.min(x1-x0, y1-y0)*(z1-z0)
  occurrence(level, kind, name, place(level.placement, [x0, y0, z0]),
    body([box(0, x1-x0, 0, y1-y0, 0, z1-z0, 'Frame concrete')]), { Length: length, CrossSectionArea: area, GrossVolume: area*length })
}
function space(level, code, title, x0, x1, y0, y1, height) {
  const frame = place(level.placement, [x0, y0, 0])
  const ref = root('Space', 'room/' + code, code, '$', frame, body([box(0, x1-x0, 0, y1-y0, 0, height)]),
    quote(title), '.ELEMENT.', '.INTERNAL.', '$')
  level.spaces.push(ref)
  const area = (x1-x0)*(y1-y0)
  properties(ref, code, 'Pset_SpaceCommon', { NetPlannedArea: ['AREAMEASURE', real(area)] })
  measurements.push({ ref, entity: 'Space', quantities: { GrossFloorArea: area } })
}

const [ground, first, mezz, roof] = levels
slab(ground, 'ground', 'Ground slab', -12.6, 12.6, -6.6, 6.6, 0, .3)
slab(first, 'floor', 'First floor slab', -12.5, 12.45, -6.45, 6.45, 0, .3)
slab(mezz, 'floor', 'Mezzanine slab', 0, 12.45, -6.45, 6.45, 0, .3)
slab(roof, 'roofSlab', 'Roof slab', -.2, 12.45, -6.45, 6.45, 0, .3)

for (const level of [ground, first, mezz]) {
  for (const [i, x] of gridX.entries()) {
    if (level === mezz && x < 0) continue
    for (const [j, y] of gridY.entries()) {
      let height = level === ground ? 3.9 : 3.3
      if (level === first && x < 0) height = x === -6 && y === 0 ? 6.5 : 6.9
      if (level === first && (x === 0 || x === 6)) height = 2.7 // underside of the mezzanine beams
      occurrence(level, 'column', 'C400 Concrete column · ' + 'ABCDE'[i] + (j+1), place(level.placement, [x, y, 0]),
        body([box(-.2, .2, -.2, .2, 0, height, 'Frame concrete')]), { Length: height, CrossSectionArea: .16, GrossVolume: .16*height })
    }
  }
}
wall(ground, 'North A–C', 'facade', false, 6.25, -12.45, 0, 0, 3.9, doorFill(-9.05, 1.1, 2.2, true))
wall(ground, 'North C–E', 'facade', false, 6.25, 0, 12.45, 0, 3.9, windowFill(6, 2.4, 7.6, .9, 4))
wall(ground, 'West', 'facade', true, -12.30, -3.38, 6.1, 0, 3.9)
wall(ground, 'East', 'facade', true, 12.30, -3.38, 6.1, 0, 3.9, doorFill(-2))
curtain(ground, 'shopfront', 'Shopfront glazing · South', false, -3.3, -12.15, 12.15, 12, [0, 2.8, 3.9])
space(ground, 'G01', 'Shop', -12.15, 12.15, -3.21, 6.1, 3.9)

for (const level of [first, mezz]) {
  for (const [span, a, b, center] of [['C–D', 0, 6.225, 3.1], ['D–E', 6.225, 12.45, 9.35]]) {
    wall(level, 'South ' + span, 'facade', false, -6.25, a, b, 0, 3.3, windowFill(center, .95, 2.8, 1.6, 2))
    wall(level, 'North ' + span, 'facade', false, 6.25, a, b, 0, 3.3, windowFill(center, 1.4, 3.8, 1.2, 3))
  }
  wall(level, 'East 1–2', 'facade', true, 12.30, -6.1, -2.95, 0, 3.3, windowFill(-4.5, .6, .9, 2.2, 1))
  wall(level, 'East 2', 'facade', true, 12.30, -2.95, 2.95, 0, 3.3, doorFill(-2))
  wall(level, 'East 2–3', 'facade', true, 12.30, 2.95, 6.1, 0, 3.3, windowFill(4.5, .6, .9, 2.2, 1))
}
wall(first, 'North A–B', 'facade', false, 6.25, -12.45, -6.225, 0, 6.9, windowFill(-9.3, 3.9, 3.8, 2, 3))
wall(first, 'North B–C', 'facade', false, 6.25, -6.225, 0, 0, 6.9, windowFill(-3.1, 3.9, 3.8, 2, 3))
wall(first, 'West', 'facade', true, -12.30, -6.2, 6.1, 0, 6.9, windowFill(0, 1.1, 5.2, 4, 3))
curtain(first, 'studio', 'Studio curtain wall · South', false, -6.30, -12.45, 0, 6, [0, 2.3, 4.6, 6.9])
for (const [tag, x] of [['C', 0], ['D', 6]]) beam(first, 'beam', 'Beam ' + tag + ' 1–3', x-.2, x+.2, -6.1, 6.1, 2.7, 3.3)
occurrence(mezz, 'guard', 'Mezzanine balustrade', place(mezz.placement),
  body([[-5.65, -.2], [.2, 5.65]].flatMap(([a, b]) =>
    [box(.025, .045, a, b, 0, 1.04, glazing), box(0, .07, a, b, 1.04, 1.1, steel)])), { Length: 10.9 })
space(first, 'F01', 'Studio', -12.15, 0, -6.2, 6.1, 6.9)
space(first, 'F02', 'Workroom', 0, 12.15, -6.1, 6.1, 3.3)
space(mezz, 'M01', 'Mezzanine', .07, 12.15, -6.1, 6.1, 3.3)

// Roof profiles lie in X/Z and extrude from north to south.
function profile(vertices) {
  return add('ArbitraryClosedProfileDef', '.AREA.', '$', ring(vertices))
}
beam(roof, 'edge', 'Edge beam · South', -12.5, -.2, -6.45, -5.6, -.3, 0)
beam(roof, 'edge', 'Edge beam · North', -12.5, -.2, 5.6, 6.45, -.3, 0)
beam(roof, 'edge', 'Edge beam · West', -12.5, -11.65, -5.6, 5.6, -.3, 0)
beam(roof, 'spine', 'Spine girder', -11.65, -.2, -.15, .15, -.7, 0)
for (const [i, end] of [-8.4, -4.3, -.2].entries()) {
  // Support the full sill width, with each half framing into the spine.
  for (const [side, a, b] of [['South', -5.6, -.15], ['North', .15, 5.6]]) {
    beam(roof, 'valley', 'Valley beam ' + (i+1) + ' ' + side, end-.30, end, a, b, -.5, 0)
  }
}

const slope = profile([[0, 0], [4.35, 2.05], [4.35, 2.27], [0, .22]])
const seam = profile([[0, .22], [4.35, 2.27], [4.35, 2.32], [0, .27]])
const gable = profile([[0, 0], [4.1, 0], [4.1, 1.93]])
for (let i = 0; i < 3; i++) {
  const x = -12.5 + 4.1*i, n = i+1
  const panels = [sweep(slope, axis([0, 6.6, 0], south), 13.2, 'Zinc')]
  for (let j = 0; j < 22; j++) panels.push(sweep(seam, axis([0, 6.32-.6*j, 0], south), .04, 'Zinc'))
  occurrence(roof, 'roof', 'Sawtooth roof ' + n, place(roof.placement, [x, 0, 0]), body(panels),
    { GrossArea: Math.hypot(4.35, 2.05)*13.2, ProjectedArea: 4.35*13.2 })
  for (const [face, y] of [['North', 6.4], ['South', -6.1]]) {
    occurrence(roof, 'gable', 'W300 Concrete gable · ' + face + ' ' + n, place(roof.placement, [x, y, 0]),
      body([sweep(gable, axis([0, 0, 0], south), .3, 'Wall concrete')]), { GrossSideArea: 4.1*1.93/2 })
  }
  const rake = 2.05/4.35, centre = 4.1-.08
  curtain(roof, 'rooflight', 'Rooflight glazing ' + n, true, x+centre, -6.1, 6.1, 6, [0, centre*rake], rake)
}
for (const [face, side, fixed, a, b] of [
  ['South', false, -6.275, -.2, 12.45], ['North', false, 6.275, -.2, 12.45],
  ['East 1–2', true, 12.325, -6.15, -2.95], ['East 2–3', true, 12.325, 2.95, 6.15],
]) wall(roof, face, 'parapet', side, fixed, a, b, 0, .8)
const flue = add('CircleProfileDef', '.AREA.', '$', '$', real(.22))
occurrence(roof, 'ahu', 'AHU-01 Air handling unit', place(roof.placement, [4.6, 1.4, 0]),
  body([box(0, 4.6, 0, 2.6, 0, .15, 'Galvanized steel'), box(.2, 4.4, .2, 2.4, .15, 1.6, 'Galvanized steel'),
    sweep(flue, axis([3.7, 1.3, 1.6]), 1.3, 'Galvanized steel')]))

// East stair core. Each stair owns its intermediate landing and two straight
// flights. The arrival landing belongs to the storey it serves.
slab(ground, 'ground', 'Core base slab', 12.6, 15.6, -3.1, 3.1, 0, .3)
for (const [face, y] of [['South', -2.825], ['North', 2.825]]) {
  wall(ground, face, 'core', false, y, 12.45, 15.45, 0, 13.9)
}
curtain(ground, 'stairGlazing', 'Stair glazing · East', true, 15.16, -2.7, 2.7, 4, [0, 2.1, 4.2, 6, 7.8, 9.6, 11.4, 13.9])
for (const [i, code] of ['G02', 'F03', 'M02'].entries()) {
  const level = levels[i], next = levels[i+1], rise = (next.z-level.z)/2
  const risers = Math.round(rise/.18), treads = risers-1, tread = .27, run = treads*tread
  const frame = place(level.placement, [12.45, -1.5, 0])
  const name = 'Stair · ' + level.label + ' to ' + next.label
  const parent = occurrence(level, 'stair', name, frame, '$')
  const children = [], vertices = [[0, 0]]
  occurrence(level, 'landing', name + ' · Half landing', place(frame),
    body([box(0, 2.6, run, 4.2, rise-.25, rise, 'Frame concrete')]), null, null, children)
  for (let j = 0; j < treads; j++) vertices.push([j*tread, (j+1)*rise/risers], [(j+1)*tread, (j+1)*rise/risers])
  vertices.push([run, rise-rise/risers-.2], [.2*tread*risers/rise, 0])
  const steps = profile(vertices.reverse())
  for (const [label, xyz, forward] of [['Lower', [0, 0, 0], north], ['Upper', [2.6, run, rise], south]]) {
    const solid = sweep(steps, axis([0, 0, 0], south), 1.2, 'Frame concrete')
    occurrence(level, 'flight', name + ' · ' + label, place(frame, xyz, forward), body([solid]), null,
      [risers, treads, real(rise/risers), real(tread), '.STRAIGHT.'], children)
  }
  aggregate(level.label + '/stair', parent, children)
  slab(next, 'landing', 'Stair landing · ' + next.label, 12.45, 15.05, -2.7, -1.5, 0, .25)
  space(level, code, 'Stair', 12.45, 15.08, -2.7, 2.7, rise*2)
}
wall(roof, 'Roof access', 'core', true, 12.325, -2.95, 2.95, 0, 2.5, doorFill(-2, 1, 2.1, true))
slab(roof, 'coreLid', 'Core roof slab', 12.2, 15.45, -2.95, 2.95, 2.75, .25)

for (const level of levels) {
  root('RelContainedInSpatialStructure', 'contain/' + level.label, null, list(level.products), level.level)
  if (level.spaces.length) aggregate(level.label, level.level, level.spaces)
}
for (const [key, { ref, members }] of Object.entries(types)) {
  root('RelDefinesByType', 'typed/' + key, null, list(members), ref)
}
for (const [name, material] of Object.entries(materials)) {
  const refs = Object.values(types).filter(t => t.material === name).map(t => t.ref)
  if (refs.length) root('RelAssociatesMaterial', 'material/' + name, null, list(refs), material)
}
// Identical measured schedules (e.g. the C400 columns on one level) can
// share one IFC quantity set and one relationship.
const schedules = new Map()
for (const { entity, ref, quantities } of measurements) {
  const values = Object.entries(quantities).map(([label, value]) => {
    const dimension = label.endsWith('Area') ? 'Area' : label.endsWith('Volume') ? 'Volume' : 'Length'
    return sharedValue('Quantity' + dimension, quote(label), '$', '$', real(value), '$')
  })
  const key = entity + '/' + JSON.stringify(quantities)
  if (!schedules.has(key)) {
    const set = root('ElementQuantity', 'qto/' + key, entity === 'CurtainWall' ? 'Qto_CurtainWallQuantities' : 'Qto_' + entity + 'BaseQuantities', '$', list(values))
    schedules.set(key, { set, products: [] })
  }
  schedules.get(key).products.push(ref)
}
for (const [key, { set, products }] of schedules) {
  root('RelDefinesByProperties', 'quantities/' + key, null, list(products), set)
}

const output = [
  'ISO-10303-21;', 'HEADER;', "FILE_DESCRIPTION(('Mill Studio viewer sample'),'2;1');",
  "FILE_NAME('Mill Studio.ifc','2026-12-10T00:00:00',('slopifc'),('slopifc'),'slopifc','slopifc','');",
  "FILE_SCHEMA(('IFC4'));", 'ENDSEC;', 'DATA;', ...rows, 'ENDSEC;', 'END-ISO-10303-21;', '',
].join('\n')
const bytes = Buffer.from(output)
assert(rows.length <= 3000 && bytes.length <= 150000, 'Startup sample exceeds its budget (' + rows.length + ' entities, ' + bytes.length + ' bytes)')
const destination = new URL('../public/sample.ifc', import.meta.url)
if (process.argv.includes('--check')) assert(bytes.equals(readFileSync(destination)), 'Regenerate the startup sample')
else writeFileSync(destination, bytes)
console.log('Mill Studio: ' + rows.length + ' entities, ' + bytes.length + ' bytes')
