import { readFile } from 'node:fs/promises'
import { fileURLToPath } from 'node:url'
import { expect, test, type Page } from '@playwright/test'
import * as ui from './ui'

/** A first visit: no sheet was left open, so the shell starts at rest. */
const AT_REST: ui.ShellState = { navTab: null, lastTab: 'model', inspectorOpen: false }

async function open(page: Page) {
  await ui.openViewer(page, AT_REST)
  await expect(page.locator('.tb-name')).toHaveAttribute('data-active-model', ui.SAMPLE)
  await ui.cameraReady(page)
}

/** Picks the element at the middle of the window, where the fitted model sits. */
async function pick(page: Page) {
  const size = page.viewportSize()!
  await page.mouse.click(size.width / 2, size.height / 2)
  await expect(page.getByRole('group', { name: 'Context' }).getByLabel(/^Selected: /)).toBeVisible()
}

const navigator = (page: Page) => page.getByRole('region', { name: 'Navigator' })
const inspector = (page: Page) => page.getByRole('region', { name: 'Inspector' })
const tools = (page: Page) => page.getByRole('toolbar', { name: 'Tools' })

/** Pairs of bars, blocks and sheets that overlap by more than a shared 1 px rule. */
function overlaps(page: Page) {
  return page.evaluate(() => {
    const parts = ['.toolbar', '.ctx', '.status-block', '.view-strip', '.sheet-nav', '.sheet-insp']
      .flatMap(name => [...document.querySelectorAll(name)].filter(node => node.checkVisibility()).map(node => ({ name, box: node.getBoundingClientRect() })))
    const hits: string[] = []
    parts.forEach((a, i) => parts.slice(i + 1).forEach(b => {
      const x = Math.min(a.box.right, b.box.right) - Math.max(a.box.left, b.box.left)
      const y = Math.min(a.box.bottom, b.box.bottom) - Math.max(a.box.top, b.box.top)
      if (x > 1 && y > 1) hits.push(`${a.name} over ${b.name}`)
    }))
    return hits
  })
}

/** A long error: the status block wraps it, at a readable width, clear of every bar and sheet. */
async function showLongError(page: Page) {
  const name = `${'a-long-file-name-that-is-not-an-ifc-model-'.repeat(3)}at-all.txt`
  await page.locator('input[type=file][accept=".ifc"][multiple]').setInputFiles({ name, mimeType: 'text/plain', buffer: Buffer.from('x') })
  await expect(page.locator('.status-block')).toContainText(`Skipped unsupported file: ${name}`)
}

async function expectClearBottomEdge(page: Page, state: string) {
  await expect(page.locator('.status-block')).toBeVisible()
  await expect(page.getByRole('button', { name: 'Reset view' })).toBeVisible()
  await expect(page.getByRole('group', { name: 'Context' })).toBeVisible()
  expect(await overlaps(page), state).toEqual([])
  expect((await page.locator('.status-block').boundingBox())!.width, state).toBeGreaterThanOrEqual(280)
}

test('sheets rest closed, Esc closes popovers first, the inspector opens once and returns focus', async ({ page }) => {
  await open(page)
  await expect(navigator(page)).toBeHidden()
  await expect(inspector(page)).toBeHidden()

  await ui.openTab(page, 'model')
  await expect(navigator(page)).toBeVisible()
  const view = tools(page).getByRole('button', { name: 'View', exact: true })
  await view.click()
  await expect(page.getByRole('dialog', { name: 'View' })).toBeVisible()
  await page.keyboard.press('Escape')
  await expect(page.getByRole('dialog', { name: 'View' })).toHaveCount(0)
  await expect(view).toBeFocused()
  await page.keyboard.press('Escape')
  await expect(navigator(page)).toBeVisible()

  // The file menu takes Escape too, and its items take the arrow keys.
  await page.locator('.tb-name').click()
  const menu = page.getByRole('menu', { name: 'File' })
  await expect(menu.getByRole('menuitem', { name: 'Open…' })).toBeFocused()
  await page.keyboard.press('ArrowDown')
  await expect(menu.getByRole('menuitem', { name: 'Add model…' })).toBeFocused()
  await page.keyboard.press('End')
  await expect(menu.getByRole('menuitem', { name: 'About' })).toBeFocused()
  await page.keyboard.press('Escape')
  await expect(menu).toHaveCount(0)
  await expect(page.locator('.tb-name')).toBeFocused()

  // The first selection opens the inspector; closing it returns focus to the canvas.
  await pick(page)
  await expect(inspector(page)).toBeVisible()
  await inspector(page).getByRole('button', { name: 'Close inspector' }).click()
  await expect(inspector(page)).toBeHidden()
  await expect(page.getByRole('main', { name: 'Model viewport' })).toBeFocused()
  await page.keyboard.press('p')
  await expect(inspector(page)).toBeVisible()

})

test('below 1100 px one sheet shows at a time', async ({ page }) => {
  await page.setViewportSize({ width: 900, height: 800 })
  await open(page)
  await ui.openTab(page, 'model')
  await pick(page)
  await expect(inspector(page)).toBeVisible()
  await expect(navigator(page)).toBeHidden()
  await ui.openTab(page, 'model')
  await expect(navigator(page)).toBeVisible()
  await expect(inspector(page)).toBeHidden()
})

test('the phone sheet has two heights and View stays on screen', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 })
  await open(page)
  await ui.openTab(page, 'model')
  const sheet = navigator(page)
  await expect.poll(async () => (await sheet.boundingBox())?.height).toBe(320)
  await sheet.getByRole('button', { name: 'Expand sheet' }).click()
  await expect.poll(async () => (await sheet.boundingBox())?.y).toBe(45)
  await sheet.getByRole('button', { name: 'Collapse sheet' }).click()
  await expect.poll(async () => (await sheet.boundingBox())?.height).toBe(320)
  await sheet.getByRole('button', { name: 'Close sheet' }).click()
  await expect(sheet).toBeHidden()
  await expect(page.locator('.tb-tab[data-tab="model"]')).toBeFocused()

  await tools(page).getByRole('button', { name: 'View', exact: true }).click()
  const box = (await page.getByRole('dialog', { name: 'View' }).boundingBox())!
  expect(box.x).toBeGreaterThanOrEqual(0)
  expect(box.x + box.width).toBeLessThanOrEqual(390)
})

for (const [width, height] of [[1440, 900], [1280, 720], [1100, 800], [900, 800]] as const) {
  test(`the bottom edge never overlaps at ${width} px`, async ({ page }) => {
    await page.setViewportSize({ width, height })
    await open(page)
    await pick(page)
    await ui.setColour(page, 'class')
    await showLongError(page)
    await expect(inspector(page)).toBeVisible()
    await expectClearBottomEdge(page, 'inspector')
    await page.keyboard.press('p')
    await expect(inspector(page)).toBeHidden()
    await expectClearBottomEdge(page, 'no sheet')
    await ui.openTab(page, 'model')
    await expectClearBottomEdge(page, 'navigator')
    await page.keyboard.press('p')
    await expect(inspector(page)).toBeVisible()
    await expectClearBottomEdge(page, width >= 1100 ? 'both sheets' : 'inspector again')
  })
}

test('on a phone each new selection brings Properties back', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 })
  await open(page)
  await pick(page)
  await expect(inspector(page)).toBeVisible()
  await inspector(page).getByRole('button', { name: 'Close sheet' }).click()
  await expect(inspector(page)).toBeHidden()
  await pick(page)
  await expect(inspector(page)).toBeVisible()
})

test('with Build on, Esc closes the open popover or menu and Build stays on', async ({ page }) => {
  await open(page)
  await ui.startEditing(page)
  const build = ui.readyToEdit(page)
  await expect(build).toHaveAttribute('aria-pressed', 'true')
  await page.locator('.tb-name').click()
  await expect(page.getByRole('menu', { name: 'File' })).toBeVisible()
  await page.keyboard.press('Escape')
  await expect(page.getByRole('menu', { name: 'File' })).toHaveCount(0)
  await expect(build).toHaveAttribute('aria-pressed', 'true')
  // Escape leaves focus where it is when it was outside the popover.
  await ui.openTab(page, 'model')
  await tools(page).getByRole('button', { name: 'View', exact: true }).click()
  const find = page.getByRole('textbox', { name: 'Find element' })
  await find.focus()
  await page.keyboard.press('Escape')
  await expect(page.getByRole('dialog', { name: 'View' })).toHaveCount(0)
  await expect(find).toBeFocused()
  await expect(build).toHaveAttribute('aria-pressed', 'true')
})

test('comparing two files from an empty workspace shows the result in Changes', async ({ page }) => {
  const sample = fileURLToPath(new URL('../public/sample.ifc', import.meta.url))
  await open(page)
  await ui.removeModel(page, ui.SAMPLE)
  await expect(ui.emptyState(page)).toBeVisible()
  await page.getByRole('button', { name: 'Compare two files' }).click()
  // No dialog: the Changes tab opens on its Before and After pickers.
  const changes = page.locator('.tb-tab[data-tab="changes"]')
  await expect(changes).toBeEnabled()
  await expect(changes).toHaveAttribute('aria-expanded', 'true')
  await navigator(page).getByLabel('Before IFC file').setInputFiles(sample)
  await expect(navigator(page).getByRole('status').filter({ hasText: 'Choose the other end to compare.' })).toBeVisible()
  await navigator(page).getByLabel('After IFC file').setInputFiles(sample)
  await expect(navigator(page).getByRole('list', { name: 'Affected products' })).toBeVisible()
  // No workspace model, so no lens chip: the tab carries the way out.
  const notice = navigator(page).getByRole('status').filter({ hasText: 'The scene does not show this comparison.' })
  await notice.getByRole('button', { name: 'End comparison' }).click()
  await expect(navigator(page).getByRole('list', { name: 'Affected products' })).toHaveCount(0)
  await expect(ui.emptyState(page)).toBeVisible()
})

test('unsaved work in a hidden model stays counted in the title block', async ({ page }) => {
  const simple = fileURLToPath(new URL('../tests/fixtures/viewer-simple.ifc.txt', import.meta.url))
  await ui.openViewer(page)
  await ui.cameraReady(page)
  // Rename a wall in place.
  await (await ui.treeElement(page, 'W300 Concrete facade · East')).click()
  await expect(ui.propertyValue(page, 'Name')).toHaveValue('W300 Concrete facade · East')
  await ui.editField(page, 'Name', 'Renamed facade')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-unsaved', '1')
  // A second model, then hide the edited one: the clean model becomes active.
  await ui.addModels(page, { name: 'simple.ifc', mimeType: 'application/octet-stream', buffer: await readFile(simple) })
  await expect(ui.modelLoaded(page, 'simple.ifc', 2)).toBeVisible()
  await ui.toggleModelVisibility(page, 1)
  await expect(page.locator('.tb-name')).toHaveAttribute('data-active-model', 'simple.ifc')
  // With every sheet closed, the title block still shows the unsaved record.
  await page.locator('.tb-tab[aria-expanded="true"]').click()
  const close = inspector(page).getByRole('button', { name: 'Close inspector' })
  if (await close.isVisible()) await close.click()
  await expect(page.locator('.sheet:not([hidden])')).toHaveCount(0)
  await expect(page.locator('.tb-name').getByLabel('Unsaved changes')).toBeVisible()
  await expect(page.locator('.tb-tab[data-tab="changes"]').getByLabel('1 unsaved changes')).toBeVisible()
  // Changes says where the work is.
  await ui.openTab(page, 'changes')
  await expect(navigator(page).locator('.changes-head')).toContainText('No changes in this model · 1 unsaved in other models')
})
