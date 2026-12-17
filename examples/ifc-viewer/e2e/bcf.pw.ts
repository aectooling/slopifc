import * as ui from './ui'
import { readFile } from 'node:fs/promises'
import type { Page } from '@playwright/test'
import { validateXML } from 'xmllint-wasm'
import { readBcfArchive, writeBcfArchive, type BcfCamera, type BcfVisualization } from '@aectooling/slopifc-wasm/bcf'
import { readStoreZip } from '../tests/read-store-zip'
import { expect, test } from './corpus-fixture'
import { observeAuthoringScenes } from './authoring-scene'
import { dragBoxFace } from './section-drag'

/** Exports the open archive; it keeps the name it was imported under, else `review.bcfzip`. */
async function download(page: Page, name = 'review.bcfzip') {
  const waiting = page.waitForEvent('download')
  await page.getByRole('button', { name: 'Export BCF' }).click()
  const file = await waiting
  expect(file.suggestedFilename()).toBe(name)
  return readFile((await file.path())!)
}

function compareViews(expected: BcfVisualization, actual: BcfVisualization) {
  const camera = (v: BcfVisualization): BcfCamera => (v.perspectiveCamera ?? v.orthogonalCamera)!
  const a = camera(expected), b = camera(actual)
  expect(b.kind).toBe(a.kind)
  for (const key of ['position', 'direction', 'up'] as const) {
    expect(Math.hypot(...a[key].map((v, i) => v - b[key][i]!))).toBeLessThan(1e-5)
  }
  if (a.kind === 'orthogonal' && b.kind === 'orthogonal') expect(Math.abs(a.viewToWorldScale - b.viewToWorldScale)).toBeLessThan(1e-5)
  if (a.kind === 'perspective' && b.kind === 'perspective') expect(Math.abs(a.fieldOfView - b.fieldOfView)).toBeLessThan(1e-5)
  const planes = actual.clippingPlanes!
  expect(planes).toHaveLength(6)
  for (const face of expected.clippingPlanes!) {
    const match = planes.find(p => p.direction.every((v, i) => Math.abs(v - face.direction[i]!) < 1e-5))!
    expect(Math.abs(match.location.reduce((d, v, i) => d + (v - face.location[i]!) * face.direction[i]!, 0))).toBeLessThan(1e-5)
  }
  expect(actual.components).toEqual(expected.components)
}

test('creates, validates and restores both BCF review cameras in the sample IFC', async ({ page }) => {
  test.setTimeout(180_000)
  const errors: string[] = []
  page.on('pageerror', error => errors.push(error.message))
  page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()) })
  await observeAuthoringScenes(page)
  await ui.openViewer(page)
  await ui.cameraReady(page)
  const canvas = (await page.locator('canvas').first().boundingBox())!
  // A crossing selection through the centre picks visible sample geometry.
  await page.mouse.move(canvas.x + canvas.width * 0.6, canvas.y + canvas.height * 0.4)
  await page.mouse.down()
  await page.mouse.move(canvas.x + canvas.width * 0.4, canvas.y + canvas.height * 0.6, { steps: 6 })
  await page.mouse.up()
  await ui.isolate(page)
  await ui.toggleSection(page)
  await ui.openBcf(page)
  await page.getByLabel('New topic title').fill('Check crop at Level 1')
  await page.getByRole('button', { name: 'Create topic' }).click()
  await page.getByLabel('Description').fill('Review the selected components.')
  // Colour selection… lives under the topic's ⋯: a neutral colour to start, then Apply.
  await ui.topicAction(page, 'Colour selection…')
  await expect(page.getByLabel('Selection colour')).toHaveValue('#8c8c87')
  await page.getByRole('button', { name: 'Apply', exact: true }).click()
  await page.getByLabel('Comment', { exact: true }).fill('Check the plan view too.')
  await page.getByRole('button', { name: 'Add comment' }).click()
  const capture = page.getByRole('button', { name: 'Capture viewpoint' })
  await capture.click()
  await expect(ui.viewpoint(page, 1)).toBeVisible()
  await ui.setCameraProjection(page, 'orthographic')
  await capture.click()
  await expect(ui.viewpoint(page, 2)).toBeVisible()
  const bytes = await download(page)
  const schemas = new Map([['bcf.version', 'version'], ['project.bcfp', 'project'], ['markup.bcf', 'markup'], ['bcfv', 'visinfo']])
  const checked: string[] = []
  for (const [name, data] of readStoreZip(bytes)) {
    const schema = [...schemas].find(([suffix]) => name.endsWith(suffix))?.[1]
    if (!schema) continue
    const xsd = await readFile(new URL(`../tests/bcf-2.1/${schema}.xsd`, import.meta.url), 'utf8')
    const result = await validateXML({ xml: [{ fileName: name, contents: new TextDecoder().decode(data) }], schema: [xsd] })
    expect(result.errors, result.rawOutput).toEqual([])
    checked.push(schema)
  }
  expect(checked.sort()).toEqual(['markup', 'project', 'version', 'visinfo', 'visinfo'])
  const archive = await readBcfArchive(bytes)
  const topic = archive.topics[0]!
  expect(topic.comments?.[0]?.comment).toBe('Check the plan view too.')
  const views = topic.viewpoints!
  expect(views).toHaveLength(2)
  expect(views[0]!.visualization?.perspectiveCamera).toBeDefined()
  expect(views[1]!.visualization?.orthogonalCamera).toBeDefined()
  for (const view of views) {
    expect(view.snapshot!.slice(0, 8)).toEqual(new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10]))
    const png = new DataView(view.snapshot!.buffer, view.snapshot!.byteOffset)
    expect([png.getUint32(16), png.getUint32(20)]).toEqual([1024, 576])
    const vis = view.visualization!
    expect(vis.clippingPlanes).toHaveLength(6)
    expect(vis.components!.selection!.length).toBeGreaterThan(0)
    expect(vis.components!.visibility.defaultVisibility).toBe(false)
    expect(vis.components!.visibility.exceptions).toEqual(vis.components!.selection)
    expect(vis.components!.coloring?.[0]?.components).toEqual(vis.components!.selection)
  }
  archive.extraEntries = new Map([['attachments/note.txt', new TextEncoder().encode('Site note')]])
  await page.reload()
  await ui.cameraReady(page)
  await ui.openBcf(page)
  await ui.importBcf(page, { name: 'review.bcfzip', mimeType: 'application/zip',
    buffer: Buffer.from((await writeBcfArchive(archive)).bytes) })
  // An import shows the archive's topics; the review opens one.
  await ui.openTopic(page, 'Check crop at Level 1')
  for (const i of [1, 0]) {
    await ui.viewpoint(page, i + 1).click()
    await expect(ui.cameraProjection(page)).toHaveAttribute('data-camera-projection', i ? 'orthographic' : 'perspective')
    await capture.click()
    await expect(ui.viewpoint(page, 4 - i)).toBeVisible()
  }
  const restored = await readBcfArchive(await download(page))
  expect(restored.extraEntries.get('attachments/note.txt')).toEqual(archive.extraEntries.get('attachments/note.txt'))
  const captured = restored.topics[0]!.viewpoints!
  compareViews(views[1]!.visualization!, captured[2]!.visualization!)
  compareViews(views[0]!.visualization!, captured[3]!.visualization!)
  // Every exit from a topic releases its restored box cut: ‹ Topics, and leaving Topics.
  await ui.viewpoint(page, 1).click()
  await expect.poll(() => ui.viewChips(page)).toContain('Section')
  await ui.backToChecks(page)
  await expect(page.getByRole('button', { name: 'Open topic Check crop at Level 1' })).toBeVisible()
  await expect.poll(() => ui.viewChips(page)).not.toContain('Section')
  await ui.openTopic(page, 'Check crop at Level 1')
  await ui.viewpoint(page, 1).click()
  await expect.poll(() => ui.viewChips(page)).toContain('Section')
  // A Section drag cancelled with Esc puts the restored box back as it was: it is still the topic's,
  // so leaving Topics still releases it.
  await ui.tool(page, 'Section').click()
  const bar = ui.contextBar(page), size = bar.locator('.fill .data')
  const before = await size.textContent()
  await dragBoxFace(page, size, bar.locator('.esc'))
  await page.keyboard.press('Escape')
  await expect(size).toHaveText(before!)
  await page.mouse.up()
  await ui.tool(page, 'Select').click()
  await expect.poll(() => ui.viewChips(page)).toContain('Section')
  await ui.closeBcf(page)
  await expect.poll(() => ui.viewChips(page)).not.toContain('Section')
  await ui.openBcf(page)
  // External plan view with roll and a single section whose supplier chose
  // a non-unit normal and an off-axis coplanar point.
  const externalGuid = crypto.randomUUID()
  const plan = { ...views[1]!.visualization!.orthogonalCamera!, direction: [0, 0, -1] as const, up: [0.6, 0.8, 0] as const }
  const sections = [{ location: [3, -1, 5] as const, direction: [-2, 1, 0] as const }]
  const selection = views[0]!.visualization!.components!.selection!
  const external = { guid: externalGuid, visualization: { guid: externalGuid, orthogonalCamera: plan, clippingPlanes: sections,
    components: { selection, visibility: { defaultVisibility: true, exceptions: selection.slice(0, 1) },
      coloring: [{ color: '80AA4400', components: selection }] } } }
  topic.viewpoints = [external]
  await ui.importBcf(page, { name: 'section.bcfzip', mimeType: 'application/zip',
    buffer: Buffer.from((await writeBcfArchive(archive)).bytes) })
  await ui.openTopic(page, 'Check crop at Level 1')
  await expect(ui.viewpoint(page, 2)).toHaveCount(0)
  await ui.viewpoint(page, 1).click()
  await capture.click()
  await expect(ui.viewpoint(page, 2)).toBeVisible()
  const recaptured = (await readBcfArchive(await download(page, 'section.bcfzip'))).topics[0]!.viewpoints![1]!.visualization!
  expect(recaptured.clippingPlanes).toEqual(sections)
  const actualPlan = recaptured.orthogonalCamera!
  for (const key of ['position', 'direction', 'up'] as const) {
    expect(Math.hypot(...plan[key].map((v, i) => v - actualPlan[key][i]!))).toBeLessThan(1e-5)
  }
  expect(recaptured.components?.visibility).toEqual(external.visualization.components.visibility)
  expect(recaptured.components?.coloring).toEqual(external.visualization.components.coloring)
  // The viewpoint's plane is a cut that Section names and removes.
  await ui.tool(page, 'Section').click()
  await expect(ui.contextBar(page)).toContainText('Viewpoint cut')
  await ui.removeSection(page)
  await expect(ui.tool(page, 'Select')).toHaveAttribute('aria-pressed', 'true')
  await expect(ui.contextBar(page).getByRole('button', { name: 'Remove cut' })).toHaveCount(0)
  expect(errors).toEqual([])
})

test('restores a viewpoint over a live edit: the edit, its document and the next edit carry on', async ({ page }) => {
  test.setTimeout(120_000)
  const errors: string[] = []
  page.on('pageerror', error => errors.push(error.message))
  page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()) })
  await ui.openViewer(page)
  await ui.cameraReady(page)
  const name = page.getByRole('textbox', { name: 'Name', exact: true })
  // Viewpoint 1 selects the north wall, captured before any edit.
  await (await ui.treeElement(page, 'W300 Concrete facade · North A–C')).click()
  await ui.openBcf(page)
  await page.getByLabel('New topic title').fill('North wall')
  await page.getByRole('button', { name: 'Create topic' }).click()
  await page.getByRole('button', { name: 'Capture viewpoint' }).click()
  await expect(ui.viewpoint(page, 1)).toBeVisible()
  await ui.closeBcf(page)
  // The first edit intent, in place: no edit mode to enter or leave.
  await (await ui.treeElement(page, 'W300 Concrete facade · East')).click()
  await expect(ui.editingStarted(page)).toHaveCount(0)
  await expect(name).toHaveValue('W300 Concrete facade · East')
  await ui.editField(page, 'Name', 'Edited facade · East')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-revision', '1')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-unsaved', '1')
  // BCF stayed available while the edit is live; restoring changes the view, never the model.
  await ui.openBcf(page)
  await ui.openTopic(page, 'North wall')
  await ui.viewpoint(page, 1).click()
  await ui.closeBcf(page)
  await expect(await ui.treeElement(page, 'W300 Concrete facade · North A–C')).toHaveAttribute('aria-selected', 'true')
  await expect(await ui.treeElement(page, 'Edited facade · East')).toBeVisible()
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-revision', '1')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-unsaved', '1')
  // The restored selection edits like any other.
  await expect(name).toHaveValue('W300 Concrete facade · North A–C')
  await ui.editField(page, 'Name', 'Edited facade · North')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-revision', '2')
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-unsaved', '2')
  await expect(page.getByRole('alert')).toHaveCount(0)
  expect(errors).toEqual([])
})
