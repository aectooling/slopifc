import * as ui from './ui'
import { readFile } from 'node:fs/promises'
import { fileURLToPath } from 'node:url'
import type { Page } from '@playwright/test'
import { expect, test } from './corpus-fixture'
import { twoMaterialGlb } from './byog-fixtures'

const simple = fileURLToPath(new URL('../tests/fixtures/viewer-simple.ifc.txt', import.meta.url))
const EAST = 'W300 Concrete facade · East'
const NORTH = 'W300 Concrete facade · North A–C'

/** Delays every worker message: the edit document opens well after the next click. */

const blur = (page: Page) => page.evaluate(() => (document.activeElement as HTMLElement | null)?.blur())
const moreActions = (page: Page) => ui.propertiesPanel(page).getByRole('button', { name: 'More actions' })
const deleteItem = (page: Page) => page.getByRole('menu', { name: 'More actions' }).getByRole('menuitem', { name: 'Delete', exact: true })
const identityLabels = (page: Page) => ui.propertiesPanel(page).locator('.sec').filter({ has: page.getByRole('button', { name: 'Identity' }) }).locator('.prow .k')

test('⋯ Delete and the Delete key are one delete: Select only, and checked again once the document opens', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await (await ui.treeElement(page, EAST)).click()
  // Typing in a field never deletes.
  await page.getByRole('textbox', { name: 'Find element' }).focus()
  await page.keyboard.press('Delete')
  await page.waitForTimeout(1_000)
  await expect(page.getByRole('dialog')).toHaveCount(0)
  await expect(ui.editingStarted(page)).toHaveCount(0)
  // Section turned on while the edit document opens: the request lapses.
  await ui.slowWorkers(page)
  await moreActions(page).click()
  await deleteItem(page).click()
  await ui.toggleSection(page)
  await expect(ui.editingStarted(page)).toBeAttached({ timeout: 30_000 })
  await page.waitForTimeout(3_000)
  await expect(page.getByRole('dialog')).toHaveCount(0)
  await ui.slowWorkers(page, false)
  // Section on: Delete is off.
  await moreActions(page).click()
  await expect(deleteItem(page)).toBeDisabled()
  await page.keyboard.press('Escape')
  // Leaving Section keeps the cut, a view setting: under Select, Delete is on.
  await ui.toggleSection(page)
  await expect(ui.tool(page, 'Select')).toHaveAttribute('aria-pressed', 'true')
  expect(await ui.viewChips(page)).toContain('Section')
  await moreActions(page).click()
  await expect(deleteItem(page)).toBeEnabled()
  await page.keyboard.press('Escape')
  // Build is not Select: Delete is off.
  await ui.openBuild(page)
  await moreActions(page).click()
  await expect(deleteItem(page)).toBeDisabled()
  await page.keyboard.press('Escape')
  // An import holds the inspector: its form has no ⋯ menu.
  await ui.importGeometry(page)
  await expect(ui.importForm(page)).toBeVisible()
  await expect(moreActions(page)).toHaveCount(0)
  await ui.importForm(page).getByRole('button', { name: 'Cancel' }).click()
  await expect(ui.importForm(page)).toHaveCount(0)
  // Under Select, Delete opens the plan.
  await ui.chooseSelect(page)
  await (await ui.treeElement(page, EAST)).click()
  await moreActions(page).click()
  await deleteItem(page).click()
  await expect(page.getByRole('dialog').getByRole('button', { name: 'Delete 1 product' })).toBeVisible()
  // The Delete key opens the same plan, from the focused tree row.
  await page.getByRole('dialog').getByRole('button', { name: 'Cancel' }).click()
  await expect(page.getByRole('dialog')).toHaveCount(0)
  await (await ui.treeElement(page, EAST)).click()
  await page.keyboard.press('Delete')
  await expect(page.getByRole('dialog').getByRole('button', { name: 'Delete 1 product' })).toBeVisible()
})

test('⋯ Delete lapses if a drag on the model is held while the document opens', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await (await ui.treeElement(page, EAST)).click()
  await ui.slowWorkers(page)
  await moreActions(page).click()
  await deleteItem(page).click()
  // A right-button orbit, held while the edit document opens.
  const box = await page.getByRole('main', { name: 'Model viewport' }).locator('canvas').first().boundingBox()
  if (!box) throw new Error('Model viewport is missing')
  const x = box.x + box.width / 2, y = box.y + box.height / 2
  await page.mouse.move(x, y)
  await page.mouse.down({ button: 'right' })
  await page.mouse.move(x + 40, y + 10, { steps: 4 })
  await expect(ui.editingStarted(page)).toBeAttached({ timeout: 30_000 })
  await page.waitForTimeout(3_000)
  await expect(page.getByRole('dialog')).toHaveCount(0)
  await page.mouse.up({ button: 'right' })
  await page.waitForTimeout(1_000)
  await expect(page.getByRole('dialog')).toHaveCount(0)
})

test('a touch or pen release that never arrives does not hold Delete off', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await (await ui.treeElement(page, EAST)).click()
  const canvas = page.getByRole('main', { name: 'Model viewport' }).locator('canvas').first()
  const press = (pointerId: number, pointerType: string) => canvas.evaluate((element, init) => {
    element.dispatchEvent(new PointerEvent('pointerdown', { ...init, bubbles: true, buttons: 1, isPrimary: true }))
  }, { pointerId, pointerType })
  // A touch whose release is lost with its pointer capture, then the menu from the keyboard.
  await press(31, 'touch')
  await canvas.evaluate(element => element.dispatchEvent(new PointerEvent('lostpointercapture', { pointerId: 31, pointerType: 'touch', bubbles: true })))
  await moreActions(page).focus()
  await page.keyboard.press('Enter')
  await expect(deleteItem(page)).toBeEnabled()
  await page.keyboard.press('Escape')
  // A pen whose release never arrives, then an ordinary mouse move.
  await press(32, 'pen')
  const box = await canvas.boundingBox()
  if (!box) throw new Error('Model viewport is missing')
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2)
  await page.mouse.move(box.x + box.width / 2 + 30, box.y + box.height / 2, { steps: 3 })
  await moreActions(page).focus()
  await page.keyboard.press('Enter')
  await expect(deleteItem(page)).toBeEnabled()
})

test('⋯ Delete as the first edit intent opens the plan once the document is ready', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await (await ui.treeElement(page, EAST)).click()
  await moreActions(page).click()
  await deleteItem(page).click()
  await expect(page.getByRole('dialog').getByRole('button', { name: 'Delete 1 product' })).toBeVisible()
  // The Delete key opens the same plan.
  await page.getByRole('dialog').getByRole('button', { name: 'Cancel' }).click()
  await expect(page.getByRole('dialog')).toHaveCount(0)
  await blur(page)
  await page.keyboard.press('Delete')
  await expect(page.getByRole('dialog').getByRole('button', { name: 'Delete 1 product' })).toBeVisible()
})

test('an edit intent lapses on any change of selection while the document opens, even back to the same element', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await (await ui.treeElement(page, EAST)).click()
  await ui.slowWorkers(page)
  await ui.propertiesPanel(page).getByRole('button', { name: 'Add property set' }).click()
  await (await ui.treeElement(page, NORTH)).click()
  await (await ui.treeElement(page, EAST)).click()
  await expect(ui.editingStarted(page)).toBeAttached({ timeout: 30_000 })
  await page.waitForTimeout(3_000)
  await expect(page.getByText('Applies to')).toHaveCount(0)
})

test('removing another, unselected model keeps a pending edit intent', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await ui.addModels(page, { name: 'simple.ifc', mimeType: 'application/octet-stream', buffer: await readFile(simple) })
  await expect(ui.modelLoaded(page, 'simple.ifc', 2)).toBeVisible()
  await ui.modelLoaded(page, ui.SAMPLE, 1).click()
  await expect(page.locator('.tb-name')).toHaveAttribute('data-active-model', ui.SAMPLE)
  await (await ui.treeElement(page, EAST)).click()
  await ui.slowWorkers(page)
  await ui.propertiesPanel(page).getByRole('button', { name: 'Add property set' }).click()
  await ui.removeModel(page, 'simple.ifc', 2)
  await expect(ui.modelLoaded(page, 'simple.ifc', 2)).toHaveCount(0)
  await expect(page.getByText('Applies to')).toBeVisible({ timeout: 30_000 })
})

test('an import ends when its model stops being active, and another model can import', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await ui.startEditing(page)
  await ui.importGeometry(page)
  await expect(ui.importForm(page)).toBeVisible()
  await ui.addModels(page, { name: 'simple.ifc', mimeType: 'application/octet-stream', buffer: await readFile(simple) })
  await expect(ui.modelLoaded(page, 'simple.ifc', 2)).toBeVisible()
  await ui.modelLoaded(page, 'simple.ifc', 2).click()
  await expect(page.locator('.tb-name')).toHaveAttribute('data-active-model', 'simple.ifc')
  await expect(ui.importForm(page)).toHaveCount(0)
  // The second model imports; the first model's request no longer blocks it.
  await ui.importGeometry(page)
  await expect(ui.importForm(page)).toBeVisible()
  // Back on the first model, its old request does not return.
  await page.keyboard.press('Escape')
  await expect(ui.importForm(page)).toHaveCount(0)
  await ui.modelLoaded(page, ui.SAMPLE, 1).click()
  await expect(page.locator('.tb-name')).toHaveAttribute('data-active-model', ui.SAMPLE)
  await expect(ui.importForm(page)).toHaveCount(0)
})

test('an import ends when Undo moves the document on', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await (await ui.treeElement(page, EAST)).click()
  await ui.editField(page, 'Name', 'East facade')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-revision', '1')
  await ui.importGeometry(page)
  await expect(ui.importForm(page)).toBeVisible()
  await ui.openTab(page, 'changes')
  await page.locator('.changes-head').getByRole('button', { name: /^Undo/ }).click()
  await expect(ui.ledgerStatus(page)).not.toHaveAttribute('data-revision', '1')
  await expect(ui.importForm(page)).toHaveCount(0)
})

test('an import ends when an Undo queued just before Place moves the document on', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await (await ui.treeElement(page, EAST)).click()
  await ui.editField(page, 'Name', 'East facade')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-revision', '1')
  await ui.importGeometry(page)
  await ui.importForm(page).getByLabel('Geometry file').setInputFiles(twoMaterialGlb())
  await expect(ui.importForm(page).getByRole('button', { name: 'Place element' })).toBeEnabled()
  await ui.openTab(page, 'changes')
  // Undo, then Place in the same task: the Undo is queued ahead of the import's apply.
  await page.evaluate(() => {
    const undo = document.querySelector<HTMLButtonElement>('.changes-head button[aria-label^="Undo"]')
    const place = [...document.querySelectorAll<HTMLButtonElement>('button')].find(button => button.textContent === 'Place element')
    undo?.click(); place?.click()
  })
  await expect(ui.importForm(page)).toHaveCount(0)
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-busy', 'false')
  await expect(page.getByRole('button', { name: /^Stool #/ })).toHaveCount(0)
})

test('Identity has one row list, and Find matches labels, before and after the first edit', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await (await ui.treeElement(page, EAST)).click()
  const rows = ['Name', 'Description', 'Object type', 'Tag', 'GlobalId', 'Predefined type']
  await expect(identityLabels(page)).toHaveText(rows)
  const find = ui.propertiesPanel(page).getByRole('searchbox', { name: 'Find property' })
  for (const [query, label] of [['object type', 'Object type'], ['predefined', 'Predefined type']]) {
    await find.fill(query)
    await expect(identityLabels(page)).toHaveText([label])
  }
  await find.fill('')
  await ui.startEditing(page)
  await expect(identityLabels(page)).toHaveText(rows)
  for (const [query, label] of [['object type', 'Object type'], ['predefined', 'Predefined type']]) {
    await find.fill(query)
    await expect(identityLabels(page).locator('visible=true')).toHaveText([label])
  }
})

test('a slab offers Edit geometry before the first edit', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await (await ui.treeElement(page, 'Ground slab')).click()
  const edit = ui.propertiesPanel(page).getByRole('button', { name: 'Edit geometry' })
  await edit.click()
  await expect(ui.editingStarted(page)).toBeAttached()
  await expect(edit).toHaveCount(0)
  const shell = ui.propertiesPanel(page).getByRole('form', { name: 'Shell geometry' })
  await expect(shell.getByLabel('Thickness')).toBeVisible()
  // Find matches each of the shell form's labels, as it does other rows.
  await ui.propertiesPanel(page).getByRole('searchbox', { name: 'Find property' }).fill('base elevation')
  await expect(shell.getByLabel('Base elevation')).toBeVisible()
  await expect(shell.getByLabel('Thickness')).toBeHidden()
})

test('an attribute the class lacks, by its schema, is read-only in both states: a room has no Tag', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await ui.findInTree(page, 'G01')
  await ui.treeRow(page, /^G01\b/).first().click()
  await expect(ui.propertiesPanel(page).getByText('IfcSpace', { exact: true })).toBeVisible()
  await expect(ui.propertyRow(page, 'Tag')).toHaveAttribute('data-field-state', 'readonly')
  await expect(ui.propertyRow(page, 'Name')).toHaveAttribute('data-field-state', 'rest')
  await ui.startEditing(page)
  await expect(ui.propertyRow(page, 'Tag')).toHaveAttribute('data-field-state', 'readonly')
})

test('Esc on a boolean field returns focus to its value at rest', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await ui.startEditing(page)
  await (await ui.treeElement(page, EAST)).click()
  const value = ui.propertyValue(page, 'IsExternal')
  await expect(value).toHaveValue('True')
  await value.dblclick()
  const choice = ui.propertiesPanel(page).getByRole('combobox', { name: 'IsExternal', exact: true })
  await expect(choice).toBeFocused()
  await page.keyboard.press('Escape')
  await expect(value).toBeFocused()
  await expect(value).not.toBeEditable()
})
