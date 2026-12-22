import { useSyncExternalStore } from 'react'
import { useViewerStore, viewerStore } from '../stores/viewer-store'
import { walkActions } from '../stores/walk-store'
import { latestMiniMapCameraPose, miniMapLevelOptions, subscribeMiniMapCameraPose, type MiniMapLevelOption } from './minimap'
import { storeyAt } from './walk-navigation'

/** The active model's storeys, lowest first. */
function storeys(): MiniMapLevelOption[] {
  const { models, activeModelId, explodeGap } = viewerStore.getState()
  return miniMapLevelOptions(models, activeModelId, explodeGap)
}
const current = (list: readonly MiniMapLevelOption[]) => storeyAt(list, latestMiniMapCameraPose()?.floorElevation ?? 0)

/** The storeys to go to, and the one under the walker's feet. */
export function useWalkStoreys() {
  useViewerStore(state => state.models)
  useViewerStore(state => state.activeModelId)
  useViewerStore(state => state.explodeGap)
  const key = useSyncExternalStore(subscribeMiniMapCameraPose, () => current(storeys())?.key ?? null)
  const list = storeys()
  return { list, current: list.find(storey => storey.key === key) ?? null }
}

/** PageUp and PageDown: the same spot, one storey up or down. */
export function stepStorey(delta: 1 | -1) {
  const list = storeys(), from = current(list)
  const next = from && list[list.indexOf(from) + delta]
  if (next) walkActions.goToElevation?.(next.elevation)
}
