import * as ui from './ui'
import { readFileSync } from 'node:fs'
import { createSlopIfc } from '@aectooling/slopifc-wasm'
import type { Page } from '@playwright/test'
import type { Mesh } from 'three'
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

test('authors a snapped shell, lifts its level and reopens the STEP file', async ({ page }) => {
  test.setTimeout(240_000)
  page.setDefaultTimeout(15_000)
  const errors: string[] = []
  page.on('pageerror', e => errors.push(e.message))
  page.on('console', m => { if (m.type() === 'error') errors.push(m.text()) })
  await observeAuthoringScenes(page)
  await ui.openViewer(page)
  const properties = ui.propertiesPanel(page)
  const button = (name: string) => page.getByRole('button', { name, exact: true })
  await ui.removeModel(page, ui.SAMPLE)
  await ui.newIfc(page, 'Shell')
  const bar = ui.authoringTools(page)
  const move = async (p: Point, h = 0) => {
    const at = await pixel(page,p,h)
    await page.mouse.move(at.x,at.y)
    return at
  }
  const click = async (p: Point, h = 0) => {
    const at = await move(p,h)
    await page.mouse.click(at.x,at.y)
  }
  const element = (name: string) => ui.treeElement(page, name)
  const ready = async (revision: number) => {
    await expect(ui.ledgerStatus(page)).toHaveAttribute('data-revision', String(revision))
    await expect(page.locator('[data-mesh-status]')).toContainText('Current')
    await expect(ui.ledgerStatus(page)).toHaveAttribute('data-busy','false')
    await expect(page.getByRole('alert')).toHaveCount(0)
  }
  await expect(bar).toContainText('Ground floor')
  // Cut plan works on an empty storey.
  const level = await ui.storeyAction(page, 'Cut plan', 'Ground floor')
  await level.click()
  await expect(level).toHaveAttribute('aria-pressed', 'true')
  await expect.poll(() => ui.viewChips(page)).toContain('Storey Ground floor')
  await level.click()
  await expect.poll(() => ui.viewChips(page)).not.toContain('Storey Ground floor')
  // The level's tag selects its datum, sized to the new model's site.
  const tag = page.getByTitle('Level Ground floor · 0.00 m')
  await tag.click()
  // The first storey's workplane, named while the Build bar still shows its storey list.
  const storey = await bar.getByLabel('Active storey').locator('option').first().getAttribute('value')
  const datum = () => page.evaluate(storey => {
    const scene = window.authoringScenes.find(s => s.__r3f?.root)!
    const plane = scene.getObjectByProperty('name', 'Level datum #'+storey) as Mesh | undefined
    const box = plane?.geometry.boundingBox
    return box ? [box.max.x-box.min.x,box.max.z-box.min.z,box.min.y].map(n => Number(n.toFixed(2))) : null
  }, storey)
  await expect.poll(datum).toEqual([12,12,.02])
  await tag.click()
  await ui.buildAction(page, 'Grids…')
  await button('Create grid').click()
  await ready(1)
  await ui.buildTool(page, 'Wall chain')
  await move([-3.96,-3.96])
  await expect(bar.locator('output')).toContainText('A / 1')
  await click([-3.96,-3.96])
  await click([3.96,-3.96]); await ready(2)
  // The second chain segment also joins the first one's end (one undo step, two revisions).
  await click([3.96,3.96]); await ready(4)
  await expect(await element('Wall')).toHaveCount(2)
  const opening = async (door: boolean, x: number, revision: number) => {
    if (door) await ui.buildTool(page, 'Door')
    else await ui.buildTool(page, 'Window')
    await move([x,-4],1)
    await expect(bar.locator('output')).toContainText(/Wall #\d+ · Offset/)
    await page.keyboard.type(door ? '5' : '1')
    await page.keyboard.press('Enter')
    await ready(revision)
  }
  await opening(false,-2,5)
  await opening(true,1.5,6)
  const polygon = async (points: Point[], revision: number) => {
    for (const p of points) await click(p)
    await move(points[0])
    await expect(bar.locator('output')).toContainText('Close polygon')
    await click(points[0]); await ready(revision)
  }
  await ui.buildTool(page, 'Slab')
  await polygon([[-4,-4],[4,-4],[4,4],[-4,4]],7)
  await ui.buildTool(page, 'Select')
  await (await element('Slab')).click()
  await properties.getByRole('button', { name: 'Add void', exact: true }).click()
  await polygon([[-3,1],[-2,1],[-2,2],[-3,2]],8)
  await ui.buildTool(page, 'Room')
  await bar.getByRole('button',{name:'Sketch outline'}).click()
  await ui.toggleToolSettings(page)
  await bar.getByLabel('Name',{exact:true}).fill('101')
  await bar.getByLabel('Long name').fill('Studio')
  await ui.toggleToolSettings(page)
  await polygon([[-2,-2],[1,-2],[1,0],[-2,0]],9)
  await expect(await ui.roomRow(page, '101 · Studio')).toContainText('6.0 m²')
  await ui.buildTool(page, 'Roof')
  await ui.toggleToolSettings(page)
  await bar.getByLabel('Pitch (°)').fill('12')
  await ui.toggleToolSettings(page)
  await polygon([[-4,-4],[4,-4],[4,4],[-4,4]],10)
  await ui.buildTool(page, 'Curtain wall')
  await click([-2,-5]); await click([2,-5]); await ready(11)
  await ui.buildTool(page, 'Select')
  const isolateLevel = async () => {
    const isolate = await ui.storeyAction(page, 'Isolate', 'Ground floor')
    if (await isolate.getAttribute('aria-pressed') !== 'true') await isolate.click()
    await expect(isolate).toHaveAttribute('aria-pressed','true')
  }
  await isolateLevel()
  const inspectChild = async (x: number, z: number, name: string) => {
    await isolateLevel()
    await click([x,-5],z)
    await expect((await element(name)).and(page.locator('[aria-selected=true]'))).toHaveCount(1)
    await expect(page.getByLabel('Shell geometry')).toContainText('Curtain wall #')
  }
  await inspectChild(-1,.7,'Panel')
  await inspectChild(0,1,'Mullion')
  await isolateLevel()
  await ui.buildAction(page, 'Levels…')
  const dialog = page.getByRole('dialog',{name:'Manage levels'})
  await dialog.getByRole('combobox').selectOption({label:'Ground floor'})
  await dialog.getByLabel('Elevation (m)').fill('1.5')
  await dialog.getByRole('button',{name:'Update level'}).click()
  await ready(12)
  // The level's datum, selected by its tag, moves with the level.
  const groundDatum = async () => {
    const tag = page.locator('.datum-tag[title^="Level Ground floor ·"]')
    if (await tag.getAttribute('aria-pressed') !== 'true') await tag.click()
    return (await datum())?.[2]
  }
  await expect.poll(groundDatum).toBe(1.52)
  await inspectChild(-1,3.8,'Panel')
  await isolateLevel()
  // Group by Class turns on the Class lens; its swatches show on the class rows.
  await ui.groupTree(page, 'Class')
  await expect.poll(() => ui.viewChips(page)).toContain('Lens Class')
  for (const c of ['IfcSlab','IfcDoor','IfcSpace','IfcRoof','IfcMember','IfcPlate']) {
    await expect(ui.treeGroup(page, c).locator('.swatch')).toBeVisible()
  }
  await ui.groupTree(page, 'Storey')
  await ui.historyAction(page, 'Undo', 'Update level'); await ready(13)
  await expect.poll(groundDatum).toBe(.02)
  await ui.historyAction(page, 'Redo', 'Update level'); await ready(14)
  const downloading = await ui.exportIfc(page)
  const bytes = readFileSync((await downloading.path())!)
  const runtime = await createSlopIfc({wasmBinary:readFileSync(new URL('../../../packages/wasm/dist/slopifc.wasm',import.meta.url))})
  const reopened = await runtime.open(bytes)
  try {
    const ids = (type: string) => [...reopened.getEntities().byType(type)].map(e => e.getExpressID())
    const edit = reopened.edit
    expect(edit.recognizeStorey(ids('IFCBUILDINGSTOREY')[0]).elevation).toBe(1.5)
    expect(edit.recognizeGrid(ids('IFCGRID')[0]).uAxes.map(a => a.tag)).toEqual(['A','B'])
    const walls = ids('IFCWALL').map(id => edit.recognizeWall(id))
    expect(walls.map(w => [w.startLocal,w.endLocal])).toEqual([[[-4,-4],[4,-4]],[[4,-4],[4,4]]])
    const door = edit.recognizeHostedDoor(ids('IFCDOOR')[0]), win = edit.recognizeHostedWindow(ids('IFCWINDOW')[0])
    expect(door).toMatchObject({ wallId:win.wallId, offsetAlongWall:5, sillHeight:0, width:.9, height:2.1 })
    expect(win).toMatchObject({ offsetAlongWall:1, width:1.2, height:1.4, sillHeight:.9 })
    expect(walls[0].openingIds).toEqual(expect.arrayContaining([win.openingId,door.openingId]))
    const slab = edit.recognizeSlab(ids('IFCSLAB')[0])
    expect(slab).toMatchObject({ baseZ:-.2, thickness:.2, outline:expect.arrayContaining([[-4,-4],[4,-4],[4,4],[-4,4]]) })
    expect(slab.voids).toEqual([expect.arrayContaining([[-3,1],[-2,1],[-2,2],[-3,2]])])
    expect(edit.recognizeSpace(ids('IFCSPACE')[0])).toMatchObject({name:'101',longName:'Studio',height:3})
    expect(edit.recognizeRoof(ids('IFCROOF')[0]).pitchRadians).toBeCloseTo(Math.PI/15,9)
    const curtain = edit.recognizeCurtainWall(ids('IFCPLATE')[0])
    expect(curtain).toMatchObject({columns:2,rows:2,height:3,startLocal:[-2,-5],endLocal:[2,-5]})
    expect(curtain.memberIds).toHaveLength(9)
    expect(curtain.plateIds).toHaveLength(4)
  } finally { reopened.close() }
  await ui.markSaved(page)
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-unsaved','0')
  await ui.removeModel(page, 'Shell.ifc')
  await ui.openIfc(page, {name:'Reopened.ifc',mimeType:'application/octet-stream',buffer:bytes})
  await expect(await ui.roomRow(page, '101 · Studio')).toContainText('6.0 m²')
  // The reopened workspace rebases its viewer datum against the slab underside.
  // The storey's parametric inspector reports the IFC building-local elevation.
  await ui.startEditing(page)
  await ui.buildAction(page, 'Levels…')
  await dialog.getByRole('combobox').selectOption({label:'Ground floor'})
  await expect(dialog.getByLabel('Elevation (m)')).toHaveValue('1.5')
  await button('Cancel').click()
  const inspector = page.getByLabel('Shell geometry')
  await (await ui.roomRow(page, '101 · Studio')).click()
  await inspector.getByLabel('Long name').fill('Workshop')
  await inspector.getByRole('button', {name:'Apply geometry'}).click()
  await ready(1)
  await expect(await ui.roomRow(page, '101 · Workshop')).toContainText('6.0 m²')
  await (await element('Grid')).click()
  await properties.getByRole('button', { name: 'Edit grid', exact: true }).click()
  const gridDialog = page.getByRole('dialog', {name:'Manage grids'})
  await gridDialog.getByLabel('U tag 1').fill('West')
  await gridDialog.getByRole('button', {name:'Remove V axis 2'}).click()
  await gridDialog.getByRole('button', {name:'Add U axis'}).click()
  await gridDialog.getByRole('button', {name:'Update grid'}).click()
  await ready(2)
  await properties.getByRole('button', { name: 'Edit grid', exact: true }).click()
  await expect(gridDialog.getByLabel('U tag 1')).toHaveValue('West')
  await expect(gridDialog.locator('[data-axis=U]')).toHaveCount(3)
  await expect(gridDialog.locator('[data-axis=V]')).toHaveCount(1)
  await button('Cancel').click()
  await ui.buildAction(page, 'Levels…')
  await dialog.getByLabel('Name',{exact:true}).fill('Upper floor')
  await dialog.getByRole('button', {name:'Create level'}).click()
  await ready(3)
  await expect(bar.getByLabel('Active storey').locator('option')).toHaveText(['Ground floor','Upper floor'])
  await (await element('Door')).click()
  await ui.editField(page.getByLabel('Parametric geometry'), 'Height', '2.2')
  await ready(4)
  await ui.historyAction(page, 'Undo', 'Update door', control => expect(control).toBeEnabled())
  await (await element('Roof')).click()
  await inspector.getByLabel('Pitch (°)').fill('0')
  await inspector.getByRole('button',{name:'Apply geometry'}).click()
  await ready(5)
  await expect(inspector.getByLabel('Pitch (°)')).toHaveValue('0')
  await (await element('Panel')).first().click()
  await inspector.getByLabel('Columns').fill('3')
  await inspector.getByRole('button',{name:'Apply geometry'}).click()
  await ready(6)
  await expect(await element('Panel')).toHaveCount(6)
  expect(errors).toEqual([])
})
