import { profileSync } from '../diagnostics/edit-profile.js'
import type { IfcModel } from '../core/model.types.js'

/** One sorted 33-byte/product owned table, with no retained entity wrappers. */
export function ownProductAnchors(model: IfcModel) {
  return profileSync('anchors.own', () => ownProductAnchorsInner(model))
}
function ownProductAnchorsInner(model: IfcModel) {
  const selection = model.getEntities().byType('IFCPRODUCT', { includeSubtypes: true })
  const count = selection.getCount()
  const buffer = new ArrayBuffer(count * 33)
  const ids = new BigUint64Array(buffer, 0, count)
  const coordinates = new Float64Array(buffer, count * 8, count * 3)
  const present = new Uint8Array(buffer, count * 32, count)
  let row = 0
  for (const product of selection) ids[row++] = product.getExpressID()
  ids.sort()
  let anchorCount = 0
  for (let i = 0; i < count; i++) {
    const anchor = model.getProductAnchor(ids[i]!)
    if (anchor !== undefined) {
      present[i] = 1
      coordinates.set(anchor, i * 3)
      anchorCount++
    }
  }
  return {
    byteLength: buffer.byteLength,
    anchorCount,
    read(id: bigint): readonly [number, number, number] | undefined {
      let low = 0, high = count
      while (low < high) {
        const mid = low + Math.floor((high - low) / 2)
        if (ids[mid]! < id) low = mid + 1
        else high = mid
      }
      return low < count && ids[low] === id && present[low]
        ? [coordinates[low * 3]!, coordinates[low * 3 + 1]!, coordinates[low * 3 + 2]!]
        : undefined
    },
  }
}
