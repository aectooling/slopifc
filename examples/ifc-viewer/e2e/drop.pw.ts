import * as ui from './ui'
import { expect, test, type Page } from '@playwright/test'
import { coordinationIfc } from '../tests/clash-fixture'

/** A file dragged to (x, y): each event goes to the element there, as a real drag's does. */
function drag(page: Page, type: 'dragenter' | 'dragover' | 'drop', x: number, y: number) {
  return page.evaluate(({ type, x, y, text }) => {
    const dataTransfer = new DataTransfer()
    dataTransfer.items.add(new File([text], 'coordination.ifc'))
    document.elementFromPoint(x, y)!.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, clientX: x, clientY: y, dataTransfer }))
  }, { type, x, y, text: coordinationIfc() })
}

const lit = (page: Page) => page.locator('strong', { hasText: /^Release to (add|replace)$/ })
const roots = (page: Page) => ui.modelElements(ui.modelPanel(page)).locator('[aria-level="1"]')

// The overlay and the drop split the window the same way on both sides of the
// phone breakpoint: the half that lights up under the pointer is what the drop does.
for (const width of [719, 720, 760]) {
  test(`at ${width} px the lit drop half is the one under the pointer, and the drop does what it says`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 })
    await ui.openViewer(page)
    await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
    // Left and low: the left half side by side (add), the lower half stacked (replace).
    const x = width / 4, y = 700
    await drag(page, 'dragenter', x, y)
    await drag(page, 'dragover', x, y)
    await expect(lit(page)).toHaveCount(1)
    const half = (await lit(page).locator('..').boundingBox())!
    expect(x >= half.x && x <= half.x + half.width && y >= half.y && y <= half.y + half.height).toBe(true)
    const adds = (await lit(page).textContent()) === 'Release to add'
    expect(adds).toBe(width > 719)
    await drag(page, 'drop', x, y)
    await expect(lit(page)).toHaveCount(0)
    await expect(ui.modelLoaded(page, 'coordination.ifc', adds ? 2 : 1)).toBeVisible()
    await expect(roots(page)).toHaveCount(adds ? 2 : 1)
  })
}

test('a file dropped while a modal dialog is open is refused: no overlay, no model, and the dialog stays', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.startEditing(page)
  await ui.chooseSelect(page)
  await (await ui.treeElement(page, 'W300 Concrete facade · West')).first().click()
  const shared = ui.propertiesPanel(page).locator('.sec').filter({ has: page.locator('.badge', { hasText: /Shared/ }) }).first()
  await ui.editField(shared, 'FireRating', 'REI 90')
  await page.getByRole('button', { name: 'Show in model' }).click()
  const dialog = page.locator('dialog.edit-dialog[open]')
  await expect(dialog).toBeVisible()
  expect(await page.evaluate(() => !!document.querySelector('dialog:modal'))).toBe(true)
  // Over the backdrop, left of the dialog.
  await drag(page, 'dragenter', 60, 450)
  await drag(page, 'dragover', 60, 450)
  await expect(page.getByRole('status').filter({ hasText: /drop target active/ })).toHaveCount(0)
  await expect(lit(page)).toHaveCount(0)
  await drag(page, 'drop', 60, 450)
  await page.waitForTimeout(1000)
  await expect(roots(page)).toHaveCount(1)
  await expect(dialog).toBeVisible()
})
