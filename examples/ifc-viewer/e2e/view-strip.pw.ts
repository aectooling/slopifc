import { expect, test } from '@playwright/test'
import * as ui from './ui'

// S3: the view strip lists each way the view differs from the file, one chip each.
test('hide, isolate, ghost, cut and lens each add one chip; × removes only its own; Reset view clears all', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  const chips = () => ui.viewChips(page)
  const strip = page.getByRole('group', { name: 'View changes' })

  // A fresh model shows no chips: spaces and openings hidden at load are the baseline.
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await expect(strip).toHaveCount(0)

  // Hide: an element row's eye.
  const wall = (await ui.treeElement(page, 'W300 Concrete facade · East')).first()
  await wall.hover()
  await wall.getByRole('button', { name: 'Hide W300 Concrete facade · East' }).click()
  await expect.poll(chips).toEqual(['Hidden 1'])

  // Isolate: a storey row's Isolate.
  await (await ui.storeyAction(page, 'Isolate', 'First floor')).click()
  await expect.poll(chips).toEqual([expect.stringMatching(/^Isolated \d+$/), 'Hidden 1'])

  // Ghost: the selection bar's Ghost others.
  await (await ui.treeElement(page, 'W300 Concrete facade · North A–C')).first().click()
  await page.getByRole('group', { name: 'Context' }).getByRole('button', { name: 'Ghost others', exact: true }).click()
  await expect.poll(chips).toEqual([expect.stringMatching(/^Isolated /), 'Hidden 1', 'Ghost'])

  // Cut: a storey row's Cut plan, 1.1 m above the level.
  await (await ui.storeyAction(page, 'Cut plan', 'Ground floor')).click()
  await expect.poll(chips).toEqual([expect.stringMatching(/^Isolated /), 'Hidden 1', 'Ghost', 'Storey Ground floor'])

  // Lens: Group by Class turns on the Class lens, first in the strip.
  await ui.groupTree(page, 'Class')
  const all = ['Lens Class', expect.stringMatching(/^Isolated /), 'Hidden 1', 'Ghost', 'Storey Ground floor']
  await expect.poll(chips).toEqual(all)

  // Each × removes only its own change.
  for (const [label, prefix] of [['Ghost', 'Ghost'], ['Hidden', 'Hidden'], ['Storey', 'Storey'], ['Lens', 'Lens'], ['Isolated', 'Isolated']] as const) {
    const before = await chips()
    await ui.removeViewChip(page, label)
    await expect.poll(chips).toEqual(before.filter(chip => !chip.startsWith(prefix)))
  }
  await expect(strip).toHaveCount(0)
  // The grouping stays; its lens went with the chip.
  await expect(ui.modelPanel(page).getByRole('group', { name: 'Group by' }).getByRole('button', { name: 'Class' })).toHaveAttribute('aria-pressed', 'true')

  // Reset view clears every change at once.
  await ui.groupTree(page, 'Material')
  await (await ui.storeyAction(page, 'Cut plan', 'First floor')).click()
  await (await ui.storeyAction(page, 'Isolate', 'First floor')).click()
  await expect.poll(async () => (await chips()).length).toBe(2)
  await ui.resetView(page)
  await expect(strip).toHaveCount(0)
})

// A3: chips that do not fit beside the bar fold into `n view changes`.
test('the strip folds its chips when they do not fit', async ({ page }) => {
  await page.setViewportSize({ width: 900, height: 800 })
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await (await ui.storeyAction(page, 'Isolate', 'First floor')).click()
  await (await ui.storeyAction(page, 'Cut plan', 'Ground floor')).click()
  const fold = page.getByRole('group', { name: 'View changes' }).getByRole('button', { name: /^\d+ view changes?$/ })
  await expect(fold).toHaveText('2 view changes')
  await fold.click()
  await expect(page.locator('.view-strip-pop').getByRole('button', { name: 'Remove storey' })).toBeVisible()
  await page.locator('.view-strip-pop').getByRole('button', { name: 'Remove storey' }).click()
  await expect(fold).toHaveText('1 view change')
})
