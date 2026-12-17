import * as ui from './ui'
import { corpusBytes } from './corpus-fixture'
import { expect, test } from './corpus-fixture'
import { basename } from 'node:path'
import { fileURLToPath } from 'node:url'

// A small real model (577 KB, about 110 products) from the LFS corpus. CI
// fetches it with `git lfs pull --include=<this path>`.
const model = fileURLToPath(new URL('../../../samples/2025_BIMfundamentals/model_190.ifc', import.meta.url))
const modelName = basename(model)

test('a real model opens through the hosted base path without an error alert', async ({ page, baseURL }) => {
  test.setTimeout(180_000)

  const errors: string[] = []
  page.on('pageerror', (error) => errors.push(error.message))
  page.on('console', (message) => {
    if (message.type() === 'error') errors.push(message.text())
  })
  // Every runtime asset must come from the configured base path, as on the
  // Worker where the viewer lives under /viewer/.
  const base = new URL(baseURL ?? 'http://127.0.0.1:4173/')
  const assets: { url: URL; status: number; type: string }[] = []
  page.on('response', (response) => {
    const url = new URL(response.url())
    if (url.origin === base.origin) assets.push({ url, status: response.status(), type: response.headers()['content-type'] ?? '' })
  })

  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.removeModel(page, ui.SAMPLE)
  await expect(ui.emptyState(page)).toBeVisible()

  // One best-effort pass: the model opens with no consent step and no error.
  // An incomplete-model notice is allowed; it is disclosure, not failure.
  await ui.openIfc(page, { name: modelName, mimeType: 'application/octet-stream', buffer: corpusBytes(model) })
  const loaded = ui.modelLoaded(page, modelName)
  const alert = page.getByRole('alert')
  await expect(loaded.or(alert).first()).toBeVisible({ timeout: 120_000 })
  await expect(alert, `unexpected alert: ${await alert.allInnerTexts()}`).toHaveCount(0)
  await expect(loaded).toBeVisible()
  await expect(page.getByRole('button', { name: 'Load supported geometry' })).toHaveCount(0)
  // Coverage posts one status line, not a canvas overlay; Review opens the check.
  const coverage = page.getByRole('status').filter({ hasText: /^\d+ elements? needs? checking$/ })
  await expect(coverage).toHaveCount(1)
  await page.locator('.status-block[data-coverage]').getByRole('button', { name: 'Review' }).click()
  await expect(page.getByRole('complementary', { name: 'Geometry coverage' })).toBeVisible()
  await expect(coverage).toHaveCount(0)

  const wasm = assets.filter(({ url }) => url.pathname.endsWith('.wasm'))
  expect(wasm.length, 'slopifc.wasm was not requested').toBeGreaterThan(0)
  for (const { url, status, type } of wasm) {
    expect(url.pathname.startsWith(base.pathname), `${url.pathname} is outside ${base.pathname}`).toBe(true)
    expect(status, url.pathname).toBeLessThan(400)
    expect(type, url.pathname).toContain('application/wasm')
  }
  expect(assets.filter(({ status }) => status >= 400).map(({ url, status }) => `${status} ${url.pathname}`)).toEqual([])
  expect(errors).toEqual([])
})
