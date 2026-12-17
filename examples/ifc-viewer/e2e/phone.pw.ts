import * as ui from './ui'
import { expect, test, type Locator, type Page } from '@playwright/test'
import { readFile } from 'node:fs/promises'
import { coordinationIfc } from '../tests/clash-fixture'

// The phone layout (spec S15) at 390 × 844: one top bar, one toolbar, one
// sheet, 44 px touch targets and no sideways page scroll.
test.use({ viewport: { width: 390, height: 844 }, hasTouch: true })

const sheet = (page: Page) => page.locator('.sheet:not([hidden])')
const sheetHead = (page: Page) => sheet(page).locator('.sheet-head')

/** The page never scrolls sideways: nothing is wider than the screen, and nothing has scrolled. */
async function noSideScroll(page: Page) {
  const overflow = await page.evaluate(() => [document.documentElement, document.body, document.querySelector('.frame')!]
    .map(element => ({ over: element.scrollWidth - element.clientWidth, left: element.scrollLeft })))
  for (const { over, left } of overflow) {
    expect(over).toBeLessThanOrEqual(0)
    expect(left).toBe(0)
  }
}

async function closeSheet(page: Page) {
  if (await sheet(page).isVisible()) await page.getByRole('button', { name: 'Close sheet' }).click()
  await expect(sheet(page)).toBeHidden()
}

const CONTROLS = 'button, input:not([type=hidden]), select, textarea, summary, a[href], [role=treeitem], [role=option], .tree .row .chev, label:has(> input[type=checkbox]), label:has(> input[type=radio])'

/**
 * Every control in `scope` that is in view takes a tap anywhere within 21 px of
 * its centre: a 44 px target, by its box or by a hit area (::after). A point on
 * the screen's edge or past it, or one that any other control takes, is a miss;
 * a control partly scrolled out of its list, or under a bar's surface, is not a target now.
 */
async function touchTargets(scope: Locator) {
  const { checked, misses } = await scope.evaluateAll((roots, selector) => {
    const misses: string[] = []
    let checked = 0
    const controls = [...new Set(roots.flatMap(root => [...(root.matches(selector) ? [root] : []), ...root.querySelectorAll(selector)]))] as HTMLElement[]
    const at = (x: number, y: number) => x < 0 || y < 0 || x >= innerWidth || y >= innerHeight ? null : document.elementFromPoint(x, y)
    for (const el of controls) {
      // A tap on a label is a tap on its field: the label is the target.
      if (el.tagName === 'INPUT' && el.closest('label')) continue
      const r = el.getBoundingClientRect()
      if (!r.width || !r.height || getComputedStyle(el).visibility === 'hidden') continue
      // Partly scrolled out of its list or menu: not a target until it scrolls into view.
      let clipped = false
      for (let box = el.parentElement; box && !clipped; box = box.parentElement) {
        const style = getComputedStyle(box), c = box.getBoundingClientRect()
        clipped = /auto|scroll|hidden/.test(style.overflow) && (r.top < c.top - .5 || r.bottom > c.bottom + .5 || r.left < c.left - .5 || r.right > c.right + .5)
        // A fixed popover escapes the bars it sits in.
        if (style.position === 'fixed') break
      }
      if (clipped) continue
      const name = `${el.getAttribute('aria-label') || el.textContent?.trim().slice(0, 30) || el.className} ${Math.round(r.width)}x${Math.round(r.height)}`
      const mine = (t: Element | null) => !!t && (t === el || el.contains(t))
      const other = (t: Element | null) => { const c = t?.closest(selector); return c && c !== el && !c.contains(el) && !el.contains(c) ? c : undefined }
      const cx = r.left + r.width / 2, cy = r.top + r.height / 2
      const own = [[r.left + 1, r.top + 1], [r.right - 1, r.top + 1], [r.left + 1, r.bottom - 1], [r.right - 1, r.bottom - 1], [cx, cy]].map(([x, y]) => at(x, y))
      const thief = own.map(other).find(Boolean)
      if (thief) { misses.push(`${name} under ${thief.getAttribute('aria-label') || thief.textContent?.trim().slice(0, 30)}`); continue }
      if (!own.every(mine)) continue
      checked++
      if (![[cx - 21, cy], [cx + 21, cy], [cx, cy - 21], [cx, cy + 21]].every(([x, y]) => mine(at(x, y)))) misses.push(name)
    }
    return { checked, misses }
  }, CONTROLS)
  expect(misses).toEqual([])
  expect(checked).toBeGreaterThan(0)
}

/** Every grid bubble on screen takes a tap at its centre and its corners: no tag or pad is over its own box. */
async function bubblesKeepTheirBoxes(page: Page) {
  const bubbles = page.locator('.datum-bubble')
  expect(await bubbles.count()).toBeGreaterThan(0)
  const stolen = await bubbles.evaluateAll(tags => tags.flatMap(tag => {
    const r = tag.getBoundingClientRect()
    if (!r.width || getComputedStyle(tag).visibility === 'hidden' || r.left < 0 || r.top < 0 || r.right > innerWidth || r.bottom > innerHeight) return []
    const points = [[(r.left + r.right) / 2, (r.top + r.bottom) / 2], [r.left + 1, r.top + 1], [r.right - 1, r.top + 1], [r.left + 1, r.bottom - 1], [r.right - 1, r.bottom - 1]]
    const lost = points.filter(([x, y]) => !tag.contains(document.elementFromPoint(x, y)))
    return lost.length ? [`${tag.textContent} lost ${lost.length} of 5`] : []
  }))
  expect(stolen).toEqual([])
}

async function openCoordination(page: Page) {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.openIfc(page, { name: 'coordination.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(coordinationIfc()) })
  await expect(ui.modelLoaded(page, 'coordination.ifc')).toBeVisible()
}

test('on a phone: open a model, select, read a property, step two results, and the page never scrolls sideways', async ({ page }) => {
  await openCoordination(page)
  await noSideScroll(page)

  // Select from the navigator sheet, then read the element in the inspector sheet.
  await (await ui.treeElement(page, 'Beam')).first().click()
  await closeSheet(page)
  const selected = page.getByRole('button', { name: /^Selected: / })
  await expect(selected).toContainText('Beam')
  await selected.click()
  await expect(ui.propertiesPanel(page)).toBeVisible()
  await expect(ui.propertyValue(page, 'Name')).toHaveValue('Beam')
  await noSideScroll(page)
  await closeSheet(page)

  // Run clash detection and step two results from the context bar.
  await ui.openClash(page)
  await ui.runClash(page)
  await expect(ui.clashRows(page)).toHaveCount(3)
  await ui.clashRows(page).first().click()
  await closeSheet(page)
  const stepper = ui.clashStepper(page)
  await expect(stepper).toBeVisible()
  const current = page.locator('.clash-marker[aria-current="true"]')
  const seen = [await current.textContent()]
  for (let step = 0; step < 2; step++) {
    await stepper.getByRole('button', { name: 'Next clash' }).click()
    await expect(current).not.toHaveText(seen.at(-1)!)
    seen.push(await current.textContent())
  }
  expect(new Set(seen).size).toBe(3)
  // Only the focused marker is solid red; the others are outlined on paper.
  const markers = await page.locator('.clash-marker:visible').evaluateAll(items => {
    // The tokens as computed colours: --color-fail and --color-paper.
    const probe = document.body.appendChild(document.createElement('i'))
    probe.style.color = 'var(--color-fail)'; probe.style.background = 'var(--color-paper)'
    const fail = getComputedStyle(probe).color, paper = getComputedStyle(probe).backgroundColor
    probe.remove()
    return items.map(marker => {
      const style = getComputedStyle(marker)
      return { current: marker.getAttribute('aria-current') === 'true', fill: style.backgroundColor, border: style.borderTopColor, fail, paper }
    })
  })
  expect(markers.length).toBeGreaterThan(1)
  for (const { current, fill, border, fail, paper } of markers) {
    expect(border).toBe(fail)
    expect(fill).toBe(current ? fail : paper)
  }
  await noSideScroll(page)
})

test('on a phone, the chrome, the sheets, their rows and the View popover are 44 px touch targets', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  const open = sheet(page)
  await touchTargets(open)
  // The virtual list spaces its rows by the same 44 px: none overlaps the next.
  const rows = ui.modelElements(ui.modelPanel(page)).getByRole('treeitem')
  const tops = (await rows.evaluateAll(items => items.map(item => item.getBoundingClientRect().top))).sort((a, b) => a - b)
  for (let i = 1; i < tops.length; i++) expect(tops[i] - tops[i - 1]).toBeGreaterThanOrEqual(44)
  // A storey row's chevron and its row actions (Cut plan, Isolate, Hide).
  const storey = ui.treeGroup(page, 'Ground floor').first()
  await storey.locator('.chev').click()
  await storey.focus()
  await expect(storey.getByRole('button', { name: 'Cut plan' })).toBeVisible()
  await touchTargets(open)
  // The inspector, read at full height.
  await (await ui.treeElement(page, 'W300 Concrete facade · West')).first().click()
  await closeSheet(page)
  await touchTargets(page.locator('.title-block, .toolbar, .ctx'))
  await page.getByRole('button', { name: /^Selected: / }).click()
  await page.getByRole('button', { name: 'Expand sheet' }).click()
  await touchTargets(open)
  // Check and Changes.
  await ui.openTab(page, 'check')
  await touchTargets(open)
  await ui.openTab(page, 'changes')
  await touchTargets(open)
  await closeSheet(page)
  // The view strip after Isolate, the View popover and the palette.
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('i')
  await expect(page.locator('.view-strip > .reset')).toBeVisible()
  await touchTargets(page.locator('.view-strip'))
  await page.getByRole('toolbar', { name: 'Tools' }).getByRole('button', { name: 'View', exact: true }).click()
  await touchTargets(page.getByRole('dialog', { name: 'View' }))
  // The minimap's level picker and Collapse, and Reset once a drag zooms the map.
  await page.getByRole('dialog', { name: 'View' }).getByText('Minimap', { exact: true }).click()
  await page.keyboard.press('Escape')
  const minimap = page.getByRole('complementary', { name: 'Floor minimap' })
  await expect(minimap).toBeVisible()
  await touchTargets(minimap)
  const map = (await page.locator('#floor-minimap-content').boundingBox())!
  await page.mouse.move(map.x + 20, map.y + 20)
  await page.mouse.down()
  await page.mouse.move(map.x + 90, map.y + 90, { steps: 4 })
  await page.mouse.up()
  await expect(minimap.getByRole('button', { name: 'Reset minimap extent' })).toBeVisible()
  await touchTargets(minimap)
  await page.keyboard.press('ControlOrMeta+k')
  const palette = page.getByRole('dialog', { name: 'Command palette' })
  await expect(palette).toBeVisible()
  await touchTargets(palette)
  await noSideScroll(page)
})

test('on a phone, each grid bubble keeps its own box, and its 44 px pad takes a near miss', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  await closeSheet(page)
  await expect(page.locator('.datum-bubble').first()).toBeVisible()
  await bubblesKeepTheirBoxes(page)
  // A tap just below a bubble, on no other tag, lands on its pad and presses it.
  const miss = await page.locator('.datum-bubble').evaluateAll(tags => {
    for (const tag of tags as HTMLElement[]) {
      const r = tag.getBoundingClientRect(), x = (r.left + r.right) / 2, y = r.bottom + 8
      const hit = document.elementFromPoint(x, y) as HTMLElement | null
      if (hit?.classList.contains('datum-hit') && hit.dataset.gridId === tag.dataset.gridId) return { x, y, label: tag.getAttribute('aria-label')! }
    }
    return null
  })
  expect(miss).not.toBeNull()
  await page.mouse.click(miss!.x, miss!.y)
  await expect(page.getByRole('button', { name: miss!.label, exact: true }).first()).toHaveAttribute('aria-pressed', 'true')
})

test('on a phone, the sheet drags: up to full, down to peek, and well below peek closes it', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  const drag = async (dy: number) => {
    const head = (await sheetHead(page).locator('.t').boundingBox())!
    const x = head.x + 20, y = head.y + head.height / 2
    await page.mouse.move(x, y)
    await page.mouse.down()
    for (let i = 1; i <= 6; i++) await page.mouse.move(x, y + dy * i / 6)
    await page.mouse.up()
  }
  const height = async () => (await sheet(page).boundingBox())!.height
  const peek = await height()
  await expect(sheet(page)).not.toHaveClass(/full/)
  await drag(-200)
  await expect.poll(height).toBeGreaterThan(peek + 200)
  await expect(page.getByRole('button', { name: 'Collapse sheet' })).toBeVisible()
  await drag(200)
  await expect.poll(height).toBeCloseTo(peek, 0)
  await expect(page.getByRole('button', { name: 'Expand sheet' })).toBeVisible()
  await drag(peek)
  await expect(sheet(page)).toBeHidden()
  await noSideScroll(page)
  // A short landscape screen with no context bar: the close follows the peek the sheet has.
  await page.setViewportSize({ width: 640, height: 360 })
  await ui.openTab(page, 'model')
  const short = await height()
  await drag(60)
  await expect.poll(height).toBeCloseTo(short, 0)
  await expect(sheet(page)).toBeVisible()
  await drag(90)
  await expect(sheet(page)).toBeHidden()
})

test('on a phone, the on-screen keyboard gives the sheet the screen and hides the bars below it', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  const find = ui.modelPanel(page).getByRole('textbox', { name: 'Find element' })
  await find.focus()
  // The keyboard takes the lower half: the visual viewport shrinks while a field has focus.
  await page.setViewportSize({ width: 390, height: 480 })
  await expect(page.locator('.frame.keyboard')).toHaveCount(1)
  await expect(page.getByRole('toolbar', { name: 'Tools' })).toBeHidden()
  const box = (await sheet(page).boundingBox())!
  expect(box.y + box.height).toBeLessThanOrEqual(480)
  await expect(find).toBeInViewport()
  // The keyboard closes: the bars come back.
  await page.setViewportSize({ width: 390, height: 844 })
  await expect(page.locator('.frame.keyboard')).toHaveCount(0)
  await expect(page.getByRole('toolbar', { name: 'Tools' })).toBeVisible()

  // A field outside the sheet (View's floor gap, above the toolbar) keeps its bars: hiding them would drop its focus.
  await closeSheet(page)
  await page.getByRole('toolbar', { name: 'Tools' }).getByRole('button', { name: 'View', exact: true }).click()
  const gap = page.getByRole('spinbutton', { name: 'Exploded floor gap in meters' })
  await gap.focus()
  await page.setViewportSize({ width: 390, height: 480 })
  await expect(page.locator('.frame.keyboard')).toHaveCount(0)
  await expect(gap).toBeFocused()
  await expect(gap).toBeVisible()
  await expect(page.getByRole('toolbar', { name: 'Tools' })).toBeVisible()
})

/** The screen boxes of the storey and grid tags drawn now. */
const tagBoxes = (page: Page) => page.locator('.datum-tag').evaluateAll(tags => tags
  .filter(tag => (tag as HTMLElement).offsetParent !== null && getComputedStyle(tag).visibility !== 'hidden')
  .map(tag => { const box = tag.getBoundingClientRect(); return { top: box.top, bottom: box.bottom } }))

test('on a phone, storey and grid tags stay clear of the sheet over them', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  await closeSheet(page)
  await expect.poll(async () => (await tagBoxes(page)).length).toBeGreaterThan(0)
  // At peek, no tag is drawn under the sheet.
  await ui.openTab(page, 'model')
  const peek = (await sheet(page).boundingBox())!.y
  await expect.poll(async () => (await tagBoxes(page)).filter(box => box.bottom > peek).length).toBe(0)
  // Full, the sheet covers the model: no tag is drawn at all.
  await page.getByRole('button', { name: 'Expand sheet' }).click()
  await expect(page.getByRole('button', { name: 'Collapse sheet' })).toBeVisible()
  await expect.poll(async () => (await tagBoxes(page)).length).toBe(0)
})

test('on a phone, dialogs open as bottom sheets the width of the screen', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await page.locator('.tb-name').click()
  await page.getByRole('menu', { name: 'File' }).getByRole('menuitem', { name: 'Export IFC…', exact: true }).click()
  const box = (await ui.exportDialog(page).boundingBox())!
  expect(box.x).toBe(0)
  expect(box.width).toBe(390)
  expect(box.y + box.height).toBeCloseTo(844, 0)
  await noSideScroll(page)
})

test('on a short landscape phone with Build on, the sheet at peek keeps its header on screen', async ({ page }) => {
  await page.setViewportSize({ width: 640, height: 360 })
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.buildTool(page, 'Wall')
  await expect(ui.contextBar(page)).toBeVisible()
  await ui.openTab(page, 'model')
  const box = (await sheet(page).boundingBox())!
  expect(box.y).toBeGreaterThanOrEqual(45)
  await expect(page.getByRole('button', { name: 'Close sheet' })).toBeInViewport({ ratio: 1 })
  await expect(page.getByRole('button', { name: 'Expand sheet' })).toBeInViewport({ ratio: 1 })
})

test('on a phone, the first load shows a compact card in the middle, not a column down the screen', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.removeModel(page, ui.SAMPLE)
  await expect(ui.emptyState(page)).toBeVisible()
  await ui.slowWorkers(page)
  await ui.openIfc(page, { name: ui.SAMPLE, mimeType: 'application/octet-stream', buffer: await readFile(new URL('../public/sample.ifc', import.meta.url)) })
  const card = page.locator('.status-block.centred')
  await expect(card).toBeVisible()
  const box = (await card.boundingBox())!
  expect(box.height).toBeLessThan(120)
  expect(Math.abs(box.y + box.height / 2 - 422)).toBeLessThan(40)
  await ui.slowWorkers(page, false)
})

test('at 360 px the selection keeps its name in the context bar', async ({ page }) => {
  await page.setViewportSize({ width: 360, height: 640 })
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await (await ui.treeElement(page, 'W300 Concrete facade · West')).first().click()
  await closeSheet(page)
  const cell = page.locator('.ctx .sel-cell'), name = cell.locator('.ell')
  await expect(name).toBeVisible()
  expect((await cell.boundingBox())!.width).toBeGreaterThanOrEqual(200)
  expect((await name.boundingBox())!.width).toBeGreaterThanOrEqual(64)
  // The express ID gives way on a phone (mock 7b).
  await expect(cell.locator('.data')).toBeHidden()
  await noSideScroll(page)
})

test('at 360 px the Build menu and the tool settings stay on screen, one 44 px row each', async ({ page }) => {
  await page.setViewportSize({ width: 360, height: 640 })
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await closeSheet(page)
  await ui.openBuild(page)
  const menu = page.getByRole('menu', { name: 'Build' })
  if (!await menu.isVisible()) await ui.readyToEdit(page).click()
  await expect(menu).toBeVisible()
  const box = (await menu.boundingBox())!
  expect(box.x).toBeGreaterThanOrEqual(0)
  expect(box.x + box.width).toBeLessThanOrEqual(360)
  await noSideScroll(page)
  await touchTargets(menu)
  await menu.getByRole('menuitemradio', { name: 'Wall', exact: true }).click()
  await page.getByRole('button', { name: 'Tool settings' }).click()
  const settings = page.getByRole('dialog', { name: 'Tool settings' })
  await expect(settings).toBeVisible()
  await touchTargets(settings)
  // A tap on Height's row focuses Height, not the field beside it.
  const height = settings.getByRole('spinbutton', { name: /^Height/ })
  const row = (await height.locator('xpath=ancestor::label[1]').boundingBox())!
  await page.mouse.click(row.x + 8, row.y + row.height - 2)
  await expect(height).toBeFocused()
  await noSideScroll(page)
})

/** The last framed box's corners in screen pixels. */
const framedCorners = (page: Page) => page.evaluate(() => {
  const mark = performance.getEntriesByName('ifc-camera-frame-ready').at(-1) as PerformanceMark | undefined
  return mark ? (mark.detail.corners as number[][]).map(([x, y]) => [(x + 1) / 2 * innerWidth, (1 - y) / 2 * innerHeight]) : null
})

test('on a short landscape phone, Tool settings fits between the bars and scrolls, one 44 px row each', async ({ page }) => {
  await page.setViewportSize({ width: 640, height: 360 })
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await closeSheet(page)
  await ui.buildTool(page, 'Wall')
  await page.getByRole('button', { name: 'Tool settings' }).click()
  const settings = page.getByRole('dialog', { name: 'Tool settings' })
  await expect(settings).toBeVisible()
  const top = (await page.locator('.title-block').boundingBox())!, bar = (await page.locator('.ctx').boundingBox())!
  const box = (await settings.boundingBox())!
  expect(box.y).toBeGreaterThanOrEqual(top.y + top.height - 1)
  expect(box.y + box.height).toBeLessThanOrEqual(bar.y + 1)
  await touchTargets(settings)
  // Each row, scrolled into view, takes the tap meant for it.
  for (const name of [/^Thickness/, /^Height/]) {
    const field = settings.getByRole('spinbutton', { name })
    const label = field.locator('xpath=ancestor::label[1]')
    await label.scrollIntoViewIfNeeded()
    const row = (await label.boundingBox())!
    await page.mouse.click(row.x + 8, row.y + row.height / 2)
    await expect(field).toBeFocused()
  }
  await noSideScroll(page)
})

test('on a landscape phone with a notch and a home bar, the popovers and the minimap keep clear of the insets', async ({ page }) => {
  await page.setViewportSize({ width: 640, height: 360 })
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await closeSheet(page)
  // Chromium has no notch: stand the insets in for env(safe-area-inset-*).
  await page.addStyleTag({ content: '.frame.phone.frame { --safe-left: 30px; --safe-right: 30px; --safe-bottom: 21px; }' })
  const inside = async (locator: Locator) => {
    const box = (await locator.boundingBox())!, name = await locator.evaluate(element => element.getAttribute('aria-label') ?? element.textContent)
    expect(box.x, name!).toBeGreaterThanOrEqual(30)
    expect(box.x + box.width, name!).toBeLessThanOrEqual(610)
    return box
  }
  // View: its rows clear both sides.
  await page.getByRole('toolbar', { name: 'Tools' }).getByRole('button', { name: 'View', exact: true }).click()
  const view = page.getByRole('dialog', { name: 'View' })
  for (const option of await view.locator('.opt').all()) if (await option.isVisible()) await inside(option)
  await view.getByText('Minimap', { exact: true }).click()
  await page.keyboard.press('Escape')
  await inside(page.getByRole('complementary', { name: 'Floor minimap' }))
  // The Build menu, and Tool settings between the title block and the context bar.
  await ui.openBuild(page)
  const menu = page.getByRole('menu', { name: 'Build' })
  if (!await menu.isVisible()) await ui.readyToEdit(page).click()
  await inside(menu)
  await menu.getByRole('menuitemradio', { name: 'Wall', exact: true }).click()
  await page.getByRole('button', { name: 'Tool settings' }).click()
  const settings = await inside(page.getByRole('dialog', { name: 'Tool settings' }))
  const top = (await page.locator('.title-block').boundingBox())!, bar = (await page.locator('.ctx').boundingBox())!
  expect(settings.y).toBeGreaterThanOrEqual(top.y + top.height - 1)
  expect(settings.y + settings.height).toBeLessThanOrEqual(bar.y + 1)
  await touchTargets(page.getByRole('dialog', { name: 'Tool settings' }))
})

/** Zoom from the context bar: the framed corners, once drawn. */
async function zoomWest(page: Page) {
  await page.evaluate(() => performance.clearMarks('ifc-camera-frame-ready'))
  await page.getByRole('group', { name: 'Context' }).getByRole('button', { name: 'Zoom', exact: true }).click()
  await expect.poll(() => framedCorners(page)).not.toBeNull()
  return (await framedCorners(page))!
}

/** Every corner lies in the strip between the title block and the sheet. */
async function inStrip(page: Page, corners: number[][]) {
  const top = (await page.locator('.title-block').boundingBox())!, sheetTop = (await sheet(page).boundingBox())!.y
  for (const [x, y] of corners) {
    expect(x).toBeGreaterThanOrEqual(-1)
    expect(x).toBeLessThanOrEqual(page.viewportSize()!.width + 1)
    expect(y).toBeGreaterThanOrEqual(top.y + top.height - 1)
    expect(y).toBeLessThanOrEqual(sheetTop + 1)
  }
}

for (const height of [360, 304]) test(`on a ${height} px landscape phone, Zoom frames the element in the strip above the sheet, and a full sheet drops to peek first`, async ({ page }) => {
  await page.setViewportSize({ width: 640, height })
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  await (await ui.treeElement(page, 'W300 Concrete facade · West')).first().click()
  const peek = (await sheet(page).boundingBox())!.height
  await inStrip(page, await zoomWest(page))
  await page.getByRole('button', { name: 'Expand sheet' }).click()
  await expect.poll(async () => (await sheet(page).boundingBox())!.height).toBeGreaterThan(peek + 40)
  const corners = await zoomWest(page)
  await expect(page.getByRole('button', { name: 'Expand sheet' })).toBeVisible()
  expect((await sheet(page).boundingBox())!.height).toBeCloseTo(peek, 0)
  await inStrip(page, corners)
})

/** The camera distance of the last frame. */
const frameDistance = (page: Page) => page.evaluate(() =>
  (performance.getEntriesByName('ifc-camera-frame').at(-1) as PerformanceMark | undefined)?.detail.distance as number)

/** Runs `act`, waits for the frame it draws, and returns that frame's distance and corners. */
async function framed(page: Page, act: () => Promise<unknown>) {
  await page.evaluate(() => performance.clearMarks('ifc-camera-frame-ready'))
  await act()
  await expect.poll(() => framedCorners(page)).not.toBeNull()
  return { distance: await frameDistance(page), corners: (await framedCorners(page))! }
}

async function expandSheet(page: Page) {
  await page.getByRole('button', { name: 'Expand sheet' }).click()
  await expect(page.getByRole('button', { name: 'Collapse sheet' })).toBeVisible()
}

test('on a phone with the sheet full, Fit, an opened model and a clash row drop the sheet to peek and frame above it', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  const fit = () => framed(page, async () => { await page.locator('.frame-canvas').focus(); await page.keyboard.press('f') })
  const atPeek = async (result: { distance: number, corners: number[][] }, reference: number) => {
    await expect(page.getByRole('button', { name: 'Expand sheet' })).toBeVisible()
    expect(result.distance).toBeLessThan(reference * 2)
    await inStrip(page, result.corners)
  }
  // Fit.
  const peek = await fit()
  await expandSheet(page)
  await atPeek(await fit(), peek.distance)
  // Open a second model.
  await expandSheet(page)
  const opened = await framed(page, async () => {
    await ui.openIfc(page, { name: 'coordination.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(coordinationIfc()) })
    await expect(ui.modelLoaded(page, 'coordination.ifc')).toBeVisible()
  })
  await atPeek(opened, (await fit()).distance)
  // A clash row.
  await ui.openClash(page)
  await ui.runClash(page)
  await expect(ui.clashRows(page)).toHaveCount(3)
  const row = await framed(page, () => ui.clashRows(page).first().click())
  await ui.clashRows(page).nth(1).click()
  await expandSheet(page)
  await atPeek(await framed(page, () => ui.clashRows(page).first().click()), row.distance)
})

test('on a phone, a touch the platform cancels on a grid pad leaves the canvas taking taps', async ({ page }) => {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  await closeSheet(page)
  await expect(page.locator('.datum-hit').first()).toBeAttached()
  // The model's middle, from the last frame.
  const [x, y] = await page.evaluate(() => {
    const [nx, ny] = (performance.getEntriesByName('ifc-camera-frame').at(-1) as PerformanceMark).detail.projectedCenter as number[]
    return [(nx + 1) / 2 * innerWidth, (1 - ny) / 2 * innerHeight]
  })
  const selected = page.getByRole('button', { name: /^Selected: / })
  await page.mouse.click(x, y)
  await expect(selected).toBeVisible()
  await page.keyboard.press('Escape')
  await expect(selected).toBeHidden()
  await page.locator('.datum-hit').first().evaluate(pad => {
    const init = { bubbles: true, pointerId: 7, pointerType: 'touch', isPrimary: true }
    pad.dispatchEvent(new PointerEvent('pointerdown', init))
    pad.dispatchEvent(new PointerEvent('pointercancel', init))
  })
  await page.mouse.click(x, y)
  await expect(selected).toBeVisible()
})
