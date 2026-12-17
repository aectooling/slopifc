import type { PlanPoint, PlanSegment } from './plan-loops.js'
import type { PlanCutResult } from './plan-slicer.js'

export interface PlanSheetOptions { marginMm?: number }

/** Paper coordinates in mm, X right and Y up, including the annotation strip below the plan. */
export function planSheet(plan: PlanCutResult, options: PlanSheetOptions) {
  const margin = options.marginMm ?? 8
  if (!Number.isFinite(margin) || margin < 0) throw new Error('Invalid paper margin')
  const [minX, minY, maxX, maxY] = plan.bounds, factor = 1000 / plan.scaleDenominator
  const width = Math.max(118, (maxX - minX) * factor) + 2 * margin
  const height = (maxY - minY) * factor + 2 * margin + 22
  const toPaper = ([x, y]: PlanPoint): PlanPoint => [margin + (x - minX) * factor, height - margin - (maxY - y) * factor]
  const toWorld = ([x, y]: PlanPoint): PlanPoint => [minX + (x - margin) / factor, maxY + (y - height + margin) / factor]
  const magnitude = 10 ** Math.floor(Math.log10(20 / factor))
  const metres = ([5, 2, 1].find(n => n * magnitude * factor <= 20) ?? 1) * magnitude
  const end = margin + metres * factor, y = margin + 5
  const [nx, ny] = plan.trueNorth, ox = width - margin - 7, oy = margin + 9
  const tip: PlanPoint = [ox + 6 * nx, oy + 6 * ny]
  const lines: PlanSegment[] = [
    [[margin, y], [end, y]], [[margin, y - 1], [margin, y + 1]], [[end, y - 1], [end, y + 1]],
    [[ox - 3 * nx, oy - 3 * ny], tip],
    [tip, [tip[0] - 2 * nx + ny, tip[1] - 2 * ny - nx]], [tip, [tip[0] - 2 * nx - ny, tip[1] - 2 * ny + nx]],
  ]
  const labels: { at: PlanPoint; text: string }[] = [
    { at: [margin, margin], text: metres + ' m' },
    { at: [margin + 25, y], text: 'Plan  1:' + plan.scaleDenominator + '   Elev. ' + plan.cutElevationMetres + ' m' },
    { at: [ox, margin + 16], text: 'N' },
  ]
  return { width, height, margin, factor, toPaper, toWorld, lines, labels }
}
