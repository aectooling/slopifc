import { existsSync, readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { build } from 'vite'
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

// Limits a little above today's sizes. Raise one only for code the page or the
// worker really needs; a jump means an import has pulled the engine back in.
it('keeps the engine out of a page that only uses worker sessions', async () => {
  const id = '\0page'
  const built = await build({
    configFile: false, logLevel: 'error', root: fileURLToPath(new URL('fixtures/', import.meta.url)),
    build: { write: false, target: 'esnext', rollupOptions: { input: id } },
    plugins: [{
      name: 'page', resolveId: source => source === id ? id : undefined,
      load: source => source !== id ? undefined : `
        import { createSlopIfc } from ${JSON.stringify(fileURLToPath(new URL('index.js', dist)))}
        const session = await (await createSlopIfc()).openSession(new Blob())
        console.log(await session.prepareSnapshot())`,
    }],
  }) as { output: ({ type: 'chunk'; fileName: string; code: string; isEntry: boolean; imports: string[] } | { type: 'asset'; fileName: string; source: string | Uint8Array })[] }
  const loaded = new Map<string, number>()
  const load = (name: string) => {
    const file = built.output.find(file => file.fileName === name)
    if (loaded.has(name) || file?.type !== 'chunk') return
    loaded.set(name, file.code.length)
    file.imports.forEach(load)
  }
  load(built.output.find(file => file.type === 'chunk' && file.isEntry)!.fileName)
  const worker = built.output.find(file => file.type === 'asset' && /parser\.worker.*\.js$/.test(file.fileName)) as { source: string | Uint8Array }
  expect([...loaded.values()].reduce((sum, bytes) => sum + bytes, 0)).toBeLessThan(210_000)
  expect(worker.source.length).toBeLessThan(440_000)
}, 30_000)
