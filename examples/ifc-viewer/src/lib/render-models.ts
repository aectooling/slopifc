import { shallow } from 'zustand/shallow'
import type { ViewerModel } from '../types'

/** Metadata refreshes replace workspace entries without changing the scene.
 * Keep those notifications out of the demand-rendered WebGL tree. Compare all
 * entry fields so selection, filters, visibility and replacement still render. */
export function createRenderModelsSelector() {
  let previous: ViewerModel[] = []
  return (state: { models: ViewerModel[] }) => {
    if (previous.length === state.models.length && previous.every((entry, i) => shallow(entry, state.models[i]))) return previous
    previous = state.models
    return previous
  }
}
