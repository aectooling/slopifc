/** A small XML 1.0 tree with ordered mixed content. Attributes retain their qualified names. */
export interface XmlElement {
  name: string
  namespace: string
  attributes: Record<string, string>
  children: (XmlElement | string)[]
}

const illegal = /[^\x09\x0a\x0d\x20-\ud7ff\ue000-\ufffd\u{10000}-\u{10ffff}]/u
const start = 'A-Z_a-z\\u00c0-\\u00d6\\u00d8-\\u00f6\\u00f8-\\u02ff\\u0370-\\u037d\\u037f-\\u1fff\\u200c-\\u200d\\u2070-\\u218f\\u2c00-\\u2fef\\u3001-\\ud7ff\\uf900-\\ufdcf\\ufdf0-\\ufffd\\u{10000}-\\u{effff}'
const ncName = '[' + start + '][' + start + '0-9.\\-\\u00b7\\u0300-\\u036f\\u203f-\\u2040]*'
const qName = ncName + '(?::' + ncName + ')?'
const validName = new RegExp('^(?:' + qName + ')$', 'u')
const xmlUri = 'http://www.w3.org/XML/1998/namespace'
const xmlnsUri = 'http://www.w3.org/2000/xmlns/'
const spaceOnly = /^[ \t\r\n]*$/

function fail(reason: string): never { throw new Error('XML: ' + reason) }
export function localName(name: string) { return name.slice(name.indexOf(':') + 1) }

function unescape(text: string) {
  return text.replace(/&(?:lt;|gt;|amp;|quot;|apos;|#(?:x[\da-fA-F]+|\d+);)?/g, ref => {
    switch (ref) {
      case '&lt;': return '<'
      case '&gt;': return '>'
      case '&amp;': return '&'
      case '&quot;': return '"'
      case '&apos;': return "'"
      case '&': return fail('invalid entity reference')
    }
    const hex = ref[2] === 'x'
    const cp = parseInt(ref.slice(hex ? 3 : 2, -1), hex ? 16 : 10)
    if (cp > 0x10ffff) fail('invalid character reference')
    const char = String.fromCodePoint(cp)
    return illegal.test(char) ? fail('invalid character reference') : char
  })
}

export function parseXml(source: string): XmlElement {
  source = source.replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n')
  if (illegal.test(source)) fail('illegal XML 1.0 character')
  let pos = 0, count = 0, attrCount = 0
  const nameToken = new RegExp(qName, 'uy')
  const spaces = /[ \t\n]+/y
  const match = (pattern: RegExp) => {
    pattern.lastIndex = pos
    const token = pattern.exec(source)
    if (token) pos = pattern.lastIndex
    return token?.[0]
  }
  const eat = (token: string) => {
    if (!source.startsWith(token, pos)) return false
    pos += token.length
    return true
  }
  function until(token: string) {
    const end = source.indexOf(token, pos)
    if (end < 0) fail('missing ' + token)
    const value = source.slice(pos, end)
    pos = end + token.length
    return value
  }
  function node() { if (++count > 250_000) fail('node limit exceeded') }
  const base: Record<string, string> = Object.create(null)
  base.xml = xmlUri
  const stack: { element: XmlElement; scope: Record<string, string> }[] = []
  let root: XmlElement | undefined
  if (/^<\?xml[ \t\n]/.test(source)) {
    const declaration = until('?>')
    if (!/^<\?xml[ \t\n]+version[ \t\n]*=[ \t\n]*(['"])1\.0\1(?:[ \t\n]+encoding[ \t\n]*=[ \t\n]*(['"])[A-Za-z][A-Za-z0-9._-]*\2)?(?:[ \t\n]+standalone[ \t\n]*=[ \t\n]*(['"])(?:yes|no)\3)?[ \t\n]*$/.test(declaration)) fail('invalid XML declaration')
  }

  while (pos < source.length) {
    const parent = stack.at(-1)
    if (eat('<!--')) {
      const comment = until('-->')
      if (comment.includes('--') || comment.endsWith('-')) fail('invalid comment')
    } else if (eat('<?')) {
      const target = match(nameToken)
      if (!target || target.toLowerCase() === 'xml') fail('invalid processing instruction')
      if (!eat('?>')) {
        if (!match(spaces)) fail('expected processing instruction whitespace')
        until('?>')
      }
    } else if (eat('<![CDATA[')) {
      if (!parent) fail('CDATA outside root')
      node()
      parent.element.children.push(until(']]>'))
    } else if (eat('<!')) {
      fail('DOCTYPE, ENTITY and other declarations are forbidden')
    } else if (eat('</')) {
      const name = match(nameToken)
      match(spaces)
      if (!parent || parent.element.name !== name || !eat('>')) fail('mismatched end tag')
      stack.pop()
    } else if (eat('<')) {
      node()
      if (stack.length >= 128) fail('nesting limit exceeded')
      const name = match(nameToken) ?? fail('expected element name')
      const attributes: Record<string, string> = Object.create(null)
      const scope: Record<string, string> = Object.create(parent?.scope ?? base)
      let empty = false, attributeIndex = 0
      for (;;) {
        const separated = match(spaces)
        if (eat('/>')) { empty = true; break }
        if (eat('>')) break
        if (!separated) fail('expected whitespace before attribute')
        if (++attributeIndex > 256 || ++attrCount > 250_000) fail('attribute limit exceeded')
        const key = match(nameToken) ?? fail('expected attribute name')
        match(spaces)
        if (!eat('=')) fail('expected =')
        match(spaces)
        const quote = source[pos++]
        if (quote !== '"' && quote !== "'") fail('expected quoted attribute')
        const raw = until(quote)
        if (raw.includes('<') || Object.hasOwn(attributes, key)) fail('invalid or duplicate attribute')
        const value = unescape(raw.replace(/[\t\n]/g, ' '))
        attributes[key] = value
        if (key === 'xmlns' || key.startsWith('xmlns:')) {
          const prefix = key === 'xmlns' ? '' : localName(key)
          if (prefix === 'xmlns' || value === xmlnsUri || (prefix === 'xml') !== (value === xmlUri) ||
            (prefix && !value)) fail('invalid namespace declaration')
          scope[prefix] = value
        }
      }
      function namespace(key: string) {
        const colon = key.indexOf(':')
        return colon < 0 ? scope[''] ?? '' : scope[key.slice(0, colon)] ?? fail('unbound prefix in ' + key)
      }
      const expanded = new Set<string>()
      for (const key of Object.keys(attributes)) {
        if (key === 'xmlns' || key.startsWith('xmlns:')) continue
        const id = (key.includes(':') ? namespace(key) : '') + '\0' + localName(key)
        if (expanded.has(id)) fail('duplicate expanded attribute')
        expanded.add(id)
      }
      const element: XmlElement = { name, namespace: namespace(name), attributes, children: [] }
      if (parent) parent.element.children.push(element)
      else if (root) fail('multiple roots')
      else root = element
      if (!empty) stack.push({ element, scope })
    } else {
      const end = source.indexOf('<', pos)
      const raw = source.slice(pos, end < 0 ? source.length : end)
      pos += raw.length
      if (raw.includes(']]>')) fail('unexpected CDATA terminator')
      if (parent) {
        node()
        parent.element.children.push(unescape(raw))
      } else if (!spaceOnly.test(raw)) fail('text outside root')
    }
  }
  if (!root || stack.length) fail('incomplete document')
  return root
}

export function writeXml(root: XmlElement): string {
  const clean = new RegExp(illegal.source, 'gu')
  const escape = (text: string) => text.replace(clean, '').replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('\r', '&#13;')
  function render(node: XmlElement, depth: number): string {
    if (depth > 128 || !validName.test(node.name)) fail('invalid element or nesting depth')
    const attrs = Object.keys(node.attributes).sort().map(name => {
      if (!validName.test(name)) fail('invalid attribute name')
      const value = escape(node.attributes[name]!).replaceAll('"', '&quot;').replaceAll('\t', '&#9;').replaceAll('\n', '&#10;')
      return ' ' + name + '="' + value + '"'
    }).join('')
    const open = '<' + node.name + attrs
    if (!node.children.length) return open + '/>'
    return open + '>' + node.children.map(c => typeof c === 'string' ? escape(c) : render(c, depth + 1)).join('') + '</' + node.name + '>'
  }
  return '<?xml version="1.0" encoding="UTF-8"?>\n' + render(root, 1)
}
