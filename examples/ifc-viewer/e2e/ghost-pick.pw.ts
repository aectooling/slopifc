import * as ui from './ui'
import { fileURLToPath } from 'node:url'
import { expect, test } from './corpus-fixture'
import type { RootState } from '@react-three/fiber'
import type { BatchedMesh, InstancedMesh, Intersection, Material, Mesh, MeshStandardMaterial, Scene } from 'three'

type ObservedScene = Scene & { __r3f?: { root: { getState(): RootState } } }
type Slot = { object: string; slot: number }
declare global {
  interface Window {
    ghostPickScenes: ObservedScene[]
    ghostPickSlot(slot: Slot): { ghost: boolean; selected: boolean }
  }
}

const ids = fileURLToPath(new URL('../../../testdata/ids/walls.ids', import.meta.url))

test('a click on an IDS ghost selects the solid element behind it, and Shift adds the ghost', async ({ page }) => {
  await page.addInitScript(() => {
    // Observe the live Three scene through its devtools event, without application test hooks.
    const events = new EventTarget()
    window.ghostPickScenes = []
    Object.assign(window, { __THREE_DEVTOOLS__: events })
    events.addEventListener('observe', event => {
      const object = (event as CustomEvent).detail
      if (object.isScene) window.ghostPickScenes.push(object)
    })
    // The viewer's shader reads per-instance markers: red < 0 is a ghost, green < 0 is selected.
    window.ghostPickSlot = ({ object, slot }) => {
      let found: Mesh | undefined
      for (const scene of window.ghostPickScenes) found ??= scene.getObjectByProperty('uuid', object) as Mesh | undefined
      if (!found) throw new Error('Picked mesh left the scene')
      const color = (found.material as MeshStandardMaterial).color.clone()
      ;(found as BatchedMesh | InstancedMesh).getColorAt(slot, color)
      return { ghost: color.r < 0, selected: color.g < 0 }
    }
  })
  await ui.openViewer(page)
  await expect(ui.modelLoaded(page, 'Mill Studio.ifc')).toBeVisible()
  await ui.cameraReady(page)
  await ui.openIds(page)
  await ui.loadIds(page, ids)
  await expect(ui.idsSpec(page, 'Exterior walls')).toBeVisible()
  await expect.poll(() => ui.viewChips(page)).toContain('Lens IDS')

  // Find a pixel whose nearest surface is a ghost (not applicable to the
  // IDS) with an applicable, solid wall behind it along the same ray.
  const find = () => page.evaluate(() => {
    const scene = window.ghostPickScenes.find(candidate => candidate.__r3f)
    if (!scene) return null
    const { camera, gl, raycaster, pointer } = scene.__r3f!.root.getState()
    const meshes: Mesh[] = []
    scene.traverse(object => {
      const material = (object as Mesh).material as Material & { isMeshStandardMaterial?: boolean } | undefined
      if ((object as Mesh).isMesh && material?.isMeshStandardMaterial) meshes.push(object as Mesh)
    })
    const slotOf = (hit: Intersection) => {
      const mesh = hit.object as BatchedMesh & InstancedMesh
      const slot = mesh.isBatchedMesh ? hit.batchId : mesh.isInstancedMesh && mesh.instanceColor ? hit.instanceId : undefined
      return slot === undefined ? undefined : { object: mesh.uuid, slot }
    }
    const rect = gl.domElement.getBoundingClientRect()
    for (let row = 1; row < 40; row++) for (let column = 1; column < 60; column++) {
      const x = rect.left + rect.width * column / 60, y = rect.top + rect.height * row / 40
      if (document.elementFromPoint(x, y) !== gl.domElement) continue
      raycaster.setFromCamera(pointer.clone().set(column / 30 - 1, 1 - row / 20), camera)
      const hits = raycaster.intersectObjects(meshes, false)
      const first = hits[0] && slotOf(hits[0])
      if (!first || !window.ghostPickSlot(first).ghost) continue
      for (const hit of hits.slice(1)) {
        const slot = slotOf(hit)
        if (!slot) break
        if (!window.ghostPickSlot(slot).ghost) return { x, y, ghost: first, solid: slot }
      }
    }
    return null
  })
  let target: Awaited<ReturnType<typeof find>> = null
  await expect.poll(async () => (target = await find()), { message: 'a ghost in front of a solid wall' }).not.toBeNull()
  const { x, y, ghost, solid } = target!
  await page.mouse.click(x, y)
  await expect.poll(() => page.evaluate(slot => window.ghostPickSlot(slot), solid)).toEqual({ ghost: false, selected: true })
  expect(await page.evaluate(slot => window.ghostPickSlot(slot), ghost)).toEqual({ ghost: true, selected: false })

  // Shift-click on the same ghost: the selected wall behind it gives way, so the
  // ghost joins the selection instead of the wall toggling off.
  await page.keyboard.down('Shift')
  await page.mouse.click(x, y)
  await page.keyboard.up('Shift')
  await expect.poll(() => page.evaluate(slot => window.ghostPickSlot(slot), ghost)).toEqual({ ghost: false, selected: true })
  expect(await page.evaluate(slot => window.ghostPickSlot(slot), solid)).toEqual({ ghost: false, selected: true })
})
