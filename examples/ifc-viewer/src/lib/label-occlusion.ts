export type LabelOcclusionState = {
  hidden: boolean
  occludedSamples: number
}

export const INITIAL_LABEL_OCCLUSION_STATE: LabelOcclusionState = {
  hidden: false,
  occludedSamples: 0,
}

export const MAX_VISIBLE_DATUM_LABELS = 80
export const MAX_LABEL_PROBE_DRAWS_PER_FRAME = 40

export type LabelProbeBudget = {
  frame: number
  remaining: number
}

export type DatumLabelScore = {
  key: string
  active: boolean
  inViewport: boolean
  distanceSquared: number
}

/** Keep label query work bounded while favoring selected and nearby datums. */
export function cappedDatumLabelKeys(
  candidates: readonly DatumLabelScore[],
  limit = MAX_VISIBLE_DATUM_LABELS,
): Set<string> {
  const safeLimit = Number.isFinite(limit) ? Math.max(0, Math.floor(limit)) : 0
  return new Set([...candidates]
    .filter((candidate) => candidate.inViewport)
    .sort((left, right) => (
      Number(right.active) - Number(left.active)
      || left.distanceSquared - right.distanceSquared
      || left.key.localeCompare(right.key)
    ))
    .slice(0, safeLimit)
    .map((candidate) => candidate.key))
}

/** Share a fixed probe-draw allowance across every label rendered in one frame. */
export function claimLabelProbeBudget(
  budget: LabelProbeBudget,
  frame: number,
  count: number,
  limit = MAX_LABEL_PROBE_DRAWS_PER_FRAME,
): boolean {
  const safeLimit = Number.isFinite(limit) ? Math.max(0, Math.floor(limit)) : 0
  if (budget.frame !== frame) {
    budget.frame = frame
    budget.remaining = safeLimit
  }
  const safeCount = Number.isFinite(count) ? Math.max(0, Math.floor(count)) : safeLimit + 1
  if (safeCount > budget.remaining) return false
  budget.remaining -= safeCount
  return true
}

export function labelProbeSamplesVisible(
  samples: readonly boolean[],
  hideAtOccludedSamples = 2,
): boolean {
  const threshold = Math.max(1, hideAtOccludedSamples)
  let occluded = 0
  for (const visible of samples) {
    if (!visible && ++occluded >= threshold) return false
  }
  return true
}

export function nextLabelOcclusionState(
  current: LabelOcclusionState,
  sampleVisible: boolean,
  hideAfter = 2,
): LabelOcclusionState {
  if (sampleVisible) {
    return current.hidden || current.occludedSamples !== 0
      ? INITIAL_LABEL_OCCLUSION_STATE
      : current
  }

  const occludedSamples = Math.min(
    current.occludedSamples + 1,
    Math.max(1, hideAfter),
  )
  const hidden = occludedSamples >= Math.max(1, hideAfter)
  return hidden === current.hidden && occludedSamples === current.occludedSamples
    ? current
    : { hidden, occludedSamples }
}
