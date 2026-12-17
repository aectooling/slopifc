/** Compile an anchored XSD expression to at most 512 Thompson instructions.
 * Build backwards from the continuation so cycles never require recursion
 * during matching. Unsupported character categories are explicit in the IR. */
type Node =
  | { kind: 'ranges'; ranges: [number, number][] }
  | { kind: 'dot' }
  | { kind: 'class'; op: number }
  | { kind: 'seq' | 'alt'; nodes: Node[] }
  | { kind: 'repeat'; node: Node; min: number; max: number }
export type State = [number, number, number, number]
function unsupported(): never {
  throw new Error('unsupported_pattern')
}
export function compilePattern(pattern: string): State[] | undefined {
  if (pattern.length > 4096) return undefined
  const chars = Array.from(pattern)
  let pos = 0
  const take = () => chars[pos++] ?? unsupported()
  function char(): [number, number][] {
    let c = take()
    if (c === '\\') {
      c = take()
      if (c === 'p' || c === 'P') {
        const negated = c === 'P'
        if (take() !== '{') unsupported()
        const start = pos
        while (pos < chars.length && chars[pos] !== '}') pos++
        const block = chars.slice(start, pos).join('')
        if (take() !== '}') unsupported()
        if (block === 'IsBasicLatin') return negated ? [[128, 0x10ffff]] : [[0, 127]]
        if (block === 'IsLatin-1Supplement')
          return negated
            ? [
                [0, 127],
                [256, 0x10ffff],
              ]
            : [[128, 255]]
        unsupported()
      }
      if (c === 'S')
        return [
          [0, 8],
          [11, 12],
          [14, 31],
          [33, 0x10ffff],
        ]
      if (c === 's')
        return [
          [9, 10],
          [13, 13],
          [32, 32],
        ]
      if (c === 'n') c = '\n'
      else if (c === 'r') c = '\r'
      else if (c === 't') c = '\t'
      else if (!'\\/|.-?*+{}()[]^$'.includes(c)) unsupported()
    }
    const n = c.codePointAt(0)!
    return [[n, n]]
  }
  function expr(depth: number): Node {
    if (depth > 64) unsupported()
    const branches: Node[] = []
    do {
      const nodes: Node[] = []
      while (pos < chars.length && chars[pos] !== ')' && chars[pos] !== '|') {
        let node: Node
        if (chars[pos] === '(') {
          pos++
          node = expr(depth + 1)
          if (take() !== ')') unsupported()
        } else if (chars[pos] === '[') {
          pos++
          const neg = chars[pos] === '^'
          if (neg) pos++
          let ranges: [number, number][] = []
          while (chars[pos] !== ']') {
            if (chars[pos] === '[') unsupported()
            const r = char()
            if (chars[pos] === '-' && chars[pos + 1] !== ']') {
              pos++
              if (chars[pos] === '[') unsupported()
              const end = char()
              if (r.length !== 1 || end.length !== 1 || end[0]![0] < r[0]![0]) unsupported()
              r[0]![1] = end[0]![0]
            }
            ranges.push(...r)
          }
          pos++
          if (!ranges.length) unsupported()
          if (neg) {
            const inverse: [number, number][] = []
            let lo = 0
            for (const [a, b] of ranges.sort((x, y) => x[0] - y[0])) {
              if (a > lo) inverse.push([lo, a - 1])
              lo = Math.max(lo, b + 1)
            }
            if (lo <= 0x10ffff) inverse.push([lo, 0x10ffff])
            ranges = inverse
            if (!ranges.length) unsupported()
          }
          node = { kind: 'ranges', ranges }
        } else if (chars[pos] === '\\' && /^[dDwW]$/.test(chars[pos + 1] ?? '')) {
          node = { kind: 'class', op: 5 + 'dDwW'.indexOf(chars[pos + 1]!) }
          pos += 2
        } else if (chars[pos] === '.') {
          pos++
          node = { kind: 'dot' }
        } else {
          if ('?*+{}]'.includes(chars[pos]!)) unsupported()
          node = { kind: 'ranges', ranges: char() }
        }
        const q = chars[pos]
        if (q === '?' || q === '*' || q === '+') {
          pos++
          node = { kind: 'repeat', node, min: q === '+' ? 1 : 0, max: q === '?' ? 1 : Infinity }
        } else if (q === '{') {
          const m = /^\{(\d+)(?:,(\d*))?\}/.exec(chars.slice(pos).join(''))
          if (!m) unsupported()
          const min = Number(m[1]),
            max = m[2] === undefined ? min : m[2] === '' ? Infinity : Number(m[2])
          if (min > 512 || min > max || (max !== Infinity && max > 512)) unsupported()
          pos += m[0].length
          node = { kind: 'repeat', node, min, max }
        }
        nodes.push(node)
      }
      branches.push({ kind: 'seq', nodes })
      if (chars[pos] !== '|') break
      pos++
    } while (true)
    return { kind: 'alt', nodes: branches }
  }
  const states: State[] = [
    [4, 0, 0, 0],
    [0, 0, 0, 0],
  ]
  function add(state: State) {
    if (states.length === 512) unsupported()
    states.push(state)
    return states.length - 1
  }
  let steps = 0
  function emit(node: Node, next: number): number {
    if (++steps > 4096) unsupported()
    if (node.kind === 'class') return add([node.op, next, 0, 0])
    if (node.kind === 'dot') return add([2, next, 0, 0])
    if (node.kind === 'repeat') {
      let n = next
      if (node.max === Infinity) {
        const loop = add([3, 0, next, 0])
        states[loop]![1] = emit(node.node, loop)
        n = loop
      } else for (let i = node.min; i < node.max; i++) n = add([3, emit(node.node, n), n, 0])
      for (let i = 0; i < node.min; i++) n = emit(node.node, n)
      return n
    }
    if (node.kind === 'seq') return node.nodes.reduceRight((n, child) => emit(child, n), next)
    const alternatives =
      node.kind === 'ranges'
        ? node.ranges.map(([lo, hi]) => add([1, next, lo, hi]))
        : node.nodes.map((child) => emit(child, next))
    return alternatives.reduce((x, y) => add([3, x, y, 0]))
  }
  try {
    const ast = expr(0)
    if (pos !== chars.length) return undefined
    states[0]![1] = emit(ast, 1)
    return states
  } catch (e) {
    if (e instanceof Error && e.message === 'unsupported_pattern') return undefined
    throw e
  }
}
