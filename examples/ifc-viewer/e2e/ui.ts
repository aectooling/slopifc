import { expect, type Locator, type Page } from '@playwright/test'

type Files = Parameters<Locator['setInputFiles']>[0]

function button(page: Page | Locator, name: string | RegExp) {
  return page.getByRole('button', { name, exact: true })
}

/** Delays every worker message by 1.5 s while on, so an edit document stays preparing. */
export function slowWorkers(page: Page, slow = true) {
  return page.evaluate(slow => {
    const flags = window as unknown as { slowWorkers?: boolean }
    if (flags.slowWorkers === undefined) {
      for (const proto of [Worker.prototype, MessagePort.prototype] as { postMessage: (...args: unknown[]) => void }[]) {
        const post = proto.postMessage
        proto.postMessage = function (...args) { if (flags.slowWorkers) setTimeout(() => post.apply(this, args), 1500); else post.apply(this, args) }
      }
    }
    flags.slowWorkers = slow
  }, slow)
}

/** The sample's display name (spec A9). */
export const SAMPLE = 'Mill Studio.ifc'

/** The sheets a user left open last session. */
export type ShellState = { navTab: Tab | null; lastTab: Tab; inspectorOpen: boolean }
/** By default the Model tab, so the model tree is in reach as it was in the old three-column layout. */
const MODEL_TAB: ShellState = { navTab: 'model', lastTab: 'model', inspectorOpen: false }

/**
 * Opens the viewer in a new tab as a user who left `shell` open last session.
 * The shell persists its sheets; each new tab starts from `shell`, and a
 * reload keeps what the page changed.
 */
export async function openViewer(page: Page, shell: ShellState = MODEL_TAB) {
  await page.addInitScript(state => {
    if (sessionStorage.getItem('e2e.shell')) return
    sessionStorage.setItem('e2e.shell', '1')
    localStorage.setItem('slopifc.viewer.shell', JSON.stringify(state))
  }, shell)
  return page.goto('./')
}

type Tab = 'model' | 'check' | 'changes'

/** Opens a navigator tab; a tab that is already open stays open. */
export async function openTab(page: Page, tab: Tab) {
  const button = page.locator(`.tb-tab[data-tab="${tab}"]`)
  // Tabs are disabled, and read as closed, until a model has loaded.
  await expect(button).toBeEnabled()
  if (await button.getAttribute('aria-expanded') !== 'true') await button.click()
}

/** Opens the title block's file menu and chooses an item. */
async function fileMenu(page: Page, item: string) {
  const menu = page.getByRole('menu', { name: 'File' })
  if (!await menu.isVisible()) await page.locator('.tb-name').click()
  return menu.getByRole('menuitem', { name: item, exact: true })
}

/** Opens one check from the Check tab's list; clash opens its first test. */
async function openCheck(page: Page, check: 'clash' | 'ids' | 'geometry' | 'topics') {
  await openTab(page, 'check')
  const back = page.locator('.sheet-nav .sheet-ctl .back')
  if (await back.isVisible()) await back.click()
  await page.locator(`.check-row[data-check="${check}"]`).first().click()
}

/** The Check tab's list of checks, one row each (spec 3.4). */
export function checksList(page: Page) {
  return page.getByRole('list', { name: 'Checks' })
}

/** Back from a check to the list. */
export function backToChecks(page: Page) {
  return page.locator('.sheet-nav .sheet-ctl .back').click()
}

/** Everything the shell draws over the canvas: sheets, bars, blocks and popovers. */
export function chrome(page: Page) {
  return page.locator('.sheet, .top-edge, .toolbar, .ctx, .view-strip, .status-block, .pop')
}

/** The empty canvas's call to action. */
export function emptyState(page: Page) {
  return page.getByRole('heading', { name: 'Open an IFC model' })
}

export function cameraReady(page: Page) {
  return page.waitForFunction(() => performance.getEntriesByName('ifc-camera-frame-ready').length > 0)
}

/** The Model tab's body. The Model tab is open by default (openViewer). */
export function modelPanel(page: Page) {
  return page.locator('#navigator-sheet[data-tab="model"]')
}

export function propertiesPanel(page: Page) {
  return page.getByRole('complementary', { name: 'Properties', exact: true })
}

/** A property's value in the inspector: text at rest, with its textbox over it. */
export function propertyValue(scope: Page | Locator, label: string) {
  return ('goto' in scope ? propertiesPanel(scope) : scope).getByRole('textbox', { name: label, exact: true })
}

/** A property's row, by its label. Its value cell is `.v`. */
export function propertyRow(scope: Page | Locator, label: string) {
  const page = 'goto' in scope ? scope : scope.page()
  return ('goto' in scope ? propertiesPanel(scope) : scope).locator('.prow').filter({ has: page.locator('.k').getByText(label, { exact: true }) })
}

/** Edit in place: double-click the value, type it, Enter. The first edit
 * intent opens the model's document; this waits for the field itself. */
export async function editField(scope: Page | Locator, label: string, value: string) {
  const field = propertyValue(scope, label)
  await field.dblclick()
  await expect(field).toHaveAttribute('data-edit-field-key', /./)
  await expect(field).toBeEditable()
  await field.fill(value)
  await field.press('Enter')
}

/** The ⋯ menu in the inspector's header, then one of its items. */
export async function inspectorAction(page: Page, name: string) {
  await propertiesPanel(page).getByRole('button', { name: 'More actions' }).click()
  await page.getByRole('menu', { name: 'More actions' }).getByRole('menuitem', { name, exact: true }).click()
}

/** A model's root row in the Model tab's tree; roots are in slot order. */
export function modelLoaded(page: Page, name: string, slot = 1) {
  const tree = modelElements(modelPanel(page))
  return tree.locator('[aria-level="1"]').nth(slot - 1).and(tree.getByRole('treeitem', { name, exact: true }))
}

/** A row's actions show on hover; the root carries Hide model and Remove model. */
async function rootAction(page: Page, action: string | RegExp, name?: string, slot = 1) {
  await openTab(page, 'model')
  const root = name === undefined ? modelElements(modelPanel(page)).locator('[aria-level="1"]').nth(slot - 1) : modelLoaded(page, name, slot)
  await root.hover()
  return root.getByRole('button', { name: action }).click()
}

export function removeModel(page: Page, name: string, slot = 1) {
  return rootAction(page, `Remove model ${slot}, ${name}`, name, slot)
}

/** Hide model n (or Show model n, if it is hidden). */
export function toggleModelVisibility(page: Page, slot = 1) {
  return rootAction(page, new RegExp(`^(Hide|Show) model ${slot}, `), undefined, slot)
}

async function chooseFiles(page: Page, trigger: Locator, files: Files) {
  const chooser = page.waitForEvent('filechooser')
  await trigger.click()
  await (await chooser).setFiles(files)
}

export function openIfc(page: Page, files: Files, via: 'input' | 'button' = 'input') {
  if (via === 'button') return fileMenu(page, 'Open…').then(item => chooseFiles(page, item, files))
  return page.locator('input[type=file][accept=".ifc"][multiple]').setInputFiles(files)
}

export async function addModels(page: Page, files: Files) {
  await chooseFiles(page, await fileMenu(page, 'Add model…'), files)
}

export async function newIfc(page: Page, project: string) {
  const empty = button(page, 'New IFC')
  if (await empty.isVisible()) await empty.click()
  else await (await fileMenu(page, 'New IFC…')).click()
  await page.getByLabel('Project name').fill(project)
  await button(page, 'Create IFC').click()
  // A new project opens Build on it.
  await expect(readyToEdit(page)).toHaveAttribute('aria-pressed', 'true')
}

// There is no edit mode. A model's edit document opens on its first edit
// intent and stays open until the model closes.

/** Build: shows the authoring tools and opens the active model's document. Enabled once a model is active. */
export function readyToEdit(page: Page) {
  return button(page.getByRole('toolbar', { name: 'Tools' }), 'Build')
}

/** The ledger status exists once the active model has an edit document. */
export function editingStarted(page: Page) {
  return ledgerStatus(page)
}

/** The first edit intent: turn Build on (if it is off) and wait for the document. */
export async function startEditing(page: Page) {
  await openBuild(page)
  await editingStarted(page).waitFor({ state: 'attached' })
}

export function exportDialog(page: Page) {
  return page.getByRole('dialog', { name: 'Export IFC' })
}

/** Export IFC… to a browser download: wait for the validation check, confirm,
 * and resolve with the download once the receipt shows. `incomplete` ticks
 * "Export without a complete check" for a spec that expects the check to stop short. */
export async function exportIfc(page: Page, { incomplete = false } = {}) {
  await (await fileMenu(page, 'Export IFC…')).click()
  const dialog = exportDialog(page)
  await dialog.getByRole('radio', { name: 'Browser download' }).check()
  await dialog.locator('.export-check:not(.pending)').waitFor()
  if (incomplete) await dialog.getByRole('checkbox', { name: /^Export without a complete check/ }).check()
  const download = page.waitForEvent('download')
  await dialog.locator('[data-export-action="export"]').click()
  await dialog.getByRole('region', { name: 'Export receipt' }).waitFor()
  return download
}

/** The receipt's Mark as saved, then Close once it reads Saved. */
export async function markSaved(page: Page) {
  const dialog = exportDialog(page)
  await button(dialog, 'Mark as saved').click()
  await dialog.getByRole('region', { name: 'Export receipt' }).getByRole('status').filter({ hasText: /^Saved$/ }).waitFor()
  await button(dialog, 'Close').click()
  await page.locator('#ledger-status[data-unsaved="0"]').waitFor({ state: 'attached' })
}

/**
 * Undo or Redo, named for the edit it acts on, in the Changes tab's header.
 * Opens Changes, runs `check` (default: click), and returns to the tab that
 * was open.
 */
export async function historyAction(page: Page, action: 'Undo' | 'Redo', edit: string, check: (control: Locator) => Promise<unknown> = control => control.click()) {
  const open = await page.locator('.tb-tab[aria-expanded="true"]').getAttribute('data-tab').catch(() => null) as Tab | null
  await openTab(page, 'changes')
  await check(button(page.locator('.changes-head'), `${action}: ${edit}`))
  if (open === 'changes') return
  if (open) await openTab(page, open)
  else await page.locator('.tb-tab[data-tab="changes"]').click()
}

export function importGeometry(page: Page) {
  return buildAction(page, 'Import geometry…')
}

export function replaceGeometry(page: Page) {
  return inspectorAction(page, 'Replace geometry…')
}

/** While an import is open, its form is the inspector's content. */
export function importForm(page: Page) {
  return page.getByRole('region', { name: 'Import geometry' })
}

export function ledgerStatus(page: Page) {
  return page.locator('#ledger-status')
}

export async function revision(page: Page) {
  return Number(await ledgerStatus(page).getAttribute('data-revision'))
}

export function modelElements(scope: Page | Locator) {
  return scope.getByRole('tree', { name: 'Model elements' })
}

/** Types into the Model tab's Find field, then leaves it, so keys go back to the page. An empty query shows the whole tree. */
export async function findInTree(page: Page, query: string) {
  await openTab(page, 'model')
  const find = modelPanel(page).getByRole('textbox', { name: 'Find element' })
  await find.fill(query)
  await find.blur()
}

const literal = (name: string) => name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')

/** An element or room row, by name and optional `#id`. */
export function treeRow(page: Page, name: string | RegExp, id?: number) {
  const tree = modelElements(modelPanel(page))
  if (typeof name !== 'string') return tree.getByRole('treeitem', { name })
  if (id !== undefined) return tree.getByRole('treeitem', { name: `${name} #${id}`, exact: true })
  return tree.getByRole('treeitem', { name: new RegExp(`^${literal(name)} #\\d+$`) })
}

/** Finds an element's row: when no open group shows it, types its name into Find. */
export async function treeElement(page: Page, name: string, id?: number) {
  await openTab(page, 'model')
  const row = treeRow(page, name, id)
  if (!await row.first().isVisible()) await findInTree(page, id === undefined ? name : `${name} #${id}`)
  return row
}

/** A room's row (name, then its area), found through Find. */
export async function roomRow(page: Page, name: string) {
  await findInTree(page, name)
  return treeRow(page, new RegExp(`^${literal(name)}`))
}

/** The Model tab's grouping: Storey, Class or Material. */
export async function groupTree(page: Page, grouping: 'Storey' | 'Class' | 'Material') {
  await findInTree(page, '')
  await button(modelPanel(page).getByRole('group', { name: 'Group by' }), grouping).click()
}

/** A group row (storey, class or material) by its exact name. */
export function treeGroup(page: Page, name: string) {
  return modelElements(modelPanel(page)).getByRole('treeitem', { name, exact: true })
}

export function openClash(page: Page) {
  return openCheck(page, 'clash')
}

export function clashPanel(page: Page) {
  return page.getByRole('complementary', { name: 'Clash detection' })
}

export function runClash(page: Page) {
  return button(clashPanel(page), 'Run').click()
}

export function focusClash(page: Page, name: RegExp) {
  return button(clashPanel(page), name)
}

/** The result rows of the open clash test (spec 6.7), with `data-status` and `aria-current`. */
export function clashRows(page: Page, status?: 'new' | 'active' | 'resolved') {
  return clashPanel(page).getByRole('list', { name: 'Clash results' }).locator(status ? `.rrow[data-status="${status}"]` : '.rrow')
}

/** The open clash count of one kind, from the Kind select's option (`Hard 1`). */
export function clashKindCount(page: Page, kind: 'hard' | 'clearance') {
  return clashPanel(page).getByRole('combobox', { name: 'Kind' }).locator(`option[value="${kind}"]`)
}

/** The stale line above the results: `STALE · reason`, with Re-run. */
export function clashStale(page: Page) {
  return clashPanel(page).getByRole('status').filter({ hasText: /^Stale · / })
}

/** The setup form, opened from the setup line when it is collapsed. */
export async function clashSetup(page: Page) {
  const line = clashPanel(page).locator('.clash-setup')
  if (await line.getAttribute('aria-expanded') !== 'true') await line.click()
  return clashPanel(page).getByRole('form', { name: 'Clash test setup' })
}

/** The stepper (spec 3.8): the context bar while a clash is focused. */
export function clashStepper(page: Page) {
  return page.getByRole('group', { name: 'Result stepper' })
}

/** The stepper's Edit A: selects element A and opens its properties. */
export function editClashElement(page: Page) {
  return button(clashStepper(page), 'Edit A')
}

/** The status block's re-check message after an edit (spec 6.5): a status, never an alert. */
export function recheckStatus(page: Page) {
  return page.locator('.status-block[data-recheck]')
}

/** Ends the clash check (⋯ ▸ End this check) and returns to the Model tab. */
export async function closeClash(page: Page) {
  await button(clashPanel(page), 'Clash test actions').click()
  await page.getByRole('menuitem', { name: 'End this check' }).click()
  await openTab(page, 'model')
}

export function openIds(page: Page) {
  return openCheck(page, 'ids')
}

export function idsPanel(page: Page) {
  return page.getByRole('complementary', { name: 'IDS checks' })
}

export function loadIds(page: Page, file: Files) {
  return idsPanel(page).getByLabel('IDS file').setInputFiles(file)
}

/** The drill-in's Run button, once a report exists (the stale notice has its own). */
export function rerunIds(page: Page) {
  return idsPanel(page).locator('.drill-ctl').getByRole('button', { name: 'Re-run', exact: true })
}

/** A specification's row in the IDS results; its `data-status` is the specification's status. */
export function idsSpec(page: Page, name: string) {
  return idsPanel(page).locator('.rrow', { has: page.getByRole('button', { name, exact: true }) })
}

/** The verdict line: `FAIL · 1 of 2 specifications`. */
export function idsVerdict(page: Page) {
  return idsPanel(page).locator('.check-summary .verdict')
}

/** A drill-in's ⋯ menu item, such as End this check. */
async function drillAction(page: Page, menu: string | RegExp, item: string) {
  await page.locator('.sheet-nav .drill-ctl').getByRole('button', { name: menu }).click()
  await page.getByRole('menuitem', { name: item, exact: true }).click()
}

/** Ends the IDS check (⋯ ▸ End this check) and returns to the Model tab. */
export async function closeIds(page: Page) {
  await drillAction(page, 'IDS actions', 'End this check')
  await openTab(page, 'model')
}

export function openBcf(page: Page) {
  return openCheck(page, 'topics')
}

/** Ends the Topics check (⋯ ▸ End this check) and returns to the Model tab. */
export async function closeBcf(page: Page) {
  await drillAction(page, /^Topics? actions$/, 'End this check')
  await openTab(page, 'model')
}

export function importBcf(page: Page, file: Files) {
  return page.getByLabel('Import BCF archive').setInputFiles(file)
}

/** Opens a topic from the Topics list. */
export function openTopic(page: Page, title: string) {
  return page.getByRole('button', { name: `Open topic ${title}` }).click()
}

/** An item of the open topic's ⋯ menu, such as Colour selection…. */
export function topicAction(page: Page, item: 'Colour selection…' | 'End this check') {
  return drillAction(page, 'Topic actions', item)
}

export function viewpoint(page: Page, index: number) {
  return page.getByRole('button', { name: `Restore viewpoint ${index}` })
}

/** The Changes tab's body: header, Before and After, results and footer. */
export function changesTab(page: Page) {
  return page.locator('#navigator-sheet[data-tab="changes"]')
}

/** Picks Before or After by its option's text (`Mill Studio.ifc · As opened`); a complete pair runs by itself. */
export async function pickEnd(page: Page, end: 'Before' | 'After', option: string) {
  await openTab(page, 'changes')
  await changesTab(page).getByLabel(`${end} revision`).selectOption({ label: option })
}

/** The option Before or After shows. */
export function chosenEnd(page: Page, end: 'Before' | 'After') {
  return changesTab(page).getByLabel(`${end} revision`).locator('option:checked')
}

/** Options ▸ Keep current: names the active model's edits as a point to compare against. */
export async function keepCurrent(page: Page, name: string) {
  await openTab(page, 'changes')
  const tab = changesTab(page)
  const options = button(tab, 'Options')
  if (await options.getAttribute('aria-expanded') !== 'true') await options.click()
  const group = tab.getByRole('group', { name: 'Compare options' })
  await group.getByRole('textbox', { name: 'Point name' }).fill(name)
  await button(group, 'Keep current').click()
  await expect(group.getByRole('status')).toHaveText(`Kept “${name}”. Choose it as Before or After.`)
  await options.click()
}

/** Fields (the ledger), Products or Records: Fields only on Last save or As opened → Now. */
export function viewSwitch(page: Page) {
  return changesTab(page).getByRole('group', { name: 'Show' })
}

export function showView(page: Page, name: 'Fields' | 'Products' | 'Records') {
  return button(viewSwitch(page), name).click()
}

/** The Changes tab's result rows (ledger fields, products or records), optionally by status. */
export function changeRows(page: Page, status?: 'added' | 'removed' | 'changed' | 'unresolved' | 'structure') {
  return changesTab(page).locator(`.results > .rrow${status ? `[data-status="${status}"]` : ''}`)
}

/** A8: the Changes lens chip's × ends a comparison; the tab returns to the ledger. */
export async function endComparison(page: Page) {
  await removeViewChip(page, 'Lens')
}

/** A tool in the toolbar: Select, Measure, Section, Walk or Build. */
export function tool(page: Page, name: 'Select' | 'Measure' | 'Section' | 'Walk' | 'Build') {
  return button(page.getByRole('toolbar', { name: 'Tools' }), name)
}

export function sectionButton(page: Page) {
  return tool(page, 'Section')
}

/** The Section tool: entering it shows the cut's box; leaving it keeps the cut. */
export function toggleSection(page: Page) {
  return sectionButton(page).click()
}

/** Enters the Section tool, if it is not active, and removes the cut. */
export async function removeSection(page: Page) {
  if (await sectionButton(page).getAttribute('aria-pressed') !== 'true') await sectionButton(page).click()
  await button(contextBar(page), 'Remove cut').click()
}

/** The context bar on the toolbar: the active tool's options, or the selection. */
export function contextBar(page: Page) {
  return page.locator('.ctx')
}

/** Reset view shows only while the view differs from the file; a caller expects a change to reset. */
export async function resetView(page: Page) {
  const reset = button(page, 'Reset view')
  await expect(reset).toBeVisible()
  await reset.click()
}

export function isolate(page: Page) {
  return button(page.getByRole('group', { name: 'Context' }), 'Isolate').click()
}

/** Turns the Build tool on, which shows the authoring tools in the context bar. */
/** The Select tool: leaves Build, Measure and Walk. */
export function chooseSelect(page: Page) {
  return button(page.getByRole('toolbar', { name: 'Tools' }), 'Select').click()
}

export async function openBuild(page: Page) {
  const build = button(page.getByRole('toolbar', { name: 'Tools' }), 'Build')
  if (await build.getAttribute('aria-pressed') !== 'true') await build.click()
}

export function authoringTools(page: Page) {
  return page.getByLabel('Authoring tools')
}

/** Build's elements (spec 6.3), as the Build menu names them. */
export type BuildElement = 'Wall' | 'Wall chain' | 'Door' | 'Window' | 'Slab' | 'Room' | 'Roof' | 'Gable roof' | 'Curtain wall'

/** Picks an element from the Build menu, entering Build first. Select leaves Build for the Select tool. */
export async function buildTool(page: Page, name: BuildElement | 'Select') {
  if (name === 'Select') return tool(page, 'Select').click()
  await openBuild(page)
  const menu = page.getByRole('menu', { name: 'Build' })
  if (!await menu.isVisible()) await readyToEdit(page).click()
  await menu.getByRole('menuitemradio', { name, exact: true }).click()
}

/** Runs one of the Build menu's actions, entering Build first. */
export async function buildAction(page: Page, name: 'Add product…' | 'Import geometry…' | 'Grids…' | 'Levels…') {
  await openBuild(page)
  const menu = page.getByRole('menu', { name: 'Build' })
  if (!await menu.isVisible()) await readyToEdit(page).click()
  await menu.getByRole('menuitem', { name, exact: true }).click()
}

/** The toolbar's Build label names the element being built: `Build · Wall`. */
export function buildLabel(page: Page) {
  return readyToEdit(page)
}

/** The ⋯ cell of the Build bar: the element's settings, and the toggles when the bar is short of room. */
export function toggleToolSettings(page: Page) {
  return button(authoringTools(page), 'Tool settings').click()
}

/** A storey row's Cut plan or Isolate; row actions show on hover. */
export async function storeyAction(page: Page, verb: 'Cut plan' | 'Isolate', storey: string) {
  await findInTree(page, '')
  const byStorey = button(modelPanel(page).getByRole('group', { name: 'Group by' }), 'Storey')
  if (await byStorey.getAttribute('aria-pressed') !== 'true') await byStorey.click()
  const row = treeGroup(page, storey).first()
  await row.hover()
  return row.getByTitle(`${verb} ${storey}`, { exact: true })
}

/** Runs an action inside View ▾, then closes the popover. */
async function inView(page: Page, action: (view: Locator) => Promise<void>) {
  const view = page.getByRole('dialog', { name: 'View' })
  if (!await view.isVisible()) await button(page.getByRole('toolbar', { name: 'Tools' }), 'View').click()
  await action(view)
  await button(page.getByRole('toolbar', { name: 'Tools' }), 'View').click()
  await view.waitFor({ state: 'detached' })
}

/** Opens the view strip's fold, if its chips are folded into `n view changes` (A3). */
async function unfoldViewStrip(page: Page) {
  const fold = page.locator('.view-strip > .chip > .l[aria-expanded="false"]')
  if (await fold.isVisible()) await fold.click()
}

/** The view strip's chips as `Label value` (`Lens Class`, `Hidden 3`, `Ghost`), folded or not. */
export async function viewChips(page: Page) {
  await unfoldViewStrip(page)
  return page.locator('.view-strip > .chip:has(.x), .view-strip-pop > .chip').evaluateAll(chips =>
    chips.map(chip => [...chip.querySelectorAll('.l > span')].map(span => span.textContent).join(' ')))
}

/** A chip's ×: removes only that change. */
export async function removeViewChip(page: Page, label: 'Lens' | 'Isolated' | 'Hidden' | 'Ghost' | 'Section' | 'Storey' | 'Rooms' | 'Explode') {
  await unfoldViewStrip(page)
  await button(page.getByRole('group', { name: 'View changes' }), `Remove ${label.toLowerCase()}`).click()
}

/** Section ▸ Fit to selection crops to the selected grids and levels (spec A6). */
export async function cropToDatums(page: Page) {
  if (await sectionButton(page).getAttribute('aria-pressed') !== 'true') await sectionButton(page).click()
  await button(contextBar(page), 'Fit to selection').click()
}

const LENS_LABELS = { original: 'As authored', class: 'Class', material: 'Material' } as const

export function setColour(page: Page, mode: keyof typeof LENS_LABELS) {
  return inView(page, view => view.getByRole('radio', { name: LENS_LABELS[mode] }).check())
}

export function setGeometry(page: Page, mode: 'Building' | 'Rooms') {
  return inView(page, view => button(view.getByRole('group', { name: 'Geometry' }), mode).click())
}

/** Display modes are in View ▸ Display. */
export function setDisplay(page: Page, name: 'Outline' | 'Shaded' | 'Toon') {
  return inView(page, view => button(view.getByRole('group', { name: 'Display' }), name).click())
}

export function cameraProjection(page: Page) {
  return page.getByRole('main', { name: 'Model viewport' })
}

export function setCameraProjection(page: Page, projection: 'perspective' | 'orthographic') {
  return inView(page, view => button(view.getByRole('group', { name: 'Camera projection' }), projection === 'orthographic' ? 'Orthographic' : 'Perspective').click())
}

/** The viewport, carrying the display mode it renders as `data-display-mode`. */
export function displayMode(page: Page) {
  return page.getByRole('main', { name: 'Model viewport' })
}

/** The status block's notice that Outline fell back to Shaded. */
export function outlineFallback(page: Page) {
  return page.locator('[data-outline-fallback]')
}

// Busy-waits inside every animation frame, so each frame misses the budget.
export function slowFrames(page: Page, ms = 60) {
  return page.evaluate(ms => {
    const request = window.requestAnimationFrame.bind(window)
    window.requestAnimationFrame = callback => request(time => {
      const until = performance.now() + ms
      while (performance.now() < until) { /* a slow frame */ }
      callback(time)
    })
  }, ms)
}

// A fast GPU on SwiftShader: a frame the previous frame asked for reports
// 16.7 ms after it. Frames woken by an event or a timer keep their real time.
export function fastFrames(page: Page) {
  return page.evaluate(() => {
    const request = window.requestAnimationFrame.bind(window)
    let running: number | null = null
    window.requestAnimationFrame = callback => {
      const parent = running
      return request(time => {
        running = parent === null ? time : parent + 1000 / 60
        try { callback(running) } finally { running = null }
      })
    }
  })
}

// Orbits with the right button held until `until` holds or the steps run out.
export async function orbit(page: Page, until: () => Promise<boolean>, maxSteps = 120) {
  const box = await page.getByRole('main', { name: 'Model viewport' }).locator('canvas').first().boundingBox()
  if (!box) throw new Error('Model viewport is missing')
  const x = box.x + box.width / 2, y = box.y + box.height / 2
  await page.mouse.move(x, y)
  await page.mouse.down({ button: 'right' })
  try {
    for (let step = 0; step < maxSteps && !await until(); step++) {
      await page.mouse.move(x + 120 * Math.sin(step / 8), y + 30 * Math.cos(step / 8))
      await page.waitForTimeout(16)
    }
  } finally {
    await page.mouse.up({ button: 'right' })
  }
}

/** ⋯ Delete in the inspector, under the Select tool, then the plan dialog's confirm. */
export async function deleteSelected(page: Page, confirmation: string | RegExp = /^Delete \d+ products?$/) {
  await chooseSelect(page)
  await inspectorAction(page, 'Delete')
  await button(page.getByRole('dialog'), confirmation).click()
}

/** The file cell: Export 2D plan… is in its menu, and focus returns to it. */
export function planButton(page: Page) {
  return page.locator('.tb-name')
}

export async function exportPlan(page: Page) {
  await (await fileMenu(page, 'Export 2D plan…')).click()
}
