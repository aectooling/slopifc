/** Uniform Fisher-Yates sample; sorted input makes selection independent of discovery order. */
export function seededSample(values, count, seed) {
  const pool = [...new Set(values)].sort((a, b) => a - b)
  let state = seed >>> 0
  const random = () => {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0
    return state / 0x100000000
  }
  const size = Math.min(count, pool.length)
  for (let i = 0; i < size; i += 1) {
    const j = i + Math.floor(random() * (pool.length - i))
    ;[pool[i], pool[j]] = [pool[j], pool[i]]
  }
  return pool.slice(0, size)
}

/** A fixed selection must belong to the same product population as sampled runs. */
export function selectProducts(values, count, seed, expressID = null) {
  if (expressID !== null) {
    if (!values.includes(expressID)) {
      throw new Error(`IFC #${expressID} is not a product candidate in this snapshot`)
    }
    return [expressID]
  }
  const selected = seededSample(values, count, seed)
  if (selected.length === 0) throw new Error('snapshot has no product candidates')
  return selected
}
