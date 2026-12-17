import type { BcfArchive, BcfExportOptions, BcfPreservedXml, BcfProject, BcfTopic, BcfVisualization, BcfXmlExtension } from './bcf-model.js'
import { localName, parseXml, writeXml, type XmlElement } from './xml-tree.js'

/** Each ordered field describes both directions of the same XSD particle. */
type Scalar = 'string' | 'uuid' | 'ifcGuid' | 'double' | 'fov' | 'int' | 'date' | 'boolean' | 'color' | 'bitmap'
interface Field {
  name: string
  key: string
  type: Scalar | Shape
  cardinality: '?' | '*' | '+' | '1'
  attribute: boolean
}
interface Shape {
  fields: Field[]
  /** Single-field wrappers (Selection, RelatedTopic, etc.) flatten in the public model. */
  unwrap?: string
  vector?: true
  camera?: 'orthogonal' | 'perspective'
}
type Row = Record<string, unknown>
const field = (name: string, type: Field['type'] = 'string', cardinality: Field['cardinality'] = '?',
  key = name[0]!.toLowerCase() + name.slice(1)): Field => ({ name, key, type, cardinality, attribute: false })
const attr = (name: string, type: Scalar = 'string', required = false) =>
  ({ ...field(name, type, required ? '1' : '?'), attribute: true })
const required = (name: string, type: Field['type'] = 'string', key?: string) => field(name, type, '1', key)
const shape = (...fields: Field[]): Shape => ({ fields })
const wrap = (f: Field): Shape => ({ fields: [f], unwrap: f.key })
const guid = attr('Guid', 'uuid', true)
const guidRef = wrap(guid)
const vector: Shape = { ...shape(...['X', 'Y', 'Z'].map(n => required(n, 'double'))), vector: true }
const cameraFrame = [required('CameraViewPoint', vector, 'position'), required('CameraDirection', vector, 'direction'),
  required('CameraUpVector', vector, 'up')]
const component = shape(attr('IfcGuid', 'ifcGuid'), field('OriginatingSystem'), field('AuthoringToolId'))
const componentList = field('Component', component, '+', 'components')
const components = shape(
  field('ViewSetupHints', shape(...['SpacesVisible', 'SpaceBoundariesVisible', 'OpeningsVisible'].map(n => attr(n, 'boolean')))),
  field('Selection', wrap(componentList)),
  required('Visibility', shape(attr('DefaultVisibility', 'boolean'), field('Exceptions', wrap(componentList)))),
  field('Coloring', wrap(field('Color', shape(attr('Color', 'color'), componentList), '+'))),
)
const visualization = shape(guid, field('Components', components),
  field('OrthogonalCamera', { ...shape(...cameraFrame, required('ViewToWorldScale', 'double')), camera: 'orthogonal' }),
  field('PerspectiveCamera', { ...shape(...cameraFrame, required('FieldOfView', 'fov')), camera: 'perspective' }),
  field('Lines', wrap(field('Line', shape(required('StartPoint', vector), required('EndPoint', vector)), '+'))),
  field('ClippingPlanes', wrap(field('ClippingPlane', shape(required('Location', vector), required('Direction', vector)), '*'))),
  field('Bitmap', shape(required('Bitmap', 'bitmap', 'format'), required('Reference'), required('Location', vector),
    required('Normal', vector), required('Up', vector), required('Height', 'double')), '*', 'bitmaps'),
)
const file = shape(attr('IfcProject', 'ifcGuid'), attr('IfcSpatialStructureElement', 'ifcGuid'), attr('isExternal', 'boolean'),
  field('Filename'), field('Date', 'date'), field('Reference'))
const topic = shape(guid, attr('TopicType'), attr('TopicStatus'),
  field('ReferenceLink', 'string', '*', 'referenceLinks'), required('Title'), field('Priority'), field('Index', 'int'),
  field('Labels', 'string', '*'), required('CreationDate', 'date'), required('CreationAuthor'), field('ModifiedDate', 'date'),
  field('ModifiedAuthor'), field('DueDate', 'date'), field('AssignedTo'), field('Stage'), field('Description'),
  field('BimSnippet', shape(attr('SnippetType', 'string', true), attr('isExternal', 'boolean'), required('Reference'), required('ReferenceSchema'))),
  field('DocumentReference', shape(attr('Guid', 'uuid'), attr('isExternal', 'boolean'), field('ReferencedDocument'),
    field('Description')), '*', 'documentReferences'),
  field('RelatedTopic', guidRef, '*', 'relatedTopics'),
)
const comment = shape(guid, required('Date', 'date'), required('Author'), required('Comment'),
  field('Viewpoint', guidRef, '?', 'viewpointGuid'), field('ModifiedDate', 'date'), field('ModifiedAuthor'))
const viewpoint = shape(guid, field('Viewpoint', 'string', '?', 'viewpointFile'), field('Snapshot', 'string', '?', 'snapshotFile'), field('Index', 'int'))
const markup = shape(field('Header', wrap(field('File', file, '+')), '?', 'headerFiles'), required('Topic', topic),
  field('Comment', comment, '*', 'comments'), field('Viewpoints', viewpoint, '*'))
const version = shape(attr('VersionId', 'string', true), field('DetailedVersion'))
const project = shape(field('Project', shape(attr('ProjectId', 'string', true), field('Name'))), required('ExtensionSchema'))

function invalid(path: string, reason: string): never { throw new Error(path + ': ' + reason) }
function validDate(value: string) {
  const m = /^(-?)([0-9]{4}|[1-9][0-9]{4,})-(\d\d)-(\d\d)T(\d\d):([0-5]\d):([0-5]\d)(\.\d+)?(?:Z|[+-](?:(?:0\d|1[0-3]):[0-5]\d|14:00))?$/.exec(value)
  if (!m || /^0+$/.test(m[2]!)) return false
  const year = Number(m[2]!.slice(-4)), month = Number(m[3]), day = Number(m[4])
  const leap = year % 4 === 0 && (year % 100 !== 0 || year % 400 === 0)
  const days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
  return day >= 1 && day <= (days[month - 1] ?? 0) &&
    (Number(m[5]) < 24 || (m[5] === '24' && Number(m[6]) + Number(m[7]) + Number(m[8] ?? 0) === 0))
}
/** Return the canonical domain value. Presence of warnings denotes export. */
function scalar(type: Scalar, raw: unknown, path: string, warnings?: string[]): unknown {
  const value = String(raw)
  const normalized = value.trim()
  switch (type) {
    case 'string': if (typeof raw === 'string') return raw; break
    case 'uuid': if (/^[\da-f]{8}(?:-[\da-f]{4}){3}-[\da-f]{12}$/i.test(value)) return value; break
    case 'ifcGuid':
      if (/^[0-9A-Za-z_$]{22}$/.test(value)) return value
      warnings?.push(path + ': omitted invalid IfcGuid')
      return undefined
    case 'color': {
      const color = value.replace(/^#/, '').toUpperCase()
      if (/^[A-F0-9]{6}(?:[A-F0-9]{2})?$/.test(color)) return color
      break
    }
    case 'bitmap': if (value === 'PNG' || value === 'JPG') return value; break
    case 'date': if (validDate(normalized)) return normalized; break
    case 'boolean':
      if (normalized === '1' || normalized === 'true') return true
      if (normalized === '0' || normalized === 'false') return false
      break
    case 'int': {
      const n = Number(normalized)
      if (/^[+-]?\d+$/.test(normalized) && n >= -2147483648 && n <= 2147483647) return n
      break
    }
    case 'fov':
    case 'double': {
      const n = Number(normalized)
      if (!/^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?$/i.test(normalized) || !Number.isFinite(n)) break
      if (type === 'double') return n
      if (!(n > 1 && n < 179)) break
      if (warnings) {
        const clamped = Math.min(60, Math.max(45, n))
        if (clamped !== n) warnings.push(path + ': clamped FieldOfView from ' + n + ' to ' + clamped + ' degrees for BCF 2.1')
        return clamped
      }
      return n
    }
  }
  return invalid(path, 'invalid ' + type + ' value')
}

type Extras = Map<string, BcfXmlExtension>
function childPath(parent: string, name: string, index: number, id: unknown) {
  return parent + '/' + name + '[' + (typeof id === 'string' ? id : index) + ']'
}
function decode(node: XmlElement, type: Shape | Scalar, path: string, extras: Extras): unknown {
  const fields = typeof type === 'string' ? [] : type.fields
  const row: Row = {}
  const attributes: Record<string, string> = Object.create(null)
  const unknown: { index: number; element: XmlElement }[] = []
  for (const [name, raw] of Object.entries(node.attributes)) {
    const f = fields.find(f => f.attribute && f.name === name)
    if (f) {
      const value = scalar(f.type as Scalar, raw, path + '/@' + name)
      if (value !== undefined) row[f.key] = value
    } else attributes[name] = raw
  }
  let text = '', last = -1, knownCount = 0
  for (const child of node.children) {
    if (typeof child === 'string') { text += child; continue }
    const i = child.namespace === node.namespace ? fields.findIndex(f => !f.attribute && f.name === localName(child.name)) : -1
    if (i < 0) {
      unknown.push({ index: typeof type === 'string' ? text.length : knownCount, element: child })
      continue
    }
    const f = fields[i]!
    const many = f.cardinality === '*' || f.cardinality === '+'
    if (i < last || (i === last && !many)) invalid(path, 'out of sequence: ' + f.name)
    last = i
    knownCount++
    const list = many ? (row[f.key] ??= []) as unknown[] : undefined
    const value = decode(child, f.type, childPath(path, f.name, list?.length ?? 0, child.attributes.Guid), extras)
    if (list) list.push(value)
    else row[f.key] = value
  }
  const qualifiedName = node.name.includes(':') ? node.name : undefined
  if (unknown.length || Object.keys(attributes).length || qualifiedName) {
    extras.set(path, { ...(qualifiedName ? { qualifiedName } : {}), attributes, children: unknown })
  }
  if (typeof type === 'string') return scalar(type, text, path)
  if (/[^ \t\n\r]/.test(text)) invalid(path, 'unexpected text')
  for (const f of fields) {
    if ((f.cardinality === '1' || f.cardinality === '+') && row[f.key] === undefined) invalid(path, 'missing ' + f.name)
  }
  if (type.vector) return [row.x, row.y, row.z]
  if (type.camera) row.kind = type.camera
  return type.unwrap ? row[type.unwrap] ?? [] : row
}

function encode(name: string, type: Shape | Scalar, value: unknown, path: string,
  warnings: string[], extras?: BcfPreservedXml): XmlElement {
  const node: XmlElement = { name, namespace: '', attributes: Object.create(null), children: [] }
  if (typeof type === 'string') {
    node.children.push(String(scalar(type, value, path, warnings)))
  } else {
    let row = value as Row
    if (type.unwrap) row = { [type.unwrap]: value }
    if (type.vector) {
      if (!Array.isArray(value) || value.length !== 3) invalid(path, 'expected a three-coordinate vector')
      row = { x: value[0], y: value[1], z: value[2] }
    }
    for (const f of type.fields) {
      const v = row[f.key]
      const many = f.cardinality === '+' || f.cardinality === '*'
      if (v === undefined) {
        if (f.cardinality === '1' || f.cardinality === '+') invalid(path, 'missing ' + f.name)
        continue
      }
      // An empty optional list has no container in schemas requiring at least one child.
      if (f.cardinality === '?' && typeof f.type === 'object' && f.type.unwrap &&
        f.type.fields[0]?.cardinality === '+' && Array.isArray(v) && !v.length) continue
      if (f.attribute) {
        const a = scalar(f.type as Scalar, v, path + '/@' + f.name, warnings)
        if (a !== undefined) node.attributes[f.name] = String(a)
      } else {
        const values = many ? v : [v]
        if (!Array.isArray(values) || (!values.length && f.cardinality === '+')) invalid(path, 'invalid list for ' + f.name)
        values.forEach((item, i) => {
          const id = typeof f.type === 'object' && f.type.unwrap === 'guid' ? item : item?.guid
          node.children.push(encode(f.name, f.type, item, childPath(path, f.name, i, id), warnings, extras))
        })
      }
    }
  }
  const ext = extras?.get(path)
  if (ext) {
    node.name = ext.qualifiedName ?? node.name
    Object.assign(node.attributes, ext.attributes)
    const known = node.children
    node.children = []
    let i = 0
    if (typeof type === 'string') {
      const text = known[0] as string
      for (const child of ext.children) {
        node.children.push(text.slice(i, child.index), child.element)
        i = child.index
      }
      node.children.push(text.slice(i))
      return node
    }
    for (const child of ext.children) {
      while (i < known.length && i < child.index) node.children.push(known[i++]!)
      node.children.push(child.element)
    }
    while (i < known.length) node.children.push(known[i++]!)
  }
  return node
}

function read<T>(xml: string, name: string, type: Shape) {
  const root = parseXml(xml)
  if (localName(root.name) !== name) invalid(name, 'unexpected root ' + root.name)
  const preservedXml: Extras = new Map()
  const row = decode(root, type, name, preservedXml) as T
  return { ...row, ...(preservedXml.size ? { preservedXml } : {}) }
}
interface WriteContext { warnings: string[]; options: BcfExportOptions }
function write(name: string, type: Shape, row: Row, extensions: BcfPreservedXml | undefined, ctx: WriteContext) {
  const extras = ctx.options.preserveUnknownXml ?? (ctx.options.strictXsd === false)
  return writeXml(encode(name, type, row, name, ctx.warnings, extras ? extensions : undefined))
}

export function readVersion(xml: string) {
  const { versionId, ...rest } = read<{ versionId: string; detailedVersion?: string }>(xml, 'Version', version)
  return { version: versionId, ...rest }
}
export function writeVersion(a: BcfArchive, ctx: WriteContext) {
  return write('Version', version, { versionId: a.version, detailedVersion: a.detailedVersion }, a.preservedXml, ctx)
}
export function readProject(xml: string): BcfProject {
  const { project: info, ...rest } = read<{ project?: Pick<BcfProject, 'projectId' | 'name'>; extensionSchema: string }>(xml, 'ProjectExtension', project)
  return { ...info, ...rest }
}
export function writeProject(p: BcfProject, ctx: WriteContext) {
  return write('ProjectExtension', project, { project: p.projectId === undefined && p.name === undefined ? undefined : p, extensionSchema: p.extensionSchema }, p.preservedXml, ctx)
}
export function readMarkup(xml: string): BcfTopic {
  const { topic, ...rest } = read<{ topic: BcfTopic } & Pick<BcfTopic, 'headerFiles' | 'comments' | 'viewpoints'>>(xml, 'Markup', markup)
  return { ...topic, ...rest }
}
export function writeMarkup(t: BcfTopic, ctx: WriteContext) {
  return write('Markup', markup, { ...t, topic: t }, t.preservedXml, ctx)
}
export function readVisualization(xml: string) { return read<BcfVisualization>(xml, 'VisualizationInfo', visualization) }
export function writeVisualization(v: BcfVisualization, ctx: WriteContext) {
  return write('VisualizationInfo', visualization, { ...v }, v.preservedXml, ctx)
}
