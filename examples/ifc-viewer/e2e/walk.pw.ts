import * as ui from './ui'
import { expect, test, type Page } from '@playwright/test'

const closed = { navTab: null, lastTab: 'model', inspectorOpen: false } as const
const walkTool = (page: Page) => ui.tool(page, 'Walk')
const speed = (page: Page) => ui.contextBar(page).locator('output')
const gait = (page: Page, name: 'Walk' | 'Fly') => ui.contextBar(page).getByRole('button', { name, exact: true })
const storey = (page: Page) => ui.contextBar(page).getByRole('button', { name: 'Storey' })
const locked = (page: Page) => page.evaluate(() => document.pointerLockElement !== null)

async function open(page: Page) {
  await ui.openViewer(page, closed)
  await ui.cameraReady(page)
}

test('Space walks where the cursor points; wheel, Shift, E, Q and the storey keys do what the bar says', async ({ page }) => {
  const errors: string[] = []
  page.on('pageerror', error => errors.push(error.message))
  await open(page)
  await page.mouse.move(720, 560)
  await page.keyboard.press('Space')
  await expect(walkTool(page)).toHaveAttribute('aria-pressed', 'true')
  await expect.poll(() => locked(page)).toBe(true)
  await expect(storey(page)).toHaveText('Ground floor')
  await expect(speed(page)).toHaveText('3 m/s')

  await page.mouse.wheel(0, -100)
  await expect(speed(page)).toHaveText('6 m/s')
  await page.keyboard.down('Shift')
  await expect(speed(page)).toHaveText('18 m/s')
  await page.keyboard.up('Shift')
  await expect(speed(page)).toHaveText('6 m/s')

  await page.keyboard.press('PageUp')
  await expect(storey(page)).toHaveText('First floor')
  await page.keyboard.press('PageUp')
  await expect(storey(page)).toHaveText('Mezzanine')
  await page.keyboard.press('PageDown')
  await expect(storey(page)).toHaveText('First floor')

  await page.keyboard.press('e')
  await expect(gait(page, 'Fly')).toHaveAttribute('aria-pressed', 'true')
  await expect(ui.contextBar(page)).toContainText('Q land')
  await page.keyboard.down('q')
  await expect(gait(page, 'Walk')).toHaveAttribute('aria-pressed', 'true')
  await page.keyboard.up('q')

  await page.keyboard.press('Space')
  await expect(walkTool(page)).toHaveAttribute('aria-pressed', 'false')
  await expect.poll(() => locked(page)).toBe(false)
  expect(errors).toEqual([])
})

test('the storey menu and the large map work with a free cursor, and Esc closes the map before it leaves Walk', async ({ page }) => {
  await open(page)
  await walkTool(page).click()
  await expect.poll(() => locked(page)).toBe(true)
  await page.evaluate(() => document.exitPointerLock())
  await expect(ui.contextBar(page)).toContainText('Click the view to look around')

  await storey(page).click()
  await page.getByRole('menuitemradio', { name: 'Mezzanine' }).click()
  await expect(storey(page)).toHaveText('Mezzanine')

  // The keys stay with the view after a click in the bar.
  await page.keyboard.press('m')
  const map = page.getByRole('complementary', { name: 'Floor minimap' })
  await expect(map).toContainText('Pick where to go')
  await expect.poll(async () => (await map.boundingBox())!.width).toBeGreaterThan(500)
  await page.keyboard.press('Escape')
  await expect(map).not.toContainText('Pick where to go')
  await expect(walkTool(page)).toHaveAttribute('aria-pressed', 'true')

  await page.keyboard.press('m')
  await map.getByRole('button', { name: /^Floor minimap/ }).click()
  await expect(map).not.toContainText('Pick where to go')
  await expect(gait(page, 'Walk')).toHaveAttribute('aria-pressed', 'true')
})

test('a toolbar hint names the tool, its key and what it is for', async ({ page }) => {
  await open(page)
  await walkTool(page).hover()
  const hint = page.locator('.tool-hint')
  await expect(hint).toContainText('Walk or fly through the model')
  await expect(hint).toContainText('Space')
  await expect(hint).toContainText('go there')
  await ui.tool(page, 'Section').hover()
  await expect(hint).toHaveCount(1)
  await expect(hint).toContainText('Cut the model with a box')
})
