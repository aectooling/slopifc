import type { EngineId } from './protocol'

export interface EngineMeta {
  id: EngineId
  label: string
  /** npm package actually benchmarked. */
  pkg: string
  href: string
  blurb: string
  /** Tailwind colour tokens, shared by the cards and the timing bars. */
  accent: string
  bar: string
  /** Foreground that reads on top of `bar` (used by the live matrix cells). */
  tintText: string
}

export const ENGINES: Record<EngineId, EngineMeta> = {
  slopifc: {
    id: 'slopifc',
    label: 'slopifc',
    pkg: '@aectooling/slopifc-wasm',
    href: 'https://github.com/aectooling/slopifc-public',
    blurb:
      'Zig IFC parser, editor, author and STEP writer compiled to wasm32-freestanding.',
    accent: 'border-ink bg-ink text-surface',
    bar: 'bg-ink',
    tintText: 'text-surface',
  },
  'ifc-lite': {
    id: 'ifc-lite',
    label: 'ifc-lite',
    pkg: '@ifc-lite/parser + mutations + export',
    href: 'https://www.npmjs.com/package/@ifc-lite/parser',
    blurb:
      'TypeScript columnar parser paired with @ifc-lite/mutations overlay and @ifc-lite/export StepExporter.',
    accent: 'border-ink bg-ink/55 text-surface',
    bar: 'bg-ink/55',
    tintText: 'text-surface',
  },
  'web-ifc': {
    id: 'web-ifc',
    label: 'web-ifc',
    pkg: 'web-ifc',
    href: 'https://www.npmjs.com/package/web-ifc',
    blurb: 'C++ IFC loader and STEP writer compiled with Emscripten.',
    accent: 'border-ink bg-ink/25 text-ink',
    bar: 'bg-ink/25',
    tintText: 'text-ink',
  },
}
