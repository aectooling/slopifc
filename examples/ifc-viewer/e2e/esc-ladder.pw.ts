import * as ui from './ui'
import { expect, test } from '@playwright/test'
import { coordinationIfc } from '../tests/clash-fixture'

// Spec 3.6: Esc undoes one thing per press, innermost first, and the context
// bar's last cell names what the next press will do.
test('six presses of Esc undo six states in order: popover, field, gesture, tool, result focus, selection', async ({ page }) => {
  const errors: string[] = []
  page.on('pageerror', error => errors.push(error.message))
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.openIfc(page, { name: 'coordination.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(coordinationIfc()) })
  await expect(ui.modelLoaded(page, 'coordination.ifc')).toBeVisible()

  // A focused clash and a selection.
  await ui.openClash(page)
  await ui.runClash(page)
  const panel = ui.clashPanel(page)
  await ui.focusClash(page, /Focus hard clash/).click()
  const focused = panel.locator('.rrow[aria-current=true]')
  await expect(focused).toHaveCount(1)
  await ui.openTab(page, 'model')
  await (await ui.treeElement(page, 'Beam')).click()
  const hint = ui.contextBar(page).locator('.esc')
  // A focused result outranks the selection: the stepper holds the bar. Between both
  // sheets it is short of room, so its Esc cell moves to the first cell's tooltip (A2).
  await expect(ui.clashStepper(page).locator('.c').first()).toHaveAttribute('title', 'Esc clear focus')
  // Both sheets closed, so the bars have room for their Esc cell (A2 drops it first).
  await page.locator('.tb-tab[data-tab="model"]').click()
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('p')
  await expect(page.locator('.sheet-insp')).toBeHidden()
  await expect(hint).toHaveText('Esc clear focus')

  // Build, a half-drawn wall with a typed length, and the View popover.
  await ui.buildTool(page, 'Wall')
  const bar = ui.authoringTools(page)
  const canvas = (await page.locator('canvas[data-engine]').boundingBox())!
  await page.mouse.click(canvas.x + canvas.width * 0.5, canvas.y + canvas.height * 0.55)
  await expect(bar.locator('.typed-cell')).toBeVisible()
  await page.mouse.move(canvas.x + canvas.width * 0.6, canvas.y + canvas.height * 0.55)
  await page.keyboard.type('4')
  await expect(bar.locator('.typed')).toHaveText('4')
  await ui.tool(page, 'Build').focus()
  await page.getByRole('toolbar', { name: 'Tools' }).getByRole('button', { name: 'View', exact: true }).click()
  const view = page.getByRole('dialog', { name: 'View' })
  await expect(view).toBeVisible()
  await expect(hint).toHaveText('Esc close')

  // 1. The popover.
  await page.keyboard.press('Escape')
  await expect(view).toHaveCount(0)
  await expect(bar.locator('.typed')).toHaveText('4')
  await expect(hint).toHaveText('Tab next · Enter apply · Esc revert')
  // 2. The typed value.
  await page.keyboard.press('Escape')
  await expect(bar.locator('.typed')).toHaveText('')
  await expect(bar.locator('.typed-cell')).toBeVisible()
  await expect(hint).toHaveText('Tab next · Enter apply · Esc cancel')
  // 3. The half-drawn wall.
  await page.keyboard.press('Escape')
  await expect(bar.locator('.typed-cell')).toHaveCount(0)
  await expect(hint).toHaveText('Esc exit Build')
  await expect(ui.tool(page, 'Build')).toHaveAttribute('aria-pressed', 'true')
  // 4. The tool.
  await page.keyboard.press('Escape')
  await expect(ui.tool(page, 'Select')).toHaveAttribute('aria-pressed', 'true')
  await expect(hint).toHaveText('Esc clear focus')
  // 5. The focused result.
  await page.keyboard.press('Escape')
  await expect(hint).toHaveText('Esc clear')
  await expect(ui.contextBar(page).getByLabel(/^Selected: /)).toBeVisible()
  // 6. The selection.
  await page.keyboard.press('Escape')
  await expect(ui.contextBar(page)).toHaveCount(0)
  // Nothing is left: Esc changes no visibility.
  await page.keyboard.press('Escape')
  await expect(page.getByRole('button', { name: 'Reset view', exact: true })).toHaveCount(0)
  // The clash list is as it was, with no row in focus.
  await ui.openTab(page, 'check')
  await expect(ui.clashRows(page)).not.toHaveCount(0)
  await expect(focused).toHaveCount(0)
  expect(errors).toEqual([])
})

test('the tool keys switch tools and are ignored while typing', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  await page.locator('.frame-canvas').focus()
  for (const [key, name] of [['m', 'Measure'], ['x', 'Section'], ['v', 'Select']] as const) {
    await page.keyboard.press(key)
    await expect(ui.tool(page, name)).toHaveAttribute('aria-pressed', 'true')
  }
  // Leaving Section keeps the cut: the view strip names it, and Reset view undoes it.
  await expect(page.getByRole('button', { name: 'Reset view', exact: true })).toBeVisible()
  expect(await ui.viewChips(page)).toContain('Section')
  // The Section chip reopens the tool on its cut.
  await page.locator('.view-strip > [data-chip="section"] .l, .view-strip-pop > [data-chip="section"] .l').click()
  await expect(ui.tool(page, 'Section')).toHaveAttribute('aria-pressed', 'true')
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('v')
  await ui.openTab(page, 'model')
  await page.getByRole('textbox', { name: 'Find element' }).focus()
  await page.keyboard.type('mxb')
  await expect(ui.tool(page, 'Select')).toHaveAttribute('aria-pressed', 'true')
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('b')
  await expect(ui.tool(page, 'Build')).toHaveAttribute('aria-pressed', 'true')
  await expect(ui.contextBar(page).locator('.esc')).toHaveText('Esc exit Build')
})

test('a typed length takes its units, and tool letters never throw the draft away', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  await ui.buildTool(page, 'Wall')
  const bar = ui.authoringTools(page)
  const canvas = (await page.locator('canvas[data-engine]').boundingBox())!
  await page.mouse.move(canvas.x + canvas.width * 0.6, canvas.y + canvas.height * 0.85, { steps: 4 })
  await page.mouse.click(canvas.x + canvas.width * 0.6, canvas.y + canvas.height * 0.85)
  await page.mouse.move(canvas.x + canvas.width * 0.7, canvas.y + canvas.height * 0.85, { steps: 4 })
  await expect(bar.locator('.typed-cell')).toContainText('Length')
  await page.keyboard.type('4m')
  await expect(bar.locator('.typed')).toHaveText('4m')
  await expect(ui.tool(page, 'Build')).toHaveAttribute('aria-pressed', 'true')
  await page.keyboard.press('Backspace'); await page.keyboard.press('Backspace')
  await page.keyboard.type('400cm')
  await expect(bar.locator('.typed')).toHaveText('400cm')
  // V, X, B and Space are ignored while the wall is half drawn.
  for (const key of ['v', 'x', 'b', ' ']) await page.keyboard.press(key === ' ' ? 'Space' : key)
  await expect(ui.tool(page, 'Build')).toHaveAttribute('aria-pressed', 'true')
  await expect(bar.locator('.typed')).toHaveText('400cm')
  await expect(bar.locator('.typed-cell')).toContainText('Length')
})

test('Delete asks to delete the selection under Select, and not in Build', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  const canvas = (await page.locator('canvas[data-engine]').boundingBox())!
  await page.mouse.click(canvas.x + canvas.width * 0.5, canvas.y + canvas.height * 0.6)
  await expect(ui.contextBar(page).getByLabel(/^Selected: /)).toBeVisible()
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('Delete')
  const dialog = page.getByRole('dialog', { name: /^Delete / })
  await expect(dialog).toBeVisible()
  await dialog.getByRole('button', { name: 'Cancel' }).click()
  await expect(dialog).toHaveCount(0)
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('b')
  await expect(ui.tool(page, 'Build')).toHaveAttribute('aria-pressed', 'true')
  await page.keyboard.press('Delete')
  // A barrier: Export runs on the same edit queue, so a delete plan queued by
  // Delete would open before it. Export opening first proves Delete queued nothing.
  await page.keyboard.press('ControlOrMeta+s')
  await expect(ui.exportDialog(page)).toBeVisible()
  await expect(dialog).toHaveCount(0)
})
