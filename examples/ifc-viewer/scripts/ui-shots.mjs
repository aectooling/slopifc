// From examples/ifc-viewer with Node 22.18+: bun run build && node scripts/ui-shots.mjs before
// For LFS pointers, set SLOPIFC_LFS_OBJECTS to the shared .git/lfs/objects directory.
// Set SLOPIFC_HEAVY_IFC to a large IFC to add the heavy-model captures.
import { mkdir, readFile } from 'node:fs/promises'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { chromium } from '@playwright/test'
import { preview } from 'vite'
import { requireCorpusFixture } from '../../../scripts/corpus-fixture.mjs'
import * as ui from '../e2e/ui.ts'
import { twoMaterialGlb } from '../e2e/byog-fixtures.ts'
import { coordinationIfc } from '../tests/clash-fixture.ts'

const label = process.argv[2]
if (!label || !/^[\w-][\w.-]*$/.test(label)) throw new Error('Usage: node scripts/ui-shots.mjs <label>')
const viewer = fileURLToPath(new URL('../', import.meta.url))
const destination = fileURLToPath(new URL(`../../../.build/ui-overhaul/shots/${label}/`, import.meta.url))
const sample = requireCorpusFixture(new URL('../public/sample.ifc', import.meta.url), reason => { throw new Error(reason) })
const ids = fileURLToPath(new URL('../../../testdata/ids/walls.ids', import.meta.url))

// Each state names its window and the sheets the user left open last session.
const DESKTOP = { width: 1440, height: 900 }
const PHONE = { width: 390, height: 844 }
const REST = { navTab: null, lastTab: 'model', inspectorOpen: false }
const MODEL = { navTab: 'model', lastTab: 'model', inspectorOpen: false }

/** A point in the canvas area that no sheet covers, as fractions of its width and the window height. */
function uncovered(page, fx, fy) {
  return page.evaluate(([fx, fy]) => {
    const box = selector => document.querySelector(selector + ':not([hidden])')?.getBoundingClientRect()
    const nav = innerWidth >= 720 ? box('.sheet-nav') : undefined
    const insp = innerWidth >= 720 ? box('.sheet-insp') : undefined
    const left = nav ? nav.right : 0
    const right = insp ? insp.left : innerWidth
    return { x: left + (right - left) * fx, y: innerHeight * fy }
  }, [fx, fy])
}

/** Selects what is under the middle of the uncovered canvas; the first selection opens the inspector. */
async function pickWall(page) {
  const { x, y } = await uncovered(page, 0.5, page.viewportSize().width < 720 ? 0.42 : 0.62)
  await page.mouse.click(x, y)
  await page.getByRole('group', { name: 'Context' }).waitFor()
}

// Runs in the page before load: the export preflight asks for a revision the
// session never reaches, so the check fails the way a stale check does.
function failExportPreflight() {
  const post = Worker.prototype.postMessage
  Worker.prototype.postMessage = function (message, ...rest) {
    if (message?.type === 'validate' && message.call?.op === 'preflight') {
      const revision = message.call.expectedRevision ?? 0
      message = { ...message, call: { ...message.call, expectedRevision: typeof revision === 'bigint' ? revision + 1_000n : revision + 1_000 } }
    }
    return post.call(this, message, ...rest)
  }
}

// Facade names repeat on every storey; the first is the ground floor's.
const wall = 'W300 Concrete facade · West'

/** Selects the wall from the Model tab's tree, with Properties showing it. */
async function selectWall(page) {
  await ui.openTab(page, 'model')
  await (await ui.treeElement(page, wall)).first().press('Enter')
  // A phone shows one sheet: the selection chip brings Properties up.
  if (page.viewportSize().width < 720) {
    await closeNav(page)
    await page.getByRole('button', { name: /^Selected: / }).click()
  }
  await ui.propertyRow(page, 'Name').getByText(wall, { exact: true }).waitFor()
}

/** Edit in place: no edit mode, the double-click opens the field. */
async function editName(page) {
  await selectWall(page)
  const name = ui.propertyValue(page, 'Name')
  await name.dblclick()
  await page.locator('.inspector input[data-edit-field-key]:not([readonly])').waitFor()
  return name
}

async function renameWall(page) {
  const name = await editName(page)
  await name.fill('West facade wall')
  await name.press('Enter')
  await page.locator('#ledger-status[data-unsaved="1"]').waitFor({ state: 'attached' })
}

/** Holds every worker message for a few seconds: the state between catches up with the screenshot. */
function slowWorkers(page) {
  return page.evaluate(() => {
    for (const proto of [Worker.prototype, MessagePort.prototype]) {
      const post = proto.postMessage
      proto.postMessage = function (...args) { setTimeout(() => post.apply(this, args), 5000) }
    }
  })
}

/** Build · Wall on the ground floor: a wall started near the front and a typed length (mock screen 6). */
async function startWall(page, length) {
  await ui.startEditing(page)
  await ui.buildTool(page, 'Wall')
  await ui.authoringTools(page).getByLabel('Active storey').selectOption({ label: 'Ground floor' })
  const start = await uncovered(page, 0.2, 0.8)
  const end = await uncovered(page, 0.45, 0.85)
  // Hover first: the tool picks its snap on pointer move.
  await page.mouse.move(start.x, start.y, { steps: 4 })
  await page.mouse.down()
  await page.mouse.up()
  await page.mouse.move(end.x, end.y, { steps: 4 })
  await page.keyboard.type(length)
  await ui.authoringTools(page).locator('.typed', { hasText: length }).waitFor()
}

/** The typed length, before Enter. */
const typedWall = page => startWall(page, '4.2')

/** Draws a 4 m wall and selects it: the inspector shows its Geometry. */
async function drawWall(page) {
  await startWall(page, '4')
  await page.keyboard.press('Enter')
  await page.locator('#ledger-status[data-revision="1"][data-busy="false"]').waitFor({ state: 'attached' })
  await page.keyboard.press('Escape')
  await ui.buildTool(page, 'Select')
  await ui.openTab(page, 'model')
  // The new wall is named Wall.
  await (await ui.treeElement(page, 'Wall')).last().click()
  await page.getByRole('group', { name: 'Wall ends' }).waitFor()
}

/** The south core wall: a plain extruded wall, recognised as parametric. */
async function selectCoreWall(page) {
  await (await ui.treeElement(page, 'W250 Concrete core wall · South')).first().click()
}

/** Fourteen curtain wall parts from the tree: click the first, Shift-click the fourteenth. */
async function selectFourteen(page) {
  await ui.findInTree(page, 'Studio curtain wall')
  const elements = ui.treeRow(page, /^Studio curtain wall .* #\d+$/)
  await elements.nth(0).click()
  await elements.nth(13).click({ modifiers: ['Shift'] })
  await ui.propertiesPanel(page).getByText('14 elements', { exact: true }).waitFor()
}

async function compareRenamedWall(page) {
  await renameWall(page)
  await ui.openTab(page, 'model')
  await (await ui.treeElement(page, 'West facade wall')).waitFor()
  await compareKept(page)
}

/** Keeps the edits as a point and compares the opened file with it (As opened → Now is the ledger). */
async function compareKept(page) {
  await ui.keepCurrent(page, 'edited')
  await ui.pickEnd(page, 'After', `${ui.SAMPLE} · Kept “edited”`)
  await page.getByRole('list', { name: 'Affected products' }).locator('.rrow').first().waitFor()
}

async function inView(page, action) {
  const toggle = page.getByRole('toolbar', { name: 'Tools' }).getByRole('button', { name: 'View', exact: true })
  await toggle.click()
  await action(page.getByRole('dialog', { name: 'View' }))
  await toggle.click()
}

/** An IFC the engine refuses, under a long name: the status block's longest message. */
async function longError(page) {
  await ui.addModels(page, { name: 'Mill Studio, coordination issue 14, structural markup received from the engineer.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('x','',(''),(''),'','','');\nFILE_SCHEMA(('IFC9X'));\nENDSEC;\nDATA;\nENDSEC;\nEND-ISO-10303-21;\n") })
  await page.locator('.status-block [role=alert]').waitFor()
}

/** A crossing drag through the middle of the canvas: several elements at once. */
async function pickMany(page) {
  const from = await uncovered(page, 0.6, 0.5)
  const to = await uncovered(page, 0.56, 0.62)
  await page.mouse.move(from.x, from.y)
  await page.mouse.down()
  await page.mouse.move(to.x, to.y, { steps: 6 })
  await page.mouse.up()
  await page.getByRole('group', { name: 'Context' }).getByText(/elements/).waitFor()
}

const tool = (page, name) => page.getByRole('toolbar', { name: 'Tools' }).getByRole('button', { name, exact: true }).click()

async function closeNav(page) {
  const tab = page.locator('.tb-tab[aria-expanded=true]')
  if (await tab.count()) await tab.click()
}

const states = [
  { name: '01-at-rest', shell: REST },
  { name: '02-navigator-open', shell: MODEL },
  { name: '03-inspector-selection', shell: REST, prepare: async page => { await pickWall(page); await closeNav(page) } },
  { name: '04-both-sheets', shell: MODEL, prepare: pickWall },
  { name: '05-view-strip', shell: REST, prepare: async page => {
    await pickWall(page); await closeNav(page)
    await ui.isolate(page)
    await ui.setColour(page, 'class')
  } },
  { name: '06-1280x720-sheet', shell: MODEL, viewport: { width: 1280, height: 720 } },
  { name: '07a-phone-at-rest', shell: REST, viewport: PHONE, phone: true },
  { name: '07b-phone-selected', shell: REST, viewport: PHONE, phone: true, prepare: async page => { await pickWall(page) } },
  { name: '07c-phone-sheet-peek', shell: REST, viewport: PHONE, phone: true, prepare: async page => { await ui.openTab(page, 'model') } },
  { name: '07d-phone-sheet-full', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await ui.openTab(page, 'model')
    await page.getByRole('button', { name: 'Expand sheet' }).click()
  } },
  { name: '07e-phone-view-popover', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await page.getByRole('toolbar', { name: 'Tools' }).getByRole('button', { name: 'View', exact: true }).click()
  } },
  { name: '08-selected-inspector-edit', shell: MODEL, prepare: selectWall },
  { name: '09-clash-review', shell: MODEL, prepare: async page => {
    await ui.openClash(page)
    const panel = ui.clashPanel(page)
    await panel.getByRole('combobox', { name: 'Add filter to Set A' }).selectOption('class:IFCWALL')
    await panel.getByRole('combobox', { name: 'Add filter to Set B' }).selectOption('class:IFCWALL')
    await ui.runClash(page)
    await ui.focusClash(page, /^Focus /).first().click()
    await ui.clashPanel(page).locator('.rrow[aria-current=true]').waitFor()
  } },
  { name: '10-ids-fix', shell: MODEL, prepare: async page => {
    await ui.openIds(page)
    await ui.loadIds(page, ids)
    await ui.idsSpec(page, 'Exterior walls').waitFor()
  } },
  { name: '11-compare', shell: MODEL, prepare: compareRenamedWall },
  { name: '12-drawing-a-wall', shell: REST, prepare: typedWall },
  { name: '13-view-popover', shell: REST, prepare: async page => {
    await page.getByRole('toolbar', { name: 'Tools' }).getByRole('button', { name: 'View', exact: true }).click()
  } },
  { name: '14-file-menu', shell: REST, prepare: async page => { await page.locator('.tb-name').click() } },
  { name: '15-checks-list', shell: { ...REST, navTab: 'check', lastTab: 'check' } },
  { name: '16-empty-state', shell: REST, prepare: async page => {
    await ui.removeModel(page, ui.SAMPLE)
    await ui.emptyState(page).waitFor()
  } },
  { name: '18-inspector-status-error', shell: REST, prepare: async page => { await pickWall(page); await longError(page) } },
  { name: '18b-1100-both-sheets-error', shell: MODEL, viewport: { width: 1100, height: 800 }, prepare: async page => {
    await pickWall(page)
    await ui.setColour(page, 'class')
    await longError(page)
  } },
  { name: '18c-900-inspector-error', shell: REST, viewport: { width: 900, height: 800 }, prepare: async page => { await pickWall(page); await longError(page) } },
  { name: '07f-phone-reselect', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await pickWall(page)
    await page.getByRole('region', { name: 'Inspector' }).getByRole('button', { name: 'Close sheet' }).click()
    await pickWall(page)
    await page.getByRole('region', { name: 'Inspector' }).waitFor()
  } },
  { name: '19-section-with-selection', shell: REST, prepare: async page => {
    await pickWall(page)
    await ui.toggleSection(page)
    await page.getByRole('button', { name: 'Fit to selection' }).waitFor()
  } },
  { name: '20-compare-from-empty', shell: REST, prepare: async page => {
    await ui.removeModel(page, ui.SAMPLE)
    await ui.emptyState(page).waitFor()
    await page.getByRole('button', { name: 'Compare two files' }).click()
    await page.locator('.tb-tab[data-tab=changes][aria-expanded=true]').waitFor()
    await ui.changesTab(page).getByLabel('Before IFC file').setInputFiles(sample)
    await ui.changesTab(page).getByLabel('After IFC file').setInputFiles(sample)
    await page.getByRole('region', { name: 'Navigator' }).waitFor()
  } },
  { name: '17-narrow-900', shell: MODEL, viewport: { width: 900, height: 800 }, prepare: async page => { await pickWall(page) } },
  { name: '07g-phone-edit-in-place', shell: REST, viewport: PHONE, phone: true, prepare: renameWall },
  { name: '07h-phone-changes-full', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await renameWall(page)
    await ui.openTab(page, 'changes')
    await page.getByRole('button', { name: 'Expand sheet' }).click()
  } },
  { name: '21-edit-in-place-draft', shell: REST, prepare: async page => {
    const name = await editName(page)
    await name.fill('West facade wall')
  } },
  { name: '22-unsaved-count', shell: REST, prepare: renameWall },
  { name: '23-changes-tab', shell: REST, prepare: async page => {
    await renameWall(page)
    await ui.openTab(page, 'changes')
  } },
  { name: '24-ctrl-s-export-checking', shell: REST, prepare: async page => {
    await renameWall(page)
    // The check is fast on the sample: hold worker requests for a few seconds to catch it running.
    await page.evaluate(() => {
      for (const proto of [Worker.prototype, MessagePort.prototype]) {
        const post = proto.postMessage
        proto.postMessage = function (...args) { setTimeout(() => post.apply(this, args), 5000) }
      }
    })
    await page.keyboard.press('ControlOrMeta+s')
    await ui.exportDialog(page).locator('.export-check.pending').waitFor()
  } },
  { name: '25-export-receipt', shell: REST, prepare: async page => {
    await renameWall(page)
    await ui.exportIfc(page)
  } },
  { name: '26-export-check-failed', shell: REST, init: failExportPreflight, prepare: async page => {
    await page.keyboard.press('ControlOrMeta+s')
    await page.getByText('Check did not finish').waitFor()
  } },
  { name: '27-room-selected', shell: MODEL, prepare: async page => {
    // Room mode first: focused among the building elements, the camera lands inside a column.
    await inView(page, view => view.getByRole('group', { name: 'Geometry' }).getByRole('button', { name: 'Rooms' }).click())
    await ui.findInTree(page, 'Studio')
    await ui.treeRow(page, /· Studio #/).dblclick()
    await ui.propertiesPanel(page).getByText('IfcSpace').first().waitFor()
  } },
  { name: '28-compare-removed-wall', shell: MODEL, prepare: async page => {
    await selectWall(page)
    await ui.deleteSelected(page)
    await compareKept(page)
    await ui.changeRows(page, 'removed').first().waitFor()
  } },
  { name: '29-compare-ghosts', shell: MODEL, prepare: async page => {
    await compareRenamedWall(page)
    const ghosts = page.getByRole('group', { name: 'Before geometry' })
    for (const name of ['Removed', 'Before (changed)']) await ghosts.getByRole('checkbox', { name, exact: true }).check()
  } },
  { name: '30-measurement-label', shell: REST, prepare: async page => {
    await page.getByRole('toolbar', { name: 'Tools' }).getByRole('button', { name: 'Measure', exact: true }).click()
    const point = await uncovered(page, 0.5, 0.55)
    await page.mouse.move(point.x, point.y, { steps: 4 })
    await page.getByText(/^X /).first().waitFor()
  } },
  { name: '31-hidden-model-disabled', shell: MODEL, prepare: async page => {
    await ui.toggleModelVisibility(page, 1)
    await ui.modelLoaded(page, ui.SAMPLE).getByRole('button', { name: /^Show model 1,/ }).waitFor()
  } },
  { name: '32-build-hud', shell: REST, prepare: async page => {
    await ui.startEditing(page)
    await ui.authoringTools(page).waitFor()
  } },
  { name: '33-display-shaded', shell: REST, prepare: page => ui.setDisplay(page, 'Shaded') },
  { name: '34-display-toon', shell: REST, prepare: page => ui.setDisplay(page, 'Toon') },
  { name: '35-display-outline-selected-2x', shell: REST, scale: 2, prepare: async page => { await pickWall(page); await closeNav(page) } },
  { name: '36-display-outline-fallback', shell: REST, prepare: async page => {
    const fallback = ui.outlineFallback(page)
    await ui.slowFrames(page)
    await ui.orbit(page, () => fallback.isVisible())
    await fallback.waitFor()
    await page.evaluate(() => new Promise(resolve => setTimeout(resolve, 1500)))
  } },
  // PR 9: the inspector and its field states.
  { name: 'p9-01-element', shell: MODEL, prepare: selectWall },
  { name: 'p9-02-readonly-tooltip', shell: MODEL, prepare: async page => {
    await selectWall(page)
    await ui.propertyRow(page, 'GlobalId').locator('.txt').hover()
    await page.locator('.insp-tip').waitFor()
  } },
  { name: 'p9-03-editing', shell: MODEL, prepare: editName },
  { name: 'p9-04-applying', shell: MODEL, prepare: async page => {
    const name = await editName(page)
    await slowWorkers(page)
    await name.fill('West facade wall')
    await name.press('Enter')
    await page.locator('.prow[data-field-state=applying]').waitFor()
  } },
  { name: 'p9-05-unsaved', shell: MODEL, prepare: async page => {
    await renameWall(page)
    await page.mouse.move(700, 300)
    await page.locator('.prow[data-field-state=unsaved]').waitFor()
  } },
  { name: 'p9-06-failed', shell: MODEL, prepare: async page => {
    await drawWall(page)
    await ui.editField(page.getByRole('group', { name: 'Parametric geometry' }), 'Length', 'twelve')
    await page.locator('.prow[data-field-state=failed]').waitFor()
  } },
  { name: 'p9-07-fourteen-selected', shell: MODEL, prepare: selectFourteen },
  { name: 'p9-08-mixed', shell: MODEL, prepare: async page => {
    await selectFourteen(page)
    await ui.propertiesPanel(page).getByRole('button', { name: 'Edit common fields' }).click()
    await ui.propertyRow(page, 'Name').getByText('mixed').waitFor()
  } },
  { name: 'p9-09-preparing', shell: MODEL, prepare: async page => {
    await selectWall(page)
    await slowWorkers(page)
    await ui.propertyValue(page, 'Name').dblclick()
    await page.keyboard.type('West')
    await page.locator('.prow[data-field-state=preparing]').waitFor()
  } },
  { name: 'p9-10-scope-dialog', shell: MODEL, prepare: async page => {
    await selectWall(page)
    await ui.startEditing(page)
    const shared = ui.propertiesPanel(page).locator('.sec').filter({ has: page.locator('.badge', { hasText: /Shared/ }) }).first()
    await ui.editField(shared, 'FireRating', 'REI 90')
    await page.locator('.scope-cards').waitFor()
  } },
  { name: 'p9-11-geometry-wall', shell: MODEL, prepare: drawWall },
  { name: 'p9-12-more-menu', shell: MODEL, prepare: async page => {
    await selectWall(page)
    await ui.startEditing(page)
    await ui.propertiesPanel(page).getByRole('button', { name: 'More actions' }).click()
    await page.getByRole('menu', { name: 'More actions' }).waitFor()
  } },
  { name: 'p9-13-import-form', shell: MODEL, prepare: async page => {
    await ui.startEditing(page)
    await ui.importGeometry(page)
    await ui.importForm(page).getByLabel('Geometry file').setInputFiles(twoMaterialGlb())
    await ui.importForm(page).getByRole('button', { name: 'Place element' }).waitFor()
  } },
  { name: 'p9-14-nothing-selected', shell: { ...REST, inspectorOpen: true } },
  { name: 'p9-15-phone-peek', shell: REST, viewport: PHONE, phone: true, prepare: pickWall },
  // Mock screen 2: Geometry, the unsaved Name marker, and FireRating being edited.
  // The sample's walls are not parametric; a drawn wall is, given Pset_WallCommon.
  { name: 'p9-16-screen2', shell: MODEL, prepare: async page => {
    await drawWall(page)
    await ui.propertiesPanel(page).getByRole('button', { name: 'Add property set' }).click()
    const add = page.getByRole('dialog', { name: 'Add property set' })
    await add.getByLabel(/^Template/).selectOption('Pset_WallCommon')
    await add.getByRole('textbox', { name: 'FireRating', exact: true }).fill('REI 60')
    await add.getByRole('button', { name: 'Add set' }).click()
    await page.locator('#ledger-status[data-revision="2"][data-busy="false"]').waitFor({ state: 'attached' })
    await ui.editField(page, 'Name', 'Wall · South')
    await page.locator('#ledger-status[data-revision="3"][data-busy="false"]').waitFor({ state: 'attached' })
    await ui.propertyValue(page, 'FireRating').dblclick()
    await page.locator('.prow[data-field-state=editing]').waitFor()
    await page.keyboard.type('REI 120')
    await page.mouse.move(700, 300)
  } },
  { name: 'p9-17-geometry-before-edit', shell: MODEL, prepare: async page => {
    await selectCoreWall(page)
    await ui.propertiesPanel(page).getByRole('button', { name: 'Edit geometry' }).waitFor()
  } },
  // PR 7: tools, the context bar and the Esc ladder.
  { name: 'p7-01-measure', shell: REST, prepare: async page => {
    await tool(page, 'Measure')
    const point = await uncovered(page, 0.5, 0.55)
    await page.mouse.move(point.x, point.y, { steps: 4 })
  } },
  { name: 'p7-02-section', shell: REST, prepare: async page => { await tool(page, 'Section'); await page.getByRole('button', { name: 'Fit to selection' }).waitFor() } },
  { name: 'p7-03-section-left', shell: REST, prepare: async page => {
    await pickWall(page); await closeNav(page)
    await tool(page, 'Section')
    await tool(page, 'Select')
  } },
  { name: 'p7-04-walk', shell: REST, prepare: async page => { await tool(page, 'Walk'); await page.getByText('Walk paused').waitFor() } },
  { name: 'p7-05-build-menu', shell: REST, prepare: async page => {
    await ui.startEditing(page)
    await ui.buildTool(page, 'Wall')
    await ui.readyToEdit(page).click()
    await page.getByRole('menu', { name: 'Build' }).waitFor()
  } },
  { name: 'p7-06-build-wall-typed', shell: REST, prepare: typedWall },
  { name: 'p7-07-selection-one', shell: REST, prepare: async page => {
    await pickWall(page)
    await page.getByRole('button', { name: 'Close inspector' }).click()
  } },
  { name: 'p7-08-selection-many', shell: REST, prepare: async page => {
    await pickMany(page)
    await page.locator('.frame-canvas').focus()
    await page.keyboard.press('p')
  } },
  // The Esc hint down the ladder; p7-06 is the typing step before these.
  { name: 'p7-09a-esc-ladder-reverted', shell: REST, prepare: async page => {
    await typedWall(page)
    await page.keyboard.press('Escape')
    await page.locator('.ctx .esc', { hasText: 'Esc cancel' }).waitFor()
  } },
  { name: 'p7-09b-esc-ladder-cancelled', shell: REST, prepare: async page => {
    await typedWall(page)
    await page.keyboard.press('Escape'); await page.keyboard.press('Escape')
    await page.locator('.ctx .esc', { hasText: 'Esc exit Build' }).waitFor()
  } },
  { name: 'p7-09c-esc-ladder-selection', shell: REST, prepare: async page => {
    await pickWall(page)
    await page.getByRole('button', { name: 'Close inspector' }).click()
    await page.locator('.ctx .esc', { hasText: 'Esc clear' }).waitFor()
  } },
  { name: 'p7-10-overflow-1280-navigator', shell: MODEL, viewport: { width: 1280, height: 720 }, prepare: async page => {
    await ui.startEditing(page)
    await ui.buildTool(page, 'Window')
    await ui.authoringTools(page).getByRole('button', { name: 'Tool settings' }).waitFor()
  } },
  { name: 'p7-11-phone-build', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await ui.startEditing(page)
    await ui.buildTool(page, 'Wall')
  } },
  { name: 'p7-12-phone-measure', shell: REST, viewport: PHONE, phone: true, prepare: async page => { await tool(page, 'Measure') } },
  { name: 'p7-14-window-1100-both-sheets', shell: MODEL, viewport: { width: 1100, height: 800 }, prepare: async page => {
    await pickWall(page)
    await ui.startEditing(page)
    await ui.buildTool(page, 'Window')
    await page.getByRole('button', { name: 'Tool settings' }).waitFor()
  } },
  // A pick started from the inspector: the Build bar names it and says what to click.
  { name: 'p7-15-pick-join-end', shell: REST, prepare: async page => {
    await drawWall(page)
    await page.getByRole('group', { name: 'Wall ends' }).getByRole('button', { name: 'Join end…' }).click()
    await ui.buildLabel(page).filter({ hasText: 'Join end' }).waitFor()
  } },
  { name: 'p7-13-phone-selection', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await pickWall(page)
    await page.getByRole('region', { name: 'Inspector' }).getByRole('button', { name: 'Close sheet' }).click()
  } },
]
// PR 8: the Model tab's tree and the view strip.
const simple = fileURLToPath(new URL('../tests/fixtures/viewer-simple.ifc.txt', import.meta.url))
const twist = (page, name) => ui.treeGroup(page, name).first().locator('.chev').click()
async function hideRow(page, row) {
  await row.hover()
  await row.getByRole('button', { name: /^Hide / }).click()
}
/** Ground floor ▸ IfcWall open, one wall selected, one hidden, the columns isolated, First floor hovered. */
async function treeRows(page) {
  await twist(page, 'Ground floor')
  const columns = ui.treeGroup(page, 'IfcColumn').first()
  await columns.hover()
  await columns.getByRole('button', { name: /^Isolate / }).click()
  await twist(page, 'IfcWall')
  await ui.treeRow(page, wall).first().click()
  await hideRow(page, ui.treeRow(page, 'W300 Concrete facade · East').first())
  await ui.treeGroup(page, 'First floor').hover()
}
/** Five view changes: lens, isolated, hidden, ghost and a storey cut. */
async function fiveChanges(page) {
  await hideRow(page, (await ui.treeElement(page, 'W300 Concrete facade · East')).first())
  await (await ui.storeyAction(page, 'Isolate', 'Ground floor')).click()
  await (await ui.treeElement(page, wall)).first().click()
  await page.getByRole('group', { name: 'Context' }).getByRole('button', { name: 'Ghost others', exact: true }).click()
  await (await ui.storeyAction(page, 'Cut plan', 'Ground floor')).click()
  await ui.groupTree(page, 'Class')
}
states.push(
  { name: 'p8-01-tree-storey-rows', shell: MODEL, prepare: treeRows },
  { name: 'p8-02-tree-class-lens', shell: MODEL, prepare: async page => {
    await ui.groupTree(page, 'Class')
    await twist(page, 'IfcWall')
    await ui.treeGroup(page, 'IfcSlab').hover()
  } },
  { name: 'p8-03-tree-material-lens', shell: MODEL, prepare: async page => { await ui.groupTree(page, 'Material') } },
  { name: 'p8-04-two-models-active-root', shell: MODEL, prepare: async page => {
    await ui.addModels(page, { name: 'simple.ifc', mimeType: 'application/octet-stream', buffer: await readFile(simple) })
    await ui.modelLoaded(page, 'simple.ifc', 2).waitFor()
    await ui.modelLoaded(page, ui.SAMPLE).click()
    await ui.modelLoaded(page, ui.SAMPLE).hover()
  } },
  { name: 'p8-05-rooms-node', shell: MODEL, prepare: async page => {
    await inView(page, view => view.getByRole('group', { name: 'Geometry' }).getByRole('button', { name: 'Rooms' }).click())
    await twist(page, 'First floor')
    await ui.modelElements(ui.modelPanel(page)).getByRole('treeitem', { name: 'Rooms' }).first().locator('.chev').click()
    await ui.treeRow(page, /· Studio #/).waitFor()
  } },
  // At 1440 the selection bar leaves too little room and the strip folds (A3); 1920 shows the chips.
  { name: 'p8-06-strip-five-chips', shell: MODEL, viewport: { width: 1920, height: 1080 }, prepare: async page => {
    await fiveChanges(page)
    await closeNav(page)
    const close = page.getByRole('region', { name: 'Inspector' }).getByRole('button', { name: 'Close inspector' })
    if (await close.isVisible()) await close.click()
  } },
  { name: 'p8-07-strip-collapsed', shell: MODEL, prepare: async page => {
    await fiveChanges(page)
    await page.getByRole('group', { name: 'View changes' }).getByRole('button', { name: /view changes$/ }).click()
  } },
  { name: 'p8-08-empty-search', shell: MODEL, prepare: page => ui.findInTree(page, 'staircase 42') },
  { name: 'p8-09-1366x768-tree', shell: MODEL, viewport: { width: 1366, height: 768 }, prepare: treeRows },
  { name: 'p8-10-1280x720-tree', shell: MODEL, viewport: { width: 1280, height: 720 }, prepare: fiveChanges },
  { name: 'p8-11-phone-strip', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await ui.openTab(page, 'model')
    await (await ui.storeyAction(page, 'Cut plan', 'Ground floor')).click()
    await ui.groupTree(page, 'Class')
    await closeNav(page)
  } },
  // Grids are datums: their row actions show disabled, with the reason as the title.
  { name: 'p8-12-grids-row-actions', shell: MODEL, prepare: async page => { await ui.treeGroup(page, 'Grids').hover() } },
  // Rooms isolated from their node; a room row's actions on hover.
  { name: 'p8-13-room-row-actions', shell: MODEL, prepare: async page => {
    await twist(page, 'Ground floor')
    const rooms = ui.modelElements(ui.modelPanel(page)).getByRole('treeitem', { name: 'Rooms', exact: true }).first()
    await rooms.locator('.chev').click()
    await rooms.hover()
    await rooms.getByRole('button', { name: 'Isolate Rooms' }).click()
    await ui.modelElements(ui.modelPanel(page)).getByRole('treeitem', { level: 4 }).filter({ hasText: 'm²' }).first().hover()
  } },
  // The lens palettes: low chroma, no red.
  { name: 'pal-01-class-lens', shell: MODEL, prepare: page => ui.groupTree(page, 'Class') },
  { name: 'pal-02-material-lens', shell: MODEL, prepare: page => ui.groupTree(page, 'Material') },
  { name: 'pal-03-rooms-isolated', shell: MODEL, prepare: async page => {
    await inView(page, view => view.getByRole('group', { name: 'Geometry' }).getByRole('button', { name: 'Rooms' }).click())
    await twist(page, 'First floor')
    const rooms = ui.modelElements(ui.modelPanel(page)).getByRole('treeitem', { name: 'Rooms', exact: true }).first()
    await rooms.locator('.chev').click()
    await rooms.hover()
    await rooms.getByRole('button', { name: 'Isolate Rooms' }).click()
  } },
)

// PR 12: the Changes tab, ledger and compare in one layout.
const CHANGES = { navTab: 'changes', lastTab: 'changes', inspectorOpen: false }
const sampleText = () => readFile(sample, 'utf8')
/** Revision A of the sample: column A1 had another GlobalId (one added, one removed) and one fire rating differed. */
async function revA(edit = text => text) {
  const text = (await sampleText()).replace("'3bjf0lSMtAttmHARwGvfGB'", "'3bjf0lSMtAttmHARwGvfZZ'").replace("IFCLABEL('REI 30')", "IFCLABEL('REI 60')")
  return { name: 'Mill Studio rev A.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(edit(text)) }
}
async function compareWithFile(page, file, wait = 'list') {
  await ui.openTab(page, 'changes')
  await ui.changesTab(page).getByLabel('Before IFC file').setInputFiles(file)
  if (wait === 'list') await page.getByRole('list', { name: 'Affected products' }).locator('.rrow').first().waitFor()
}
/** Mock screen 5 for real: Before is a file, After is Now; the first changed row is focused and open. */
async function screen5(page) {
  await renameWall(page)
  await compareWithFile(page, await revA())
  const row = ui.changeRows(page, 'changed').first()
  await frameRow(page, row)
  await row.getByRole('button', { name: 'Show details' }).click()
  await row.locator('tbody tr').first().waitFor()
}
/** Click a result row and wait for the camera to arrive at its frame. */
async function frameRow(page, row) {
  await page.evaluate(() => performance.clearMarks('ifc-camera-frame-ready'))
  await row.locator('.rr-main').click()
  await page.waitForFunction(() => performance.getEntriesByName('ifc-camera-frame-ready').length > 0)
}
/** Holds every worker message for a while, so a run is caught in progress. */
function holdWorkers(ms) {
  return page => page.evaluate(ms => {
    for (const proto of [Worker.prototype, MessagePort.prototype]) {
      const post = proto.postMessage
      proto.postMessage = function (...args) { setTimeout(() => post.apply(this, args), ms) }
    }
  }, ms)
}
states.push(
  { name: 'p12-01-screen5-compare', shell: CHANGES, prepare: screen5 },
  { name: 'p12-02-ledger-revert', shell: CHANGES, prepare: async page => {
    await renameWall(page)
    await ui.openTab(page, 'changes')
    await ui.changeRows(page).first().hover()
  } },
  { name: 'p12-03-no-changes', shell: CHANGES },
  { name: 'p12-04-running', shell: CHANGES, prepare: async page => {
    const file = await revA()
    await holdWorkers(10_000)(page)
    await compareWithFile(page, file, 'none')
    await page.getByRole('progressbar', { name: 'Comparison progress' }).waitFor()
  } },
  { name: 'p12-05-failed', shell: CHANGES, prepare: async page => {
    await compareWithFile(page, { name: 'broken.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from('ISO-10303-21;\nHEADER;\nFILE_SCHEMA((\'IFC9X\'));\nENDSEC;\nDATA;\n#1=IFCWALL(;\nENDSEC;\nEND-ISO-10303-21;\n') }, 'none')
    await page.getByText('Comparison failed').waitFor()
  } },
  { name: 'p12-06-partial-units', shell: CHANGES, prepare: async page => {
    await compareWithFile(page, await revA(text => text.replace('IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.)', 'IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.)')), 'none')
    await page.getByText('Units differ').waitFor()
  } },
  { name: 'p12-07-stale', shell: CHANGES, prepare: async page => {
    await compareWithFile(page, await revA())
    await renameWall(page)
    await ui.openTab(page, 'changes')
    await page.getByText('Stale', { exact: true }).waitFor()
  } },
  { name: 'p12-08-records', shell: CHANGES, prepare: async page => {
    await compareWithFile(page, await revA())
    await ui.changesTab(page).getByRole('group', { name: 'Show' }).getByRole('button', { name: 'Records' }).click()
    await page.getByRole('list', { name: 'Changed records' }).locator('.rrow').first().waitFor()
  } },
  { name: 'p12-09-options', shell: CHANGES, prepare: async page => {
    await renameWall(page)
    await compareWithFile(page, await revA())
    await ui.changesTab(page).getByRole('button', { name: 'Options' }).click()
  } },
  { name: 'p12-10-last-export', shell: CHANGES, prepare: async page => {
    await renameWall(page)
    await ui.exportIfc(page)
    await ui.markSaved(page)
    await ui.openTab(page, 'changes')
    await page.locator('.last-export').waitFor()
  } },
  { name: 'p12-11-phone-compare', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await compareWithFile(page, await revA())
    await page.getByRole('button', { name: 'Expand sheet' }).click()
  } },
  { name: 'p12-13-own-edits-products', shell: CHANGES, prepare: async page => {
    await renameWall(page)
    await ui.openTab(page, 'changes')
    await ui.showView(page, 'Products')
    const row = ui.changeRows(page, 'changed').first()
    await row.waitFor()
    await frameRow(page, row)
    await row.getByRole('button', { name: 'Show details' }).click()
    await row.locator('tbody tr').first().waitFor()
  } },
  { name: 'p12-14-phone-ledger-tap', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await renameWall(page)
    await ui.openTab(page, 'changes')
    await page.getByRole('button', { name: 'Expand sheet' }).click()
    await page.locator('.results > .rrow .rr-main').first().tap()
  } },
  { name: 'p12-15-bulk-row', shell: CHANGES, prepare: async page => {
    await ui.openTab(page, 'model')
    for (const [index, name] of ['W300 Concrete facade · East', 'W300 Concrete facade · North A–C'].entries()) {
      const row = await ui.treeElement(page, name)
      await row.click({ modifiers: index ? ['Control'] : [] })
    }
    await page.getByRole('button', { name: 'Edit common fields' }).click()
    await ui.editField(page.getByRole('region', { name: 'Inspector' }), 'Name', 'Facade')
    await ui.openTab(page, 'changes')
    const row = ui.changeRows(page).first()
    await row.getByRole('button', { name: 'Show details' }).click()
    await row.locator('tbody tr').first().waitFor()
  } },
  { name: 'p12-12-compare-from-empty', shell: REST, prepare: async page => {
    await ui.removeModel(page, ui.SAMPLE)
    await ui.emptyState(page).waitFor()
    await page.getByRole('button', { name: 'Compare two files' }).click()
    await ui.changesTab(page).getByLabel('Before IFC file').setInputFiles(await revA())
    await page.getByText('Choose the other end to compare.').waitFor()
  } },
)

// PR 13: the command palette (detail D3) and the Shortcuts dialog.
async function palette(page, query = '') {
  await page.locator('.frame-canvas').focus()
  await page.keyboard.press('ControlOrMeta+k')
  const input = page.getByRole('dialog', { name: 'Command palette' }).getByRole('combobox')
  await input.waitFor()
  if (query) await input.pressSequentially(query)
}
states.push(
  // Real Chrome draws scrollbars: these states show the palette's one scrollbar.
  { name: 'p13-01-palette-empty', shell: REST, scrollbars: true, prepare: page => palette(page) },
  { name: 'p13-03-palette-elements-commands', shell: REST, scrollbars: true, prepare: page => palette(page, 'wall') },
  { name: 'p13-07-palette-broad', shell: REST, scrollbars: true, prepare: page => palette(page, 'e') },
  { name: 'p13-04-palette-no-results', shell: REST, prepare: page => palette(page, 'stairwell') },
  { name: 'p13-05-shortcuts', shell: REST, prepare: async page => {
    await page.locator('.frame-canvas').focus()
    await page.keyboard.press('?')
    await page.getByRole('dialog', { name: 'Shortcuts' }).waitFor()
  } },
  { name: 'p13-06-phone-palette', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await page.locator('.tb-find').click()
    await page.getByRole('dialog', { name: 'Command palette' }).getByRole('combobox').pressSequentially('wall')
  } },
)

/**
 * PR 10: a clash test by classes, run unless `run` is false. The first test of
 * the session is the default one; later ones come from Add ▾.
 */
async function clashTest(page, name, a, b, run = true) {
  await ui.openTab(page, 'check')
  const back = page.locator('.sheet-nav .sheet-ctl .back')
  if (await back.isVisible()) await back.click()
  if (await page.locator('.check-row[data-test]').count()) {
    await page.getByRole('button', { name: 'Add', exact: true }).click()
    await page.getByRole('menuitem', { name: 'Clash test' }).click()
  } else await page.locator('.check-row[data-check="clash"]').first().click()
  const setup = await ui.clashSetup(page)
  await setup.getByLabel('Name').fill(name)
  await setup.getByRole('combobox', { name: 'Add filter to Set A' }).selectOption(`class:${a}`)
  await setup.getByRole('combobox', { name: 'Add filter to Set B' }).selectOption(`class:${b}`)
  if (!run) return
  await ui.runClash(page)
  await ui.clashPanel(page).locator('.clash-setup[aria-expanded="false"]').waitFor()
}
/** Fresh, stale and not-run checks: two runs, an edit that outdates one of them and IDS, and a test never run. */
async function checksList(page) {
  await ui.openTab(page, 'check')
  await clashTest(page, 'Walls × Walls', 'IFCWALL', 'IFCWALL')
  await clashTest(page, 'Columns × Doors', 'IFCCOLUMN', 'IFCDOOR')
  await clashTest(page, 'Slabs × Walls', 'IFCSLAB', 'IFCWALL', false)
  await ui.backToChecks(page)
  await page.locator('.check-row[data-check="ids"]').click()
  await ui.loadIds(page, ids)
  await ui.idsSpec(page, 'Exterior walls').waitFor()
  // The Columns × Doors test is open last: an edit re-checks it and outdates Walls × Walls and IDS.
  await page.locator('.sheet-nav .sheet-ctl .back').click()
  await page.locator('.check-row[data-check="clash"]').nth(1).click()
  await renameWall(page)
  await ui.openTab(page, 'check')
  const back = page.locator('.sheet-nav .sheet-ctl .back')
  if (await back.isVisible()) await back.click()
  await page.locator('.check-item.stale').first().waitFor()
  await page.locator('.check-row[data-check="ids"][data-glyph="stale"]').waitFor()
}
/** Walls × Walls run and drilled into, with the inspector closed. */
async function wallsReview(page) {
  await clashTest(page, 'Walls × Walls', 'IFCWALL', 'IFCWALL')
}
/**
 * The hard clash of the coordination fixture, focused from its 3D marker (focus
 * only) with Ghost others and Section: the quiet style, its outlines and the
 * filled overlap (mock screen 3).
 */
async function focusedClash(page) {
  await ui.openIfc(page, { name: 'coordination.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(coordinationIfc()) })
  await ui.openTab(page, 'model')
  await ui.modelLoaded(page, 'coordination.ifc').waitFor()
  await ui.openClash(page)
  await ui.runClash(page)
  const hard = ui.focusClash(page, /Focus hard clash/)
  await hard.waitFor()
  const marker = await hard.locator('.tag').textContent()
  await page.getByRole('button', { name: `Clash marker ${marker}, New` }).click()
  await ui.clashPanel(page).locator('.rrow[aria-current=true]').waitFor()
  const stepper = ui.clashStepper(page)
  if (await stepper.getByLabel('Ghost others').isVisible()) await stepper.getByLabel('Ghost others').check()
  else {
    // A narrow bar keeps the toggles behind ⋯ (A2 level 2).
    await stepper.getByRole('button', { name: 'Result view settings' }).click()
    await page.getByLabel('Ghost others').check()
    await page.keyboard.press('Escape')
  }
  await ui.cameraReady(page)
}
/** Deleting element A of a focused clash: the quick check resolves its contacts. */
async function resolvedByDelete(page) {
  await ui.startEditing(page)
  await ui.editingStarted(page).waitFor()
  await ui.chooseSelect(page)
  await wallsReview(page)
  await page.getByRole('button', { name: 'Clash marker 01, New' }).click()
  await ui.editClashElement(page).click()
  await ui.deleteSelected(page)
  await ui.recheckStatus(page).getByText(/resolved/).waitFor()
}

states.push(
  { name: 'p10-01-checks-list', shell: { ...MODEL }, prepare: checksList },
  { name: 'p10-01b-checks-list-d1', shell: { ...MODEL }, clip: '.sheet-nav', prepare: checksList },
  { name: 'p10-02-clash-setup-collapsed', shell: MODEL, prepare: wallsReview },
  { name: 'p10-03-clash-setup-expanded', shell: MODEL, prepare: async page => { await wallsReview(page); await ui.clashSetup(page) } },
  { name: 'p10-04-focused-stepper-screen-3', shell: MODEL, prepare: page => focusedClash(page) },
  // The fixture's beam and pipe coincide, so A's yellow shows on a Mill Studio wall instead.
  { name: 'p10-04b-edit-a-selection-over-lens', shell: MODEL, prepare: async page => {
    await wallsReview(page)
    await page.getByRole('button', { name: 'Clash marker 01, New' }).click()
    await ui.editClashElement(page).click()
    await ui.cameraReady(page)
  } },
  { name: 'p10-04c-hard-clash-a-selected', shell: MODEL, prepare: async page => {
    // The fixture's pipe moved off the beam, so the two only partly overlap and A's yellow shows beside it.
    const pipe = '#90=IFCCARTESIANPOINT((500000.000,1000.,2.));'
    const ifc = coordinationIfc()
    if (!ifc.includes(pipe)) throw new Error('coordination fixture changed')
    await ui.openIfc(page, { name: 'offset.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(ifc.replace(pipe, '#90=IFCCARTESIANPOINT((500000.450,1000.35,2.3));')) })
    await ui.openTab(page, 'model')
    await ui.modelLoaded(page, 'offset.ifc').waitFor()
    await ui.openClash(page)
    await ui.runClash(page)
    // A row click focuses the clash, selects A and opens Properties.
    await ui.clashRows(page).filter({ hasText: /Beam × Pipe|Beam\s*×\s*Pipe/ }).first().locator('.rr-main').click()
    await ui.propertiesPanel(page).getByRole('status').filter({ hasText: /^Clash 01: hard / }).waitFor()
    await ui.cameraReady(page)
  } },
  { name: 'p10-05-recheck-message', shell: MODEL, prepare: resolvedByDelete },
  { name: 'p10-06-resolved-rows', shell: MODEL, prepare: async page => {
    await resolvedByDelete(page)
    await ui.recheckStatus(page).getByRole('button', { name: 'Review', exact: true }).click()
    await ui.clashRows(page, 'resolved').first().waitFor()
  } },
  { name: 'p10-07-phone-stepper', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await focusedClash(page)
    await closeNav(page)
  } },
  { name: 'p10-09-phone-drill-in', shell: REST, viewport: PHONE, phone: true, prepare: page => clashTest(page, 'Walls × Walls', 'IFCWALL', 'IFCWALL') },
  { name: 'p10-10-narrow-360-drill-in', shell: REST, viewport: { width: 360, height: 780 }, phone: true, prepare: page => clashTest(page, 'Walls × Walls', 'IFCWALL', 'IFCWALL') },
  { name: 'p10-08-phone-checks-list', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await clashTest(page, 'Walls × Walls', 'IFCWALL', 'IFCWALL')
    await ui.backToChecks(page)
  } },
)

// PR 11: IDS, Geometry coverage and Topics on the shared row, stepper, lens and footer.
const fireIds = (pass = false) => {
  const simple = (key, value) => `<${key}><simpleValue>${value}</simpleValue></${key}>`
  const entity = name => `<entity>${simple('name', name)}</entity>`
  const property = (set, name, value) => `<property>${simple('propertySet', set)}${simple('baseName', name)}${value ? simple('value', value) : ''}</property>`
  const attribute = name => `<attribute>${simple('name', name)}</attribute>`
  const spec = (name, applies, requires) => `<specification name="${name}" ifcVersion="IFC4"><applicability minOccurs="0" maxOccurs="unbounded">${applies}</applicability><requirements>${requires}</requirements></specification>`
  // Passing: the walls need only a name, as every wall has.
  return Buffer.from(`<ids xmlns="http://standards.buildingsmart.org/IDS"><info><title>Mill fire</title></info><specifications>${[
    pass ? spec('Walls are named', entity('IFCWALL'), attribute('Name')) : spec('Walls are rated REI 60', entity('IFCWALL'), property('Pset_WallCommon', 'FireRating', 'REI 60')),
    spec('Doors declare FireRating', entity('IFCDOOR'), property('Pset_DoorCommon', 'FireRating')),
    spec('Columns are named', entity('IFCCOLUMN'), attribute('Name')),
    spec('Spaces have a long name', entity('IFCSPACE'), attribute('LongName')),
    spec('Slabs declare LoadBearing', entity('IFCSLAB'), property('Pset_SlabCommon', 'LoadBearing')),
  ].join('')}</specifications></ids>`)
}
/** Check ▸ IDS with mill-fire.ids run against the sample. */
async function idsReview(page) {
  await ui.openIds(page)
  await ui.loadIds(page, { name: 'mill-fire.ids', mimeType: 'application/xml', buffer: fireIds() })
  await ui.idsVerdict(page).waitFor()
  await ui.cameraReady(page)
}
/** Mock screen 4: the first failure activated (Properties with its reason), Ghost others on, the IDS lens. */
async function idsFocused(page) {
  await idsReview(page)
  await ui.idsPanel(page).locator('.rrow.nest .rr-main').first().click()
  await ui.propertiesPanel(page).locator('.result-notice').waitFor()
  const bar = ui.contextBar(page)
  if (await bar.getByLabel('Ghost others').isVisible()) await bar.getByLabel('Ghost others').check()
  await ui.cameraReady(page)
}
/** A real model with incomplete geometry: the deploy smoke's. */
const realModel = fileURLToPath(new URL('../../../samples/2025_BIMfundamentals/model_190.ifc', import.meta.url))
async function openIncomplete(page) {
  await ui.openIfc(page, realModel)
  // Coverage posts its status line once the model is in.
  await page.locator('.status-block[data-coverage]').waitFor({ timeout: 120_000 })
  await ui.cameraReady(page)
}
async function geometryReview(page, highlight = true) {
  await openIncomplete(page)
  await page.locator('.status-block[data-coverage]').getByRole('button', { name: 'Review' }).click()
  await page.getByRole('complementary', { name: 'Geometry coverage' }).waitFor()
  if (highlight) await page.getByRole('button', { name: 'Highlight', exact: true }).click()
  await ui.cameraReady(page)
}
/** Topics: three topics, the first with a description, two viewpoints and two comments. */
async function topics(page, open = false) {
  await ui.openBcf(page)
  for (const title of ['Fire rating on the south facade', 'Duct route under the mezzanine', 'Stair landing headroom']) {
    await page.getByLabel('New topic title').fill(title)
    await page.getByRole('button', { name: 'Create topic' }).click()
    if (title.startsWith('Fire')) {
      await page.getByLabel('Description').fill('Walls on the south facade have no FireRating. Structure to confirm REI 90.')
      await page.getByRole('button', { name: 'Capture viewpoint' }).click()
      await ui.viewpoint(page, 1).waitFor()
      await ui.setCameraProjection(page, 'orthographic')
      await page.getByRole('button', { name: 'Capture viewpoint' }).click()
      await ui.viewpoint(page, 2).waitFor()
      await ui.setCameraProjection(page, 'perspective')
      for (const text of ['Fire strategy says REI 90 for the facade.', 'Added to the IDS; re-run after the update.']) {
        await page.getByLabel('Comment', { exact: true }).fill(text)
        await page.getByRole('button', { name: 'Add comment' }).click()
      }
    }
    if (title.startsWith('Stair')) await page.getByLabel('Status').fill('Closed')
    await page.locator('.sheet-nav .drill-ctl .back').click()
  }
  if (open) await ui.openTopic(page, 'Fire rating on the south facade')
}
const NAV = '.sheet-nav'
states.push(
  { name: 'p11-01-screen-4-ids-fix', shell: MODEL, scrollbars: true, prepare: idsFocused },
  { name: 'p11-02-ids-drill-in-lens', shell: MODEL, scrollbars: true, prepare: idsReview },
  { name: 'p11-02b-ids-pass', shell: MODEL, prepare: async page => {
    await ui.openIds(page)
    await ui.loadIds(page, { name: 'mill-named.ids', mimeType: 'application/xml', buffer: fireIds(true) })
    await ui.idsVerdict(page).waitFor()
    await ui.cameraReady(page)
  } },
  { name: 'p11-03-ids-stale-after-edit', shell: MODEL, scrollbars: true, prepare: async page => {
    await idsFocused(page)
    await ui.editField(page, 'Name', 'Edited facade wall')
    await ui.idsPanel(page).locator('.notice.dash').waitFor()
  } },
  { name: 'p11-04-geometry-lens-legend', shell: MODEL, scrollbars: true, prepare: page => geometryReview(page) },
  { name: 'p11-05-geometry-issue-focused', shell: MODEL, scrollbars: true, prepare: async page => {
    await geometryReview(page)
    const panel = page.getByRole('complementary', { name: 'Geometry coverage' })
    const twist = panel.locator('.rrow:not(.nest) .rr-twist').first()
    if (await twist.isVisible()) await twist.click()
    await panel.locator('.rrow .rr-main:not(:disabled)').nth(1).click()
    await ui.cameraReady(page)
  } },
  { name: 'p11-06-coverage-status-line', shell: REST, prepare: openIncomplete },
  { name: 'p11-07-topics-list', shell: MODEL, scrollbars: true, prepare: page => topics(page) },
  { name: 'p11-08-topic-viewpoints-comments', shell: MODEL, scrollbars: true, prepare: page => topics(page, true) },
  { name: 'p11-09-export-bcf-clash', shell: MODEL, clip: NAV, prepare: wallsReview },
  { name: 'p11-10-export-bcf-ids', shell: MODEL, clip: NAV, prepare: idsReview },
  { name: 'p11-11-export-bcf-geometry-options', shell: MODEL, clip: NAV, prepare: async page => {
    await geometryReview(page, false)
    await page.getByRole('button', { name: 'Export BCF…' }).click()
    await page.getByRole('dialog', { name: 'Export geometry issues to BCF' }).waitFor()
  } },
  { name: 'p11-12-export-bcf-topics', shell: MODEL, clip: NAV, prepare: page => topics(page) },
  { name: 'p11-13-checks-list', shell: MODEL, prepare: async page => {
    await idsReview(page)
    await topics(page)
    await ui.backToChecks(page)
  } },
  { name: 'p11-14-phone-ids-drill-in', shell: REST, viewport: PHONE, phone: true, prepare: idsReview },
  { name: 'p11-15-phone-ids-stepper', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await idsReview(page)
    // One sheet: the first tap focuses (selects and frames); the sheet closes to show it.
    await ui.idsPanel(page).locator('.rrow.nest .rr-main').first().click()
    await closeNav(page)
    await ui.cameraReady(page)
  } },
)

// PR 14: the phone pass (S15) and the empty, loading and error states (spec 6.12).
const brokenIfc = name => ({ name, mimeType: 'application/octet-stream', buffer: Buffer.from("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('x','',(''),(''),'','','');\nFILE_SCHEMA(('IFC9X'));\nENDSEC;\nDATA;\nENDSEC;\nEND-ISO-10303-21;\n") })
// Runs in the page before load: every element-properties request asks for an element that does not exist.
function failProperties() {
  const post = Worker.prototype.postMessage
  Worker.prototype.postMessage = function (message, ...rest) {
    if (message?.type === 'elementData' && message.includeContext) message = { ...message, expressID: -1 }
    return post.call(this, message, ...rest)
  }
}
/** Phone: Show in model on the West facade's shared FireRating (the scope preview, now modal). */
async function phoneScopePreview(page) {
  await ui.startEditing(page)
  await ui.chooseSelect(page)
  await selectWall(page)
  const shared = ui.propertiesPanel(page).locator('.sec').filter({ has: page.locator('.badge', { hasText: /Shared/ }) }).first()
  await ui.editField(shared, 'FireRating', 'REI 90')
  return page.getByRole('dialog')
}
async function removeSample(page) {
  await ui.openTab(page, 'model')
  await ui.removeModel(page, ui.SAMPLE)
  await ui.emptyState(page).waitFor()
}
states.push(
  { name: 'p14-01-phone-7a-at-rest', shell: REST, viewport: PHONE, phone: true },
  { name: 'p14-02-phone-7b-selected-edit', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    // Mock 7b: the South C–D facade wall with an unsaved Name edit, inspector at peek.
    const south = 'W300 Concrete facade · South C–D'
    await ui.openTab(page, 'model')
    await (await ui.treeElement(page, south)).first().press('Enter')
    await closeNav(page)
    await page.getByRole('button', { name: /^Selected: / }).click()
    const name = ui.propertyValue(page, 'Name')
    await name.dblclick()
    await page.locator('.inspector input[data-edit-field-key]:not([readonly])').waitFor()
    await name.fill('South facade wall')
    await name.press('Enter')
    await page.locator('#ledger-status[data-unsaved="1"]').waitFor({ state: 'attached' })
    // SwiftShader misses Outline's frame budget; a real phone GPU shows no such notice.
    const notice = page.getByRole('button', { name: 'Dismiss display notice' })
    if (await notice.isVisible()) await notice.click()
    // Zoom frames the wall in the canvas above the sheet.
    await page.getByRole('group', { name: 'Context' }).getByRole('button', { name: 'Zoom', exact: true }).click()
    await page.waitForTimeout(800)
  } },
  { name: 'p14-03-phone-navigator-full', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await ui.openTab(page, 'model')
    await page.getByRole('button', { name: 'Expand sheet' }).click()
    await ui.treeGroup(page, 'Ground floor').first().locator('.chev').click()
  } },
  { name: 'p14-04-phone-sheet-dragging', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await ui.openTab(page, 'model')
    const head = (await page.locator('.sheet-nav .sheet-head').boundingBox())
    await page.mouse.move(head.x + 120, head.y + 20)
    await page.mouse.down()
    await page.mouse.move(head.x + 120, head.y - 180, { steps: 6 })
  } },
  { name: 'p14-05-phone-result-stepped', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await focusedClash(page)
    await closeNav(page)
    await ui.clashStepper(page).getByRole('button', { name: 'Next clash' }).click()
    await page.waitForTimeout(400)
  } },
  { name: 'p14-06-phone-dialog-sheet', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await renameWall(page)
    await page.locator('.tb-name').click()
    await page.getByRole('menuitem', { name: /^Export IFC/ }).click()
    await ui.exportDialog(page).waitFor()
  } },
  { name: 'p14-07-phone-scope-dialog', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await (await phoneScopePreview(page)).getByRole('button', { name: 'Show in model' }).waitFor()
  } },
  { name: 'p14-08-phone-scope-preview-modal', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await (await phoneScopePreview(page)).getByRole('button', { name: 'Show in model' }).click()
    await page.locator('dialog.scope-preview[open]').waitFor()
    await page.waitForTimeout(600)
  } },
  { name: 'p14-09-phone-palette', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await page.getByRole('button', { name: 'Find', exact: true }).click()
    await page.getByRole('dialog', { name: 'Command palette' }).getByRole('combobox').pressSequentially('wall')
  } },
  { name: 'p14-10-phone-no-model', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await removeSample(page)
    await closeNav(page)
  } },
  { name: 'p14-11-no-model', shell: REST, prepare: async page => { await removeSample(page); await closeNav(page) } },
  { name: 'p14-12-dragging-files', shell: REST, prepare: async page => {
    const files = await page.evaluateHandle(() => {
      const data = new DataTransfer()
      data.items.add(new File(['ISO-10303-21;'], 'Mill Studio rev B.ifc', { type: 'application/octet-stream' }))
      return data
    })
    const { width, height } = page.viewportSize()
    await page.locator('#root > *').first().dispatchEvent('dragenter', { dataTransfer: files, clientX: width * 0.7, clientY: height / 2 })
    await page.locator('#root > *').first().dispatchEvent('dragover', { dataTransfer: files, clientX: width * 0.7, clientY: height / 2 })
  } },
  { name: 'p14-13-loading', shell: REST, prepare: async page => {
    await removeSample(page)
    await closeNav(page)
    await holdWorkers(8_000)(page)
    await ui.openIfc(page, { name: ui.SAMPLE, mimeType: 'application/octet-stream', buffer: await readFile(sample) })
    await page.locator('.status-block').waitFor()
    await page.waitForTimeout(1500)
  } },
  { name: 'p14-14-no-geometry', shell: REST, prepare: async page => {
    await removeSample(page)
    await closeNav(page)
    await ui.newIfc(page, 'Studio extension')
    await ui.buildTool(page, 'Select')
    await page.getByText('This project has no geometry. Choose Build.').waitFor()
  } },
  { name: 'p14-15-tree-no-match', shell: MODEL, prepare: page => ui.findInTree(page, 'glaz') },
  { name: 'p14-16-nothing-selected', shell: { ...REST, inspectorOpen: true } },
  { name: 'p14-17-check-not-run', shell: MODEL, prepare: page => clashTest(page, 'Walls × Columns', 'IFCWALL', 'IFCCOLUMN', false) },
  { name: 'p14-18-check-no-results', shell: MODEL, prepare: page => clashTest(page, 'Doors × Columns', 'IFCDOOR', 'IFCCOLUMN') },
  { name: 'p14-19-no-changes', shell: CHANGES },
  { name: 'p14-20-properties-failed', shell: REST, init: failProperties, prepare: async page => {
    await pickWall(page)
    await page.getByText('Could not load properties').waitFor()
  } },
  { name: 'p14-21-comparison-failed', shell: CHANGES, prepare: async page => {
    await compareWithFile(page, { name: 'broken.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from('ISO-10303-21;\nHEADER;\nFILE_SCHEMA((\'IFC9X\'));\nENDSEC;\nDATA;\n#1=IFCWALL(;\nENDSEC;\nEND-ISO-10303-21;\n') }, 'none')
    await page.getByText('Comparison failed').waitFor()
  } },
  { name: 'p14-22-fatal-load-error', shell: REST, prepare: async page => {
    await removeSample(page)
    await closeNav(page)
    await ui.openIfc(page, brokenIfc('Mill Studio rev C.ifc'))
    await page.locator('.status-block [role=alert]').waitFor()
  } },
  { name: 'p14-23-phone-load-error', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await ui.addModels(page, brokenIfc('Mill Studio rev C.ifc'))
    await page.locator('.status-block [role=alert]').waitFor()
  } },
  { name: 'p14-24-phone-landscape-build', shell: REST, viewport: { width: 640, height: 360 }, phone: true, prepare: async page => {
    await ui.buildTool(page, 'Wall')
    await ui.openTab(page, 'model')
  } },
  { name: 'p14-25-phone-loading', shell: REST, viewport: PHONE, phone: true, prepare: async page => {
    await removeSample(page)
    await holdWorkers(8_000)(page)
    await ui.openIfc(page, { name: ui.SAMPLE, mimeType: 'application/octet-stream', buffer: await readFile(sample) })
    await page.locator('.status-block').waitFor()
    await page.waitForTimeout(1500)
  } },
  { name: 'p14-26-phone-build-menu', shell: REST, viewport: { width: 360, height: 640 }, phone: true, prepare: async page => {
    await ui.openBuild(page)
    const menu = page.getByRole('menu', { name: 'Build' })
    if (!await menu.isVisible()) await ui.readyToEdit(page).click()
    await menu.waitFor()
  } },
  { name: 'p14-27-phone-landscape-tool-settings', shell: REST, viewport: { width: 640, height: 360 }, phone: true, prepare: async page => {
    await ui.buildTool(page, 'Wall')
    await page.getByRole('button', { name: 'Tool settings' }).click()
    await page.getByRole('dialog', { name: 'Tool settings' }).waitFor()
  } },
  { name: 'p14-30-at-rest-1440', shell: REST },
)

const heavy = process.env.SLOPIFC_HEAVY_IFC
async function openHeavy(page, file = heavy) {
  page.setDefaultTimeout(600_000)
  await ui.openIfc(page, file)
  await page.locator('[data-mesh-status]').filter({ hasText: /meshes/ }).waitFor()
  await page.waitForFunction(() => !document.querySelector('[data-mesh-status]')?.textContent?.includes('Updating'))
  await page.evaluate(() => new Promise(resolve => setTimeout(resolve, 3000)))
}
// Set SLOPIFC_ROOMS_IFC to samples/2026_BIMprojects/model_1_arc.ifc for its Level 3 rooms.
const roomsIfc = process.env.SLOPIFC_ROOMS_IFC
if (roomsIfc) states.push({ name: 'pal-04-arc-level-3-rooms', shell: MODEL, prepare: async page => {
  await openHeavy(page, roomsIfc)
  await inView(page, view => view.getByRole('group', { name: 'Geometry' }).getByRole('button', { name: 'Rooms' }).click())
  await twist(page, 'Level 3')
  const rooms = ui.modelElements(ui.modelPanel(page)).getByRole('treeitem', { name: 'Rooms', exact: true }).first()
  await rooms.locator('.chev').click()
  await rooms.hover()
  await rooms.getByRole('button', { name: 'Isolate Rooms' }).click()
  // Frame the storey's largest room, then clear the selection so its colour shows.
  await ui.treeRow(page, /· Study Area/).first().dblclick()
  await ui.propertiesPanel(page).getByText('IfcSpace').first().waitFor()
  await page.keyboard.press('Escape')
  // 5 · Area spans the storey and covers the rooms inside it.
  await hideRow(page, ui.treeRow(page, /^5 · Area/).first())
} })
if (heavy) states.push(
  { name: '37-display-heavy-outline', shell: REST, prepare: page => openHeavy(page) },
  { name: '38-display-heavy-shaded', shell: REST, prepare: async page => {
    await openHeavy(page)
    await ui.setDisplay(page, 'Shaded')
  } },
)

await mkdir(destination, { recursive: true })
const server = await preview({ root: viewer, preview: { host: '127.0.0.1', port: 0 } })
try {
  // Playwright hides scrollbars by default; a state with `scrollbars` gets a browser that draws them.
  const browsers = new Map()
  const browserFor = async scrollbars => browsers.get(scrollbars) ?? browsers.set(scrollbars, await chromium.launch({
    channel: process.env.PLAYWRIGHT_CHANNEL,
    args: ['--use-angle=swiftshader', '--enable-unsafe-swiftshader'],
    ignoreDefaultArgs: scrollbars ? ['--hide-scrollbars'] : [],
  })).get(scrollbars)
  try {
    for (const { name, prepare, shell, viewport = DESKTOP, phone = false, init, scale = 1, scrollbars = false, clip } of states) {
      if (process.argv[3] && !name.startsWith(process.argv[3])) continue
      const browser = await browserFor(scrollbars)
      const context = await browser.newContext({
        baseURL: server.resolvedUrls.local[0],
        viewport,
        deviceScaleFactor: scale, isMobile: phone, hasTouch: phone, colorScheme: 'light',
      })
      try {
        const page = await context.newPage()
        page.setDefaultTimeout(30_000)
        if (init) await page.addInitScript(init)
        await page.route('**/sample.ifc', route => route.fulfill({ path: sample, contentType: 'application/octet-stream' }))
        await ui.openViewer(page, shell)
        await ui.cameraReady(page)
        if (prepare) await prepare(page).catch(async error => {
          await page.screenshot({ path: join(destination, `${name}-failed.png`) })
          throw error
        })
        // Datum tags hide behind geometry through async occlusion queries that
        // settle over a few hundred milliseconds; capture after they do.
        await page.evaluate(async () => {
          await document.fonts.ready
          const frames = () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))
          await frames()
          await new Promise(resolve => setTimeout(resolve, 600))
          await frames()
        })
        // Grid occlusion probes settle over a few frames after the last change.
        await page.waitForTimeout(500)
        const path = join(destination, name + '.png')
        if (clip) await page.locator(clip).screenshot({ path, animations: 'disabled' })
        else await page.screenshot({ path, animations: 'disabled' })
        console.log(path)
      } finally {
        await context.close()
      }
    }
  } finally {
    for (const browser of browsers.values()) await browser.close()
  }
} finally {
  await server.close()
}
