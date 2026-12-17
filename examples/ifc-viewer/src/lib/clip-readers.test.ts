import { readdirSync, readFileSync } from 'node:fs'
import { join, relative } from 'node:path'
import { describe, expect, it } from 'vitest'

const root = join(__dirname, '..')

/**
 * Ways to read the cut raw: a property, `hasCut` (on, drawn or not), or a
 * destructured `clipping`/`storeyCut` (in an assignment or an arrow's
 * parameters).
 */
const RAW = [
  /\.(clipping|storeyCut)\b/g,
  /\bhasCut\b/g,
  /\{[^{}]*\b(clipping|storeyCut)\b[^{}]*\}\s*(?:=(?![=>])|\)\s*=>)/g,
]

/** The raw reads allowed outside the viewer store; every other reader goes through `clipShown`. */
const ALLOWED: [file: string, read: RegExp, why: string][] = [
  ['components/ScopeUsers.tsx', /!state\.clipping && !state\.ghost/, 'whether a preview has to hide a cut, drawn or not'],
  ['lib/compare-ghost.ts', /line\.material\.clipping =/, 'a three.js material flag, not the cut'],
  ['stores/bcf-store.ts', /planes\.clipping \?/, 'a restore reads the planes it writes'],
  ['components/ViewportPanel.tsx', /loading, clipping, cropBounds,/, 'destructures its selector, which reads clipShown (a raw read there is a .clipping)'],
]

function sources(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap(item => {
    const path = join(dir, item.name)
    if (item.isDirectory()) return sources(path)
    return /\.tsx?$/.test(item.name) && !/\.test\.tsx?$/.test(item.name) ? [path] : []
  })
}

describe('the cut as drawn', () => {
  it('is read through clipShown: no raw read of the cut outside the store and the allowed ones', () => {
    const raw: string[] = []
    for (const path of sources(root)) {
      const file = relative(root, path).replaceAll('\\', '/')
      if (file === 'stores/viewer-store.ts') continue
      const text = readFileSync(path, 'utf8')
      for (const pattern of RAW) {
        for (const match of text.matchAll(pattern)) {
          const start = text.lastIndexOf('\n', match.index) + 1
          const end = text.indexOf('\n', match.index + match[0].length)
          const context = text.slice(start, end < 0 ? undefined : end)
          if (ALLOWED.some(([allowed, read]) => allowed === file && read.test(context))) continue
          raw.push(`${file}:${text.slice(0, match.index).split('\n').length}: ${match[0].replace(/\s+/g, ' ').slice(0, 120)}`)
        }
      }
    }
    expect(raw).toEqual([])
  })
})
