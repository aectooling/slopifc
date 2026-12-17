import * as ui from './ui'
import { expect, test, type Page } from '@playwright/test'
import { readFile } from 'node:fs/promises'
import type { BatchedMesh, Color, InstancedMesh, Mesh, Scene } from 'three'
import { coordinationIfc } from '../tests/clash-fixture'
import { validateClashBcf } from '../tests/validate-clash-bcf'

declare global {
  interface Window { clashTestScenes: Scene[]; disposedClashResources: number }
}

async function observeScene(page: Page) {
  // Three's devtools event exposes the same live scene and GPU resources as the renderer.
  await page.addInitScript(() => {
    const devtools = new EventTarget()
    window.clashTestScenes = []
    devtools.addEventListener('observe', event => {
      const object = (event as CustomEvent).detail
      if (object.isScene) window.clashTestScenes.push(object)
    })
    Object.assign(window, { __THREE_DEVTOOLS__: devtools })
  })
}

function sceneState(page: Page) {
  return page.evaluate(() => {
    const colors: string[] = [], lines: string[] = []
    let ghosts = 0, planes = 0, bounds = false, witnessLength = 0, overlapLength = 0, fill = false
    for (const scene of window.clashTestScenes) scene.traverse(object => {
      if (object.name === 'clash-bounds') bounds = true
      if (object.name === 'clash-overlap-fill') { fill = true; return }
      const mesh = object as Mesh
      if (object.name === 'clash-witness' || object.name === 'clash-overlap') {
        const start = mesh.geometry.getAttribute('instanceStart'), end = mesh.geometry.getAttribute('instanceEnd')
        const length = Math.hypot(start.getX(0) - end.getX(0), start.getY(0) - end.getY(0), start.getZ(0) - end.getZ(0))
        if (object.name === 'clash-witness') witnessLength = length
        else overlapLength = length
      }
      if (!mesh.isMesh || Array.isArray(mesh.material) || !('color' in mesh.material)) return
      const color = (mesh.material.color as Color).clone()
      // Outlines (and the overlay's lines) are fat line meshes: A's and B's carry the clash colours.
      if ((object as { isLineSegments2?: boolean }).isLineSegments2) { if (object.visible) lines.push(color.getHexString()); return }
      const record = () => { if (color.r < 0) ghosts++; else colors.push(color.getHexString()) }
      const batch = mesh as BatchedMesh, instanced = mesh as InstancedMesh
      if (batch.isBatchedMesh || instanced.isInstancedMesh) {
        const count = batch.isBatchedMesh ? batch.instanceCount : instanced.count
        for (let i = 0; i < count; i++) {
          if (batch.isBatchedMesh) batch.getColorAt(i, color)
          else if (instanced.instanceColor) instanced.getColorAt(i, color)
          record()
        }
        planes = Math.max(planes, mesh.material.clippingPlanes?.length ?? 0)
      } else record()
    })
    // The quiet style (spec 5.1): A and B are outlined, only the overlap is filled, and no face is red.
    const redFaces = colors.filter(color => color === 'c7361f' || color === 'e9a79c').length
    return { a: lines.includes('c7361f'), b: lines.includes('e9a79c'), fill, redFaces, bounds, witnessLength, overlapLength, ghosts, planes }
  })
}

async function openAssembly(page: Page) {
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.openIfc(page, { name: 'coordination.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(coordinationIfc()) })
  await expect(ui.modelLoaded(page, 'coordination.ifc')).toBeVisible()
  await ui.openClash(page)
}

test('frames, colors and ghosts a real clash, validates the downloaded BCF and releases the overlay', async ({ page }) => {
  const errors: string[] = []
  page.on('pageerror', e => errors.push(e.message))
  page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()) })
  await observeScene(page)
  await openAssembly(page)
  await ui.runClash(page)
  const panel = ui.clashPanel(page)
  await expect(ui.clashKindCount(page, 'hard')).toHaveText('Hard 1')
  await expect(ui.clashKindCount(page, 'clearance')).toHaveText('Clearance 2')
  await expect(ui.clashRows(page)).toHaveCount(3)
  await expect(panel.getByRole('button', { name: /Focus .*Window/ })).toHaveCount(0)
  // A marker focuses only (spec 3.8); a row click would also select A.
  const hardRow = ui.focusClash(page, /Focus hard clash/)
  await page.getByRole('button', { name: `Clash marker ${await hardRow.locator('.tag').textContent()}, New` }).click()
  // The stepper takes the context bar; the clash lens names its marker in the view strip.
  const stepper = ui.clashStepper(page)
  await expect(stepper).toContainText(/Clash \d \/ 3/)
  await expect(stepper).toContainText(/hard [\d.,]+ mm/)
  await expect.poll(() => ui.viewChips(page)).toEqual([expect.stringMatching(/^Lens Clash \d\d$/), 'Section'])
  await expect.poll(() => sceneState(page)).toMatchObject({ a: true, b: true, fill: true, redFaces: 0, bounds: true, witnessLength: 0 })
  // A hard clash has no witness pair: the overlap line spans the overlap box instead.
  expect((await sceneState(page)).overlapLength).toBeGreaterThan(0)
  // A row click selects A as well: its yellow stays pure, so the red overlap fill steps aside.
  await hardRow.click()
  await expect(ui.propertiesPanel(page).getByRole('status').filter({ hasText: /^Clash \d\d: hard / })).toBeVisible()
  await expect.poll(() => sceneState(page)).toMatchObject({ a: true, b: true, fill: false, redFaces: 0 })
  // Every corner of the framed context box is on screen.
  await expect.poll(() => page.evaluate(() => {
    const mark = performance.getEntriesByName('ifc-camera-frame-ready').at(-1) as PerformanceMark | undefined
    return mark ? Math.max(...(mark.detail.corners as number[][]).flatMap(([x, y]) => [Math.abs(x), Math.abs(y)])) : Infinity
  })).toBeLessThanOrEqual(0.9)
  await ui.focusClash(page, /Focus clearance clash/).first().click()
  await expect.poll(async () => (await sceneState(page)).witnessLength).toBeCloseTo(0.02, 4)
  // A clearance has no overlap to fill.
  expect(await sceneState(page)).toMatchObject({ a: true, b: true, fill: false, redFaces: 0 })
  await expect.poll(() => page.evaluate(() => {
    const frame = performance.getEntriesByName('ifc-camera-frame-ready').at(-1) as PerformanceMark | undefined
    const line = window.clashTestScenes.map(s => s.getObjectByName('clash-witness')).find(Boolean) as Mesh | undefined
    if (!line || !frame) return Infinity
    const a = line.geometry.getAttribute('instanceStart'), b = line.geometry.getAttribute('instanceEnd')
    const [x, y, z] = frame.detail.target
    return Math.hypot(x - (a.getX(0) + b.getX(0)) / 2, y - (a.getY(0) + b.getY(0)) / 2, z - (a.getZ(0) + b.getZ(0)) / 2)
  })).toBeLessThan(0.001)
  const frameBeforeIsolate = await page.evaluate(() => {
    const s = window.clashTestScenes.find(scene => (scene as unknown as { __r3f?: { root: { getState(): { gl: { info: { render: { frame: number } } } } } } }).__r3f)
    return (s as unknown as { __r3f: { root: { getState(): { gl: { info: { render: { frame: number } } } } } } }).__r3f.root.getState().gl.info.render.frame
  })
  await stepper.getByLabel('Ghost others').check()
  await expect.poll(() => ui.viewChips(page)).toEqual([expect.stringMatching(/^Lens Clash \d\d$/), 'Ghost', 'Section'])
  await expect.poll(async () => (await sceneState(page)).ghosts).toBeGreaterThan(0)
  await expect.poll(() => page.evaluate(() => {
    const s = window.clashTestScenes.find(scene => (scene as unknown as { __r3f?: { root: { getState(): { gl: { info: { render: { frame: number } } } } } } }).__r3f)
    return (s as unknown as { __r3f: { root: { getState(): { gl: { info: { render: { frame: number } } } } } } }).__r3f.root.getState().gl.info.render.frame
  })).toBeGreaterThan(frameBeforeIsolate)
  // Focus turns the section box on.
  await expect(stepper.getByLabel('Section')).toBeChecked()
  await expect.poll(() => sceneState(page)).toMatchObject({ a: true, b: true, planes: 6 })
  const downloading = page.waitForEvent('download')
  await panel.getByRole('button', { name: 'Export BCF…' }).click()
  const file = await downloading
  expect(file.suggestedFilename()).toBe('clashes.bcfzip')
  const documents = await validateClashBcf(await readFile((await file.path())!))
  const views = [...documents].filter(([name]) => name.endsWith('.bcfv')).map(([, xml]) => xml)
  expect(views).toHaveLength(3)
  for (const view of views) {
    expect(view).toContain('E53935')
    expect(view).toContain('FB8C00')
    expect(view).toContain('<Selection>')
    expect(view).toContain('<PerspectiveCamera>')
    expect(view.match(/<ClippingPlane>/g)).toHaveLength(6)
  }
  expect(views.filter(view => view.includes('<Lines>'))).toHaveLength(2)
  // Esc clears the focus: the stepper, the lens, its ghost and its section go with it.
  // A row click opened Properties too, so the narrower bar carries the Esc hint on its first cell (A2).
  await expect(stepper.locator('.c').first()).toHaveAttribute('title', 'Esc clear focus')
  await page.keyboard.press('Escape')
  const clear = { a: false, b: false, fill: false, redFaces: 0, bounds: false, witnessLength: 0, overlapLength: 0, ghosts: 0, planes: 0 }
  await expect.poll(() => sceneState(page)).toMatchObject(clear)
  await expect(stepper).toHaveCount(0)
  await expect.poll(() => ui.viewChips(page)).toEqual([])
  await ui.focusClash(page, /Focus clearance clash/).first().click()
  await expect.poll(() => sceneState(page)).toMatchObject({ a: true, b: true, bounds: true })
  await page.keyboard.press('Escape')
  await expect.poll(() => sceneState(page)).toMatchObject(clear)
  await ui.focusClash(page, /Focus clearance clash/).first().click()
  await expect.poll(() => sceneState(page)).toMatchObject({ a: true, b: true, bounds: true })
  await page.evaluate(() => {
    window.disposedClashResources = 0
    const overlay = window.clashTestScenes.map(s => s.getObjectByName('clash-overlay')).find(Boolean)!
    for (const child of overlay.children) {
      const { geometry, material } = child as Mesh
      geometry.addEventListener('dispose', () => window.disposedClashResources++)
      if (!Array.isArray(material)) material.addEventListener('dispose', () => window.disposedClashResources++)
    }
  })
  await ui.closeClash(page)
  await expect.poll(() => page.evaluate(() => window.disposedClashResources)).toBe(4)
  await expect(panel).toHaveCount(0)
  await expect.poll(() => sceneState(page)).toMatchObject(clear)
  expect(errors).toEqual([])
})

test('invalidates on workspace changes and runs a filtered cross-model check with overlapping express IDs', async ({ page }) => {
  const errors: string[] = []
  page.on('pageerror', e => errors.push(e.message))
  page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()) })
  await observeScene(page)
  await openAssembly(page)
  await ui.runClash(page)
  await ui.focusClash(page, /Focus hard clash/).click()
  await ui.addModels(page, { name: 'services.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(coordinationIfc()) })
  await expect(ui.clashStale(page)).toHaveText(/^Stale · The loaded models changed\./)
  await expect.poll(() => sceneState(page)).toMatchObject({ a: false, b: false, bounds: false })
  // The setup line summarises the test; it opens to the form with the same labels.
  await expect(ui.clashPanel(page).locator('.clash-setup')).toHaveAttribute('aria-expanded', 'false')
  const setup = await ui.clashSetup(page)
  await setup.getByRole('combobox', { name: 'Set B model' }).selectOption({ label: 'services.ifc' })
  await setup.getByRole('combobox', { name: 'Add filter to Set A' }).selectOption('class:IFCBEAM')
  await setup.getByRole('combobox', { name: 'Add filter to Set B' }).selectOption('class:IFCBEAM')
  await expect(setup.getByRole('group', { name: 'Set B' }).locator('span.clash-pill', { hasText: 'IFCBEAM' })).toBeVisible()
  await expect(ui.clashPanel(page).locator('.clash-setup')).toContainText('services · IFCBEAM')
  await ui.runClash(page)
  await expect(ui.clashKindCount(page, 'hard')).toHaveText('Hard 1')
  await expect(ui.clashKindCount(page, 'clearance')).toHaveText('Clearance 0')
  // Markers 01–03 went to the first run; editing the sets never reuses them.
  await ui.focusClash(page, /Focus hard clash between Beam #101 and Beam #101, marker 04, New/).click()
  await expect.poll(() => sceneState(page)).toMatchObject({ a: true, b: true, bounds: true })
  await ui.openIfc(page, { name: 'resolved.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(coordinationIfc(true)) }, 'button')
  await expect(ui.modelLoaded(page, 'resolved.ifc')).toBeVisible()
  await expect.poll(() => sceneState(page)).toMatchObject({ a: false, b: false, bounds: false, witnessLength: 0 })
  await ui.openClash(page)
  await ui.runClash(page)
  await expect(ui.clashPanel(page).getByText('PASS · No clashes in this test.', { exact: true })).toBeVisible()
  await expect(ui.clashStale(page)).toHaveCount(0)
  expect(errors).toEqual([])
})

test('offers a full clash re-run when an edit rebuilds the scene', async ({ page }) => {
  await openAssembly(page)
  const panel = ui.clashPanel(page)
  await ui.closeClash(page)
  await ui.startEditing(page)
  await expect(ui.editingStarted(page)).toBeVisible()
  await ui.openClash(page)
  await ui.runClash(page)
  await expect(ui.clashKindCount(page, 'hard')).toHaveText('Hard 1')
  await expect(ui.clashKindCount(page, 'clearance')).toHaveText('Clearance 2')
  await ui.closeClash(page)

  // Two deletions exceed the incremental refresh limit for this five-product fixture.
  await (await ui.treeElement(page, 'Beam', 101)).click()
  await (await ui.treeElement(page, 'Pipe', 102)).click({ modifiers: ['Control'] })
  await ui.deleteSelected(page, 'Delete 2 products')
  const recheck = ui.recheckStatus(page)
  await expect(recheck.getByRole('status')).toHaveText('Check skipped')
  await expect(page.getByRole('alert')).toHaveCount(0)
  await recheck.getByRole('button', { name: 'Re-run', exact: true }).click()
  await expect(panel).toBeVisible()
  await expect(ui.clashRows(page, 'resolved')).toHaveCount(3)
  await expect(ui.clashRows(page)).toHaveCount(3)
  await expect(recheck).toHaveCount(0)
})

test('a Walls × Walls test inside one model numbers its markers, resolves a deleted wall and exports Closed topics', async ({ page }) => {
  const errors: string[] = []
  page.on('pageerror', e => errors.push(e.message))
  page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()) })
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.startEditing(page)
  await expect(ui.editingStarted(page)).toBeVisible()
  // The tool outranks a focused result in the context bar (spec 3.6): review from Select.
  await ui.chooseSelect(page)
  await ui.openClash(page)
  const panel = ui.clashPanel(page)
  // A test that has never run opens with its setup expanded.
  const setup = await ui.clashSetup(page)
  await setup.getByLabel('Name').fill('Walls × Walls')
  await setup.getByRole('combobox', { name: 'Add filter to Set A' }).selectOption('class:IFCWALL')
  await setup.getByRole('combobox', { name: 'Add filter to Set B' }).selectOption('class:IFCWALL')
  await ui.runClash(page)
  await expect(panel.getByRole('button', { name: /Focus .*New$/ }).first()).toBeVisible()
  await expect(panel.locator('.clash-setup')).toHaveAttribute('aria-expanded', 'false')
  const rows = ui.clashRows(page), markers = page.locator('.clash-marker') // markers behind the camera are hidden
  const count = await rows.count()
  expect(count).toBeGreaterThan(0)
  // The checks list names the test, with its open count; Back returns focus to its row.
  await ui.backToChecks(page)
  const testRow = ui.checksList(page).locator('.check-row[data-check="clash"]')
  await expect(testRow).toContainText('Clash · Walls × Walls')
  await expect(testRow).toContainText(`${count} new`)
  await expect(testRow).toBeFocused()
  await testRow.click()
  await expect(markers).toHaveCount(count)
  await expect(ui.clashRows(page, 'new')).toHaveCount(count)

  await page.getByRole('button', { name: 'Clash marker 01, New' }).click()
  await expect(panel.locator('.rrow[aria-current=true] .tag')).toHaveText('01')
  // N and Shift+N step through the list; the stepper counts the position.
  if (count > 1) {
    await page.keyboard.press('n')
    await expect(panel.locator('.rrow[aria-current=true] .tag')).toHaveText('02')
    await expect(ui.clashStepper(page)).toContainText(`Clash 2 / ${count}`)
    await page.keyboard.press('Shift+N')
    await expect(panel.locator('.rrow[aria-current=true] .tag')).toHaveText('01')
  }
  await expect(ui.clashStepper(page)).toContainText(`Clash 1 / ${count}`)
  // The header's × only closes the sheet: the focus, stepper and markers stay, and the tab comes back to them.
  await panel.getByRole('button', { name: 'Close', exact: true }).click()
  await expect(panel).toHaveCount(0)
  await expect(ui.clashStepper(page)).toContainText(`Clash 1 / ${count}`)
  // The section crop keeps only the markers inside it.
  await expect(page.getByRole('button', { name: 'Clash marker 01, New' })).toHaveAttribute('aria-current', 'true')
  await ui.openTab(page, 'check')
  await expect(panel.locator('.rrow[aria-current=true] .tag')).toHaveText('01')
  // Camera fitting and marker layout settle on successive animation frames.
  // Once settled, every visible marker must accept a click at its centre.
  await expect.poll(() => markers.evaluateAll(list => {
    const view = document.querySelector('canvas')!.getBoundingClientRect()
    return list.filter(button => {
      const box = button.getBoundingClientRect(), x = box.x + box.width / 2, y = box.y + box.height / 2
      if (!box.width || x < view.left || x > view.right || y < view.top || y > view.bottom) return false
      return document.elementFromPoint(x, y) !== button
    }).map(button => button.textContent)
  })).toEqual([])
  const current = panel.locator('.rrow[aria-current=true] .tag')
  // An open ⋯ menu takes the keys: N does not step behind it, and Esc closes only the menu.
  await panel.getByRole('button', { name: 'More for clash 01' }).click()
  const more = page.getByRole('menu', { name: 'More for clash 01' })
  await expect(more).toBeVisible()
  await page.keyboard.press('n')
  await page.keyboard.press('ArrowDown')
  await expect(more).toBeVisible()
  await expect(current).toHaveText('01')
  await page.keyboard.press('Escape')
  await expect(more).toHaveCount(0)
  await expect(current).toHaveText('01')
  // The command palette over the drill-in takes the keys as well: N types into it, and Esc closes
  // only the palette (the ladder's first step), leaving the clash focused.
  await page.keyboard.press('ControlOrMeta+k')
  const palette = page.getByRole('dialog', { name: 'Command palette' })
  await expect(palette).toBeVisible()
  await page.keyboard.press('n')
  await expect(palette.getByRole('combobox')).toHaveValue('n')
  await page.keyboard.press('Escape')
  await expect(palette).toHaveCount(0)
  await expect(current).toHaveText('01')
  await expect(ui.clashStepper(page)).toContainText(`Clash 1 / ${count}`)
  // `/` inside Check: its results have no find field, so focus stays on the row and nothing opens.
  const focusedRow = panel.locator('.rrow[aria-current=true] .rr-main')
  await focusedRow.focus()
  await page.keyboard.press('/')
  await expect(focusedRow).toBeFocused()
  await expect(panel).toBeVisible()
  // A half-drawn wall keeps N and Shift+N too: neither steps, and the typed length stays.
  await ui.buildTool(page, 'Wall')
  const canvas = (await page.locator('canvas[data-engine]').boundingBox())!
  await page.mouse.move(canvas.x + canvas.width * 0.6, canvas.y + canvas.height * 0.85, { steps: 4 })
  await page.mouse.click(canvas.x + canvas.width * 0.6, canvas.y + canvas.height * 0.85)
  await page.mouse.move(canvas.x + canvas.width * 0.7, canvas.y + canvas.height * 0.85, { steps: 4 })
  await page.keyboard.type('400cm')
  await expect(ui.authoringTools(page).locator('.typed')).toHaveText('400cm')
  await page.keyboard.press('n')
  await expect(current).toHaveText('01')
  await page.keyboard.press('Shift+N')
  await expect(current).toHaveText('01')
  await expect(ui.authoringTools(page).locator('.typed')).toHaveText('400cm')
  await page.keyboard.press('Escape')
  await ui.chooseSelect(page)
  await expect(ui.clashStepper(page)).toContainText(`Clash 1 / ${count}`)
  // Back to the list is neutral: no focus, stepper, markers or Clash lens. The run stays.
  await ui.backToChecks(page)
  await expect(ui.clashStepper(page)).toHaveCount(0)
  await expect(markers).toHaveCount(0)
  expect(await ui.viewChips(page)).toEqual([])
  await testRow.click()
  await expect(markers).toHaveCount(count)
  // A click or Enter on a row focuses it, selects A and opens Properties with the clash (spec 6.7).
  const row = (marker: string) => panel.locator('.rrow').filter({ has: page.locator('.tag', { hasText: new RegExp(`^${marker}$`) }) }).locator('.rr-main')
  if (count > 1) {
    await row('02').click()
    await expect(current).toHaveText('02')
    await expect(ui.propertiesPanel(page).getByRole('status').filter({ hasText: /^Clash 02: (hard|gap) [\d.,]+ mm with / })).toBeVisible()
  }
  await row('01').press('Enter')
  await expect(current).toHaveText('01')
  await expect(ui.propertiesPanel(page).getByRole('status').filter({ hasText: /^Clash 01: (hard|gap) [\d.,]+ mm with / })).toBeVisible()
  await ui.editClashElement(page).click()
  // Edit A opens the inspector on A with the clash as its notice.
  await expect(ui.propertiesPanel(page).getByRole('status').filter({ hasText: /^Clash 01: (hard|gap) [\d.,]+ mm with / })).toBeVisible()
  // Under the Clash lens Ghost belongs to the lens: the lens chip's × ends the focus and Ghost, and A stays selected.
  await ui.clashStepper(page).getByLabel('Ghost others').check()
  await expect.poll(() => ui.viewChips(page)).toContain('Ghost')
  await ui.removeViewChip(page, 'Lens')
  await expect(ui.clashStepper(page)).toHaveCount(0)
  await expect.poll(() => ui.viewChips(page)).toEqual([])
  // Deleting lives in the model panel; the test and its statuses outlast the clash panel.
  await ui.closeClash(page)
  await ui.deleteSelected(page)
  await expect(page.getByRole('dialog')).toHaveCount(0)
  // Removing this facade resolves its two wall contacts in the incremental check.
  const recheck = ui.recheckStatus(page)
  await expect(recheck.getByRole('status')).toHaveText('Re-checked · ✓ 2 resolved')
  await recheck.getByRole('button', { name: 'Review', exact: true }).click()
  const resolved = ui.clashRows(page, 'resolved')
  await expect(resolved).toHaveCount(2)
  await ui.runClash(page)
  await expect(resolved).toHaveCount(2)
  await expect(resolved.first()).toContainText('RESOLVED')
  await expect(rows).toHaveCount(count)
  await expect(markers).toHaveCount(count)
  await expect(ui.clashRows(page, 'active')).toHaveCount(count - await resolved.count())
  // Row 01's element A was the deleted wall.
  await page.getByRole('button', { name: 'Clash marker 01, Resolved' }).click()
  await expect(panel.locator('.rrow[aria-current=true]')).toHaveAttribute('data-status', 'resolved')
  await expect(ui.editClashElement(page)).toBeDisabled()
  // Its row still opens Properties: on B, which outlived A, with the clash as the notice.
  // The notice names the counterpart, deleted A, not B.
  const nameA = (await panel.locator('.rrow[aria-current=true] .pc').first().textContent())!
  const nameB = (await panel.locator('.rrow[aria-current=true] .pc').nth(1).textContent())!
  expect(nameA).not.toBe(nameB)
  const escaped = (text: string) => text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
  await panel.locator('.rrow[aria-current=true] .rr-main').click()
  const fallback = ui.propertiesPanel(page).getByRole('status').filter({ hasText: /^Clash 01 · resolved: was / })
  await expect(fallback).toHaveText(new RegExp(`^Clash 01 · resolved: was [\\d.,]+ mm with ${escaped(nameA)} #\\d+ \\(deleted\\)\\.$`))

  const downloading = page.waitForEvent('download')
  await panel.getByRole('button', { name: 'Export BCF…' }).click()
  const documents = await validateClashBcf(await readFile((await (await downloading).path())!))
  const markups = [...documents].filter(([name]) => name.endsWith('markup.bcf')).map(([, xml]) => xml)
  expect(markups).toHaveLength(count)
  expect(markups.filter(xml => xml.includes('TopicStatus="Closed"') && xml.includes('<Labels>Resolved</Labels>'))).toHaveLength(await resolved.count())
  expect(markups.filter(xml => xml.includes('TopicStatus="Open"') && xml.includes('<Labels>Active</Labels>'))).toHaveLength(count - await resolved.count())
  expect(markups.some(xml => xml.includes('<Index>1</Index>'))).toBe(true)
  expect(errors).toEqual([])
})

test('on a phone a first tap on a clash row focuses it, and a second opens Properties', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 })
  await openAssembly(page)
  await ui.runClash(page)
  const panel = ui.clashPanel(page), row = ui.focusClash(page, /Focus hard clash/)
  await row.click()
  // One sheet at a time: the first tap focuses and frames; the list stays.
  await expect(panel.locator('.rrow[aria-current=true]')).toHaveCount(1)
  await expect(ui.clashStepper(page)).toBeVisible()
  await expect(ui.propertiesPanel(page)).toHaveCount(0)
  await row.click()
  await expect(ui.propertiesPanel(page).getByRole('status').filter({ hasText: /^Clash \d\d: hard [\d.,]+ mm with / })).toBeVisible()
})
