import * as ui from './ui'
import type { Page } from '@playwright/test'
import { readFile } from 'node:fs/promises'
import { validateClashBcf } from '../tests/validate-clash-bcf'
import { observeAuthoringScenes } from './authoring-scene'
import { expect, test } from './corpus-fixture'

type Point = readonly [number, number]
async function pixel(page: Page, point: Point) {
  return page.evaluate(point => {
    const scene = window.authoringScenes.find(s => s.__r3f?.root)!
    const p = scene.position.clone().set(point[0], 0, -point[1]).project(scene.__r3f!.root.getState().camera)
    const r = document.querySelector('canvas[data-engine]')!.getBoundingClientRect()
    return { x: r.left+(1+p.x)*r.width/2, y: r.top+(1-p.y)*r.height/2 }
  }, point)
}
// Set CLASH_SCREENSHOTS to a directory to save review screenshots of each step.
const shots = process.env.CLASH_SCREENSHOTS
const shot = (page: Page, name: string) => shots ? page.screenshot({ path: `${shots}/${name}.png` }) : Promise.resolve()

type ClashFrame = { bounds: boolean; clip: number; live: string | null; outlines: number; fill: boolean; span: boolean; markers: number; paired: boolean }
declare global { interface Window {
  clashHold?: { arm(): void; held(): number; release(): void }
  clashFrames?: { frames: ClashFrame[]; stop(): ClashFrame[] }
} }

/**
 * Holds the engine's clash replies (`type: 'clash'`) while armed, until the test releases them.
 * Every other worker reply, the scene's refresh among them, passes through.
 */
function holdClashReplies() {
  let armed = false
  const held: (() => void)[] = [], replayed = new WeakSet<Event>()
  window.clashHold = {
    arm() { armed = true },
    held: () => held.length,
    release() { armed = false; for (const replay of held.splice(0)) replay() },
  }
  const Native = window.Worker
  window.Worker = class extends Native {
    constructor(...args: ConstructorParameters<typeof Worker>) {
      super(...args)
      this.addEventListener('message', event => {
        if (!armed || replayed.has(event) || event.data?.type !== 'clash') return
        event.stopImmediatePropagation()
        held.push(() => {
          const again = new MessageEvent('message', { data: event.data, ports: [...event.ports] })
          replayed.add(again)
          this.dispatchEvent(again)
        })
      })
    }
  }
}

/** The focused clash in the scene and its markers, now. */
function clashFrame(): ClashFrame {
  const scene = window.authoringScenes.find(s => s.__r3f?.root)!
  let clip = 0
  scene.traverse(object => {
    const material = (object as { material?: { clippingPlanes?: unknown[] | null } }).material
    clip = Math.max(clip, material?.clippingPlanes?.length ?? 0)
  })
  return {
    bounds: !!scene.getObjectByName('clash-bounds'),
    clip,
    live: document.querySelector('[data-mesh-status]')!.getAttribute('data-clash-live'),
    outlines: scene.getObjectByName('clash-outlines')?.children.length ?? 0,
    fill: !!scene.getObjectByName('clash-overlap-fill'),
    span: !!(scene.getObjectByName('clash-overlap') ?? scene.getObjectByName('clash-witness')),
    markers: document.querySelectorAll('.clash-marker').length,
    // A or B is selected: the focused row is marked, and the fill waits for that alone.
    paired: !!document.querySelector('.rrow[aria-current=true].sel'),
  }
}

/** Samples `clashFrame` on every animation frame until stopped. */
function sampleClashFrames(frame: string) {
  const read = new Function(`return (${frame})()`) as () => ClashFrame
  const frames: ClashFrame[] = []
  let running = true
  const sample = () => {
    if (!running) return
    frames.push(read())
    requestAnimationFrame(sample)
  }
  requestAnimationFrame(sample)
  window.clashFrames = { frames, stop: () => { running = false; return frames } }
}

test('re-checks the active test after each edit: status message, focused row, Edit A and Resolved', async ({ page }) => {
  test.setTimeout(180_000)
  page.setDefaultTimeout(15_000)
  const errors: string[] = []
  page.on('pageerror', e => errors.push(e.message))
  page.on('console', m => { if (m.type() === 'error') errors.push(m.text()) })
  await observeAuthoringScenes(page)
  await page.addInitScript(holdClashReplies)
  await ui.openViewer(page)
  await ui.removeModel(page, ui.SAMPLE)
  await ui.newIfc(page, 'Loop')
  const bar = ui.authoringTools(page)
  await expect(bar).toContainText('Ground floor')
  const status = ui.ledgerStatus(page)
  const ready = async (revision: number) => {
    await expect(status).toHaveAttribute('data-revision', String(revision))
    await expect(page.locator('[data-mesh-status]')).toContainText('Current')
    await expect(status).toHaveAttribute('data-busy', 'false')
  }
  // `length` types the wall's length toward `to` instead of clicking its end, so
  // the length does not depend on where `to` falls inside a screen pixel.
  const wall = async (from: Point, to: Point, revision: number, length?: string) => {
    await ui.buildTool(page, 'Wall')
    for (const point of [from, to]) {
      const at = await pixel(page, point)
      await page.mouse.move(at.x, at.y)
      if (point === to && length) { await page.keyboard.type(length); await page.keyboard.press('Enter') }
      else await page.mouse.click(at.x, at.y)
    }
    await ready(revision)
  }

  // An existing wall, and a current run of the default test with nothing found.
  await wall([-4, 0], [4, 0], 1, '8')
  await ui.openClash(page)
  const panel = ui.clashPanel(page)
  await expect(panel.getByLabel('Re-check after edits')).toBeChecked()
  await ui.runClash(page)
  await expect(panel.getByText('PASS · No clashes in this test.', { exact: true })).toBeVisible()
  await ui.closeClash(page)
  await expect(panel).toHaveCount(0)

  // 1 · Draw a wall through it with the panel closed.
  await wall([0, -3], [0, 3], 2)
  // The re-check reports in the status block, as a status: never an alert.
  const recheck = ui.recheckStatus(page)
  await expect(recheck.getByRole('status')).toHaveText('Re-checked · 1 new clash ▸')
  await expect(page.getByRole('alert')).toHaveCount(0)
  const chip = recheck.getByRole('button', { name: /1 new clash ▸/ })
  await expect(chip).toBeVisible()
  const timing = await page.evaluate(() => (performance.getEntriesByName('ifc-clash-quick-check').at(-1) as PerformanceMark).detail)
  console.log('quick check after draw:', JSON.stringify(timing))
  await ui.buildTool(page, 'Select')
  await shot(page, '1-chip-after-draw')

  // 2 · The message opens the test on that row, focused, with the stepper. Nothing is selected,
  // so the overlap is filled; Ghost others joins the Clash lens and the section.
  await chip.click()
  await expect(chip).toHaveCount(0)
  const focused = panel.locator('.rrow[aria-current=true]')
  await expect(focused).toHaveAttribute('data-status', 'new')
  await expect(ui.clashRows(page)).toHaveCount(1)
  await expect(ui.clashKindCount(page, 'hard')).toHaveText('Hard 1')
  await expect(ui.clashStepper(page)).toContainText('Clash 1 / 1')
  await expect(ui.clashStepper(page).getByLabel('Section')).toBeChecked()
  await ui.clashStepper(page).getByLabel('Ghost others').check()
  const view = ['Lens Clash 01', 'Section', 'Ghost']
  await expect.poll(() => ui.viewChips(page)).toEqual(expect.arrayContaining(view))
  const chips = await ui.viewChips(page)
  const focusedFrame = await page.evaluate(clashFrame)
  expect(focusedFrame).toMatchObject({ bounds: true, live: 'true', fill: true, span: true, markers: 1, paired: false })
  expect(focusedFrame.clip).toBeGreaterThan(0)
  expect(focusedFrame.outlines).toBeGreaterThan(0)
  await shot(page, '2-focused-row')

  // 3 · Edit A opens its inspector with the clash as a notice; shortening it clears the crossing.
  await ui.editClashElement(page).click()
  await expect(ui.propertiesPanel(page).getByRole('status').filter({ hasText: /^Clash 01: hard / })).toBeVisible()
  const length = page.getByLabel('Parametric geometry').getByLabel('Length', { exact: true })
  await expect(length).toHaveValue('8')
  expect(await ui.viewChips(page)).toEqual(chips)
  // Every frame through the edit and its re-check keeps the focus's box, section and view. Only
  // the pair's outlines, the overlap's fill and ink span, and the markers wait while it is pending.
  // The re-check's reply is held, so the pending view stays until the test has seen it.
  await page.evaluate(() => window.clashHold!.arm())
  await page.evaluate(sampleClashFrames, clashFrame.toString())
  // Element A is the first wall in canonical order: 8 m long, shortened to stop 2 m short of the crossing.
  await length.dblclick()
  await length.press('Control+a')
  await length.pressSequentially('2')
  await length.press('Enter')
  await expect.poll(() => page.evaluate(() => window.clashHold!.held())).toBe(1)
  await expect(page.locator('[data-mesh-status]')).toHaveAttribute('data-clash-live', 'false')
  // Selecting A already hides the fill. A click on empty canvas clears the selection and keeps the
  // focus, so the pending frames below have neither member selected: only the pending run hides it.
  await expect(focused).toHaveClass(/(^| )sel( |$)/)
  const canvas = (await page.locator('canvas[data-engine]').boundingBox())!
  const sheet = (await page.locator('#navigator-sheet').boundingBox())!
  await page.mouse.click(sheet.x + sheet.width + 60, canvas.y + canvas.height * 0.75)
  await expect(focused).not.toHaveClass(/(^| )sel( |$)/)
  await expect(focused).toHaveAttribute('aria-current', 'true')
  // Ghost others belongs to the Clash lens, so clearing the selection keeps it.
  expect(await ui.viewChips(page)).toEqual(chips)
  const mark = await page.evaluate(() => window.clashFrames!.frames.length)
  await expect.poll(() => page.evaluate(mark => window.clashFrames!.frames.slice(mark).filter(frame => frame.live === 'false' && !frame.paired).length, mark)).toBeGreaterThanOrEqual(10)
  const pendingFrame = await page.evaluate(clashFrame)
  expect(pendingFrame).toEqual({ bounds: true, clip: focusedFrame.clip, live: 'false', outlines: 0, fill: false, span: false, markers: 0, paired: false })
  expect(await ui.viewChips(page)).toEqual(chips)
  await expect(ui.clashStepper(page)).toContainText('Clash 1 / 1')
  // The stepper and the list read the pending run as Properties does: a muted "stale" where the
  // figure was, and the row and the arrows wait, even with the focused clash filtered out of the order.
  const stepper = ui.clashStepper(page)
  const arrows = [stepper.getByRole('button', { name: 'Previous clash' }), stepper.getByRole('button', { name: 'Next clash' })]
  await expect(stepper).toContainText('stale')
  await expect(stepper).not.toContainText(/hard [\d.,]+ mm/)
  await expect(focused.locator('.rr-main')).toBeDisabled()
  for (const arrow of arrows) await expect(arrow).toBeDisabled()
  await panel.getByLabel('Kind').selectOption('clearance')
  await expect(ui.clashRows(page)).toHaveCount(0)
  await expect(stepper).toContainText('stale')
  for (const arrow of arrows) await expect(arrow).toBeDisabled()
  await panel.getByLabel('Kind').selectOption('all')
  await expect(ui.clashRows(page)).toHaveCount(1)
  // Still exactly the one held reply, the re-check's, when it is released.
  expect(await page.evaluate(() => window.clashHold!.held())).toBe(1)
  await page.evaluate(() => window.clashHold!.release())
  await ready(3)
  await expect(recheck.getByRole('status')).toHaveText('Re-checked · ✓ 1 resolved')
  await expect(page.locator('[data-mesh-status]')).toHaveAttribute('data-clash-live', 'true')
  // The gate reopens: the resolved pair's outlines come back.
  await expect.poll(() => page.evaluate(() => window.clashFrames!.frames.at(-1)!.outlines)).toBeGreaterThan(0)
  const frames = await page.evaluate(() => window.clashFrames!.stop())
  expect(frames.filter(frame => !frame.bounds || frame.clip !== focusedFrame.clip)).toEqual([])
  const pending = frames.filter(frame => frame.live === 'false')
  expect(pending.filter(frame => !frame.paired).length).toBeGreaterThanOrEqual(10)
  expect(pending.filter(frame => frame.outlines || frame.fill || frame.span || frame.markers)).toEqual([])
  const after = frames.slice(frames.map(frame => frame.live).lastIndexOf('false') + 1)
  expect(after.length).toBeGreaterThan(0)
  expect(after.every(frame => frame.live === 'true')).toBe(true)
  expect(after.at(-1)).toMatchObject({ span: true, markers: 1 })
  expect(after.at(-1)!.outlines).toBeGreaterThan(0)
  expect(await ui.viewChips(page)).toEqual(chips)
  await expect(ui.clashRows(page)).toHaveAttribute('data-status', 'resolved')
  await expect(ui.clashKindCount(page, 'hard')).toHaveText('Hard 0')
  // Editing from a result does not leave it: the stepper still holds the clash.
  await expect(ui.clashStepper(page)).toContainText('Clash 1 / 1')
  await shot(page, '3-resolved-after-fix')
  // The focused row follows its status: the selected export is a Closed topic.
  const downloading = page.waitForEvent('download')
  await panel.getByRole('button', { name: 'More for clash 01' }).click()
  await panel.getByRole('menuitem', { name: 'Export clash 01 to BCF' }).click()
  const markups = [...await validateClashBcf(await readFile((await (await downloading).path())!))].filter(([name]) => name.endsWith('markup.bcf'))
  expect(markups).toHaveLength(1)
  expect(markups[0][1]).toContain('TopicStatus="Closed"')
  const fixed = await page.evaluate(() => (performance.getEntriesByName('ifc-clash-quick-check').at(-1) as PerformanceMark).detail)
  console.log('quick check after fix:', JSON.stringify(fixed))
  expect(errors).toEqual([])
})
