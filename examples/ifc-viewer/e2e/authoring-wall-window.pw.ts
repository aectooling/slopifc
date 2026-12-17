import * as ui from './ui'
import { readFileSync } from 'node:fs'
import { createSlopIfc } from '@aectooling/slopifc-wasm'
import type { Page } from '@playwright/test'
import { observeAuthoringScenes } from './authoring-scene'
import { expect, test } from './corpus-fixture'

const seed = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url), 'utf8')
const fixture = seed.replace("#12=IFCLOCALPLACEMENT($,#7)", "#12=IFCLOCALPLACEMENT($,#22)")
  .replace("#16=IFCLOCALPLACEMENT(#14,#7)", "#16=IFCLOCALPLACEMENT(#14,#25)").replace("'Ground'", "'Upper floor'")
  .replace(/ENDSEC;\s*END-ISO/, `#21=IFCCARTESIANPOINT((120000.,-45000.,0.));
#22=IFCAXIS2PLACEMENT3D(#21,$,$);
#23=IFCCARTESIANPOINT((0.,0.,3500.));
#24=IFCDIRECTION((0.8660254037844386,0.5,0.));
#25=IFCAXIS2PLACEMENT3D(#23,#27,#24);
#26=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,8000.,6000.);
#27=IFCDIRECTION((0.,0.,1.));
#28=IFCEXTRUDEDAREASOLID(#26,#7,#27,100.);
#29=IFCSHAPEREPRESENTATION(#9,'Body','SweptSolid',(#28));
#30=IFCPRODUCTDEFINITIONSHAPE($,$,(#29));
#31=IFCSLAB('3t0PFb5fT24xHq4hB8b0C0',$,'Reference slab',$,$,#16,#30,$,.FLOOR.);
#32=IFCRELCONTAINEDINSPATIALSTRUCTURE('2U0oF1wNT4JAc2nDVNnrpA',$,$,$,(#31),#17);
ENDSEC;
END-ISO`)

// Observe the real camera to turn known fixture coordinates into CSS pixels.
// Every edit still enters through a native pointer or keyboard event.
async function screen(page: Page, x: number, z: number, grip?: string) {
  return page.evaluate(({ x, z, grip }) => {
    const scene = window.authoringScenes.find(s => s.__r3f?.root)
    if (!scene) throw new Error('Missing viewport scene')
    const p = scene.position.clone().set(x * Math.cos(Math.PI/6), z, -x / 2)
    if (grip) {
      const handle = scene.getObjectByName('Authoring ' + grip + ' grip')
      if (!handle) throw new Error('Missing ' + grip + ' grip')
      handle.getWorldPosition(p)
      p.y += z
    }
    p.project(scene.__r3f!.root.getState().camera)
    const r = document.querySelector('canvas')!.getBoundingClientRect()
    return { x: r.left + (1+p.x)*r.width/2, y:r.top+(1-p.y)*r.height/2 }
  }, { x,z,grip })
}

test('draws and edits a hosted window on a rotated millimetre storey', async ({ page }) => {
  test.setTimeout(180_000)
  page.setDefaultTimeout(15_000)
  const errors: string[] = []
  page.on('pageerror', e => errors.push(e.message))
  page.on('console', m => { if (m.type() === 'error') errors.push(m.text()) })
  await observeAuthoringScenes(page)
  await ui.openViewer(page)
  await ui.removeModel(page, ui.SAMPLE)
  const load = async (buffer: Buffer) => {
    await ui.openIfc(page, { name:'upper.ifc', mimeType:'application/octet-stream', buffer })
    await ui.modelLoaded(page, 'upper.ifc').waitFor()
    await ui.startEditing(page)
  }
  await load(Buffer.from(fixture))
  const bar = ui.authoringTools(page)
  const element = (name: string) => ui.treeElement(page, name)
  const sceneStatus = page.locator('[data-mesh-status]')
  const revision = async (n: number) => {
    await expect(ui.ledgerStatus(page)).toHaveAttribute('data-revision', String(n))
    await expect(ui.ledgerStatus(page)).toHaveAttribute('data-busy', 'false')
    await expect(sceneStatus).toContainText('Current')
    await expect(page.getByRole('alert')).toHaveCount(0)
  }
  await expect(bar).toContainText('Upper floor')
  await ui.buildTool(page, 'Wall')
  await expect(bar).toContainText('mm')
  const free = await screen(page,-1,0)
  await page.mouse.move(free.x,free.y)
  await page.mouse.down()
  await page.mouse.move(free.x+12,free.y)
  await page.mouse.move(free.x,free.y)
  await page.mouse.up()
  await page.keyboard.down('Meta'); await page.keyboard.down('Shift')
  await page.mouse.click(free.x,free.y)
  await page.keyboard.up('Shift'); await page.keyboard.up('Meta')
  await expect(bar.locator('.typed-cell')).toHaveCount(0)
  // Native click coordinates are rounded to CSS pixels. Independently unproject
  // the delivered click with the camera at that instant, including any damping.
  await page.evaluate(() => {
    const canvas = document.querySelector('canvas')!
    document.addEventListener('click', event => {
      const r = canvas.getBoundingClientRect()
      const scene = window.authoringScenes.find(s => s.__r3f?.root)!
      const cam = scene.__r3f!.root.getState().camera
      const near = scene.position.clone().set(2*(event.clientX-r.left)/r.width-1, 1-2*(event.clientY-r.top)/r.height,-1).unproject(cam)
      const far = scene.position.clone().set(2*(event.clientX-r.left)/r.width-1, 1-2*(event.clientY-r.top)/r.height,1).unproject(cam)
      const world = near.clone().lerp(far, -near.y/(far.y-near.y))
      window.startLocal = [1000*(world.x*Math.cos(Math.PI/6)-world.z*.5), -1000*(world.x*.5+world.z*Math.cos(Math.PI/6))]
    }, {capture:true, once:true})
  })
  const start = await screen(page,-2,0), end = await screen(page,2,0)
  await page.mouse.click(start.x,start.y); await page.mouse.move(end.x,end.y)
  // Toggle snap without moving the pointer.
  await page.mouse.move(end.x+12,end.y+19)
  await expect(bar.locator('output')).toContainText('°')
  const snapped = / · -?(?:0|45|90|135|180)°$/
  await expect(bar.locator('output')).not.toHaveText(snapped)
  await page.keyboard.down('Shift')
  await expect(bar.locator('output')).toHaveText(snapped)
  await page.keyboard.up('Shift')
  await expect(bar.locator('output')).not.toHaveText(snapped)
  await page.mouse.move(end.x,end.y)
  await page.keyboard.type('0'); await page.keyboard.press('Tab')
  await expect(bar.locator('.typed')).toHaveText('0')
  await expect(bar.locator('.typed-cell')).toContainText('Length')
  // Esc reverts the typed value (ladder step 2); the wall stays half-drawn.
  await page.keyboard.press('Escape')
  await page.keyboard.type('4000'); await page.keyboard.press('Tab')
  await expect(bar.locator('.typed-cell')).toContainText('Locked length 4000')
  await page.keyboard.press('Escape')
  await expect(bar.locator('.typed-cell')).not.toContainText('Locked')
  await page.keyboard.press('Shift+Tab')
  await page.keyboard.type('4000'); await page.keyboard.press('Enter')
  await revision(1)
  await expect(sceneStatus).toContainText('2 meshes')
  await expect(await element('Wall')).toBeVisible()
  await expect(ui.buildLabel(page)).toContainText('Build · Wall')
  // With nothing drawn, Esc leaves Build for Select.
  await page.keyboard.press('Escape')
  await expect(ui.tool(page, 'Select')).toHaveAttribute('aria-pressed','true')
  await ui.buildTool(page, 'Window')
  const host = await screen(page,0,1)
  await page.mouse.move(host.x,host.y)
  await expect(bar.locator('output')).toContainText(/Wall #\d+ · Offset.*mm/)
  await page.keyboard.type('1200'); await page.keyboard.press('Enter')
  await revision(2)
  await expect(await element('Wall')).toBeVisible()
  await ui.historyAction(page, 'Undo', 'Place window', control => expect(control).toBeEnabled())
  await page.keyboard.press('Escape')
  await (await element('Window')).click()
  const panel = page.getByLabel('Parametric geometry')
  await ui.editField(panel, 'Width', '1500')
  await revision(3)
  const crop = ui.sectionButton(page)
  await ui.toggleSection(page)
  await expect(crop).toHaveAttribute('aria-pressed','true')
  const hasSection = () => page.evaluate(() => window.authoringScenes.some(s => s.getObjectByProperty('renderOrder', 3)))
  await expect.poll(hasSection).toBe(true)
  await expect.poll(() => page.evaluate(() => window.authoringScenes.some(s => s.getObjectByName('Authoring height grip')))).toBe(true)
  const grip = await screen(page,0,0,'height'), target = await screen(page,0,.18,'height')
  await page.locator('canvas[data-engine]').evaluate(canvas => {
    canvas.setPointerCapture = () => {
      Reflect.deleteProperty(canvas, 'setPointerCapture')
      throw new DOMException('Pointer is no longer active', 'NotFoundError')
    }
  })
  await page.mouse.move(grip.x,grip.y); await page.mouse.down()
  await page.mouse.move(target.x,target.y); await page.mouse.up()
  await revision(3)
  for (const cancel of ['Escape','pointercancel','blur',null]) {
    await page.mouse.move(grip.x,grip.y); await page.mouse.down()
    await page.mouse.move(target.x,target.y,{steps:5})
    await expect(ui.ledgerStatus(page)).toHaveAttribute('data-revision','3')
    // A grip drag in Section reads out in the context bar.
    await expect(ui.contextBar(page).locator('output')).toContainText('Sill')
    if (cancel === 'Escape') await page.keyboard.press('Escape')
    if (cancel === 'blur') await page.evaluate(() => window.dispatchEvent(new Event('blur')))
    if (cancel === 'pointercancel') await page.locator('canvas[data-engine]').dispatchEvent('pointercancel', { pointerId:1 })
    await page.mouse.up()
  }
  await revision(4)
  await expect.poll(hasSection).toBe(true)
  await expect(crop).toHaveAttribute('aria-pressed','true')
  for (let i=0;i<4;i++) { await page.keyboard.press('Control+z'); await revision(5+i) }
  // Find searches every element, open group or not: no match means none left.
  for (const name of ['Window', 'Wall']) {
    await ui.findInTree(page, name)
    await expect(ui.treeRow(page, name)).toHaveCount(0)
  }
  await expect(panel).toHaveCount(0)
  for (let i=0;i<4;i++) { await page.keyboard.press('Control+Shift+z'); await revision(9+i) }
  const saved = await ui.exportIfc(page)
  const bytes = readFileSync((await saved.path())!)
  const text = bytes.toString()
  for (const kind of ['IFCRELFILLSELEMENT','IFCRELVOIDSELEMENT','IFCOPENINGELEMENT']) expect(text).toContain(kind)
  const id = (kind: string) => Number(new RegExp('#(\\d+)\\s*=\\s*'+kind+'\\(','i').exec(text)?.[1])
  const runtime = await createSlopIfc({ wasmBinary:readFileSync(new URL('../../../packages/wasm/dist/slopifc.wasm',import.meta.url)) })
  const reopened = await runtime.open(bytes)
  try {
    const wallId = id('IFCWALL'), wall = reopened.edit.recognizeWall(wallId)
    expect(wall.length).toBeCloseTo(4000,6)
    const startLocal = await page.evaluate(() => window.startLocal!)
    expect(wall.startLocal[0]).toBeCloseTo(startLocal[0],3)
    expect(wall.startLocal[1]).toBeCloseTo(startLocal[1],3)
    expect(reopened.edit.resolveAuthoringContext(wall.storeyId).world.origin).toEqual([120000,-45000,3500])
    const win = reopened.edit.recognizeHostedWindow(id('IFCWINDOW'))
    expect(win).toMatchObject({ width:1500, offsetAlongWall:1200, sillHeight:900, wallId:BigInt(wallId) })
    expect(win.height).toBeGreaterThan(1500)
    expect(wall.openingIds).toEqual([win.openingId])
  } finally { reopened.close() }
  await ui.markSaved(page)
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-unsaved','0')
  await ui.removeModel(page, 'upper.ifc')
  await expect(ui.emptyState(page)).toBeVisible()
  await load(bytes)
  await expect(await element('Window')).toBeVisible()
  await expect(await element('Wall')).toBeVisible()
  await expect(page.getByRole('alert')).toHaveCount(0)
  await (await element('Window')).click()
  const width = panel.getByLabel('Width',{exact:true}), height = panel.getByLabel('Height',{exact:true})
  // Tab applies the open value (no Enter) and moves to the next value, at rest; Enter opens it.
  await width.dblclick(); await expect(width).toBeEditable()
  await width.fill('1300'); await width.press('Tab')
  await revision(1)
  await expect(width).toHaveValue('1300')
  await expect(height).toBeFocused()
  await height.press('Enter'); await height.fill('1450'); await height.press('Enter')
  await revision(2)
  await expect(height).toBeFocused()
  await expect(height).toHaveValue('1450')
  await width.focus()
  await expect(width).toHaveValue('1300')
  expect(errors).toEqual([])
})
