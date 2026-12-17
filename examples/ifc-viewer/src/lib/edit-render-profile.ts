/** Opt-in diagnostics used by the local Chrome profiling probe. */
export function profileEditRender(name: string, ms: number) {
  const data = (globalThis as typeof globalThis & { __editProfile?: { stats: Record<string, { count: number; ms: number; maxMs: number; bytes: number }>; events: { name: string; start: number; ms: number }[] } }).__editProfile
  if (!data) return
  const row = data.stats[name] ??= { count: 0, ms: 0, maxMs: 0, bytes: 0 }
  row.count++; row.ms += ms; row.maxMs = Math.max(row.maxMs, ms)
  data.events.push({ name, start: performance.now() - ms, ms })
}
