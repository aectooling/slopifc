import * as ui from './ui'
import { expect, test, type Page } from '@playwright/test'

// Spec 3.9 and 6.11: the command palette over the command registry, the
// single-letter panel and visibility keys, and the generated Shortcuts dialog.

const CORE = 'W250 Concrete core wall · North'
const palette = (page: Page) => page.getByRole('dialog', { name: 'Command palette' })
const query = (page: Page) => palette(page).getByRole('combobox', { name: 'Find an element, a command or a view option' })
const option = (page: Page, name: string | RegExp) => palette(page).getByRole('option', { name })

/** The view strip's chips as `Label value`, read without unfolding it: the fold is a popover and would take the keys. */
const chips = (page: Page) => page.locator('.view-strip .vs-measure .chip').evaluateAll(items =>
  items.map(chip => [...chip.querySelectorAll('.l > span')].map(span => span.textContent).join(' ')))

async function ready(page: Page) {
  const errors: string[] = []
  page.on('pageerror', error => errors.push(error.message))
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.cameraReady(page)
  return errors
}

/** The camera's last framing distance (Viewer marks each frame). */
const frameDistance = (page: Page) => page.evaluate(() => (performance.getEntriesByName('ifc-camera-frame').at(-1) as PerformanceMark | undefined)?.detail?.distance as number | undefined)

/** A tree row's `#id`, read from its accessible name. */
async function idOf(page: Page, name: string) {
  const row = (await ui.treeElement(page, name)).first()
  const label = await row.getAttribute('aria-label') ?? await row.textContent() ?? ''
  return Number(/#(\d+)/.exec(label)![1])
}

test('Ctrl+K finds an element by #id; Enter selects and frames it, and Esc is one ladder step', async ({ page }) => {
  const errors = await ready(page)
  const id = await idOf(page, CORE)
  await ui.findInTree(page, '')
  await page.locator('.frame-canvas').focus()
  // Fit all first, for a framing distance to compare with.
  await page.keyboard.press('Shift+F')
  await expect.poll(() => frameDistance(page)).toBeGreaterThan(0)
  const whole = (await frameDistance(page))!
  await page.evaluate(() => performance.clearMarks('ifc-camera-frame'))

  await page.keyboard.press('ControlOrMeta+k')
  await expect(palette(page)).toBeVisible()
  await expect(query(page)).toBeFocused()
  await expect(ui.contextBar(page).locator('.esc')).toHaveCount(0)
  await page.keyboard.type(`#${id}`)
  const first = palette(page).getByRole('option').first()
  await expect(first).toHaveAttribute('aria-selected', 'true')
  await expect(first).toContainText(CORE)
  await expect(first).toContainText(`#${id}`)
  await page.keyboard.press('Enter')
  await expect(palette(page)).toHaveCount(0)
  await expect(page.getByRole('button', { name: `Selected: IfcWall #${id}` })).toContainText(CORE)
  await expect(ui.treeRow(page, CORE, id)).toHaveAttribute('aria-selected', 'true')
  // Framed: the camera moved in on the one wall.
  await expect.poll(() => frameDistance(page)).toBeLessThan(whole)

  // The find cell opens it too; Esc closes it and leaves the selection for the next press.
  await page.locator('.tb-find').click()
  await expect(query(page)).toBeFocused()
  await page.keyboard.press('Escape')
  await expect(palette(page)).toHaveCount(0)
  await expect(page.locator('.tb-find')).toBeFocused()
  await expect(page.getByRole('button', { name: `Selected: IfcWall #${id}` })).toBeVisible()
  // Class and GlobalId find it as well.
  await page.keyboard.press('ControlOrMeta+k')
  await page.keyboard.type('IfcWall')
  await expect(option(page, /^Select all \d+ results/)).toBeVisible()
  await page.keyboard.press('ControlOrMeta+k')
  await expect(palette(page)).toHaveCount(0)
  expect(errors).toEqual([])
})

test('the palette runs commands and view options, and hides commands that cannot run', async ({ page }) => {
  const errors = await ready(page)
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('ControlOrMeta+k')
  // Empty: commands with their keys, then view options. Nothing is selected, so Hide is not offered.
  await expect(palette(page).getByRole('group', { name: 'Commands' })).toBeVisible()
  await expect(option(page, /^Checks\s*C$/)).toBeVisible()
  await expect(option(page, /^Hide\b/)).toHaveCount(0)
  await page.keyboard.type('checks')
  await expect(option(page, /^Checks/)).toHaveAttribute('aria-selected', 'true')
  await page.keyboard.press('Enter')
  await expect(palette(page)).toHaveCount(0)
  await expect(page.locator('.sheet-nav')).toHaveAttribute('data-tab', 'check')

  await page.keyboard.press('ControlOrMeta+k')
  await page.keyboard.type('toon')
  await option(page, 'Display: Toon').click()
  await expect(palette(page)).toHaveCount(0)
  await expect(page.locator('.frame-canvas')).toHaveAttribute('data-display-mode', 'toon')

  // Arrows move the highlight; no match says so.
  await page.keyboard.press('ControlOrMeta+k')
  await page.keyboard.type('display')
  await page.keyboard.press('ArrowDown')
  await expect(palette(page).getByRole('option').nth(1)).toHaveAttribute('aria-selected', 'true')
  await query(page).fill('zzqx')
  await expect(palette(page).getByRole('status')).toHaveText('No matches for "zzqx".')
  await page.keyboard.press('Escape')
  expect(errors).toEqual([])
})

test('Select all results selects every element match', async ({ page }) => {
  const errors = await ready(page)
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('ControlOrMeta+k')
  await page.keyboard.type('W300 Concrete facade')
  const all = option(page, /^Select all (\d+) results/)
  await expect(all).toBeVisible()
  const count = Number(/(\d+)/.exec(await all.textContent() ?? '')![1])
  expect(count).toBeGreaterThan(6)
  // Every match up to 50 is a row in the one scrolling list; the arrows bring the highlight into view past the first screen.
  const rows = palette(page).getByRole('group', { name: 'Elements' }).getByRole('option')
  await expect(rows).toHaveCount(Math.min(count, 50))
  await expect(rows.nth(19)).not.toBeInViewport()
  for (let step = 0; step < 19; step++) await page.keyboard.press('ArrowDown')
  await expect(rows.nth(19)).toHaveAttribute('aria-selected', 'true')
  await expect(rows.nth(19)).toBeInViewport()
  await page.keyboard.press('Shift+Enter')
  await expect(palette(page)).toHaveCount(0)
  await expect(page.getByRole('button', { name: `Selected: ${count} elements` })).toBeVisible()
  expect(errors).toEqual([])
})

test('? shows the shortcuts from the command registry', async ({ page }) => {
  await ready(page)
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('?')
  const dialog = page.getByRole('dialog', { name: 'Shortcuts' })
  await expect(dialog).toBeVisible()
  // Two columns at desktop width; the key cell never wraps.
  await expect(dialog.locator('.shortcuts')).toHaveCSS('column-count', '2')
  await expect(dialog.getByRole('row', { name: 'One step back Esc' }).locator('td').last()).toHaveCSS('white-space', 'nowrap')
  const rows = await dialog.locator('tr:has(td)').evaluateAll(rows => rows.map(row => [...row.querySelectorAll('td')].map(cell => cell.textContent).join(' = ')))
  for (const row of ['Command palette = Ctrl K', 'Find in list = /', 'Model tree = T', 'Checks = C', 'Changes = R', 'Inspector = P',
    'Hide = H', 'Isolate = I', 'Ghost others = G', 'Reset view = Shift H', 'Shortcuts = ?', 'Export IFC… = Ctrl S', 'Select = V',
    'Next result = N', 'Previous result = Shift N', 'One step back = Esc', 'Pan = Middle drag']) expect(rows).toContain(row)
  // N and Shift+N sit under their own Results heading.
  const results = dialog.locator('table').filter({ has: page.locator('th', { hasText: /^Results$/ }) })
  await expect(results.locator('tr:has(td)')).toHaveText([/^Next result\s*N$/, /^Previous result\s*Shift\s*N$/])
  await page.keyboard.press('Escape')
  await expect(dialog).toHaveCount(0)
  // The file menu opens the same dialog.
  await page.locator('.tb-name').click()
  await page.getByRole('menu', { name: 'File' }).getByRole('menuitem', { name: /^Shortcuts/ }).click()
  await expect(dialog).toBeVisible()
})

test('panel, visibility and find keys act from the canvas', async ({ page }) => {
  const errors = await ready(page)
  const nav = page.locator('.sheet-nav')
  const canvas = page.locator('.frame-canvas')
  await canvas.focus()
  await page.keyboard.press('t')
  await expect(nav).toBeHidden()
  await page.keyboard.press('c')
  await expect(nav).toBeVisible()
  await expect(nav).toHaveAttribute('data-tab', 'check')
  await page.keyboard.press('r')
  await expect(nav).toHaveAttribute('data-tab', 'changes')
  await page.keyboard.press('t')
  await expect(nav).toHaveAttribute('data-tab', 'model')
  // `/` finds in the front list: the tree.
  await page.keyboard.press('/')
  await expect(page.getByRole('textbox', { name: 'Find element' })).toBeFocused()

  // H, I, G and Shift+H on a selection.
  await (await ui.treeElement(page, CORE)).first().click()
  await canvas.focus()
  await page.keyboard.press('g')
  await expect.poll(() => chips(page)).toContain('Ghost')
  await page.keyboard.press('i')
  await expect.poll(() => chips(page)).toContain('Isolated 1')
  await page.keyboard.press('i')
  await expect.poll(() => chips(page)).not.toContain('Isolated 1')
  await page.keyboard.press('h')
  await expect.poll(() => chips(page)).toContain('Hidden 1')
  await page.keyboard.press('Shift+H')
  await expect.poll(() => chips(page)).toEqual([])
  expect(errors).toEqual([])
})

test('typing in a field never triggers a panel, visibility or palette key', async ({ page }) => {
  await ready(page)
  await ui.openTab(page, 'model')
  await (await ui.treeElement(page, CORE)).first().click()
  await ui.findInTree(page, '')
  const nav = page.locator('.sheet-nav')
  const insp = page.locator('.sheet-insp')
  const inspectorOpen = await insp.isVisible()
  const before = await chips(page)
  const keys = 'tcrphig?/'
  const find = page.getByRole('textbox', { name: 'Find element' })
  await find.focus()
  await page.keyboard.type(keys)
  await expect(find).toHaveValue(keys)
  await expect(nav).toHaveAttribute('data-tab', 'model')
  await expect(insp).toBeVisible({ visible: inspectorOpen })
  await expect(page.getByRole('dialog')).toHaveCount(0)
  expect(await chips(page)).toEqual(before)
  await find.fill('')
  // The palette's own field too.
  await page.keyboard.press('ControlOrMeta+k')
  await page.keyboard.type(keys)
  await expect(query(page)).toHaveValue(keys)
  await expect(nav).toHaveAttribute('data-tab', 'model')
  await expect(page.getByRole('dialog', { name: 'Shortcuts' })).toHaveCount(0)
  expect(await chips(page)).toEqual(before)
})

test('a whole GlobalId and part of one find the element', async ({ page }) => {
  const errors = await ready(page)
  const id = await idOf(page, CORE)
  await (await ui.treeElement(page, CORE)).first().click()
  const guid = (await ui.propertyRow(page, 'GlobalId').textContent() ?? '').replace('GlobalId', '').trim()
  expect(guid).toHaveLength(22)
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('ControlOrMeta+k')
  await page.keyboard.insertText(guid)
  const elements = palette(page).getByRole('group', { name: 'Elements' }).getByRole('option')
  await expect(elements).toHaveCount(1)
  await expect(elements.first()).toContainText(`#${id}`)
  await query(page).fill(guid.slice(0, 10).toLowerCase())
  await expect(elements.first()).toContainText(`#${id}`)
  await page.keyboard.press('Escape')
  expect(errors).toEqual([])
})

/** Build ▸ Wall, a start point, and a typed length of 4 m: a live draft. */
async function halfDrawnWall(page: Page) {
  await ui.buildTool(page, 'Wall')
  const bar = ui.authoringTools(page)
  const canvas = (await page.locator('canvas[data-engine]').boundingBox())!
  await page.mouse.move(canvas.x + canvas.width * 0.6, canvas.y + canvas.height * 0.85, { steps: 4 })
  await page.mouse.click(canvas.x + canvas.width * 0.6, canvas.y + canvas.height * 0.85)
  await page.mouse.move(canvas.x + canvas.width * 0.7, canvas.y + canvas.height * 0.85, { steps: 4 })
  await page.keyboard.type('4m')
  await expect(bar.locator('.typed')).toHaveText('4m')
  return bar
}

test('the palette never throws a half-drawn wall away', async ({ page }) => {
  await ready(page)
  const bar = await halfDrawnWall(page)
  // Tool commands are not offered while the draft holds; Enter on a match that is left runs nothing that leaves Build.
  await page.keyboard.press('ControlOrMeta+k')
  await page.keyboard.type('measure')
  await expect(option(page, /^Measure/)).toHaveCount(0)
  await page.keyboard.press('Enter')
  await query(page).fill('select')
  await expect(option(page, /^Select\b/)).toHaveCount(0)
  // Nor anything else that would end the draft: Geometry: Rooms, a room or an element result, Undo.
  await query(page).fill('rooms')
  await expect(option(page, /^Geometry: Rooms/)).toHaveCount(0)
  await page.keyboard.press('Enter')
  await query(page).fill('Shop')
  await expect(palette(page).getByRole('group', { name: /^Elements/ })).toHaveCount(0)
  await expect(palette(page).getByRole('status')).toHaveText('Finish or cancel the drawing first.')
  await page.keyboard.press('Enter')
  await page.keyboard.press('Shift+Enter')
  await query(page).fill('undo')
  await expect(option(page, /^Undo/)).toHaveCount(0)
  await page.keyboard.press('Enter')
  await expect(palette(page)).toBeVisible()
  // What leaves the draft alone is still offered.
  await query(page).fill('model tree')
  await expect(option(page, /^Model tree/)).toBeVisible()
  await page.keyboard.press('Escape')
  await expect(palette(page)).toHaveCount(0)
  await expect(bar.locator('.typed')).toHaveText('4m')
  await expect(ui.tool(page, 'Build')).toHaveAttribute('aria-pressed', 'true')
  expect((await chips(page)).some(chip => chip.startsWith('Rooms'))).toBe(false)
})

test('Ctrl+Z during a draft, even held, cancels the draft and leaves history for the next press', async ({ page }) => {
  await ready(page)
  await ui.startEditing(page)
  await (await ui.treeElement(page, CORE)).first().click()
  await ui.editField(ui.propertiesPanel(page), 'Description', 'Lift core')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-busy', 'false')
  const before = await ui.revision(page)
  expect(before).toBeGreaterThan(0)
  const bar = await halfDrawnWall(page)
  // Held: one press, then the key's trusted repeats. The repeats must not undo the edit.
  const cdp = await page.context().newCDPSession(page)
  const z = { key: 'z', code: 'KeyZ', windowsVirtualKeyCode: 90, nativeVirtualKeyCode: 90, modifiers: 2 }
  await cdp.send('Input.dispatchKeyEvent', { type: 'rawKeyDown', ...z })
  for (let repeat = 0; repeat < 3; repeat++) await cdp.send('Input.dispatchKeyEvent', { type: 'rawKeyDown', autoRepeat: true, ...z })
  await cdp.send('Input.dispatchKeyEvent', { type: 'keyUp', ...z })
  await expect(bar.locator('.typed')).toHaveCount(0)
  await expect(bar).toContainText('Click the start point')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-busy', 'false')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-revision', String(before))
  await expect(ui.propertyValue(ui.propertiesPanel(page), 'Description')).toHaveValue('Lift core')
  // The next press is the edit's undo.
  await page.keyboard.press('ControlOrMeta+z')
  await expect(ui.ledgerStatus(page)).not.toHaveAttribute('data-revision', String(before))
})

test('Select all over a wall and its opening keeps the wall in view', async ({ page }) => {
  const errors = await ready(page)
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('ControlOrMeta+k')
  await page.keyboard.type('facade · East')
  const rows = palette(page).getByRole('group', { name: /^Elements/ }).getByRole('option')
  await expect(rows.filter({ hasText: 'IfcOpeningElement' }).first()).toBeVisible()
  await expect(rows.filter({ hasText: 'IfcWall' }).first()).toBeVisible()
  await page.keyboard.press('Shift+Enter')
  await expect(page.getByRole('button', { name: /^Selected: \d+ elements/ })).toBeVisible()
  // Building stays: the wall draws, and Rooms (where openings draw) is not forced.
  expect((await chips(page)).some(chip => chip.startsWith('Rooms'))).toBe(false)
  // Openings draw only in Rooms, so no notice claims they changed (viewer-store.test checks the state).
  await expect(page.getByText(/^Revealed .*opening/)).toHaveCount(0)
  expect(errors).toEqual([])
})

test('Select all reveals what a plan cut clips away, as a found element is revealed', async ({ page }) => {
  const errors = await ready(page)
  await (await ui.storeyAction(page, 'Cut plan', 'Ground floor')).click()
  await expect.poll(() => chips(page)).toContain('Storey Ground floor')
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('ControlOrMeta+k')
  await page.keyboard.type('sawtooth roof')
  await expect(option(page, 'Select all 3 results')).toBeVisible()
  await page.keyboard.press('Shift+Enter')
  await expect(page.getByRole('button', { name: 'Selected: 3 elements' })).toBeVisible()
  await expect(page.getByText('Revealed 3 elements: changed plan cut.')).toBeVisible()
  await expect.poll(() => chips(page)).not.toContain('Storey Ground floor')
  expect(errors).toEqual([])
})

test('Rename is offered only with a selection, and an IME keeps Enter and the arrows', async ({ page }) => {
  await ready(page)
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('ControlOrMeta+k')
  await page.keyboard.type('rename')
  await expect(option(page, /^Rename/)).toHaveCount(0)
  await page.keyboard.press('Escape')
  await (await ui.treeElement(page, CORE)).first().click()
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('ControlOrMeta+k')
  await page.keyboard.type('rename')
  await expect(option(page, /^Rename/)).toBeVisible()

  // Keys an IME composes with are its own: no highlight move, nothing runs.
  // Two results, so a move would show.
  await query(page).fill('fit')
  await expect(option(page, /^Fit/)).toHaveCount(2)
  const first = option(page, /^Fit selection or all/)
  await expect(first).toHaveAttribute('aria-selected', 'true')
  const compose = (key: string) => query(page).evaluate((input, key) => input.dispatchEvent(new KeyboardEvent('keydown', { key, isComposing: true, bubbles: true, cancelable: true })), key)
  await compose('ArrowDown')
  await expect(first).toHaveAttribute('aria-selected', 'true')
  await compose('Enter')
  await compose('Escape')
  await expect(palette(page)).toBeVisible()
  await page.keyboard.press('Escape')
  await expect(page.locator('.sheet-nav')).toHaveAttribute('data-tab', 'model')
})

test('/ leaves Check results in place, and the scrim returns focus like Esc', async ({ page }) => {
  await ready(page)
  const canvas = page.locator('.frame-canvas')
  await canvas.focus()
  await page.keyboard.press('c')
  await expect(page.locator('.sheet-nav')).toHaveAttribute('data-tab', 'check')
  await page.keyboard.press('/')
  await expect(page.locator('.sheet-nav')).toHaveAttribute('data-tab', 'check')
  await expect(page.getByRole('textbox', { name: 'Find element' })).toHaveCount(0)

  await canvas.focus()
  await page.keyboard.press('ControlOrMeta+k')
  await expect(query(page)).toBeFocused()
  await page.mouse.click(8, 450)
  await expect(palette(page)).toHaveCount(0)
  await expect(canvas).toBeFocused()
})

test('/ inside Check leaves focus there, even with the inspector open', async ({ page }) => {
  await ready(page)
  await (await ui.treeElement(page, CORE)).first().click()
  await expect(ui.propertiesPanel(page)).toBeVisible()
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('c')
  await expect(page.locator('.sheet-nav')).toHaveAttribute('data-tab', 'check')
  const control = page.locator('.sheet-nav button:visible').last()
  await control.focus()
  await page.keyboard.press('/')
  await expect(control).toBeFocused()
  await expect(page.locator('.sheet-insp [aria-label="Find property"]')).toBeVisible()
})
