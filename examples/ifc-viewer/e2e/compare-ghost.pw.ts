import * as ui from './ui'
import { readFile } from 'node:fs/promises'
import { fileURLToPath } from 'node:url'
import { expect, test } from './corpus-fixture'
import type { RootState } from '@react-three/fiber'
import type { Scene } from 'three'

type Ghost = import('three/examples/jsm/lines/LineSegments2.js').LineSegments2
type ObservedScene = Scene & { __r3f?: { root: { getState(): RootState } } }
declare global {
  interface Window {
    sceneWithGhosts(): ObservedScene | undefined
    moveSampleWall(): Promise<void>
    ghostDisposals: string[]
  }
}

test('original geometry renders, clips and releases while live walls remain pickable', async ({ page }) => {
  const errors: string[] = []
  page.on('pageerror', error => errors.push(error.message))
  page.on('console', message => { if (message.type() === 'error') errors.push(message.text()) })

  await page.addInitScript(() => {
    // Observe actual Three scenes through its devtools event, without application test hooks.
    const events = new EventTarget(), scenes: ObservedScene[] = []
    Object.assign(window, { __THREE_DEVTOOLS__: events })
    events.addEventListener('observe', event => {
      const object = (event as CustomEvent).detail
      if (object.isScene) scenes.push(object)
    })
    window.sceneWithGhosts = () => scenes.find(scene => scene.getObjectByName('compare-ghost-removed'))
    window.ghostDisposals = []

    // This viewer has no placement editor. Send one real edit through the
    // parser's commit protocol, then delete a different wall through the UI.
    const post = Worker.prototype.postMessage
    Worker.prototype.postMessage = function (request, transfer = []) {
      if (request.type === 'open') {
        window.moveSampleWall = () => new Promise((resolve, reject) => {
          const requestID = -77
          const receive = (event: MessageEvent) => {
            if (event.data.requestID !== requestID) return
            this.removeEventListener('message', receive)
            if (event.data.type === 'mutation') resolve()
            else reject(new Error(JSON.stringify(event.data.error)))
          }
          this.addEventListener('message', receive)
          this.postMessage({ type: 'commit', requestID, edits: [{
            expressID: 80, attribute: 0,
            value: { kind: 'list', values: [4.1, 0, 0.25].map(value => ({ kind: 'real64', value })) },
          }] })
        })
      }
      return Reflect.apply(post, this, [request, transfer])
    }
  })
  const fixture = fileURLToPath(new URL('../tests/fixtures/viewer-simple.ifc.txt', import.meta.url))
  await page.route('**/sample.ifc', route => route.fulfill({ path: fixture, contentType: 'application/octet-stream' }))
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.startEditing(page)
  await (await ui.treeElement(page, 'West wall', 77)).click()
  await page.evaluate(() => window.moveSampleWall())
  await ui.deleteSelected(page, 'Delete 1 product')
  await expect(page.getByRole('dialog')).toHaveCount(0)
  await expect(ui.ledgerStatus(page)).toHaveAttribute('data-revision', '2')
  // Before and After open on the ledger, As opened → Now (nothing was saved), with its rows.
  await ui.openTab(page, 'changes')
  const changes = ui.changesTab(page)
  await expect(ui.chosenEnd(page, 'Before')).toHaveText(`${ui.SAMPLE} · As opened`)
  await expect(ui.chosenEnd(page, 'After')).toHaveText(`${ui.SAMPLE} · Now`)
  await expect(changes.getByRole('list', { name: 'Changed fields' })).toBeVisible()
  // Any other pair is a comparison, and it starts by itself once both ends are chosen.
  await ui.keepCurrent(page, 'edited')
  await ui.pickEnd(page, 'After', `${ui.SAMPLE} · Kept “edited”`)
  await expect(ui.chosenEnd(page, 'Before')).toHaveText(`${ui.SAMPLE} · As opened`)
  await expect(ui.chosenEnd(page, 'After')).toHaveText(`${ui.SAMPLE} · Kept “edited”`)
  await expect(changes.getByRole('list', { name: 'Affected products' })).toBeVisible()
  await expect.poll(() => ui.viewChips(page)).toContain('Lens Changes')
  // Points in time order. As opened carries its digest; a kept point its revision.
  await expect(changes.getByLabel('After revision').locator('option')).toHaveText([`${ui.SAMPLE} · As opened`, `${ui.SAMPLE} · Kept “edited”`, `${ui.SAMPLE} · Now`, 'IFC file…'])
  await expect(changes.locator('.endpt').nth(0).locator('.data')).toContainText('sha256')
  await expect(changes.locator('.endpt').nth(1).locator('.data')).toHaveText(/^IFC\w+ · revision 2$/)
  const beforeGeometry = changes.getByRole('group', { name: 'Before geometry' })
  await beforeGeometry.getByLabel('Removed', { exact: true }).check()
  await beforeGeometry.getByLabel('Before (changed)', { exact: true }).check()
  await expect.poll(() => page.evaluate(() => !!window.sceneWithGhosts()?.getObjectByName('compare-ghost-modifiedBefore'))).toBe(true)

  await ui.toggleSection(page)
  // Query actual rasterization through the active crop materials. A plane
  // moved past the model must suppress every dashed outline fragment.
  const samples = await page.evaluate(async () => {
    const scene = window.sceneWithGhosts()!
    const state = scene.__r3f!.root.getState()
    const source = scene.getObjectByName('compare-ghost-removed')!.parent!
    const probe = scene.clone(false)
    probe.background = null
    const gl = state.gl.getContext() as WebGL2RenderingContext
    const rendered = async () => {
      const query = gl.createQuery()!
      try {
        gl.beginQuery(gl.ANY_SAMPLES_PASSED, query)
        state.gl.render(probe, state.camera)
        gl.endQuery(gl.ANY_SAMPLES_PASSED)
        gl.flush()
        while (!gl.getQueryParameter(query, gl.QUERY_RESULT_AVAILABLE)) await new Promise(resolve => requestAnimationFrame(resolve))
        return Boolean(gl.getQueryParameter(query, gl.QUERY_RESULT))
      } finally { gl.deleteQuery(query) }
    }
    const results: boolean[][] = []
    for (const object of source.children as Ghost[]) {
      if (!object.isLineSegments2 || !object.material.dashed || object.material.depthTest) throw new Error('Expected a dashed Before outline over the scene')
      const copy = object.clone()
      probe.add(copy)
      const plane = copy.material.clippingPlanes![0]!
      const previous = plane.constant
      try {
        const inside = await rendered()
        plane.constant -= 1_000_000
        results.push([inside, await rendered()])
      } finally {
        plane.constant = previous
        probe.remove(copy)
      }
    }
    state.invalidate()
    return results
  })
  expect(samples).toEqual(Array.from({ length: 2 }, () => [true, false]))
  const point = await page.evaluate(async () => {
    const scene = window.sceneWithGhosts()!
    const state = scene.__r3f!.root.getState()
    const before = scene.getObjectByName('compare-ghost-modifiedBefore') as Ghost
    const ghosts = before.parent!.children as Ghost[]
    const drawn = new Set<string>()
    for (const ghost of ghosts) {
      if (ghost.material.clippingPlanes?.length !== 6) throw new Error(`Missing CropBox planes on ${ghost.name}`)
      const previous = ghost.onAfterRender
      ghost.onAfterRender = function (...args) { drawn.add(ghost.name); previous.apply(this, args) }
      ghost.geometry.addEventListener('dispose', () => window.ghostDisposals.push(ghost.name + '/geometry'))
      ghost.material.addEventListener('dispose', () => window.ghostDisposals.push(ghost.name + '/material'))
    }
    state.invalidate()
    await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))
    if (drawn.size !== 2) throw new Error(`Only ${drawn.size} ghost draw calls`)
    before.geometry.computeBoundingBox()
    const center = before.geometry.boundingBox!.getCenter(state.camera.position.clone())
    const ndc = center.project(state.camera)
    state.raycaster.setFromCamera(state.pointer.clone().set(ndc.x, ndc.y), state.camera)
    if (state.raycaster.intersectObjects(ghosts).length) throw new Error('Ghost intercepted the live picking ray')
    const rect = state.gl.domElement.getBoundingClientRect()
    return { x: rect.left + (ndc.x + 1) * rect.width / 2, y: rect.top + (1 - ndc.y) * rect.height / 2 }
  })
  await ui.removeSection(page)
  await page.mouse.click(point.x, point.y)
  await expect(ui.propertyRow(page, 'GlobalId').locator('.v')).toHaveText('3t0PFb5fT24xHq4hB8b0C3')

  await expect.poll(() => page.evaluate(async () => {
    const state = window.sceneWithGhosts()!.__r3f!.root.getState()
    const frame = state.gl.info.render.frame
    await new Promise(resolve => setTimeout(resolve, 300))
    return state.frameloop === 'demand' && state.gl.info.render.frame === frame
  })).toBe(true)
  const camBefore = await page.evaluate(() => {
    const pos = window.sceneWithGhosts()!.__r3f!.root.getState().camera.position
    return [pos.x, pos.y, pos.z]
  })
  // Focus is the row click: the removed wall's Before outline is framed and the row takes the ink frame.
  const removed = ui.changeRows(page, 'removed').first()
  await removed.locator('.rr-main').click()
  await expect(removed).toHaveAttribute('aria-current', 'true')
  await expect.poll(() => page.evaluate(() => window.sceneWithGhosts()?.children.some(object => object.type === 'Box3Helper'))).toBe(true)
  await expect.poll(() => page.evaluate((prev) => {
    const pos = window.sceneWithGhosts()!.__r3f!.root.getState().camera.position
    return Math.hypot(pos.x - prev[0]!, pos.y - prev[1]!, pos.z - prev[2]!)
  }, camBefore)).toBeGreaterThan(0.05)
  await page.keyboard.press('Escape')
  await expect.poll(() => page.evaluate(() => window.sceneWithGhosts()?.children.some(object => object.type === 'Box3Helper'))).toBe(false)
  // A8: the lens chip's × ends the comparison; the tab returns to the ledger.
  await ui.endComparison(page)
  await expect.poll(() => page.evaluate(() => [!!window.sceneWithGhosts(), new Set(window.ghostDisposals).size, window.ghostDisposals.length])).toEqual([false, 4, 4])
  expect(await ui.viewChips(page)).not.toContain('Lens Changes')
  await expect(ui.chosenEnd(page, 'After')).toHaveText(`${ui.SAMPLE} · Now`)
  await expect(changes.getByRole('list', { name: 'Changed fields' })).toBeVisible()
  expect(errors).toEqual([])
})

test('a two-model comparison outlines the removed wall by default', async ({ page }) => {
  const errors: string[] = []
  page.on('pageerror', error => errors.push(error.message))
  page.on('console', message => { if (message.type() === 'error') errors.push(message.text()) })
  await page.addInitScript(() => {
    const events = new EventTarget(), scenes: ObservedScene[] = []
    Object.assign(window, { __THREE_DEVTOOLS__: events })
    events.addEventListener('observe', event => {
      const object = (event as CustomEvent).detail
      if (object.isScene) scenes.push(object)
    })
    window.sceneWithGhosts = () => scenes.find(scene => scene.getObjectByName('compare-ghost-removed'))
    // Model geometry draws with the viewer's standard material; overlays and ghosts do not.
    Object.assign(window, { modelMeshes: () => scenes.reduce((count, scene) => {
      scene.traverse(object => { if ((object as { material?: { isMeshStandardMaterial?: boolean } }).material?.isMeshStandardMaterial) count++ })
      return count
    }, 0) })
  })
  const fixture = fileURLToPath(new URL('../tests/fixtures/viewer-simple.ifc.txt', import.meta.url))
  const before = await readFile(fixture, 'utf8')
  const after = before.replace(/^#83=IFCWALL\(.*\n/m, '').replace('(#54,#67,#77,#83)', '(#54,#67,#77)')
  expect(after).not.toContain('East wall')
  await page.route('**/sample.ifc', route => route.fulfill({ path: fixture, contentType: 'application/octet-stream' }))
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, 'Mill Studio.ifc')).toBeVisible()
  const modelMeshes = () => page.evaluate(() => (window as unknown as { modelMeshes(): number }).modelMeshes())
  await expect.poll(modelMeshes).toBeGreaterThan(0)
  const oneModel = await modelMeshes()
  await ui.addModels(page, { name: 'after.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(after) })
  await expect(ui.modelLoaded(page, 'after.ifc', 2)).toBeVisible()
  await expect.poll(modelMeshes).toBeGreaterThan(oneModel)
  const twoModels = await modelMeshes()

  await ui.pickEnd(page, 'Before', `${ui.SAMPLE} · As opened`)
  await ui.pickEnd(page, 'After', 'after.ifc · As opened')
  await expect(ui.chosenEnd(page, 'Before')).toHaveText(`${ui.SAMPLE} · As opened`)
  await expect(ui.chosenEnd(page, 'After')).toHaveText('after.ifc · As opened')
  await expect(ui.changeRows(page, 'removed')).toHaveCount(1)

  // Without touching Before geometry, the removed wall is a dashed outline over
  // the After model, while Before's own meshes leave the scene.
  await expect(ui.changesTab(page).getByRole('group', { name: 'Before geometry' }).getByLabel('Removed', { exact: true })).toBeChecked()
  await expect.poll(() => page.evaluate(() => {
    const line = window.sceneWithGhosts()?.getObjectByName('compare-ghost-removed') as Ghost | undefined
    return !!line && line.visible && line.material.dashed && line.geometry.getAttribute('instanceStart').count > 0
  })).toBe(true)
  await expect.poll(modelMeshes).toBeLessThan(twoModels)
  expect(errors).toEqual([])
})

/** Counts what a comparison draws: model meshes, and dashed outlines that are on. */
async function observeScene(page: import('@playwright/test').Page) {
  await page.addInitScript(() => {
    const events = new EventTarget(), scenes: ObservedScene[] = []
    Object.assign(window, { __THREE_DEVTOOLS__: events })
    events.addEventListener('observe', event => {
      const object = (event as CustomEvent).detail
      if (object.isScene) scenes.push(object)
    })
    window.sceneWithGhosts = () => scenes.find(scene => scene.getObjectByName('compare-ghost-removed'))
    const count = (test: (object: unknown) => boolean) => scenes.reduce((total, scene) => {
      scene.traverseVisible(object => { if (test(object)) total++ })
      return total
    }, 0)
    Object.assign(window, {
      modelMeshes: () => count(object => !!(object as { material?: { isMeshStandardMaterial?: boolean } }).material?.isMeshStandardMaterial),
      dashedOutlines: () => count(object => !!(object as Ghost).isLineSegments2 && !!(object as Ghost).material.dashed && ((object as Ghost).geometry.getAttribute('instanceStart')?.count ?? 0) > 0),
    })
  })
  const read = (name: 'modelMeshes' | 'dashedOutlines') => page.evaluate(name => (window as unknown as Record<string, () => number>)[name]!(), name)
  return { modelMeshes: () => read('modelMeshes'), dashedOutlines: () => read('dashedOutlines') }
}

const settle = (page: import('@playwright/test').Page) => page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))))

// With the Changes lens off, a comparison leaves the scene exactly as it was: Before stays, nothing is outlined.
test('Reset view during a two-model comparison leaves the scene as without one', async ({ page }) => {
  const scene = await observeScene(page)
  const fixture = fileURLToPath(new URL('../tests/fixtures/viewer-simple.ifc.txt', import.meta.url))
  const after = (await readFile(fixture, 'utf8')).replace(/^#83=IFCWALL\(.*\n/m, '').replace('(#54,#67,#77,#83)', '(#54,#67,#77)')
  await page.route('**/sample.ifc', route => route.fulfill({ path: fixture, contentType: 'application/octet-stream' }))
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.addModels(page, { name: 'after.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(after) })
  await expect(ui.modelLoaded(page, 'after.ifc', 2)).toBeVisible()
  await expect.poll(scene.modelMeshes).toBeGreaterThan(0)
  await ui.setColour(page, 'class')
  await ui.pickEnd(page, 'Before', `${ui.SAMPLE} · As opened`)
  // Hold every worker message for three seconds, so the run is still going when the view resets.
  await page.evaluate(() => {
    const until = performance.now() + 3000
    for (const proto of [Worker.prototype, MessagePort.prototype]) {
      const post = proto.postMessage as (...args: unknown[]) => void
      proto.postMessage = function (this: unknown, ...args: unknown[]) {
        const wait = until - performance.now()
        if (wait > 0) setTimeout(() => post.apply(this, args), wait)
        else post.apply(this, args)
      } as typeof proto.postMessage
    }
  })
  await ui.pickEnd(page, 'After', 'after.ifc · As opened')
  await expect(page.getByRole('progressbar', { name: 'Comparison progress' })).toBeVisible()
  await ui.resetView(page)
  await ui.openTab(page, 'changes')
  const changes = ui.changesTab(page)
  await expect(ui.changeRows(page, 'removed')).toHaveCount(1, { timeout: 30_000 })
  await expect(changes.getByRole('status').filter({ hasText: 'The scene does not show this comparison.' })).toBeVisible()
  await settle(page)
  const hidden = { meshes: await scene.modelMeshes(), dashed: await scene.dashedOutlines() }
  await changes.getByRole('button', { name: 'End comparison' }).click()
  await expect(changes.getByRole('list', { name: 'Affected products' })).toHaveCount(0)
  await settle(page)
  // The same scene as with no comparison: both models' meshes, and no dashed outline.
  expect(hidden).toEqual({ meshes: await scene.modelMeshes(), dashed: 0 })
})

// Swapped, a live wall is Removed: one dashed outline, and clearing Removed hides it.
test('a removed live wall draws one outline that the Removed box hides', async ({ page }) => {
  const scene = await observeScene(page)
  const fixture = fileURLToPath(new URL('../tests/fixtures/viewer-simple.ifc.txt', import.meta.url))
  const after = (await readFile(fixture, 'utf8')).replace(/^#83=IFCWALL\(.*\n/m, '').replace('(#54,#67,#77,#83)', '(#54,#67,#77)')
  await page.route('**/sample.ifc', route => route.fulfill({ path: fixture, contentType: 'application/octet-stream' }))
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  await ui.openTab(page, 'changes')
  const changes = ui.changesTab(page)
  // after.ifc → Now adds the East wall; swapped, the live East wall is Removed.
  await changes.getByLabel('Before IFC file').setInputFiles({ name: 'after.ifc', mimeType: 'application/octet-stream', buffer: Buffer.from(after) })
  await expect(ui.changeRows(page, 'added')).toHaveCount(1)
  await changes.getByRole('button', { name: 'Swap Before and After' }).click()
  await expect(ui.chosenEnd(page, 'Before')).toHaveText(`${ui.SAMPLE} · Now`)
  await expect(ui.changeRows(page, 'removed')).toHaveCount(1)
  const removed = changes.getByRole('group', { name: 'Before geometry' }).getByLabel('Removed', { exact: true })
  await expect(removed).toBeChecked()
  await expect.poll(() => page.evaluate(() => !!window.sceneWithGhosts())).toBe(true)
  await settle(page)
  expect(await scene.dashedOutlines()).toBe(1)
  await removed.uncheck()
  await expect.poll(scene.dashedOutlines).toBe(0)
})
