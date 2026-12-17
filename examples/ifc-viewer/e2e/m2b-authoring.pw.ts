import * as ui from './ui'
import type { Page } from '@playwright/test'
import { observeAuthoringScenes } from './authoring-scene'
import { expect, test } from './corpus-fixture'

type Point = readonly [number, number]
async function pixel(page: Page, point: Point, height = 0) {
  return page.evaluate(({ point, height }) => {
    const scene = window.authoringScenes.find(s => s.__r3f?.root)!
    const p = scene.position.clone().set(point[0], height, -point[1]).project(scene.__r3f!.root.getState().camera)
    const r = document.querySelector('canvas[data-engine]')!.getBoundingClientRect()
    return { x: r.left+(1+p.x)*r.width/2, y: r.top+(1-p.y)*r.height/2 }
  }, { point, height })
}
// Set M2B_SCREENSHOTS to a directory to save review screenshots of each tool.
const shots = process.env.M2B_SCREENSHOTS
const shot = (page: Page, name: string) => shots ? page.screenshot({ path: `${shots}/${name}.png` }) : Promise.resolve()

test('joins chain corners, authors a gable roof, clips walls to it and detects rooms', async ({ page }) => {
  test.setTimeout(240_000)
  page.setDefaultTimeout(15_000)
  const errors: string[] = []
  page.on('pageerror', e => errors.push(e.message))
  page.on('console', m => { if (m.type() === 'error') errors.push(m.text()) })
  await observeAuthoringScenes(page)
  await ui.openViewer(page)
  await ui.removeModel(page, ui.SAMPLE)
  await ui.newIfc(page, 'House')
  const bar = ui.authoringTools(page), output = bar.locator('output')
  const move = async (p: Point, h = 0) => {
    const at = await pixel(page, p, h)
    await page.mouse.move(at.x, at.y)
    return at
  }
  const click = async (p: Point, h = 0) => {
    const at = await move(p, h)
    await page.mouse.click(at.x, at.y)
  }
  const element = (name: string) => ui.treeElement(page, name)
  const status = ui.ledgerStatus(page)
  const revision = () => ui.revision(page)
  const settled = async () => {
    await expect(page.locator('[data-mesh-status]')).toContainText('Current')
    await expect(status).toHaveAttribute('data-busy', 'false')
    await expect(page.getByRole('alert')).toHaveCount(0)
  }
  // Every action commits a new revision; undo and redo can replay several session steps.
  const step = async (action: () => Promise<unknown>) => {
    const before = await revision()
    await action()
    await expect.poll(revision).not.toBe(before)
    await settled()
  }
  await expect(bar).toContainText('Ground floor')

  // 1. A closed wall chain joins every corner, including the closing one.
  await ui.buildTool(page, 'Wall chain')
  await click([-4, -4])
  await step(() => click([4, -4]))
  await step(() => click([4, 4]))
  await step(() => click([-4, 4]))
  await move([-4, -4])
  await expect(output).toContainText('Closes the chain')
  await step(() => click([-4, -4]))
  await expect(await element('Wall')).toHaveCount(4)
  await ui.buildTool(page, 'Select')
  const ends = page.getByLabel('Wall ends'), top = page.getByLabel('Wall top')
  const corners = async () => {
    for (let i = 0; i < 4; i++) {
      await (await element('Wall')).nth(i).click()
      await expect(ends).toContainText(/Start\s*L → #\d+/)
      await expect(ends).toContainText(/End\s*L → #\d+/)
    }
  }
  await corners()
  await shot(page, 'wall-ends')
  await step(() => ui.historyAction(page, 'Undo', 'Draw wall'))
  await expect(await element('Wall')).toHaveCount(3)
  await (await element('Wall')).nth(0).click()
  await expect(ends).toContainText(/Start\s*Free/)
  await step(() => ui.historyAction(page, 'Redo', 'Draw wall'))
  await corners()

  // 2. Unjoin a wall and join it again by picking a wall in the viewport.
  await (await element('Wall')).nth(1).click()
  await step(() => ends.getByRole('button', { name: 'Unjoin' }).click())
  await expect(ends).toContainText('0 joins')
  await ends.getByRole('button', { name: 'Join end…' }).click()
  await expect(ui.buildLabel(page)).toContainText('Build · Join end')
  await move([0, -4], 1)
  await expect(output).toContainText(/Join #\d+ → wall #\d+/)
  await shot(page, 'join-pick')
  await step(() => click([0, -4], 1))
  await expect(ends).toContainText(/Start\s*L → #\d+/)
  await expect(ends).toContainText(/End\s*Free/)
  await step(() => ui.historyAction(page, 'Undo', 'Join walls'))
  await expect(ends).toContainText('0 joins')
  await step(() => ui.historyAction(page, 'Redo', 'Join walls'))

  // 3. Click inside the walls to preview and create a room; refusals stay in the HUD.
  await ui.buildTool(page, 'Room')
  await expect(bar.getByRole('button', { name: 'Click inside' })).toHaveAttribute('aria-pressed', 'true')
  await move([-7, 0])
  await expect(output).toContainText('Close the room perimeter')
  await shot(page, 'room-refusal')
  await move([0, 0])
  await expect(output).toContainText('ROOM · 60.8 m² · 4 walls · h 2.70')
  await expect(page.locator('[data-room-preview]')).toContainText('ROOM · 60.8 m²')
  await shot(page, 'room-click-inside')
  // A click on the previewed room creates it, the same as Enter.
  await step(() => click([0, 0]))
  const roomRow = (await ui.roomRow(page, 'Room')).filter({ hasText: 'm²' })
  await expect(roomRow).toContainText('60.8 m²')
  await step(() => ui.historyAction(page, 'Undo', 'Draw room'))
  // Absence is checked page-wide, as before the harness.
  await expect(page.getByRole('treeitem', { name: /^Room/ }).filter({ hasText: 'm²' })).toHaveCount(0)
  await step(() => ui.historyAction(page, 'Redo', 'Draw room'))
  await expect(roomRow).toContainText('60.8 m²')

  // 4. Gable roof: sketch the outline, then pick the ridge axis.
  await ui.buildTool(page, 'Gable roof')
  await ui.toggleToolSettings(page)
  await bar.getByLabel('Eave elevation').fill('2.2')
  await bar.getByLabel('Eave elevation').press('Tab')
  await ui.toggleToolSettings(page)
  for (const p of [[-4, -4], [4, -4], [4, 4], [-4, 4]] as const) await click(p)
  await click([-4, -4])
  await move([3.5, .5])
  await expect(output).toContainText('Ridge X · 8.8 × span 8.8')
  await shot(page, 'gable-ridge')
  await step(() => page.keyboard.press('Enter'))
  await ui.buildTool(page, 'Select')
  await (await element('Gable roof')).first().click()
  const inspector = page.getByLabel('Shell geometry')
  await expect(inspector).toContainText('Gable roof #')
  await expect(inspector).toContainText('4 walls · 0 clipped')
  await expect(inspector.getByLabel('Overhang')).toHaveValue('0.4')
  await inspector.getByLabel('Pitch (°)').fill('40')
  await step(() => inspector.getByRole('button', { name: 'Apply geometry' }).click())
  await expect(inspector.getByLabel('Pitch (°)')).toHaveValue('40')
  await step(() => ui.historyAction(page, 'Undo', 'Update gable roof'))
  await expect(inspector.getByLabel('Pitch (°)')).toHaveValue('35')
  await step(() => ui.historyAction(page, 'Redo', 'Update gable roof'))

  // 5. Clip every wall under the roof in one undo step.
  await step(() => inspector.getByRole('button', { name: 'Clip all walls to roof' }).click())
  await expect(inspector).toContainText('4 walls · 4 clipped')
  await shot(page, 'gable-clipped')
  await step(() => ui.historyAction(page, 'Undo', 'Clip walls to roof'))
  await expect(inspector).toContainText('4 walls · 0 clipped')
  await step(() => ui.historyAction(page, 'Redo', 'Clip walls to roof'))
  await expect(inspector).toContainText('4 walls · 4 clipped')
  const clipAll = inspector.getByRole('button', { name: 'Clip all walls to roof' })
  // After a roof edit the walls can be clipped again to the new shape.
  await inspector.getByLabel('Pitch (°)').fill('30')
  await step(() => inspector.getByRole('button', { name: 'Apply geometry' }).click())
  await expect(clipAll).toBeEnabled()
  await step(() => clipAll.click())
  await expect(inspector).toContainText('4 walls · 4 clipped')
  await ui.historyAction(page, 'Undo', 'Clip walls to roof', control => expect(control).toBeVisible())

  // 6. Unclip one wall from its inspector, then clip it again by picking the roof.
  await (await element('Wall')).nth(0).click()
  await expect(top).toContainText(/Roof · \d planes?/)
  await step(() => top.getByRole('button', { name: 'Unclip' }).click())
  await expect(top).toContainText('Flat')
  await top.getByRole('button', { name: 'Clip to roof…' }).click()
  await move([0, 0], 4.5)
  await expect(output).toContainText(/Clip #\d+ → roof #\d+/)
  await step(() => click([0, 0], 4.5))
  await expect(top).toContainText(/Roof · \d planes?/)
  await shot(page, 'wall-top')
  await step(() => ui.historyAction(page, 'Undo', 'Clip wall to roof'))
  await expect(top).toContainText('Flat')
  expect(errors).toEqual([])
})
