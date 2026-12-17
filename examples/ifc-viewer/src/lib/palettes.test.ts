import { expect, it } from 'vitest'
import type { IfcRenderData } from '@aectooling/slopifc-wasm'
import type { IfcRoom } from '../types'
import { viewerMaterial } from './material-colors'
import { CATEGORICAL_COLORS, CLASS_COLORS, GLAZING_COLOR, MATERIAL_COLORS } from './palettes'
import { roomColorMap } from './room-data'
import { nextPaletteSeed, semanticColorMap } from './viewer-semantics'

/** OKLCH lightness, chroma and hue (degrees) of a #rrggbb colour. */
function oklch(hex: string): { l: number, c: number, h: number } {
  const value = Number.parseInt(hex.slice(1), 16)
  const linear = (channel: number) => {
    const c = channel / 255
    return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4
  }
  const [r, g, b] = [linear(value >> 16 & 255), linear(value >> 8 & 255), linear(value & 255)]
  const l = Math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
  const m = Math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
  const s = Math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
  const a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
  const bb = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
  return {
    l: 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
    c: Math.hypot(a, bb),
    h: (Math.atan2(bb, a) * 180 / Math.PI + 360) % 360,
  }
}

const palette = [
  ...Object.values(CLASS_COLORS),
  ...CATEGORICAL_COLORS,
  ...MATERIAL_COLORS.map(entry => entry.color),
]

/** Red means failure: a colour with any tint stays out of hues 330°–45°. */
function reddish(color: string): boolean {
  const { c, h } = oklch(color)
  return c > 0.03 && (h >= 330 || h <= 45)
}

it('keeps every lens colour muted and out of the red and pink hues', () => {
  for (const color of palette) {
    expect(color).toMatch(/^#[0-9A-F]{6}$/i)
    expect(oklch(color).c, `${color} chroma`).toBeLessThanOrEqual(0.07)
    expect(reddish(color), `${color} hue ${oklch(color).h.toFixed(0)}°`).toBe(false)
  }
})

it('the guard catches saturated and muted reds', () => {
  expect(oklch('#ad557c').c).toBeGreaterThan(0.07)
  expect(reddish('#c45f49')).toBe(true)
  expect(reddish('#BF9B93')).toBe(true)
})

it('gives named classes their colour and the rest muted colours', () => {
  const classes = ['IFCWALL', 'IFCSLAB', 'IFCBEAM', 'IFCSPACE', 'IFCMEMBER', 'IFCFLOWTERMINAL', 'IFCRAMP']
  const colors = semanticColorMap(classes, 1)
  expect(colors.get('IFCWALL')).toBe(CLASS_COLORS.IfcWall)
  expect(colors.get('IFCSLAB')).toBe(CLASS_COLORS.IfcSlab)
  for (const key of ['IFCFLOWTERMINAL', 'IFCRAMP']) expect(CATEGORICAL_COLORS).toContain(colors.get(key))
  // Shuffle deals the same muted colours differently.
  const shuffled = semanticColorMap(classes, nextPaletteSeed(1))
  expect([...shuffled.values()].every(color => palette.includes(color))).toBe(true)
  expect(shuffled).not.toEqual(colors)
})

it('gives a class the same colour in every model at every seed', () => {
  const millStudio = ['IFCBEAM', 'IFCCOLUMN', 'IFCDOOR', 'IFCMEMBER', 'IFCOPENINGELEMENT', 'IFCPLATE', 'IFCRAILING', 'IFCROOF',
    'IFCSLAB', 'IFCSPACE', 'IFCSTAIRFLIGHT', 'IFCUNITARYEQUIPMENT', 'IFCWALL', 'IFCWINDOW', 'IFCFLOWTERMINAL']
  for (const seed of [1, 2, 3, 4, 5, 17, 99]) {
    const left = semanticColorMap(millStudio, seed)
    for (const key of ['IFCWALL', 'IFCSLAB', 'IFCFLOWTERMINAL']) {
      expect(semanticColorMap([key, 'IFCRAMP'], seed).get(key), `${key} at seed ${seed}`).toBe(left.get(key))
    }
  }
})

it('gives every room on a storey of up to 12 rooms its own colour', () => {
  const storey = (level: number, count: number): IfcRoom[] => Array.from({ length: count }, (_, index) => ({
    expressID: level * 100 + index, name: `${index + 1} · Room`, levelExpressID: level, focusable: true,
  }))
  for (const count of [2, 7, CATEGORICAL_COLORS.length]) {
    for (const seed of [1, 4]) {
      const colors = roomColorMap([...storey(1, count), ...storey(2, count)].reverse(), seed)
      for (const level of [1, 2]) {
        const own = storey(level, count).map(room => colors.get(room.expressID))
        expect(new Set(own).size, `${count} rooms at seed ${seed}`).toBe(count)
        expect(own.every(color => (CATEGORICAL_COLORS as readonly string[]).includes(color!))).toBe(true)
      }
    }
  }
})

it('keeps glass glass when its name also names a metal, with its authored transparency', () => {
  const names = ['Graphite-tinted glass', 'Steel']
  const renderData = { materials: {
    rgba: new Float32Array([0.2, 0.2, 0.2, 0.6, 0.5, 0.5, 0.5, 1]),
    name: (index: number) => names[index],
  } } as unknown as IfcRenderData
  const glass = viewerMaterial(renderData, 0)
  expect(glass.suggestedColor).toBe(GLAZING_COLOR)
  expect(glass.diagramOpacity).toBeCloseTo(0.6)
  expect(viewerMaterial(renderData, 1).diagramOpacity).toBe(1)
})
