import { Box3 } from 'three'
import { frameProduct } from './scope-camera'
import { levelVerticalOffsets, productVerticalOffsets, selectionBox } from './viewer-spatial'
import { openInspector, selectQuietly } from '../stores/ui-store'
import { viewerStore } from '../stores/viewer-store'

/** The scene bounds of some of a model's products, exploded as the view is. */
export function productsBox(modelId: string, ids: Iterable<number>): Box3 {
  const state = viewerStore.getState()
  const entry = state.models.find(item => item.id === modelId)
  if (!entry) return new Box3()
  const offsets = state.explodeGap > 0 ? productVerticalOffsets(entry.model, levelVerticalOffsets(entry.model.levels, state.explodeGap)) : undefined
  return selectionBox(entry.model, new Set(ids), offsets)
}

/**
 * A result row's products in 3D (spec 6.7): select them and frame them. A
 * step (↑ ↓, a first tap) does only that; activating the row (Enter, click)
 * also opens Properties, before framing so the frame leaves room for it.
 */
export function showProducts(modelId: string, ids: readonly number[], inspect = false) {
  const viewer = viewerStore.getState()
  if (viewer.tool === 'walk') viewer.setTool('select')
  if (inspect) openInspector()
  selectQuietly(() => {
    if (ids.length === 1) viewer.select({ modelId, expressID: ids[0]! })
    else viewer.selectMany(ids.map(expressID => ({ modelId, expressID })))
  })
  frameProduct(productsBox(modelId, ids))
}
