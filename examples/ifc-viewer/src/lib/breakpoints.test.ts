import { readdirSync, readFileSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { describe, expect, it } from 'vitest'
import { PHONE_MAX, shellLayout } from './safe-frame'

// One phone breakpoint (spec S15): every width query in the viewer's source is
// PHONE_MAX. A second value splits the layout, as the drop overlay once did at
// 760 while the drop handler split at 719 (#544 review).
const src = fileURLToPath(new URL('..', import.meta.url))
const files = (dir: string): string[] => readdirSync(dir, { withFileTypes: true }).flatMap(entry =>
  entry.isDirectory() ? files(join(dir, entry.name)) : /\.(css|tsx?)$/.test(entry.name) && !entry.name.endsWith('.test.ts') ? [join(dir, entry.name)] : [])

/** A width written as a number: media queries, range syntax, Tailwind variants and window-width comparisons. */
const WIDTHS = [
  /\((?:max|min)-width:\s*(\d+)px\)/g,
  /\(\s*width\s*[<>]=?\s*(\d+)px/g,
  /\b(?:max|min)-\[(\d+)px\]:/g,
  /innerWidth\s*[<>]=?\s*(\d+)/g,
]

describe('the phone breakpoint', () => {
  const sources = files(src).map(file => ({ file: file.slice(src.length), text: readFileSync(file, 'utf8') }))

  it('is the only width written as a number in a query, a variant or a window-width test', () => {
    const widths = sources.flatMap(({ file, text }) => WIDTHS.flatMap(pattern => [...text.matchAll(pattern)].map(match => `${file}: ${match[1]}`)))
    expect(widths.length).toBeGreaterThan(0)
    expect(widths.filter(width => !width.endsWith(`: ${PHONE_MAX}`))).toEqual([])
  })

  it('is the Tailwind phone variant and the shell layout split', () => {
    const styles = sources.find(({ file }) => file === 'styles.css')!.text
    expect(styles).toContain(`@custom-variant phone (@media (max-width: ${PHONE_MAX}px));`)
    expect(shellLayout(PHONE_MAX)).toBe('phone')
    expect(shellLayout(PHONE_MAX + 1)).toBe('narrow')
  })
})
