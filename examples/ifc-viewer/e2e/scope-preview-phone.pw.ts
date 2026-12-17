import * as ui from './ui'
import { expect, test, type Page } from '@playwright/test'
import { observeAuthoringScenes } from './authoring-scene'
import { coordinationIfc } from '../tests/clash-fixture'

// #543: on a phone, Show in model folds its dialog to a bar at the bottom and
// stays modal, as the desktop dialog does. The palette, the tools and Reset
// view cannot run under it, so its undo always meets the view it left. One
// test per repro in the issue, each set up as the issue describes.

const WEST = 'W300 Concrete facade · West'
const EAST = 'W300 Concrete facade · East'
const CORE = 'W250 Concrete core wall · North'
const palette = (page: Page) => page.getByRole('dialog', { name: 'Command palette' })
const preview = (page: Page) => page.locator('dialog.scope-preview[open]')

/** The view strip's chips as `Label value`, read without unfolding it (the dialog is modal). */
const chips = (page: Page) => page.locator('.view-strip .vs-measure .chip').evaluateAll(items =>
  items.map(chip => [...chip.querySelectorAll('.l > span')].map(span => span.textContent).join(' ')))

/** Selects `name` in the tree and presses `key` on the canvas: H hides, I isolates, G ghosts the others. */
async function keyOn(page: Page, name: string, key: string) {
  await (await ui.treeElement(page, name)).first().click()
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press(key)
}

/**
 * `before` sets up the view at desktop width. Then, on a phone, Show in model
 * on the West facade's shared FireRating. Returns the chips from before.
 */
async function previewOnPhone(page: Page, before?: () => Promise<void>) {
  await observeAuthoringScenes(page)
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  await before?.()
  const start = await chips(page)
  await page.setViewportSize({ width: 390, height: 844 })
  await ui.startEditing(page)
  await ui.chooseSelect(page)
  await (await ui.treeElement(page, WEST)).first().click()
  await page.getByRole('button', { name: /^Selected: / }).click()
  await expect(ui.propertiesPanel(page)).toBeVisible()
  const shared = ui.propertiesPanel(page).locator('.sec').filter({ has: page.locator('.badge', { hasText: /Shared/ }) }).first()
  await ui.editField(shared, 'FireRating', 'REI 90')
  await page.getByRole('button', { name: 'Show in model' }).click()
  await expect(preview(page)).toBeVisible()
  await expect.poll(() => chips(page)).toContainEqual(expect.stringMatching(/^Isolated \d+$/))
  return start
}

/**
 * Everything the issue reached under the preview: Ctrl+K, the Section key and
 * Reset view, with focus in the bar and with focus fallen to the page. None of
 * them runs, and the preview's own view stays as it was.
 */
async function reachOutside(page: Page) {
  const during = await chips(page)
  // The preview is the page's modal: the tools and the strip are under its backdrop.
  expect(await page.evaluate(() => document.querySelector('dialog:modal')?.classList.contains('scope-preview'))).toBe(true)
  for (const blur of [false, true]) {
    if (blur) await page.evaluate(() => (document.activeElement as HTMLElement | null)?.blur())
    await page.keyboard.press('ControlOrMeta+k')
    await page.keyboard.press('x')
  }
  // Reset view sits under the top bar, clear of the bar at the bottom: a press there meets the backdrop.
  const reset = await page.locator('.view-strip > .reset').boundingBox()
  expect(reset).not.toBeNull()
  await page.mouse.click(reset!.x + reset!.width / 2, reset!.y + reset!.height / 2)
  await expect(palette(page)).toHaveCount(0)
  await expect(preview(page)).toBeVisible()
  await expect(ui.tool(page, 'Section')).toHaveAttribute('aria-pressed', 'false')
  expect(await chips(page)).toEqual(during)
}

/** Cancel ends the preview: the view is exactly the one it started from. */
async function cancel(page: Page, start: string[]) {
  await preview(page).getByRole('button', { name: 'Cancel' }).click()
  await expect(page.locator('dialog.edit-dialog[open]')).toHaveCount(0)
  await expect.poll(() => chips(page)).toEqual(start)
}

test('#543 hidden outside the scope: Ctrl+K cannot reach past the preview, and Cancel keeps the hide', async ({ page }) => {
  const start = await previewOnPhone(page, async () => {
    await keyOn(page, CORE, 'h')
    await expect.poll(() => chips(page)).toEqual(['Hidden 1'])
  })
  await reachOutside(page)
  await cancel(page, start)
})

test('#543 isolated: the preview over an isolation ends on the same isolation', async ({ page }) => {
  const start = await previewOnPhone(page, async () => {
    await keyOn(page, CORE, 'i')
    await expect.poll(() => chips(page)).toEqual(['Isolated 1'])
  })
  await reachOutside(page)
  await cancel(page, start)
})

test('#543 hidden inside the scope: the preview shows the member, and Cancel hides it again', async ({ page }) => {
  const start = await previewOnPhone(page, async () => {
    await keyOn(page, EAST, 'h')
    await expect.poll(() => chips(page)).toEqual(['Hidden 1'])
  })
  // The preview shows every member of the scope, East included.
  expect(await chips(page)).not.toContain('Hidden 1')
  await reachOutside(page)
  await cancel(page, start)
})

test('#543 two hides: nothing under the preview can drop the unrelated one', async ({ page }) => {
  const start = await previewOnPhone(page, async () => {
    await keyOn(page, EAST, 'h')
    await keyOn(page, CORE, 'h')
    await expect.poll(() => chips(page)).toEqual(['Hidden 2'])
  })
  await reachOutside(page)
  await cancel(page, start)
})

test('#543 Ghost: Reset view cannot run under the preview, so Cancel brings back the Ghost the user set', async ({ page }) => {
  const start = await previewOnPhone(page, async () => {
    await keyOn(page, WEST, 'g')
    await expect.poll(() => chips(page)).toContain('Ghost')
  })
  // The preview turns Ghost off while it shows.
  expect(await chips(page)).not.toContain('Ghost')
  await reachOutside(page)
  await cancel(page, start)
  expect(start).toContain('Ghost')
})

test('#543 Section: the preview is a full-width bar at the bottom, and Section cannot open under it', async ({ page }) => {
  const start = await previewOnPhone(page)
  const bar = (await preview(page).boundingBox())!
  expect(bar.x).toBe(0)
  expect(bar.width).toBe(390)
  expect(bar.y + bar.height).toBeCloseTo(844, 0)
  await reachOutside(page)
  // Back to scope returns to the dialog as a sheet; Cancel there ends it all.
  await preview(page).getByRole('button', { name: 'Back to scope' }).click()
  await expect(preview(page)).toHaveCount(0)
  const dialog = page.locator('dialog.edit-dialog[open]')
  await expect(dialog).toBeVisible()
  await dialog.getByRole('button', { name: 'Cancel' }).click()
  await expect(dialog).toHaveCount(0)
  await expect.poll(() => chips(page)).toEqual(start)
})

test('on a phone, the scope preview owns Esc: one press steps back, and a held Esc does not close the dialog', async ({ page }) => {
  await previewOnPhone(page)
  const esc = (init: { isComposing?: boolean; repeat?: boolean }) => page.evaluate(({ isComposing = false, repeat = false }) =>
    (document.activeElement ?? document.body).dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true, isComposing, repeat })), init)
  // Esc that ends an IME composition, or repeats from a held key, closes nothing.
  await esc({ isComposing: true })
  await esc({ repeat: true })
  await expect(preview(page)).toBeVisible()
  // A real held Esc: the press steps back to the scope list, and the key's
  // trusted repeats must not fire the dialog's native cancel and close it.
  const cdp = await page.context().newCDPSession(page)
  const key = { key: 'Escape', code: 'Escape', windowsVirtualKeyCode: 27, nativeVirtualKeyCode: 27 }
  await cdp.send('Input.dispatchKeyEvent', { type: 'rawKeyDown', ...key })
  const dialog = page.locator('dialog.edit-dialog[open]')
  await expect(preview(page)).toHaveCount(0)
  await expect(dialog).toBeVisible()
  for (let repeat = 0; repeat < 3; repeat++) await cdp.send('Input.dispatchKeyEvent', { type: 'rawKeyDown', autoRepeat: true, ...key })
  await cdp.send('Input.dispatchKeyEvent', { type: 'keyUp', ...key })
  await page.waitForTimeout(200)
  await expect(dialog).toBeVisible()
})

/** The viewport scene's materials that clip: the cut as drawn. */
const clippingMaterials = (page: Page) => page.evaluate(() => {
  type Item = { material?: { clippingPlanes?: unknown[] | null } | { clippingPlanes?: unknown[] | null }[] }
  let count = 0
  window.authoringScenes.find(scene => scene.__r3f?.root)?.traverse(object => {
    const material = (object as Item).material
    for (const item of Array.isArray(material) ? material : material ? [material] : []) if (item.clippingPlanes?.length) count++
  })
  return count
})

test('on a phone, a scope preview over a topic\'s cut hides the cut, and its end draws it again', async ({ page }) => {
  const start = await previewOnPhone(page, async () => {
    await ui.toggleSection(page)
    await ui.openBcf(page)
    await page.getByLabel('New topic title').fill('Facade cut')
    await page.getByRole('button', { name: 'Create topic' }).click()
    await page.getByRole('button', { name: 'Capture viewpoint' }).click()
    await ui.viewpoint(page, 1).click()
    await expect.poll(() => chips(page)).toContain('Section')
    await expect.poll(() => clippingMaterials(page)).toBeGreaterThan(0)
  })
  expect(await chips(page)).not.toContain('Section')
  await expect.poll(() => clippingMaterials(page)).toBe(0)
  await reachOutside(page)
  await cancel(page, start)
  await expect.poll(() => clippingMaterials(page)).toBeGreaterThan(0)
})

test('on a phone, a file dropped over the scope preview is refused: no overlay, no second model, the preview stays', async ({ page }) => {
  const start = await previewOnPhone(page)
  // A real IFC, so only the refusal keeps it out.
  const drag = (type: 'dragenter' | 'dragover' | 'drop') => page.evaluate(({ type, text }) => {
    const dataTransfer = new DataTransfer()
    dataTransfer.items.add(new File([text], 'coordination.ifc'))
    document.elementFromPoint(195, 300)!.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, clientX: 195, clientY: 300, dataTransfer }))
  }, { type, text: coordinationIfc() })
  await drag('dragenter')
  await drag('dragover')
  await page.waitForTimeout(300)
  await expect(page.locator('strong', { hasText: /^(Release to|Drop to)/ })).toHaveCount(0)
  await drag('drop')
  await page.waitForTimeout(1000)
  await expect(preview(page)).toBeVisible()
  await cancel(page, start)
  await ui.openTab(page, 'model')
  await expect(ui.modelElements(ui.modelPanel(page)).locator('[aria-level="1"]')).toHaveCount(1)
})

test('on a phone, a close the platform makes on its own (a second back press) ends the preview as Cancel does', async ({ page }) => {
  const start = await previewOnPhone(page)
  // Android's back gesture skips a refused cancel the second time and closes the dialog outright.
  await page.evaluate(() => document.querySelector<HTMLDialogElement>('dialog.edit-dialog[open]')!.close())
  await expect(page.locator('dialog.edit-dialog')).toHaveCount(0)
  await expect.poll(() => chips(page)).toEqual(start)
  await expect(page.locator('.title-block')).toHaveCSS('opacity', '1')
})

test('on a phone, the title block and view strip under the modal preview read as inert', async ({ page }) => {
  await previewOnPhone(page)
  await expect(page.locator('.title-block')).toHaveCSS('opacity', '0.4')
  await expect(page.locator('.view-strip')).toHaveCSS('opacity', '0.4')
})
