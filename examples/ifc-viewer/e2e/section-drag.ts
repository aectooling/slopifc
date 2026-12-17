import { expect, type Locator, type Page } from '@playwright/test'
import './authoring-scene'

/** The selected box face's arrow on screen: its base and its tip, from the scene's camera. */
function faceArrow(page: Page) {
  return page.evaluate(() => {
    type V = { clone(): V; project(camera: unknown): V; x: number; y: number }
    type O = { isMesh?: boolean; renderOrder: number; geometry?: { type: string }; material?: { color?: { r: number; b: number } }; parent: O | null; position: V; getWorldPosition(v: V): V; traverse(f: (o: O) => void): void }
    const scene = window.authoringScenes.find(item => item.__r3f?.root) as unknown as O & { __r3f: { root: { getState(): { camera: unknown; gl: { domElement: HTMLCanvasElement } } } } }
    const { camera, gl } = scene.__r3f.root.getState()
    let cone: O | undefined
    // The drawn face arrow: a handle cone (render order 1002) in the selection yellow; the box's move arrows are ink,
    // and the drag targets' own cones are invisible and drawn in another order.
    scene.traverse(object => {
      const color = object.material?.color
      if (object.isMesh && object.renderOrder === 1002 && object.geometry?.type === 'ConeGeometry' && color && color.r > 0.9 && color.b < 0.2) cone = object
    })
    const base = cone?.parent?.parent
    if (!cone || !base) return null
    const rect = gl.domElement.getBoundingClientRect()
    const screen = (object: O) => {
      const v = object.getWorldPosition(object.position.clone()).project(camera)
      return { x: rect.left + (v.x + 1) / 2 * rect.width, y: rect.top + (1 - v.y) / 2 * rect.height }
    }
    return { base: screen(base), tip: screen(cone) }
  })
}

/**
 * Picks the Section box's face under the viewport's centre (Alt reaches it
 * through the model), then holds a drag on its arrow until the box has
 * resized (`size`, the bar's figure) and the hint offers Esc cancel. A pick
 * or a grab that missed is tried again. The mouse stays down.
 */
export async function dragBoxFace(page: Page, size: Locator, hint: Locator) {
  // An Alt-click can land as a plain pick (an element, no face): click again until a face has its arrow.
  const canvas = (await page.locator('canvas[data-engine]').boundingBox())!
  for (let attempt = 1; ; attempt++) {
    await page.keyboard.down('Alt')
    await page.mouse.click(canvas.x + canvas.width * 0.5, canvas.y + canvas.height * 0.5)
    await page.keyboard.up('Alt')
    try {
      await expect.poll(() => faceArrow(page), { timeout: 3_000 }).not.toBeNull()
      break
    } catch (error) {
      if (attempt === 3) throw error
    }
  }
  // The arrow, once the camera has settled: the same screen position on two reads.
  const settledArrow = async () => {
    let last = ''
    let arrow: Awaited<ReturnType<typeof faceArrow>> = null
    await expect.poll(async () => {
      arrow = await faceArrow(page)
      const now = JSON.stringify(arrow)
      const same = !!arrow && now === last
      last = now
      return same
    }, { intervals: [100] }).toBe(true)
    return arrow!
  }
  const start = await size.textContent()
  for (let attempt = 1; ; attempt++) {
    const arrow = await settledArrow()
    const along = (t: number) => ({ x: arrow.base.x + (arrow.tip.x - arrow.base.x) * t, y: arrow.base.y + (arrow.tip.y - arrow.base.y) * t })
    const grab = along(0.8)
    await page.mouse.move(grab.x, grab.y, { steps: 2 })
    await page.mouse.down()
    const to = along(2.5)
    await page.mouse.move(to.x, to.y, { steps: 8 })
    try {
      await expect(size).not.toHaveText(start!, { timeout: 3_000 })
      await expect(hint).toHaveText('Esc cancel')
      return
    } catch (error) {
      await page.mouse.up()
      if (attempt === 3) throw error
    }
  }
}
