import * as ui from './ui'
import { readFile } from 'node:fs/promises'
import { expect, test, type Locator } from '@playwright/test'
import { readBcfArchive } from '@aectooling/slopifc-wasm/bcf'
import { validateIdsBcf } from '../tests/validate-ids-bcf'

const guid = '0000000000000000000100'
const simple = (key: string, value: string) => `<${key}><simpleValue>${value}</simpleValue></${key}>`
const entity = `<entity>${simple('name', 'IFCCOLUMN')}</entity>`
const spec = (name: string, applicability: string, requirement: string) =>
  `<specification name="${name}" ifcVersion="IFC4"><applicability>${applicability}</applicability><requirements>${requirement}</requirements></specification>`
const xml = `<ids xmlns="http://standards.buildingsmart.org/IDS"><info><title>Column checks</title></info><specifications>` +
  spec('Column reference', entity + `<attribute>${simple('name', 'GlobalId')}${simple('value', guid)}</attribute>`,
    `<property dataType="IFCLABEL">${simple('propertySet', 'Pset_ColumnCommon')}${simple('baseName', 'Reference')}${simple('value', 'C-02')}</property>`) +
  spec('Column name', entity, `<attribute>${simple('name', 'Name')}${simple('value', 'Column two')}</attribute>`) +
  '</specifications></ids>'

// Measure the actual Chrome WebGL output. The central crop excludes gizmos, and
// the shell's chrome over the full-bleed canvas is masked, so a red label cannot
// satisfy the highlight check.
async function redPixels(canvas: Locator) {
  return (await redShare(canvas)).red
}

/**
 * Red pixels, and red fill: red pixels with red 6 px away on all four sides.
 * The IDS lens outlines a failure (2 px) over a quiet fill, so it has red but
 * next to no red fill; a red-filled silhouette would be mostly fill.
 */
async function redShare(canvas: Locator) {
  const png = (await canvas.screenshot({ mask: [ui.chrome(canvas.page())] })).toString('base64')
  return canvas.evaluate(async (_, data) => {
    const img = new Image()
    img.src = 'data:image/png;base64,' + data
    await img.decode()
    const c = document.createElement('canvas')
    c.width = img.width
    c.height = img.height
    const ctx = c.getContext('2d')!
    ctx.drawImage(img, 0, 0)
    const { data: pixels, width, height } = ctx.getImageData(c.width * .12, c.height * .18, c.width * .76, c.height * .64)
    const isRed = (x: number, y: number) => {
      const i = (y * width + x) * 4
      return pixels[i] > 80 && pixels[i] > pixels[i+1] * 1.5 && pixels[i] > pixels[i+2] * 1.5
    }
    let red = 0, fill = 0
    for (let y = 6; y < height - 6; y++) for (let x = 6; x < width - 6; x++) {
      if (!isRed(x, y)) continue
      red++
      if (isRed(x - 6, y) && isRed(x + 6, y) && isRed(x, y - 6) && isRed(x, y + 6)) fill++
    }
    return { red, fill }
  }, png)
}

test('review IDS failures, export a viewpoint, edit the property and re-run in Chrome', async ({ page }) => {
  const errors: string[] = []
  page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()) })
  page.on('pageerror', error => errors.push(error.message))
  await ui.openViewer(page)
  const fixture = (await readFile(new URL('../../../src/slopifc/testing/geometry.ifc.txt', import.meta.url), 'utf8'))
    .replace('column-one', guid).replace('column-two', '0000000000000000000101')
    .replace(/ENDSEC;\s*END-ISO/, `#200=IFCPROPERTYSINGLEVALUE('Reference',$,IFCLABEL('C-01'),$);
#201=IFCPROPERTYSET('0000000000000000000201',$,'Pset_ColumnCommon',$,(#200));
#202=IFCRELDEFINESBYPROPERTIES('0000000000000000000202',$,$,$,(#100),#201);
ENDSEC;
END-ISO`)
  const openIfc = (name: string) => ui.openIfc(page, { name, mimeType: 'application/octet-stream', buffer: Buffer.from(fixture) })
  await openIfc('columns.ifc')
  await ui.startEditing(page)
  await ui.openIds(page)
  await ui.loadIds(page, { name: 'columns.ids', mimeType: 'application/xml', buffer: Buffer.from(xml) })
  const panel = ui.idsPanel(page)
  const reference = ui.idsSpec(page, 'Column reference')
  const names = ui.idsSpec(page, 'Column name')
  await expect(reference).toContainText('1 applicable · 0 pass · 1 fail')
  await expect(names).toContainText('2 applicable · 1 pass · 1 fail')
  await expect(ui.idsVerdict(page)).toHaveText(/FAIL\s*2 of 2 specifications/)
  const viewport = page.getByRole('main', { name: 'Model viewport' }).locator('canvas').first()
  // The results turn on the IDS lens; the Lens IDS chip's × turns it off, and opening the results from the list again turns it on.
  await expect.poll(() => ui.viewChips(page)).toContain('Lens IDS')
  await expect.poll(() => redPixels(viewport)).toBeGreaterThan(100)
  // The lens outlines the failure in red over a quiet fill: no red fill inside its silhouette.
  const lensRed = await redShare(viewport)
  expect(lensRed.fill).toBeLessThan(lensRed.red / 10)
  await ui.removeViewChip(page, 'Lens')
  await expect.poll(() => redPixels(viewport)).toBeLessThan(100)
  await ui.openIds(page)
  await expect.poll(() => redPixels(viewport)).toBeGreaterThan(100)

  // Under the IDS lens the Model tree marks failing elements red; the lens stays on across tabs.
  const failing = () => ui.modelElements(ui.modelPanel(page)).locator('.mk.fail')
  await ui.findInTree(page, 'Column')
  await expect(ui.treeRow(page, 'Column one', 100).locator('.mk.fail')).toBeVisible()
  await expect.poll(() => ui.viewChips(page)).toContain('Lens IDS')
  await ui.openTab(page, 'check')
  // A failure is a result row: activating it selects the element and opens Properties with the reason.
  await panel.getByRole('button', { name: /#100 IfcColumn · Column one/ }).first().click()
  await expect(page.locator('.result-notice')).toHaveText('Fails "Column reference". Property 1: expected C-02, found C-01.')

  const field = page.getByRole('textbox', { name: 'Reference', exact: true })
  await expect(field).toHaveValue('C-01')
  // The notice follows the report: an edit makes it stale, with no failure claim; a re-run that
  // passes says so in ink; failing again, it is a failure again. The focus stays throughout.
  const notice = page.locator('.result-notice')
  await expect(notice).toHaveAttribute('data-tone', 'fail')
  await ui.editField(page, 'Reference', 'C-02')
  await expect(notice).toHaveText(/^Stale · edited since revision \d+\. Re-run IDS to check "Column reference" again\.$/)
  await expect(notice).toHaveAttribute('data-tone', 'stale')
  await ui.rerunIds(page).click()
  await expect(notice).toHaveText('Resolved · passes "Column reference" now.')
  await expect(notice).toHaveAttribute('data-tone', 'note')
  await ui.editField(page, 'Reference', 'C-01')
  await ui.rerunIds(page).click()
  await expect(notice).toHaveText('Fails "Column reference". Property 1: expected C-02, found C-01.')
  await expect(notice).toHaveAttribute('data-tone', 'fail')
  // Out of Build, the context bar is the stepper: it names the result among the list's failures.
  await ui.tool(page, 'Select').click()
  await expect(ui.contextBar(page)).toContainText('IDS 1 / 2')
  await expect(ui.contextBar(page)).toContainText('#100 IfcColumn · Column one')
  // Under Outline, the selection's line draws over the failure's on the same edges: yellow, with no red through it.
  await ui.setDisplay(page, 'Outline')
  await expect(ui.displayMode(page)).toHaveAttribute('data-display-mode', 'outline')
  await expect.poll(() => redPixels(viewport)).toBeLessThan(100)
  await ui.setDisplay(page, 'Shaded')
  // The result selects its element's row in the tree.
  await ui.openTab(page, 'model')
  const columnOne = ui.treeRow(page, 'Column one', 100)
  await expect(columnOne).toHaveAttribute('aria-selected', 'true')
  // A stale report paints nothing, though the lens is still on. Renaming Column two, which passes, makes
  // it stale and leaves #100, the failing column, with no "changed" mark that could stand in for its
  // fail mark. With #100 deselected (its yellow hides any red) there is no red in 3D and no fail mark.
  await expect(columnOne.locator('.mk.fail')).toBeVisible()
  await ui.treeRow(page, 'Column two').click()
  await ui.editField(page, 'Name', 'Column 2')
  await expect.poll(() => ui.viewChips(page)).toContain('Lens IDS')
  await expect(columnOne).not.toHaveAttribute('aria-selected', 'true')
  await expect(columnOne.locator('.mk.fail')).toHaveCount(0)
  await expect.poll(() => redPixels(viewport)).toBeLessThan(100)
  // The stepper reads the report as Properties does: stale, not the old reason.
  await ui.tool(page, 'Select').click()
  await expect(ui.contextBar(page)).toContainText('Column one · stale')
  // Stale failures cannot be focused by ↑ ↓ either: from the specification's row, ↓ passes over them,
  // and Column two (now "Column 2") stays the selection.
  await ui.openTab(page, 'check')
  await reference.getByRole('button', { name: 'Column reference', exact: true }).focus()
  await page.keyboard.press('ArrowDown')
  const staleRow = panel.getByRole('button', { name: /#100 IfcColumn · Column one/ }).first()
  await expect(staleRow).toBeDisabled()
  // Keyboard focus passes over the stale row too: it lands on the next live row, never on the failure.
  await expect(staleRow).not.toBeFocused()
  await expect(names.getByRole('button', { name: 'Column name', exact: true })).toBeFocused()
  await ui.openTab(page, 'model')
  await expect(ui.treeRow(page, 'Column 2')).toHaveAttribute('aria-selected', 'true')
  await expect(columnOne).not.toHaveAttribute('aria-selected', 'true')
  await ui.editField(page, 'Name', 'Column two')
  await columnOne.click()
  await ui.openTab(page, 'check')
  await expect(panel.locator('.notice.dash')).toContainText(/Stale · edited since revision \d/)
  // Stale results do not step.
  await expect(ui.contextBar(page).getByRole('button', { name: 'Next result' })).toBeDisabled()
  await ui.editField(page, 'Reference', 'C-02')
  const exportButton = panel.getByRole('button', { name: 'Export BCF…' })
  await expect(exportButton).toBeDisabled()
  await ui.rerunIds(page).click()
  await expect(reference).toContainText('1 applicable · 1 pass · 0 fail')
  await expect(reference).toHaveAttribute('data-status', 'pass')
  await expect(names).toHaveAttribute('data-status', 'fail')
  await expect(ui.idsVerdict(page)).toHaveText(/FAIL\s*1 of 2 specifications/)
  const pendingDownload = page.waitForEvent('download')
  await exportButton.click()
  const download = await pendingDownload
  expect(download.suggestedFilename()).toBe('columns-ids.bcfzip')
  const bytes = await readFile((await download.path())!)
  await validateIdsBcf(bytes)
  const archive = await readBcfArchive(bytes)
  expect(archive.topics.map(t => t.title)).toEqual(['Column name'])
  const view = archive.topics[0].viewpoints![0].visualization!
  expect(view.components?.selection).toEqual([{ ifcGuid: guid }])
  expect(view.components?.coloring).toEqual([{ color: 'FFFF3B30', components: [{ ifcGuid: guid }] }])
  expect(view.perspectiveCamera?.fieldOfView).toBe(45)

  await ui.resetView(page)
  await expect.poll(() => ui.viewChips(page)).toEqual([])
  await ui.editField(page, 'Name', 'Column two')
  await expect(panel.locator('.notice.dash')).toContainText(/Stale · edited since revision \d/)
  await ui.rerunIds(page).click()
  await expect(names).toContainText('2 applicable · 2 pass · 0 fail')
  await expect(ui.idsVerdict(page)).toHaveText(/PASS\s*2 specifications/)
  await expect(exportButton).toBeDisabled()
  // The run finished in view, with no view change since it began: its lens is back.
  await expect.poll(() => ui.viewChips(page)).toContain('Lens IDS')
  await ui.openTab(page, 'model')
  await expect(ui.treeRow(page, 'Column two')).toHaveCount(2)
  await expect(failing()).toHaveCount(0)
  await ui.openIds(page)
  await ui.closeIds(page)
  await expect(panel).toHaveCount(0)
  await ui.openIds(page)
  await ui.loadIds(page, { name: 'columns.ids', mimeType: 'application/xml', buffer: Buffer.from(xml) })
  await expect(names).toHaveAttribute('data-status', 'pass')
  await openIfc('replacement.ifc')
  await page.getByRole('button', { name: 'Discard and continue' }).click()
  await expect(panel.getByText('columns.ids')).toHaveCount(0)
  await ui.openIds(page)
  await expect(panel).toContainText('replacement.ifc')
  await expect(ui.rerunIds(page)).toHaveCount(0)
  expect(errors).toEqual([])
})
