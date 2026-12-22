import { existsSync, readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { expect, it } from 'vitest'

const dist = new URL('../dist/', import.meta.url)

/** Every built module the entry reaches, through static and dynamic imports alike. */
function graph(entry: string): Map<string, string> {
  const files = new Map<string, string>()
  const visit = (url: URL) => {
    if (files.has(url.href)) return
    const code = readFileSync(url, 'utf8')
    files.set(url.href, code)
    for (const [, specifier] of code.matchAll(/(?:\bfrom|\bimport|\bimport\s*\()\s*['"](\.{1,2}\/[^'"]+)['"]/g)) visit(new URL(specifier!, url))
  }
  visit(new URL(entry, dist))
  return files
}

it('keeps the code that constructs the worker out of the worker', () => {
  expect(existsSync(fileURLToPath(new URL('parser.worker.js', dist)))).toBe(true)
  // The walk does find it from the main entry, so an empty result below means something.
  const constructs = (entry: string) => [...graph(entry)].filter(([, code]) => /new Worker\(/.test(code)).map(([url]) => url.slice(dist.href.length))
  expect(constructs('index.js')).not.toEqual([])
  expect(constructs('parser.worker.js')).toEqual([])
})
