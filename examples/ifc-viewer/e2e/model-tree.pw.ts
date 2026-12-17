import { fileURLToPath } from 'node:url'
import { expect, test, type Page } from '@playwright/test'
import * as ui from './ui'

const sample = fileURLToPath(new URL('../public/sample.ifc', import.meta.url))

const focused = (page: Page) => page.locator(':focus')
/** Dark pixels the 3D scene draws (edges and shading), with the chrome and datum tags masked out. */
async function scenePixels(page: Page) {
  const canvas = page.getByRole('main', { name: 'Model viewport' }).locator('canvas').first()
  const png = (await canvas.screenshot({ mask: [ui.chrome(page), page.locator('.datum-tag')], maskColor: '#ffffff' })).toString('base64')
  return canvas.evaluate(async (_, data) => {
    const image = new Image()
    image.src = 'data:image/png;base64,' + data
    await image.decode()
    const context = Object.assign(document.createElement('canvas'), { width: image.width, height: image.height }).getContext('2d')!
    context.drawImage(image, 0, 0)
    const pixels = context.getImageData(0, 0, image.width, image.height).data
    let dark = 0
    for (let i = 0; i < pixels.length; i += 4) if (pixels[i] + pixels[i + 1] + pixels[i + 2] < 3 * 150) dark++
    return dark
  }, png)
}
const scrollTree = (page: Page, top: number) => ui.modelPanel(page).locator('.tree-scroll').evaluate((element, top) => {
  element.scrollTop = top
  element.dispatchEvent(new Event('scroll'))
}, top)

test('keyboard focus stays in the tree: Show more and a row scrolled out of view', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await ui.groupTree(page, 'Class')
  const tree = ui.modelElements(ui.modelPanel(page))

  // Enter on `Show n more` moves focus to the first row it revealed.
  await ui.treeGroup(page, 'IfcMember').focus()
  await page.keyboard.press('ArrowRight')
  const more = tree.getByRole('treeitem', { name: /^Show \d+ more of \d+$/ })
  await scrollTree(page, 100_000)
  await more.focus()
  await page.keyboard.press('Enter')
  await expect(more).toHaveCount(0)
  await expect(focused(page)).toHaveAttribute('role', 'treeitem')
  await expect(focused(page)).toHaveAttribute('aria-label', /#\d+$/)

  // The focused row keeps the tab stop when it scrolls out of the window.
  const key = await focused(page).getAttribute('data-key')
  await scrollTree(page, 0)
  await ui.modelPanel(page).getByRole('textbox', { name: 'Find element' }).focus()
  await page.keyboard.press('Tab')
  await expect(focused(page)).toHaveAttribute('data-key', key!)
})

test('Rooms and Grids rows have row actions; a group click selects what it holds; only the active root is bold', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  const tree = ui.modelElements(ui.modelPanel(page))

  // Grids are datums: their Isolate and Hide show, disabled, with the reason.
  const grids = ui.treeGroup(page, 'Grids')
  await grids.hover()
  await expect(grids.getByRole('button', { name: 'Isolate Grids' })).toBeDisabled()
  await expect(grids.getByRole('button', { name: 'Isolate Grids' })).toHaveAttribute('title', 'Grids cannot be isolated')
  await expect(grids.getByRole('button', { name: 'Hide Grids' })).toBeDisabled()
  await grids.click()
  await expect(grids).toHaveAttribute('aria-selected', 'true')

  // A Rooms node isolates and hides its rooms, and a click selects them.
  await ui.treeGroup(page, 'Ground floor').focus()
  await page.keyboard.press('ArrowRight')
  const rooms = tree.getByRole('treeitem', { name: 'Rooms', exact: true }).first()
  await rooms.focus()
  await page.keyboard.press('ArrowRight')
  await rooms.click()
  await expect(rooms).toHaveAttribute('aria-selected', 'true')
  await rooms.hover()
  await rooms.getByRole('button', { name: 'Isolate Rooms' }).click()
  // Building geometry hides rooms, so isolating rooms shows them in Rooms: the scene still draws.
  await expect.poll(() => ui.viewChips(page)).toEqual([expect.stringMatching(/^Isolated [1-9]\d*$/), 'Rooms'])
  await expect.poll(() => scenePixels(page)).toBeGreaterThan(10_000)

  // A room row hides like any element row.
  const room = tree.getByRole('treeitem', { level: 4 }).filter({ hasText: 'm²' }).first()
  await room.hover()
  await room.getByRole('button', { name: /^Hide / }).click()
  await expect.poll(() => ui.viewChips(page)).toEqual([expect.stringMatching(/^Isolated /), 'Hidden 1', 'Rooms'])

  // The rooms' isolation entered Rooms, so the Rooms chip's × ends it too: the building draws again.
  await ui.removeViewChip(page, 'Rooms')
  await expect.poll(() => ui.viewChips(page)).toEqual(['Hidden 1'])
  await expect.poll(() => scenePixels(page)).toBeGreaterThan(10_000)

  // The active root alone is bold, with its dot.
  await ui.addModels(page, sample)
  const roots = tree.getByRole('treeitem', { level: 1 })
  await expect(roots).toHaveCount(2)
  const weight = (index: number) => roots.nth(index).locator('.nm').evaluate(element => getComputedStyle(element).fontWeight)
  await expect.poll(() => Promise.all([weight(0), weight(1)])).toEqual(['400', expect.stringMatching(/^[6-9]00$/)])
  await expect(roots.nth(1).locator('.dot')).toHaveCount(1)
  await expect(roots.nth(0).locator('.dot')).toHaveCount(0)
})

test('a row chosen in Find stays open and in view once the query clears', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  const row = (await ui.treeElement(page, 'W300 Concrete facade · East')).first()
  await row.click()
  await ui.modelPanel(page).getByRole('textbox', { name: 'Find element' }).fill('')
  await expect(row).toBeInViewport()
  await expect(row).toHaveAttribute('aria-selected', 'true')
})

// #536: a Shift-click range selects rows, not the text between them.
test('a Shift-click range in the tree selects rows, not their text', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await ui.groupTree(page, 'Class')
  await ui.treeGroup(page, 'IfcMember').focus()
  await page.keyboard.press('ArrowRight')
  const rows = ui.modelElements(ui.modelPanel(page)).getByRole('treeitem', { name: /#\d+$/ })
  await rows.nth(0).click()
  await rows.nth(4).click({ modifiers: ['Shift'] })
  await expect(ui.modelElements(ui.modelPanel(page)).locator('[role=treeitem][aria-selected=true]')).toHaveCount(5)
  expect(await page.evaluate(() => window.getSelection()?.toString() ?? '')).toBe('')
})
