import * as ui from './ui'
import { readFile } from 'node:fs/promises'
import { expect, test } from './corpus-fixture'

test('preview and download a scaled ground-floor plan', async ({ page }) => {
  const errors: string[] = []
  page.on('pageerror', error => errors.push(error.message))
  page.on('console', message => { if (message.type() === 'error') errors.push(message.text()) })
  await ui.openViewer(page)
  const open = ui.planButton(page)
  await expect(ui.modelLoaded(page, ui.SAMPLE)).toBeVisible()
  // The storeys are rows in the Model tab's tree, with their elevations.
  await expect(ui.treeGroup(page, 'Ground floor')).toContainText('+0.00')
  await expect(ui.treeGroup(page, 'Roof')).toContainText('+11.40')
  await ui.exportPlan(page)
  const dialog = page.getByRole('dialog', { name: '2D plan cut' })
  const storey = dialog.getByLabel('Storey', { exact: true })
  await expect(storey.locator('option')).toHaveText([
    'Ground floor (0 m)', 'First floor (4.2 m)', 'Mezzanine (7.8 m)', 'Roof (11.4 m)', 'Absolute elevation',
  ])
  await storey.selectOption({ label: 'Ground floor (0 m)' })
  await dialog.getByLabel('Cut offset (m)').fill('1.2')
  await dialog.getByLabel('Grids').check()
  const scale = dialog.getByLabel('Drawing scale')
  await scale.selectOption('50')
  const img = dialog.getByRole('img', { name: 'Scaled 2D plan preview' })
  await expect(img).toBeVisible()
  const first = await img.getAttribute('src')
  await scale.selectOption('100')
  await expect(img).toHaveAttribute('src', /^blob:/)
  await expect(img).not.toHaveAttribute('src', first!)
  await expect.poll(() => img.evaluate(el => el instanceof HTMLImageElement && el.complete && el.naturalWidth > 0 && el.naturalHeight > 0)).toBe(true)
  await expect(dialog.getByRole('status')).toContainText(/\b[1-9]\d* elements · [1-9]\d* contours\b/)
  const worker = page.workers().find(w => w.url().includes('plan-export.worker'))
  expect(worker).toBeDefined()
  for (const ext of ['svg', 'dxf'] as const) {
    const [file] = await Promise.all([page.waitForEvent('download'), dialog.getByRole('button', { name: 'Download .' + ext }).click()])
    expect(file.suggestedFilename()).toBe('Mill Studio-plan.' + ext)
    const text = await readFile((await file.path())!, 'utf8')
    if (ext === 'svg') {
      expect(text).toContain('data-slopifc-plan="1"')
      expect(text).toContain('data-scale="100"')
      expect(text).toContain('data-cut-elevation-m="1.2"')
      expect(text).toMatch(/<path\b/)
      for (const layer of ['A-WALL-CUT', 'A-COLS-CUT', 'A-DOOR-CUT', 'A-GLAZ-CUT', 'A-GRID']) {
        expect(text).toContain(`data-layer="${layer}"`)
      }
      expect(text).toEqual(await img.evaluate(async el => (await fetch((el as HTMLImageElement).src)).text()))
    } else {
      expect(text).toMatch(/^0\nSECTION\n2\nHEADER\n9\n\$ACADVER\n1\nAC1015\n/)
      expect(text).toMatch(/\n0\nLWPOLYLINE\n(?:(?!\n0\n)[\s\S])*?\n8\nA-WALL-CUT\n/)
    }
  }
  // The 1.2 m cut intersects the shopfront plates. Raise it through the
  // north ribbon window: its 7.6 m frame spans 76 mm on the 1:100 sheet.
  await dialog.getByLabel('Cut offset (m)').fill('2.9')
  await expect.poll(() => img.evaluate(async el => {
    const svg = new DOMParser().parseFromString(await (await fetch((el as HTMLImageElement).src)).text(), 'image/svg+xml')
    if (svg.documentElement.getAttribute('data-cut-elevation-m') !== '2.9') return 0
    const lines = svg.querySelectorAll('g[data-global-id="17eXeCJMD2oMdpTTZBgw02"][data-ifc-class="IfcWindow"][data-layer="A-GLAZ-CUT"] line')
    const xs = Array.from(lines).flatMap(line => ['x1', 'x2'].map(attr => Number(line.getAttribute(attr))))
    return xs.length ? Math.max(...xs)-Math.min(...xs) : 0
  })).toBeCloseTo(76, 3)
  await Promise.all([worker!.waitForEvent('close'), dialog.getByRole('button', { name: 'Close 2D plan cut' }).click()])
  await expect(dialog).toHaveCount(0)
  await expect(open).toBeFocused()
  expect(errors).toEqual([])
})
