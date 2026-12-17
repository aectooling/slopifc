import * as ui from './ui'
import { expect, test, type Page } from '@playwright/test'
import { observeAuthoringScenes } from './authoring-scene'
import { dragBoxFace } from './section-drag'

/** Starts a wall and types a length into it. */
async function typedWall(page: Page) {
  await ui.buildTool(page, 'Wall')
  const bar = ui.authoringTools(page)
  const canvas = (await page.locator('canvas[data-engine]').boundingBox())!
  await page.mouse.move(canvas.x + canvas.width * 0.6, canvas.y + canvas.height * 0.85, { steps: 4 })
  await page.mouse.click(canvas.x + canvas.width * 0.6, canvas.y + canvas.height * 0.85)
  await page.mouse.move(canvas.x + canvas.width * 0.7, canvas.y + canvas.height * 0.85, { steps: 4 })
  await page.keyboard.type('400cm')
  await expect(bar.locator('.typed')).toHaveText('400cm')
  return bar
}

// An open popover or menu owns the keys: a half-drawn wall behind it takes
// no typed units, no Tab and no Enter until the popover closes.
test('a popover over a half-drawn wall keeps its keys from the typed length', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  const bar = await typedWall(page)
  await page.getByRole('toolbar', { name: 'Tools' }).getByRole('button', { name: 'View', exact: true }).click()
  const view = page.getByRole('dialog', { name: 'View' })
  await expect(view).toBeVisible()
  await page.keyboard.press('m')
  await page.keyboard.press('Tab')
  await page.keyboard.press('Enter')
  await page.keyboard.press('Escape')
  await expect(view).toHaveCount(0)
  await expect(bar.locator('.typed')).toHaveText('400cm')
  await expect(bar.locator('.typed-cell')).not.toContainText('Locked')
  await expect(bar.locator('.typed-cell')).toContainText('Length')
  await expect(ui.tool(page, 'Build')).toHaveAttribute('aria-pressed', 'true')
})

// The view strip's fold is a popover too.
test('the folded view strip keeps its keys from the typed length', async ({ page }) => {
  await page.setViewportSize({ width: 900, height: 800 })
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  await ui.groupTree(page, 'Class')
  const wall = (await ui.treeElement(page, 'W300 Concrete facade · East')).first()
  await wall.hover()
  await wall.getByRole('button', { name: 'Hide W300 Concrete facade · East' }).click()
  const bar = await typedWall(page)
  const fold = page.getByRole('group', { name: 'View changes' }).getByRole('button', { name: /^\d+ view changes?$/ })
  await fold.click()
  await expect(page.locator('.view-strip-pop')).toBeVisible()
  await page.keyboard.press('m')
  await expect(bar.locator('.typed')).toHaveText('400cm')
  // Esc closes the fold first; the draft keeps its value.
  await page.keyboard.press('Escape')
  await expect(page.locator('.view-strip-pop')).toHaveCount(0)
  await expect(bar.locator('.typed')).toHaveText('400cm')
})

// Build opened while the first edit prepares: its items enable later, and focus follows them in.
test('the Build menu takes focus once its items enable', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  await ui.slowWorkers(page)
  await ui.openBuild(page)
  const menu = page.getByRole('menu', { name: 'Build' })
  if (!await menu.isVisible()) await ui.readyToEdit(page).click()
  const wall = menu.getByRole('menuitemradio', { name: 'Wall', exact: true })
  await expect(wall).toBeDisabled()
  await ui.slowWorkers(page, false)
  // Focus follows the first enabled item until everything is enabled: Wall, and Enter starts it.
  await expect(wall).toBeEnabled({ timeout: 30_000 })
  await expect(wall).toBeFocused()
  await page.keyboard.press('Enter')
  await expect(menu).toHaveCount(0)
  await expect(ui.buildLabel(page)).toContainText('Build · Wall')
})

test('a Section handle drag: Esc puts the box back, and after a release Esc leaves Section', async ({ page }) => {
  await observeAuthoringScenes(page)
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('x')
  await expect(ui.tool(page, 'Section')).toHaveAttribute('aria-pressed', 'true')
  const bar = ui.contextBar(page)
  const hint = bar.locator('.esc')
  const size = bar.locator('.fill .data')
  const before = await size.textContent()
  const drag = () => dragBoxFace(page, size, hint)
  // Esc mid-drag: the box returns and Section stays.
  await drag()
  await page.keyboard.press('Escape')
  await expect(size).toHaveText(before!)
  await page.mouse.up()
  await expect(ui.tool(page, 'Section')).toHaveAttribute('aria-pressed', 'true')
  await expect(hint).toHaveText('Esc exit Section')
  // A released drag keeps its size, and the hint moves on at once.
  await drag()
  await page.mouse.up()
  await expect(size).not.toHaveText(before!)
  await expect(hint).toHaveText('Esc exit Section')
  const resized = await size.textContent()
  await page.keyboard.press('Escape')
  await expect(ui.tool(page, 'Select')).toHaveAttribute('aria-pressed', 'true')
  await ui.tool(page, 'Section').click()
  await expect(size).toHaveText(resized!)
})
