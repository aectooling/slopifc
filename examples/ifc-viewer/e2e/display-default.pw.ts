import { fileURLToPath } from 'node:url'
import type { Page } from '@playwright/test'
import type { Object3D, Scene } from 'three'
import type { LineMaterial } from 'three/examples/jsm/lines/LineMaterial.js'
import { expect, test } from './corpus-fixture'
import * as ui from './ui'

// The shared config pins Shaded; this spec checks the shipped default.
test.use({ storageState: { cookies: [], origins: [] } })

declare global {
  interface Window { displayScenes: Scene[] }
}

const sample = fileURLToPath(new URL('../public/sample.ifc', import.meta.url))

function storedDisplay(page: Page) {
  return page.evaluate(() => localStorage.getItem('slopifc.viewer.displayMode'))
}

function expectDisplay(page: Page, mode: 'outline' | 'shaded' | 'toon') {
  return expect(ui.displayMode(page)).toHaveAttribute('data-display-mode', mode)
}

/** Forces slow frames and orbits until the budget trips. */
async function tripBudget(page: Page) {
  const fallback = ui.outlineFallback(page)
  await ui.slowFrames(page)
  await ui.orbit(page, () => fallback.isVisible())
  await expect(fallback).toBeVisible()
  await expectDisplay(page, 'shaded')
}

/** Slow frames and a long orbit that would trip an armed budget. */
async function orbitSlowly(page: Page) {
  await ui.slowFrames(page)
  await ui.orbit(page, async () => false, 30)
}

async function open(page: Page) {
  await ui.openViewer(page)
  await ui.cameraReady(page)
}

test('a fresh profile shows Outline and falls back to Shaded once when frames miss the budget', async ({ page }) => {
  test.setTimeout(240_000)
  await open(page)
  await expectDisplay(page, 'outline')
  expect(await storedDisplay(page)).toBeNull()

  await tripBudget(page)
  // The fallback is for this session; the stored choice is untouched.
  expect(await storedDisplay(page)).toBeNull()

  // Use Outline is an explicit choice: it is stored and the budget no longer overrides it.
  await ui.outlineFallback(page).getByRole('button', { name: 'Use Outline', exact: true }).click()
  await expect(ui.outlineFallback(page)).toHaveCount(0)
  await expectDisplay(page, 'outline')
  expect(await storedDisplay(page)).toBe('outline')
  await orbitSlowly(page)
  await expectDisplay(page, 'outline')

  // It holds across a reload and a model replace.
  await page.reload()
  await ui.cameraReady(page)
  await expectDisplay(page, 'outline')
  await orbitSlowly(page)
  await expectDisplay(page, 'outline')
  await expect(ui.outlineFallback(page)).toHaveCount(0)
  await ui.openIfc(page, sample, 'button')
  await expect(ui.modelLoaded(page, 'sample.ifc')).toBeVisible()
  await expectDisplay(page, 'outline')
  await orbitSlowly(page)
  await expectDisplay(page, 'outline')
  await expect(ui.outlineFallback(page)).toHaveCount(0)
})

test('dismissing the fallback keeps Shaded for this session only', async ({ page }) => {
  await open(page)
  await tripBudget(page)
  await ui.outlineFallback(page).getByRole('button', { name: 'Dismiss display notice' }).click()
  await expect(ui.outlineFallback(page)).toHaveCount(0)
  await expectDisplay(page, 'shaded')
  expect(await storedDisplay(page)).toBeNull()
  await page.reload()
  await ui.cameraReady(page)
  await expectDisplay(page, 'outline')
})

test('a held drag on an idle scene does not fall back', async ({ page }) => {
  await open(page)
  // Smoke only: a scripted drag keeps the render loop running, so no idle gaps form and this
  // passes even without the fix. The regression guard for held drags is in frame-budget.test.ts.
  // SwiftShader's real Outline frames miss the budget; only the idle gaps are under test.
  await ui.fastFrames(page)
  const box = (await page.getByRole('main', { name: 'Model viewport' }).locator('canvas').first().boundingBox())!
  const x = box.x + box.width / 2, y = box.y + box.height / 2
  await page.mouse.move(x, y)
  await page.mouse.down({ button: 'right' })
  await page.mouse.move(x + 32, y, { steps: 8 })
  // Damping settles and label occlusion keeps waking the canvas while the button is held.
  await page.waitForTimeout(3_000)
  await page.mouse.up({ button: 'right' })
  await expectDisplay(page, 'outline')
  await expect(ui.outlineFallback(page)).toHaveCount(0)
})

test('holding a movement key with slow frames falls back too', async ({ page }) => {
  await open(page)
  await ui.slowFrames(page)
  // Idle, slow frames alone do not trip it.
  await page.waitForTimeout(3_000)
  await expect(ui.outlineFallback(page)).toHaveCount(0)
  await page.getByRole('main', { name: 'Model viewport' }).focus()
  await page.keyboard.down('KeyW')
  try {
    await expect(ui.outlineFallback(page)).toBeVisible({ timeout: 30_000 })
  } finally {
    await page.keyboard.up('KeyW')
  }
  await expectDisplay(page, 'shaded')
})

test('an explicit display choice persists across reloads', async ({ page }) => {
  await open(page)
  await ui.setDisplay(page, 'Toon')
  await page.reload()
  await ui.cameraReady(page)
  await expectDisplay(page, 'toon')
})

test('Outline draws the selection overlay under each lens and the room outline in Rooms', async ({ page }) => {
  await page.addInitScript(() => {
    // Observe the live Three scene through its devtools event, without application test hooks.
    const events = new EventTarget()
    window.displayScenes = []
    Object.assign(window, { __THREE_DEVTOOLS__: events })
    events.addEventListener('observe', event => {
      const object = (event as CustomEvent).detail
      if (object.isScene) window.displayScenes.push(object)
    })
  })
  // The visible fat lines in the scene: their colour and width in pixels.
  const lines = () => page.evaluate(() => {
    const found: string[] = []
    const shown = (object: Object3D | null): boolean => !object || (object.visible && shown(object.parent))
    for (const scene of window.displayScenes) scene.traverse(object => {
      if (!(object as { isLineSegments2?: boolean }).isLineSegments2 || !shown(object)) return
      const material = (object as unknown as { material: LineMaterial }).material
      found.push(`#${material.color.getHexString()} ${material.linewidth}`)
    })
    return [...new Set(found)].sort()
  })
  const selection = '#ffd500 3'
  const room = '#0d0d0d 4'
  await open(page)
  await expectDisplay(page, 'outline')

  await (await ui.treeElement(page, 'W300 Concrete facade · West')).first().press('Enter')
  await expect.poll(lines).toContain(selection)

  await ui.setColour(page, 'material')
  await expect.poll(lines).toContain(selection)

  await ui.setGeometry(page, 'Rooms')
  await ui.findInTree(page, 'Studio')
  await ui.treeRow(page, /· Studio #/).dblclick()
  await expect(ui.propertiesPanel(page).getByText('IfcSpace').first()).toBeVisible()
  await expect.poll(lines).toContain(selection)

  await ui.setColour(page, 'original')
  await expect.poll(lines).toContain(room)
  expect(await lines()).not.toContain(selection)
  await expectDisplay(page, 'outline')
})
