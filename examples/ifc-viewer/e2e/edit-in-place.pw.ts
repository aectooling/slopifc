import * as ui from './ui'
import type { Page } from '@playwright/test'
import { expect, test } from './corpus-fixture'

/** Whether leaving the page now would ask first. */
function unloadGuarded(page: Page) {
  return page.evaluate(() => {
    const event = new Event('beforeunload', { cancelable: true })
    window.dispatchEvent(event)
    return event.defaultPrevented
  })
}

test('typing and Enter at the first edit intent apply, and hiding the edited model keeps the unload warning', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await (await ui.treeElement(page, 'W300 Concrete facade · East')).click()
  expect(await unloadGuarded(page)).toBe(false)
  // Type straight after the first intent: what lands while the document opens is kept.
  await ui.propertyValue(page, 'Name').dblclick()
  // Type and press Enter straight away: Enter applies the draft once the field exists.
  await page.keyboard.type('Typed facade')
  await page.keyboard.press('Enter')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-unsaved', '1')
  await expect(page.getByRole('textbox', { name: 'Name', exact: true })).toHaveValue('Typed facade')
  expect(await unloadGuarded(page)).toBe(true)
  // Hiding the only model clears the active model; the edits are still unsaved.
  await ui.toggleModelVisibility(page, 1)
  await expect(ui.ledgerStatus(page)).toHaveCount(0)
  expect(await unloadGuarded(page)).toBe(true)
})

test('Esc at the first edit intent reverts what was typed', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  const name = page.getByRole('textbox', { name: 'Name', exact: true })
  await (await ui.treeElement(page, 'W300 Concrete facade · East')).click()
  await ui.propertyValue(page, 'Name').dblclick()
  await page.keyboard.type('Discarded')
  await page.keyboard.press('Escape')
  await expect(name).toHaveValue('W300 Concrete facade · East')
  await expect(name).toHaveAttribute('data-edit-draft', 'false')
  expect(await unloadGuarded(page)).toBe(false)
})

test('Tab at the first edit intent moves on: later keys are not captured for the field', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  const name = page.getByRole('textbox', { name: 'Name', exact: true })
  await (await ui.treeElement(page, 'W300 Concrete facade · East')).click()
  await ui.propertyValue(page, 'Name').dblclick()
  await page.keyboard.press('Tab')
  // If the field was already open, Tab reached the next field and "xy" is a
  // draft there, which is right: only the field left behind is checked.
  await page.keyboard.type('xy')
  await expect(name).toHaveValue('W300 Concrete facade · East')
  await expect(name).toHaveAttribute('data-edit-draft', 'false')
})

test('Enter at the first edit intent is dropped if you move on before the field exists: the draft waits for review', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  const name = page.getByRole('textbox', { name: 'Name', exact: true })
  await (await ui.treeElement(page, 'W300 Concrete facade · East')).click()
  const value = ui.propertyValue(page, 'Name')
  await expect(value).toHaveValue('W300 Concrete facade · East')
  // A slow worker: the document opens well after the next click.
  await page.evaluate(() => {
    for (const proto of [Worker.prototype, MessagePort.prototype] as { postMessage: (...args: unknown[]) => void }[]) {
      const post = proto.postMessage
      proto.postMessage = function (...args) { setTimeout(() => post.apply(this, args), 1500) }
    }
  })
  await value.dblclick()
  await page.keyboard.type('Stale')
  await page.keyboard.press('Enter')
  await (await ui.treeElement(page, 'W300 Concrete facade · North A–C')).click()
  await expect(ui.ledgerStatus(page)).toBeVisible({ timeout: 30_000 })
  // Back on the wall, the draft is shown, unapplied, for review.
  await (await ui.treeElement(page, 'W300 Concrete facade · East')).click()
  await expect(name).toHaveValue('Stale', { timeout: 30_000 })
  await expect(name).toHaveAttribute('data-edit-draft', 'true')
  await page.waitForTimeout(4_000)
  await expect(name).toHaveAttribute('data-edit-draft', 'true')
  await expect(ui.ledgerStatus(page)).not.toHaveAttribute('data-unsaved', /[1-9]/)
})
