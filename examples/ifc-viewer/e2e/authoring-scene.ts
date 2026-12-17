import type { Page } from '@playwright/test'
import type { Camera, Scene } from 'three'

type RootScene = Scene & { __r3f?: { root: { getState(): { camera: Camera } } } }
declare global { interface Window { authoringScenes: RootScene[]; startLocal?: [number, number] } }

export async function observeAuthoringScenes(page: Page) {
  await page.addInitScript(() => {
    window.authoringScenes = []
    const target = new EventTarget()
    Object.assign(window, { __THREE_DEVTOOLS__: target })
    target.addEventListener('observe', e => {
      const object = (e as CustomEvent).detail
      if (object.isScene) window.authoringScenes.push(object)
    })
  })
}
