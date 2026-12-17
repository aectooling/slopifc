const integer = new Intl.NumberFormat('en-US')

export function count(value: number): string {
  return integer.format(value)
}

export function ms(value: number): string {
  if (value >= 1000) return `${(value / 1000).toFixed(2)} s`
  if (value >= 10) return `${value.toFixed(0)} ms`
  if (value >= 1) return `${value.toFixed(1)} ms`
  return `${value.toFixed(2)} ms`
}

export function bytes(value: number): string {
  if (value >= 1024 * 1024) return `${(value / 1024 / 1024).toFixed(1)} MB`
  if (value >= 1024) return `${(value / 1024).toFixed(1)} KB`
  return `${value} B`
}

/** MB/s over the whole run, the headline number people compare. */
export function throughput(byteLength: number, totalMs: number): string {
  if (totalMs <= 0) return '—'
  return `${(byteLength / 1024 / 1024 / (totalMs / 1000)).toFixed(1)} MB/s`
}

/** Format a precomputed bytes-per-second rate as MB/s. */
export function mbPerSec(bytesPerSecond: number): string {
  if (!Number.isFinite(bytesPerSecond) || bytesPerSecond <= 0) return '—'
  return `${(bytesPerSecond / 1024 / 1024).toFixed(1)} MB/s`
}

export function speedup(slower: number, faster: number): string {
  if (faster <= 0) return '—'
  return `${(slower / faster).toFixed(2)}×`
}
