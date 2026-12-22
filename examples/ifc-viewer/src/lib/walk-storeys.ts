import { useSyncExternalStore } from 'react'
import { useViewerStore, viewerStore } from '../stores/viewer-store'
import { walkActions } from '../stores/walk-store'
import { latestMiniMapCameraPose, miniMapLevelOptions, subscribeMiniMapCameraPose, type MiniMapLevelOption } from './minimap'
import { storeyAt } from './walk-navigation'

let cached: { of: readonly unknown[]; list: MiniMapLevelOption[] } | null = null

/** The active model's storeys, lowest first; read on every camera move, so kept until its inputs change. */
function storeys(): MiniMapLevelOption[] {
  const { models, activeModelId, explodeGap } = viewerStore.getState()
  const of = [models, activeModelId, explodeGap]
  if (!cached || cached.of.some((value, index) => value !== of[index])) cached = { of, list: miniMapLevelOptions(models, activeModelId, explodeGap) }
  return cached.list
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
