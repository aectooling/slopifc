import * as ui from './ui'
import { expect, test, type Page } from '@playwright/test'
import { readFile } from 'node:fs/promises'
import { createSlopIfc, type IfcRenderData } from '@aectooling/slopifc-wasm'
import { Box3, Matrix4, Vector3 } from 'three'
import { replacements, rotatedStorey, twoMaterialGlb } from './byog-fixtures'

/** The share of pixels that differ clearly between two screenshots of the same region. */
function changedShare(page: Page, left: Buffer, right: Buffer) {
  return page.evaluate(async ([left, right]) => {
    const pixels = async (data: string) => {
      const image = new Image()
      image.src = 'data:image/png;base64,' + data
      await image.decode()
      const canvas = document.createElement('canvas')
      canvas.width = image.width
      canvas.height = image.height
      const context = canvas.getContext('2d')!
      context.drawImage(image, 0, 0)
      return context.getImageData(0, 0, image.width, image.height).data
    }
    const [a, b] = await Promise.all([pixels(left), pixels(right)])
    let changed = 0
    for (let i = 0; i < a.length; i += 4) if (Math.max(Math.abs(a[i] - b[i]), Math.abs(a[i + 1] - b[i + 1]), Math.abs(a[i + 2] - b[i + 2])) > 24) changed++
    return changed / (a.length / 4)
  }, [left.toString('base64'), right.toString('base64')])
}

function recordErrors(page: Page, errors: string[]) {
  page.on('pageerror', error => errors.push(error.message))
  page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()) })
}

function worldMesh(data: IfcRenderData, id: bigint) {
  const box = new Box3(), colors: number[][] = []
  let triangles = 0
  for (let i = 0; i < data.instances.count; i++) {
    if (data.entities.expressIDs[data.instances.entityIndices[i]] !== id) continue
    const g = data.instances.geometryIndices[i], material = data.instances.materialIndices[i]
    const matrix = new Matrix4().fromArray(data.worldFromModel).multiply(new Matrix4().fromArray(data.instances.matrices, 16 * i))
    const start = data.geometries.vertexOffsets[g], count = data.geometries.vertexCounts[g]
    const vertices = data.vertexChunks[data.geometries.vertexChunkIndices[g]]
    for (let j = start; j < start + count; j++) box.expandByPoint(new Vector3().fromArray(vertices, j * data.vertexStride).applyMatrix4(matrix))
    triangles += data.geometries.indexCounts[g] / 3
    colors.push(Array.from(data.materials.rgba.subarray(4 * material, 4 * material + 4)))
  }
  return { bounds: [...box.min.toArray(), ...box.max.toArray()].map(v => Number(v.toFixed(4))), triangles, colors }
}

for (const format of ['obj', 'stl'] as const) {
  test(`place instanced GLB, replace a shared occurrence with ${format.toUpperCase()}, undo, redo and reopen`, async ({ page }) => {
    test.setTimeout(180_000)
    page.setDefaultTimeout(15_000)
    const errors: string[] = []
    recordErrors(page, errors)
    await page.route('**/sample.ifc', route => route.fulfill({ body: rotatedStorey, contentType: 'application/x-step' }))
    await ui.openViewer(page)
    await ui.startEditing(page)
    const ledger = ui.ledgerStatus(page), mesh = page.locator('[data-mesh-status]')
    const atRevision = async (revision: number) => {
      await expect(ledger).toHaveAttribute('data-revision', String(revision))
      await expect(ledger).toHaveAttribute('data-busy', 'false')
      if (revision) await expect(mesh).toContainText('Current')
    }
    const dialog = ui.importForm(page)
    const upload = dialog.getByLabel('Geometry file')
    const shape = twoMaterialGlb()
    await atRevision(0)
    await ui.importGeometry(page)
    await upload.setInputFiles({ name: 'broken.glb', mimeType: 'model/gltf-binary', buffer: Buffer.from('bad') })
    await expect(dialog.getByRole('alert')).toBeVisible()
    await expect(dialog.getByRole('button', { name: 'Place element' })).toBeDisabled()
    await upload.setInputFiles(shape)
    await expect(dialog.getByText('2 parts · 2 instances')).toBeVisible()
    await expect(dialog.getByText('Vertex normals stripped · 1')).toBeVisible()
    await expect(dialog.getByRole('button', { name: 'Place element' })).toBeEnabled()
    const canvas = await page.locator('canvas').first().boundingBox()
    if (!canvas) throw new Error('3D viewport is missing')
    const clip = { x: Math.ceil(canvas.x + canvas.width * 0.20), y: Math.ceil(canvas.y + canvas.height * 0.15), width: Math.floor(canvas.width * 0.48), height: Math.floor(canvas.height * 0.65) }
    const visibleGhost = await page.screenshot({ clip })
    await page.keyboard.press('Escape')
    await expect(dialog).toHaveCount(0)
    await atRevision(0)
    await expect(ledger).toHaveAttribute('data-unsaved', '0')
    expect((await page.screenshot({ clip })).equals(visibleGhost)).toBe(false)

    await ui.importGeometry(page)
    await upload.setInputFiles(shape)
    await dialog.getByLabel('IFC class').selectOption('IfcFurniture')
    await dialog.getByRole('combobox', { name: 'Storey', exact: true }).selectOption('12')
    await dialog.getByLabel('Pivot').selectOption('bottom-center')
    await dialog.getByLabel('X', { exact: true }).fill('250')
    await dialog.getByLabel('Y', { exact: true }).fill('500')
    await dialog.getByLabel('Z', { exact: true }).fill('100')
    await dialog.getByLabel('Yaw (°)').fill('90')
    await dialog.getByRole('button', { name: 'Place element' }).click()
    await expect(dialog).toHaveCount(0)
    await atRevision(1)
    await expect(mesh).toContainText('6 meshes')
    const chair = ui.treeRow(page, 'Stool')
    await expect(await ui.treeElement(page, 'Stool')).toBeVisible()
    // Group by Material lists the imported materials, one element each.
    await ui.groupTree(page, 'Material')
    for (const name of ['Jade', 'Coral']) await expect(ui.treeGroup(page, name).locator('.fig')).toHaveText('1')
    // The plan cut clips the model in 3D, and lifting it restores the same picture.
    const upper = await ui.storeyAction(page, 'Cut plan', 'Upper storey')
    const uncut = await page.screenshot({ clip })
    await upper.click()
    await expect.poll(() => ui.viewChips(page)).toContain('Storey Upper storey')
    await expect.poll(async () => changedShare(page, uncut, await page.screenshot({ clip }))).toBeGreaterThan(0.01)
    await upper.click()
    await expect.poll(() => ui.viewChips(page)).not.toContain('Storey Upper storey')
    await expect.poll(async () => changedShare(page, uncut, await page.screenshot({ clip }))).toBeLessThan(0.001)

    await (await ui.treeElement(page, 'West plinth', 25)).click()
    await ui.replaceGeometry(page)
    await upload.setInputFiles(replacements[format])
    await expect(dialog.getByText('1 part · 1 instance')).toBeVisible()
    await dialog.getByLabel('Source units').selectOption('m')
    await dialog.getByLabel('Up axis').selectOption('Z')
    await dialog.getByRole('button', { name: 'Align to old bounds center' }).click()
    const x = dialog.getByLabel('X', { exact: true }), z = dialog.getByLabel('Z', { exact: true })
    expect(Number(await x.inputValue())).toBeCloseTo(-1000, 2)
    expect(Number(await z.inputValue())).toBeCloseTo(-50, 2)
    await x.fill('0')
    await dialog.getByLabel('Y', { exact: true }).fill('0')
    await z.fill('50')
    await dialog.getByRole('button', { name: 'Replace geometry', exact: true }).click()
    await expect(dialog).toHaveCount(0)
    await atRevision(2)
    await ui.historyAction(page, 'Undo', 'Replace geometry', control => expect(control).toBeEnabled())
    await page.keyboard.press('Control+z')
    await atRevision(3)
    await ui.historyAction(page, 'Undo', 'Import Stool', control => expect(control).toBeEnabled())
    await page.keyboard.press('Control+z')
    await atRevision(4)
    await ui.findInTree(page, 'Stool')
    await expect(chair).toHaveCount(0)
    await expect(ledger).toHaveAttribute('data-unsaved', '0')
    await expect(mesh).toContainText('2 meshes')
    await page.keyboard.press('Control+Shift+z')
    await atRevision(5)
    await expect(chair).toBeVisible()
    await page.keyboard.press('Control+Shift+z')
    await atRevision(6)

    const download = await ui.exportIfc(page)
    const output = test.info().outputPath('edited.ifc')
    await download.saveAs(output)
    const runtime = await createSlopIfc({ wasmBinary: await readFile(new URL('../public/slopifc.wasm', import.meta.url)) })
    const model = await runtime.open(await readFile(output))
    try {
      const entities = model.getEntities(), furniture = [...entities.byType('IfcFurniture')]
      expect(furniture).toHaveLength(1)
      expect(furniture[0].getString('Name')).toBe('Stool')
      expect(entities.get(25)?.getString('GlobalId')).toBe('0000000000000000000025')
      expect(entities.get(25)?.getRef('ObjectPlacement')?.getExpressID()).toBe(21n)
      expect(entities.get(26)?.getRef('Representation')?.getExpressID()).toBe(18n)
      const { renderData } = await model.prepare({ render: { diagnostics: 'strict', includeBounds: true, coordinateToOrigin: false } })
      const stool = worldMesh(renderData!, furniture[0].getExpressID())
      expect(stool.triangles).toBe(4)
      expect(stool.bounds).toEqual([2.75, -2.15, 1.1, 4.25, -1.35, 2])
      expect(stool.colors.map(rgba => rgba.map(v => Number(v.toFixed(2)))).sort()).toEqual(
        [[0, 0.8, 0.2, 1], [0, 0.8, 0.2, 1], [1, 0.1, 0.05, 1], [1, 0.1, 0.05, 1]],
      )
      const fin = worldMesh(renderData!, 25n), sibling = worldMesh(renderData!, 26n)
      expect(fin.triangles).toBe(1)
      expect(fin.bounds).toEqual([4, -3.6, 1.05, 4, -1.6, 2.05])
      if (format === 'obj') {
        expect(fin.colors.map(rgba => rgba.map(v => Number(v.toFixed(2))))).toEqual([[1, 0.21, 0, 0.7]])
      }
      expect(sibling.triangles).toBe(12)
      expect(sibling.bounds).toEqual([3.65, -0.725, 6, 4.35, -0.075, 6.9])
    } finally { model.close() }

    const reopened = await page.context().newPage()
    recordErrors(reopened, errors)
    await reopened.route('**/sample.ifc', route => route.fulfill({ body: rotatedStorey, contentType: 'application/x-step' }))
    await ui.openViewer(reopened)
    await expect(ui.readyToEdit(reopened)).toBeEnabled()
    await ui.openIfc(reopened, output)
    await expect(ui.modelLoaded(reopened, 'edited.ifc')).toBeVisible()
    await expect(reopened.locator('[data-mesh-status]')).toContainText('6 meshes')
    await ui.startEditing(reopened)
    await expect(await ui.treeElement(reopened, 'Stool')).toBeVisible()
    await expect(ui.ledgerStatus(reopened)).toHaveAttribute('data-unsaved', '0')
    await reopened.close()
    expect(errors).toEqual([])
  })
}

test('dropping a mesh opens the model for editing and a voided occurrence requires explicit consent', async ({ page }) => {
  const errors: string[] = []
  recordErrors(page, errors)
  // Count real Chrome WebGL buffers across an additional import/cancel cycle.
  await page.addInitScript(() => {
    const live = new Set<WebGLBuffer>(), gl = WebGL2RenderingContext.prototype
    const create = gl.createBuffer, remove = gl.deleteBuffer
    gl.createBuffer = function () {
      const buffer = create.call(this)
      if (buffer) live.add(buffer)
      return buffer
    }
    gl.deleteBuffer = function (buffer) {
      if (buffer) live.delete(buffer)
      remove.call(this, buffer)
    }
    Object.defineProperty(window, 'byogLiveBuffers', { get: () => live.size })
  })
  const buffers = () => page.evaluate(() => Reflect.get(window, 'byogLiveBuffers') as number)
  const opening = `#90=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,100.,100.);
#91=IFCEXTRUDEDAREASOLID(#90,#4,#15,900.);
#92=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#91));
#93=IFCPRODUCTDEFINITIONSHAPE($,$,(#92));
#94=IFCOPENINGELEMENT('0000000000000000000094',$,'Opening',$,$,#21,#93,$,.OPENING.);
#95=IFCRELVOIDSELEMENT('0000000000000000000095',$,$,$,#25,#94);`
  await page.route('**/sample.ifc', route => route.fulfill({ body: rotatedStorey.replace('ENDSEC;\nEND-ISO', opening + '\nENDSEC;\nEND-ISO'), contentType: 'application/x-step' }))
  await ui.openViewer(page)
  await expect(ui.readyToEdit(page)).toBeEnabled()
  await page.locator('canvas').first().evaluate((canvas, text) => {
    const dataTransfer = new DataTransfer()
    dataTransfer.items.add(new File([text], 'Fin.stl'))
    canvas.dispatchEvent(new DragEvent('drop', { bubbles: true, cancelable: true, dataTransfer }))
  }, replacements.stl[0].buffer.toString())
  const dialog = ui.importForm(page)
  await expect(dialog.getByRole('button', { name: 'Place element' })).toBeEnabled()
  await dialog.getByRole('button', { name: 'Cancel' }).click()
  const ledger = ui.ledgerStatus(page)
  await expect(ledger).toHaveAttribute('data-revision', '0')
  await expect(ledger).toHaveAttribute('data-unsaved', '0')
  // The scene settles after the drop's cancel; take the baseline once the count holds for a second.
  let baseline = await buffers()
  await expect.poll(async () => {
    const before = baseline
    await page.waitForTimeout(1000)
    baseline = await buffers()
    return baseline === before
  }).toBe(true)
  await ui.importGeometry(page)
  await dialog.getByLabel('Geometry file').setInputFiles(twoMaterialGlb())
  await expect.poll(buffers).toBeGreaterThan(baseline)
  await page.keyboard.press('Escape')
  await expect.poll(buffers).toBe(baseline)
  await (await ui.treeElement(page, 'West plinth', 25)).click()
  await ui.replaceGeometry(page)
  await dialog.getByLabel('Geometry file').setInputFiles(replacements.stl)
  const consent = dialog.getByRole('checkbox', { name: /hosts openings/ })
  const commit = dialog.getByRole('button', { name: 'Replace geometry', exact: true })
  await expect(consent).not.toBeChecked()
  await expect(commit).toBeDisabled()
  await consent.check()
  await commit.click()
  await expect(dialog).toHaveCount(0)
  await expect(ledger).toHaveAttribute('data-revision', '1')
  await expect(ledger).toHaveAttribute('data-busy', 'false')
  expect(errors).toEqual([])
})
