import type { LoadedIfc, PropertySection } from '../types'

export type ElementPropertyRequestResult = {
  status: 'ready'
  sections: readonly PropertySection[]
} | {
  status: 'error'
  message: string
}

const errorMessage = (reason: unknown) => reason instanceof Error ? reason.message : String(reason)

/** Start one selected-element query and return a stale-response guard. */
export function requestElementProperties(
  model: LoadedIfc,
  expressID: number,
  publish: (result: ElementPropertyRequestResult) => void,
): () => void {
  let active = true
  const revision = model.revision ?? 0
  void Promise.resolve()
    .then(() => model.properties(expressID))
    .then(
      (sections) => {
        if (active && (model.revision ?? 0) === revision) publish({ status: 'ready', sections })
      },
      (reason: unknown) => {
        if (active && (model.revision ?? 0) === revision) publish({ status: 'error', message: errorMessage(reason) })
      },
    )
  return () => {
    active = false
  }
}
