import type { ElementRef } from '../types'

export type RangeAnchor = { modelId: string; expressID: number } | null

/**
 * The element tree's Shift-range anchor after the primary selection changes.
 * A change the tree made itself (`treeSelection` is the exact store object it
 * produced) keeps the tree's anchor. Any other change, such as a 3D pick, a
 * cleared selection, or another panel, re-anchors on the new primary selection.
 */
export function rangeAnchorAfterSelection(
  anchor: RangeAnchor,
  selected: ElementRef | null,
  treeSelection: ElementRef | null,
  modelId: string,
): RangeAnchor {
  if (selected === treeSelection) return anchor
  return selected?.modelId === modelId ? { modelId, expressID: selected.expressID } : null
}
