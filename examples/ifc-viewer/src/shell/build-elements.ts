import type { Tool } from '../stores/authoring-store'

/** Build's elements, in menu order (spec 6.3). */
export const BUILD_ELEMENTS: readonly (readonly [Tool, string])[] = [
  ['draw-wall', 'Wall'], ['wall-chain', 'Wall chain'], ['place-door', 'Door'], ['place-window', 'Window'], ['slab', 'Slab'],
  ['room', 'Room'], ['roof', 'Roof'], ['gable-roof', 'Gable roof'], ['curtain-wall', 'Curtain wall'],
]
/** Tools started from an element's inspector rather than from the menu. */
const PICKED: Partial<Record<Tool, string>> = { void: 'Slab void', 'join-wall': 'Join end', 'clip-roof': 'Clip to roof' }

/** The name of Build's current element, or null before one is chosen. */
export function buildElementName(tool: Tool) {
  return BUILD_ELEMENTS.find(([id]) => id === tool)?.[1] ?? PICKED[tool] ?? null
}
