export type EditProfile = { stats: Record<string, { count: number; ms: number; maxMs: number; bytes: number }>; events: { name: string; start: number; ms: number }[] }
export function profileSample(name: string, ms: number, bytes = 0, start?: number) {
  const profile = (globalThis as typeof globalThis & { __editProfile?: EditProfile }).__editProfile
  if (!profile) return
  const row = profile.stats[name] ??= { count: 0, ms: 0, maxMs: 0, bytes: 0 }
  row.count++; row.ms += ms; row.maxMs = Math.max(row.maxMs, ms); row.bytes += bytes
  if (!name.startsWith('wasm.')) {
    const began = start ?? performance.now() - ms
    profile.events.push({ name, start: began, ms })
    performance.measure(`m1.${name}`, { start: began, duration: ms })
  }
}
export function profileSync<T>(name: string, run: () => T): T {
  if (!(globalThis as typeof globalThis & { __editProfile?: EditProfile }).__editProfile) return run()
  const start = performance.now()
  try { return run() } finally { profileSample(name, performance.now() - start, 0, start) }
}
export function profileBytes(name: string, bytes: number) { profileSample(name, 0, bytes) }

export function editProfilingEnabled(): boolean {
  return !!(globalThis as typeof globalThis & { __editProfile?: EditProfile }).__editProfile
}
