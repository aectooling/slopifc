import { localName, parseXml, type XmlElement } from '../bcf/xml-tree.js'
import { compilePattern, type State } from './nfa.js'

const kinds = ['entity', 'attribute', 'property', 'material', 'classification', 'partOf']
const cards = ['required', 'optional', 'prohibited']
const ops = [
  'any',
  'simpleValue',
  'enumeration',
  'minInclusive',
  'maxInclusive',
  'minExclusive',
  'maxExclusive',
  'length',
  'minLength',
  'maxLength',
]
const relations = [
  '',
  'IFCRELAGGREGATES',
  'IFCRELNESTS',
  'IFCRELASSIGNSTOGROUP',
  'IFCRELCONTAINEDINSPATIALSTRUCTURE',
  'IFCRELVOIDSELEMENT',
  'IFCRELFILLSELEMENT',
]
const fields = [
  ['name', 'predefinedType'],
  ['name', 'value'],
  ['propertySet', 'baseName', 'value'],
  ['value'],
  ['value', 'system'],
  ['name', 'predefinedType'],
]
const version: Record<string, number> = { IFC2X3: 1, IFC4: 2, IFC4X3_ADD2: 4 }
const children = (e: XmlElement, name?: string) =>
  e.children.filter((c): c is XmlElement => typeof c !== 'string' && (!name || localName(c.name) === name))
const child = (e: XmlElement, name: string) => children(e, name)[0]
function invalid(): never {
  throw new Error('invalid IDS program')
}
const integer = (s: string) => (/^\d+$/.test(s) && Number(s) <= 0xffffffff ? Number(s) : invalid())

export function compileIds(xml: string): Uint8Array {
  if (xml.length > 8 * 1024 * 1024) invalid()
  const root = parseXml(xml)
  if (localName(root.name) !== 'ids' || (root.namespace && root.namespace !== 'http://standards.buildingsmart.org/IDS'))
    invalid()
  const pool: number[] = [],
    strings = new Map<string, number>(),
    encoder = new TextEncoder()
  function intern(s: string) {
    const old = strings.get(s)
    if (old !== undefined) return old
    const offset = pool.length,
      bytes = encoder.encode(s),
      n = bytes.length
    pool.push(n & 255, (n >>> 8) & 255, (n >>> 16) & 255, n >>> 24)
    for (const b of bytes) pool.push(b)
    strings.set(s, offset)
    return offset
  }
  intern('')
  const matchers: State[] = [[0, 0, 0, 0]],
    states: State[] = [],
    facets: number[][] = [],
    specs: number[][] = []
  function matcher(element?: XmlElement, integerValue = false): number {
    if (!element) return 0
    if (matchers.length >= 65536) invalid()
    const start = matchers.length
    const nodes = children(element)
    if (nodes.length !== 1) invalid()
    const node = nodes[0]!
    if (localName(node.name) === 'simpleValue') {
      if (children(node).length) invalid()
      const value = node.children.join('')
      if (integerValue && !/^[+-]?[0-9]+$/.test(value)) invalid()
      matchers.push([1, intern(value), 0, 0])
    } else if (localName(node.name) === 'restriction') {
      const clauses = children(node).sort(
        (a, b) => Number(localName(b.name) === 'enumeration') - Number(localName(a.name) === 'enumeration')
      )
      if (!clauses.length) invalid()
      if (matchers.length + clauses.length > 65536) invalid()
      for (const c of clauses) {
        const value = c.attributes.value ?? invalid(),
          name = localName(c.name)
        if (integerValue && name === 'enumeration' && !/^[+-]?[0-9]+$/.test(value)) invalid()
        let op = ops.indexOf(name),
          arg = 0,
          count = 0
        if (name === 'pattern') {
          const fast = /^(\.\*)?([A-Za-z0-9 _-]+)(\.\*)?$/.exec(value)
          if (fast && (fast[1] || fast[3])) {
            op = fast[1] ? (fast[3] ? 12 : 11) : 10
            arg = intern(fast[2]!)
          } else {
            const compiled = compilePattern(value)
            if (compiled) {
              op = 13
              arg = states.length
              count = compiled.length
              if ((states.length + compiled.length) * 16 > 8 * 1024 * 1024) invalid()
              states.push(...compiled)
            } else {
              op = 14
              arg = intern(value)
            }
          }
        } else {
          if (op < 2) invalid()
          arg = intern(value)
        }
        matchers.push([op, arg, count, 1])
      }
      matchers[matchers.length - 1]![3] = 0
    } else invalid()
    return start
  }
  function group(container?: XmlElement) {
    const start = facets.length
    for (const facet of container ? children(container) : []) {
      if (facets.length >= 8192) invalid()
      const kind = kinds.indexOf(localName(facet.name)),
        card = cards.indexOf(facet.attributes.cardinality ?? 'required')
      if (kind < 0 || card < 0) invalid()
      if (facet.namespace !== root.namespace) invalid()
      const source = kind === 5 ? (child(facet, 'entity') ?? invalid()) : facet
      for (const key of fields[kind]!) if (children(source, key).length > 1) invalid()
      if ((kind === 0 || kind === 1 || kind === 5) && !child(source, 'name')) invalid()
      if (kind === 2 && (!child(source, 'propertySet') || !child(source, 'baseName'))) invalid()
      if (children(source).some((n) => n.namespace !== root.namespace || !fields[kind]!.includes(localName(n.name))))
        invalid()
      const integerValue =
        kind === 2 && ['INTEGER', 'IFCINTEGER', 'IFCPOSITIVEINTEGER'].includes((facet.attributes.dataType ?? '').toUpperCase())
      const args = fields[kind]!.map((key) => matcher(child(source, key), integerValue && key === 'value'))
      while (args.length < 3) args.push(0)
      const extra =
        kind === 5 ? relations.indexOf(facet.attributes.relation ?? '') : intern(facet.attributes.dataType ?? '')
      if (extra < 0) invalid()
      facets.push([kind, card, ...args, extra])
    }
    return [start, facets.length - start]
  }
  for (const s of children(child(root, 'specifications') ?? invalid(), 'specification')) {
    if (specs.length >= 64) invalid()
    const name = s.attributes.name ?? invalid(),
      app = child(s, 'applicability') ?? invalid()
    const mask = (s.attributes.ifcVersion ?? '')
      .trim()
      .split(/\s+/)
      .reduce((a, v) => a | (Object.hasOwn(version, v) ? version[v]! : invalid()), 0)
    const min = integer(app.attributes.minOccurs ?? '1'),
      max = app.attributes.maxOccurs ?? 'unbounded'
    if (max !== 'unbounded' && min > integer(max)) invalid()
    specs.push([
      intern(s.attributes.identifier ?? name),
      intern(name),
      mask,
      min,
      max === 'unbounded' ? 0xffffffff : integer(max),
      ...group(app),
      ...group(child(s, 'requirements')),
    ])
  }
  if (!specs.length || specs.length > 64 || facets.length > 8192 || matchers.length > 65536) invalid()
  const tables = [matchers, states, facets, specs]
  const size = 28 + pool.length + tables.reduce((sum, t) => sum + t.length * (t[0]?.length ?? 0) * 4, 0)
  if (size > 8 * 1024 * 1024) invalid()
  const bytes = new Uint8Array(size),
    view = new DataView(bytes.buffer)
  bytes.set([73, 68, 83, 49])
  let pos = 4
  const word = (n: number) => {
    view.setUint32(pos, n, true)
    pos += 4
  }
  for (const n of [1, pool.length, ...tables.map((t) => t.length)]) word(n)
  bytes.set(pool, pos)
  pos += pool.length
  for (const table of tables) for (const record of table) for (const n of record) word(n)
  return bytes
}
