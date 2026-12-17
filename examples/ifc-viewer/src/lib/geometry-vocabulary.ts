// Advice only. Attribution belongs to Zig origin(reason, detail) and incoming records.
import advice from '../../../../shared/geometry-advice.json' with { type: 'json' }
export const GEOMETRY_VOCABULARY: Readonly<Record<string, { happened: string; check: string; specialCheck?: string }>> = advice.pairs
export const GEOMETRY_ADVICE = advice
