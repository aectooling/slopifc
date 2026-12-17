import { test as base, type Page } from '@playwright/test'
export { expect } from '@playwright/test'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { readCorpusFixture, requireCorpusFixture } from '../../../scripts/corpus-fixture.mjs'

export function corpusBytes(path: string | URL): Buffer {
  return readCorpusFixture(path, reason => test.skip(true, reason))
}

// Preserve real HTTP asset checks for materialised files. Only cache-backed
// lightweight worktrees need an intercepted response for the startup sample.
export async function routeCorpusSample(page: Page) {
  const url = new URL('../public/sample.ifc', import.meta.url)
  const path = requireCorpusFixture(url, reason => test.skip(true, reason))
  if (path !== fileURLToPath(url)) {
    const sample = readFileSync(path)
    await page.context().route('**/sample.ifc', route => route.fulfill({ body: sample, contentType: 'application/octet-stream' }))
  }
}

// Every default viewer scenario starts with the bundled sample already loaded.
export const test = base.extend<{ corpusPreflight: void }>({
  corpusPreflight: [async ({ page }, use) => {
    await routeCorpusSample(page)
    await use()
  }, { auto: true }],
})
