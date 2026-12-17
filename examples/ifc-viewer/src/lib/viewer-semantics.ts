import { CATEGORICAL_COLORS, CLASS_COLORS } from './palettes'

export type ViewerColorMode = 'original' | 'class' | 'material'

export const DEFAULT_PALETTE_SEED = 1
export const MAX_PALETTE_SEED = 99

export function normalizeSemanticKey(value: string): string {
  return value.normalize('NFKC').trim().replace(/\s+/g, ' ').toUpperCase()
}

// Each class has a home slot in the pool: a named class its mock colour, any
// other class a hashed categorical colour. Shuffle permutes the pool.
const NAMED_COLORS = [...new Set(Object.values(CLASS_COLORS))]
const NAMED_SLOTS = new Map(Object.entries(CLASS_COLORS).map(([name, color]) => [normalizeSemanticKey(name), NAMED_COLORS.indexOf(color)]))
const CLASS_POOL = [...NAMED_COLORS, ...CATEGORICAL_COLORS]

function hashKey(key: string): number {
  let hash = 2166136261
  for (let index = 0; index < key.length; index++) {
    hash = Math.imul(hash ^ key.charCodeAt(index), 16777619)
  }
  return hash >>> 0
}

export function normalizePaletteSeed(seed: number): number {
  if (!Number.isFinite(seed)) return DEFAULT_PALETTE_SEED
  return Math.min(MAX_PALETTE_SEED, Math.max(1, Math.trunc(seed)))
}

/** The pool reordered by a seeded Fisher–Yates shuffle; the default seed keeps it. */
function shuffledPool(seed: number): readonly string[] {
  if (seed === DEFAULT_PALETTE_SEED) return CLASS_POOL
  const pool = [...CLASS_POOL]
  let state = Math.imul(seed, 0x9e3779b1) >>> 0
  for (let index = pool.length - 1; index > 0; index--) {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0
    const other = state % (index + 1);
    [pool[index], pool[other]] = [pool[other]!, pool[index]!]
  }
  return pool
}

/** A class's Class-lens colour: a function of its name and the seed alone, so every model agrees. */
export function classColor(key: string, seed: number): string {
  const normalized = normalizeSemanticKey(key)
  const slot = NAMED_SLOTS.get(normalized) ?? NAMED_COLORS.length + hashKey(normalized) % CATEGORICAL_COLORS.length
  return shuffledPool(normalizePaletteSeed(seed))[slot]!
}

export function semanticColorMap(keys: Iterable<string>, seed: number): Map<string, string> {
  return new Map([...new Set(keys)].map(key => [key, classColor(key, seed)]))
}

export function nextPaletteSeed(seed: number): number {
  return normalizePaletteSeed(seed) % MAX_PALETTE_SEED + 1
}
