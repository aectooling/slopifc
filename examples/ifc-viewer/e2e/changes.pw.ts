import * as ui from './ui'
import { readFile } from 'node:fs/promises'
import { fileURLToPath } from 'node:url'
import { expect, test } from './corpus-fixture'
import type { Page } from '@playwright/test'

const SIMPLE = fileURLToPath(new URL('../tests/fixtures/viewer-simple.ifc.txt', import.meta.url))

/** viewer-simple at revision A: a North wall instead of the East wall, and the West wall named otherwise. */
async function simpleRevA() {
  const now = await readFile(SIMPLE, 'utf8')
  return now
    .replace(/^#83=IFCWALL\(.*\n/m, "#84=IFCWALL('3t0PFb5fT24xHq4hB8b0C4',#5,'North wall',$,$,#82,#76,$);\n")
    .replace('(#54,#67,#77,#83)', '(#54,#67,#77,#84)')
    .replace("'West wall'", "'West wall (old)'")
}

/** Rename an element of the sample through the inspector's Name field. */
async function rename(page: Page, from: string, to: string) {
  await (await ui.treeElement(page, from)).click()
  await expect(ui.propertyValue(page, 'Name')).toHaveValue(from)
  await ui.editField(page, 'Name', to)
}

// S12: an edit is counted and listed, and its ledger row reverts it.
test('an edit raises the Changes count and its ledger row reverts it', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  const tab = page.locator('.tb-tab[data-tab="changes"]')
  await expect(tab.getByLabel(/unsaved changes$/)).toHaveCount(0)
  await rename(page, 'W300 Concrete facade · East', 'Renamed facade')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-unsaved', '1')
  await expect(tab.getByLabel('1 unsaved changes')).toBeVisible()

  // The default pair is the ledger: As opened → Now before a first save.
  await ui.openTab(page, 'changes')
  await expect(ui.chosenEnd(page, 'Before')).toHaveText(`${ui.SAMPLE} · As opened`)
  await expect(ui.chosenEnd(page, 'After')).toHaveText(`${ui.SAMPLE} · Now`)
  const row = ui.changeRows(page)
  await expect(row).toHaveCount(1)
  await expect(row.locator('.l1')).toContainText(/^#\d+ Ifc\w+ · Name/)
  await expect(row.locator('.l2')).toContainText('W300 Concrete facade · East → Renamed facade')
  // The edited element is still selected, so its row shows Revert without hover.
  const revert = row.getByRole('button', { name: /^Revert Name on #\d+ · Element attribute/ })
  await expect(row).toHaveClass(/(^| )sel( |$)/)
  await expect(revert).toBeVisible()
  // Unselected, the row shows Revert on hover; Revert reverts as a new edit.
  await page.getByRole('main', { name: 'Model viewport' }).focus()
  await page.keyboard.press('Escape')
  await page.mouse.move(720, 880)
  await expect(row).not.toHaveClass(/(^| )sel( |$)/)
  await expect(revert).toBeHidden()
  await row.hover()
  await revert.click()
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-unsaved', '0')
  await expect(ui.changeRows(page)).toHaveCount(0)
  await expect(ui.changesTab(page).getByText('No changes since you opened the file.')).toBeVisible()
  await expect(tab.getByLabel(/unsaved changes$/)).toHaveCount(0)
  await expect(ui.ledgerStatus(page)).not.toHaveAttribute('data-revision', '1')
})

// S13: a file as Before compares product by product, monochrome, under the Changes lens.
test('a file as Before lists added, removed and changed products', async ({ page }) => {
  const fixture = fileURLToPath(new URL('../tests/fixtures/viewer-simple.ifc.txt', import.meta.url))
  const now = await readFile(fixture, 'utf8')
  // Revision A had a North wall instead of the East wall, and the West wall had another name.
  const revA = now
    .replace(/^#83=IFCWALL\(.*\n/m, "#84=IFCWALL('3t0PFb5fT24xHq4hB8b0C4',#5,'North wall',$,$,#82,#76,$);\n")
    .replace('(#54,#67,#77,#83)', '(#54,#67,#77,#84)')
    .replace("'West wall'", "'West wall (old)'")
  expect(revA).toContain('North wall')
  await page.route('**/sample.ifc', route => route.fulfill({ path: fixture, contentType: 'application/octet-stream' }))
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()

  await ui.openTab(page, 'changes')
  const changes = ui.changesTab(page)
  // Choosing the file completes the pair (After stays Now), so the comparison runs.
  await changes.getByLabel('Before IFC file').setInputFiles({ name: 'rev-a.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(revA) })
  await expect(ui.chosenEnd(page, 'Before')).toHaveText('rev-a.ifc')
  await expect(ui.chosenEnd(page, 'After')).toHaveText(`${ui.SAMPLE} · Now`)
  await expect(changes.getByRole('list', { name: 'Affected products' })).toBeVisible()
  await expect.poll(() => ui.viewChips(page)).toContain('Lens Changes')

  const status = changes.getByRole('group', { name: 'Product status' })
  await expect(status.getByRole('button', { name: 'Added 1', exact: true })).toBeVisible()
  await expect(status.getByRole('button', { name: 'Removed 1', exact: true })).toBeVisible()
  const added = ui.changeRows(page, 'added'), removed = ui.changeRows(page, 'removed')
  await expect(added).toHaveCount(1)
  await expect(added).toContainText('IfcWall · East wall')
  await expect(added.locator('.gl')).toHaveText('+')
  await expect(removed).toHaveCount(1)
  await expect(removed).toContainText('3t0PFb5fT24xHq4hB8b0C4')
  await expect(removed.locator('.gl')).toHaveText('−')
  const renamed = ui.changeRows(page, 'changed').filter({ hasText: 'West wall' })
  await expect(renamed).toHaveCount(1)
  await expect(renamed.locator('.gl')).toHaveText('~')
  // The chevron opens Field | Before | After in place.
  await renamed.getByRole('button', { name: 'Show details' }).click()
  const name = renamed.locator('tbody tr').filter({ hasText: /^Name/ })
  await expect(name.locator('td.bf')).toContainText('West wall (old)')
  await expect(name.locator('td.af')).toContainText('West wall')

  // A status chip filters the list; Records is the entity-level view.
  await status.getByRole('button', { name: 'Removed 1', exact: true }).click()
  await expect(ui.changeRows(page)).toHaveCount(1)
  await expect(ui.changeRows(page, 'removed')).toHaveCount(1)
  await changes.getByRole('group', { name: 'Show' }).getByRole('button', { name: 'Records', exact: true }).click()
  await expect(changes.getByRole('list', { name: 'Changed records' })).toBeVisible()
  await expect(ui.changeRows(page).first()).toBeVisible()

  // Picking the ledger pair again ends the comparison and its lens, and shows Fields (A8).
  await ui.pickEnd(page, 'Before', `${ui.SAMPLE} · As opened`)
  await expect(ui.chosenEnd(page, 'Before')).toHaveText(`${ui.SAMPLE} · As opened`)
  await expect(ui.viewSwitch(page).getByRole('button', { name: 'Fields' })).toHaveAttribute('aria-pressed', 'true')
  await expect(changes.getByText('No changes since you opened the file.')).toBeVisible()
  await expect.poll(() => ui.viewChips(page)).not.toContain('Lens Changes')
})

// Your own edits as products: Fields | Products | Records on the ledger pair, no Keep current.
test('the ledger pair shows its edits as fields, products or records', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await rename(page, 'W300 Concrete facade · East', 'Renamed facade')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-unsaved', '1')
  await ui.openTab(page, 'changes')
  const changes = ui.changesTab(page), show = ui.viewSwitch(page)
  const pressed = (name: string) => expect(show.getByRole('button', { name, exact: true })).toHaveAttribute('aria-pressed', 'true')
  const swap = changes.getByRole('button', { name: 'Swap Before and After' })
  await expect(show.getByRole('button')).toHaveText(['Fields', 'Products', 'Records'])
  await pressed('Fields')
  await expect(changes.getByRole('list', { name: 'Changed fields' })).toBeVisible()
  await expect.poll(() => ui.viewChips(page)).not.toContain('Lens Changes')
  // Fields lists edits up to Now; swapping would leave it, so Swap waits for Products or Records.
  await expect(swap).toBeDisabled()

  // Products runs the same pair as a comparison, under the Changes lens.
  await ui.showView(page, 'Products')
  await expect(ui.chosenEnd(page, 'Before')).toHaveText(`${ui.SAMPLE} · As opened`)
  await expect(ui.chosenEnd(page, 'After')).toHaveText(`${ui.SAMPLE} · Now`)
  await expect(changes.getByRole('list', { name: 'Affected products' })).toBeVisible()
  await expect(ui.changeRows(page, 'changed')).toHaveCount(1)
  await expect(ui.changeRows(page, 'changed')).toContainText('IfcWall')
  await expect.poll(() => ui.viewChips(page)).toContain('Lens Changes')

  // Swap keeps Products. Now → As opened is no ledger, so it has no Fields.
  await swap.click()
  await expect(ui.chosenEnd(page, 'Before')).toHaveText(`${ui.SAMPLE} · Now`)
  await expect(show.getByRole('button')).toHaveText(['Products', 'Records'])
  await pressed('Products')
  await expect(changes.getByRole('list', { name: 'Affected products' })).toBeVisible()
  // Swapping back is the ledger pair again, and the view stays Products.
  await swap.click()
  await expect(ui.chosenEnd(page, 'Before')).toHaveText(`${ui.SAMPLE} · As opened`)
  await expect(show.getByRole('button')).toHaveText(['Fields', 'Products', 'Records'])
  await pressed('Products')
  await expect(changes.getByRole('list', { name: 'Affected products' })).toBeVisible()
  await expect.poll(() => ui.viewChips(page)).toContain('Lens Changes')

  // Records, then the lens chip's × (A8) returns to Fields.
  await ui.showView(page, 'Records')
  await expect(changes.getByRole('list', { name: 'Changed records' })).toBeVisible()
  await ui.endComparison(page)
  await pressed('Fields')
  await expect(changes.getByRole('list', { name: 'Changed fields' })).toBeVisible()
  // Fields ends a comparison as the chip does.
  await ui.showView(page, 'Products')
  await expect.poll(() => ui.viewChips(page)).toContain('Lens Changes')
  await ui.showView(page, 'Fields')
  await expect(changes.getByRole('list', { name: 'Changed fields' })).toBeVisible()
  await expect.poll(() => ui.viewChips(page)).not.toContain('Lens Changes')
})

// A ready comparison without a lens chip (Reset view during the run) ends from the tab, and draws no Before geometry.
test('a comparison hidden by Reset view carries End comparison and no Before geometry', async ({ page }) => {
  await page.route('**/sample.ifc', route => route.fulfill({ path: SIMPLE, contentType: 'application/octet-stream' }))
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.setColour(page, 'class')
  await ui.openTab(page, 'changes')
  const changes = ui.changesTab(page)
  // Hold every worker message for three seconds, so the run is still going when the view resets.
  await page.evaluate(() => {
    const until = performance.now() + 3000
    for (const proto of [Worker.prototype, MessagePort.prototype]) {
      const post = proto.postMessage as (...args: unknown[]) => void
      proto.postMessage = function (this: unknown, ...args: unknown[]) {
        const wait = until - performance.now()
        if (wait > 0) setTimeout(() => post.apply(this, args), wait)
        else post.apply(this, args)
      } as typeof proto.postMessage
    }
  })
  await changes.getByLabel('Before IFC file').setInputFiles({ name: 'rev-a.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(await simpleRevA()) })
  await expect(page.getByRole('progressbar', { name: 'Comparison progress' })).toBeVisible()
  await ui.resetView(page)
  await ui.openTab(page, 'changes')
  await expect(changes.getByRole('list', { name: 'Affected products' })).toBeVisible({ timeout: 30_000 })
  await expect(ui.changeRows(page, 'removed')).toHaveCount(1)
  // The epoch guard kept the lens off, so nothing in the view strip could end this comparison.
  await expect.poll(() => ui.viewChips(page)).not.toContain('Lens Changes')
  await expect(changes.getByRole('group', { name: 'Before geometry' })).toHaveCount(0)
  const notice = changes.getByRole('status').filter({ hasText: 'The scene does not show this comparison.' })
  await notice.getByRole('button', { name: 'End comparison' }).click()
  await expect(changes.getByRole('list', { name: 'Affected products' })).toHaveCount(0)
  await expect(ui.viewSwitch(page).getByRole('button', { name: 'Fields' })).toHaveAttribute('aria-pressed', 'true')
})

// A dropped file that is not IFC changes nothing and says why.
test('a non-IFC file dropped on a picker leaves the pair as it was', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.openTab(page, 'changes')
  const changes = ui.changesTab(page)
  const files = await page.evaluateHandle(() => {
    const data = new DataTransfer()
    data.items.add(new File(['not an IFC'], 'bad.txt', { type: 'text/plain' }))
    return data
  })
  const before = changes.locator('.endpt').first()
  await before.dispatchEvent('dragover', { dataTransfer: files })
  await before.dispatchEvent('drop', { dataTransfer: files })
  await expect(changes.getByRole('alert')).toHaveText('bad.txt is not an IFC file.')
  await expect(ui.chosenEnd(page, 'Before')).toHaveText(`${ui.SAMPLE} · As opened`)
  await expect(ui.chosenEnd(page, 'After')).toHaveText(`${ui.SAMPLE} · Now`)
  await expect(page.getByRole('progressbar', { name: 'Comparison progress' })).toHaveCount(0)
  await expect(ui.viewSwitch(page).getByRole('button', { name: 'Fields' })).toHaveAttribute('aria-pressed', 'true')
})

// ↑ ↓ step through the ledger: select and frame, focus stays in the list. Enter jumps to the field.
test('arrow keys step through the ledger and Enter jumps to the field', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await rename(page, 'W300 Concrete facade · East', 'Renamed east')
  await rename(page, 'W300 Concrete facade · North A–C', 'Renamed north')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-unsaved', '2')
  await ui.openTab(page, 'changes')
  const rows = ui.changeRows(page)
  await expect(rows).toHaveCount(2)
  await rows.nth(0).locator('.rr-main').focus()
  await page.evaluate(() => performance.clearMarks('ifc-camera-frame-ready'))
  await page.keyboard.press('ArrowDown')
  const second = rows.nth(1)
  await expect(second.locator('.rr-main')).toBeFocused()
  await expect(second).toHaveAttribute('aria-current', 'true')
  await expect(second).toHaveClass(/(^| )sel( |$)/)
  // The stepped row shows Revert without hover; the row it left does not.
  await page.mouse.move(720, 880)
  await expect(second.getByRole('button', { name: /^Revert Name/ })).toBeVisible()
  await expect(rows.nth(0).getByRole('button', { name: /^Revert Name/ })).toBeHidden()
  // The step frames the wall from above, inside the frame the navigator leaves.
  const framed = () => page.evaluate(() => (performance.getEntriesByName('ifc-camera-frame-ready').at(-1) as PerformanceMark | undefined)?.detail as { corners: number[][]; position: number[]; target: number[] } | undefined)
  await expect.poll(framed).toBeDefined()
  const frame = (await framed())!
  expect(Math.max(...frame.corners.flatMap(([x, y]) => [Math.abs(x!), Math.abs(y!)]))).toBeLessThanOrEqual(0.9)
  expect(frame.position[1]!).toBeGreaterThan(frame.target[1]!)
  const canvas = (await page.locator('canvas').first().boundingBox())!
  const sheet = (await page.locator('#navigator-sheet').boundingBox())!
  const left = Math.min(...frame.corners.map(([x]) => canvas.x + (x! + 1) / 2 * canvas.width))
  expect(left).toBeGreaterThanOrEqual(sheet.x + sheet.width)
  // Enter jumps: focus moves to the edited field in the inspector.
  await page.keyboard.press('Enter')
  await expect(page.locator('input[id^="edit-"]:focus, select[id^="edit-"]:focus')).toHaveCount(1)
})

test.describe('on a touch screen', () => {
  test.use({ hasTouch: true })

  // Revert needs no hover: a first tap steps to the row, which shows Revert, and jumps nowhere.
  test('a tap selects a ledger row and shows its Revert', async ({ page }) => {
    await ui.openViewer(page)
    await ui.cameraReady(page)
    await rename(page, 'W300 Concrete facade · East', 'Renamed east')
    await rename(page, 'W300 Concrete facade · North A–C', 'Renamed north')
    await expect(ui.ledgerStatus(page)).toHaveAttribute('data-unsaved', '2')
    await page.setViewportSize({ width: 390, height: 844 })
    await ui.openTab(page, 'changes')
    await expect(ui.changeRows(page)).toHaveCount(2)
    const row = ui.changesTab(page).locator('.results > .rrow:not(.sel)')
    await expect(row).toHaveCount(1)
    const label = await row.locator('.rr-main').getAttribute('aria-label')
    const revert = row.getByRole('button', { name: /^Revert Name/ })
    await expect(revert).toBeHidden()
    await row.locator('.rr-main').tap()
    const tapped = ui.changesTab(page).locator('.results > .rrow').filter({ has: page.getByRole('button', { name: label!, exact: true }) })
    await expect(tapped).toHaveAttribute('aria-current', 'true')
    await expect(tapped).toHaveClass(/(^| )sel( |$)/)
    await expect(page.locator('input[id^="edit-"]:focus, select[id^="edit-"]:focus')).toHaveCount(0)
    await tapped.getByRole('button', { name: /^Revert Name/ }).tap()
    await expect(ui.ledgerStatus(page)).toHaveAttribute('data-unsaved', '1')
  })
})

// One sheet at a time (900 px), a mouse click is a first press too: it steps to the row and
// opens nothing, so the change shows in 3D before Properties covers the ledger.
test('a click on a ledger row at 900 px steps to it without opening Properties', async ({ page }) => {
  await ui.openViewer(page)
  await ui.cameraReady(page)
  await rename(page, 'W300 Concrete facade · East', 'Renamed east')
  await rename(page, 'W300 Concrete facade · North A–C', 'Renamed north')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-unsaved', '2')
  await page.setViewportSize({ width: 900, height: 800 })
  await ui.openTab(page, 'changes')
  await expect(ui.changeRows(page)).toHaveCount(2)
  await expect(ui.propertiesPanel(page)).toBeHidden()
  const row = ui.changesTab(page).locator('.results > .rrow:not(.sel)')
  await expect(row).toHaveCount(1)
  const label = await row.locator('.rr-main').getAttribute('aria-label')
  await row.locator('.rr-main').click()
  await expect(ui.propertiesPanel(page), 'a first click on one sheet must not open Properties').toBeHidden()
  const clicked = ui.changesTab(page).locator('.results > .rrow').filter({ has: page.getByRole('button', { name: label!, exact: true }) })
  await expect(clicked).toHaveAttribute('aria-current', 'true')
  await expect(clicked).toHaveClass(/(^| )sel( |$)/)
  await expect(page.locator('input[id^="edit-"]:focus, select[id^="edit-"]:focus')).toHaveCount(0)
})

// Products follow the ledger's rules: ↑ ↓ and a first tap select and frame; Enter and click also open Properties.
test('Enter on a product opens Properties even after it was closed', async ({ page }) => {
  await page.route('**/sample.ifc', route => route.fulfill({ path: SIMPLE, contentType: 'application/octet-stream' }))
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  const inspector = page.getByRole('region', { name: 'Inspector' })
  // A first selection opens Properties; close it, so only the row can bring it back.
  await (await ui.treeElement(page, 'West wall', 77)).click()
  await expect(inspector).toBeVisible()
  await inspector.getByRole('button', { name: 'Close inspector' }).click()
  await expect(inspector).toBeHidden()
  await ui.openTab(page, 'changes')
  await ui.changesTab(page).getByLabel('Before IFC file').setInputFiles({ name: 'rev-a.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(await simpleRevA()) })
  const rows = ui.changeRows(page)
  await expect(ui.changeRows(page, 'added')).toHaveCount(1)
  // A step selects and frames only.
  await rows.nth(0).locator('.rr-main').focus()
  await page.keyboard.press('ArrowDown')
  await expect(rows.nth(1)).toHaveAttribute('aria-current', 'true')
  await expect(rows.nth(1).locator('.rr-main')).toBeFocused()
  await expect(inspector).toBeHidden()
  // Enter activates: Properties opens on the product.
  const added = ui.changeRows(page, 'added')
  await added.locator('.rr-main').focus()
  await page.keyboard.press('Enter')
  await expect(inspector).toBeVisible()
  await expect(inspector).toContainText('East wall')
})

test.describe('on a phone', () => {
  test.use({ hasTouch: true, viewport: { width: 390, height: 844 } })

  // A fresh session's first tap on a product selects and frames it; Changes stays up.
  test('the first tap on a product keeps Changes open', async ({ page }) => {
    await page.route('**/sample.ifc', route => route.fulfill({ path: SIMPLE, contentType: 'application/octet-stream' }))
    await ui.openViewer(page)
    await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
    await ui.openTab(page, 'changes')
    await ui.changesTab(page).getByLabel('Before IFC file').setInputFiles({ name: 'rev-a.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(await simpleRevA()) })
    const added = ui.changeRows(page, 'added')
    await expect(added).toHaveCount(1)
    await added.locator('.rr-main').tap()
    await expect(added).toHaveAttribute('aria-current', 'true')
    await expect(ui.changesTab(page)).toBeVisible()
    await expect(page.getByRole('region', { name: 'Inspector' })).toBeHidden()
    await expect(page.locator('.ctx, [aria-label="Context"]').first()).toContainText(/#\d+/)
  })
})

test.describe('on a phone, across views', () => {
  test.use({ hasTouch: true, viewport: { width: 390, height: 844 } })

  // Products and Records keep their own stepped row: a first tap in Records steps, even after one in Products.
  test('a first tap in Records after one in Products keeps Changes open', async ({ page }) => {
    const revA = (await readFile(SIMPLE, 'utf8')).replace("'West wall'", "'West wall (old)'").replace("'East wall'", "'East wall (old)'")
    await page.route('**/sample.ifc', route => route.fulfill({ path: SIMPLE, contentType: 'application/octet-stream' }))
    await ui.openViewer(page)
    await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
    await ui.openTab(page, 'changes')
    await ui.changesTab(page).getByLabel('Before IFC file').setInputFiles({ name: 'rev-a.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(revA) })
    const inspector = page.getByRole('region', { name: 'Inspector' })
    const products = ui.changeRows(page, 'changed')
    await expect(products).toHaveCount(2)
    await products.first().locator('.rr-main').tap()
    await expect(products.first()).toHaveAttribute('aria-current', 'true')
    await expect(inspector).toBeHidden()
    await ui.showView(page, 'Records')
    await expect(ui.changesTab(page).getByRole('list', { name: 'Changed records' })).toBeVisible()
    const records = ui.changeRows(page)
    await expect(records).toHaveCount(2)
    // Nothing is stepped in Records yet.
    await expect(ui.changesTab(page).locator('.results > .rrow[aria-current="true"]')).toHaveCount(0)
    for (const index of [0, 1]) {
      await records.nth(index).locator('.rr-main').tap()
      await expect(records.nth(index)).toHaveAttribute('aria-current', 'true')
      await expect(ui.changesTab(page)).toBeVisible()
      await expect(inspector).toBeHidden()
    }
  })
})
