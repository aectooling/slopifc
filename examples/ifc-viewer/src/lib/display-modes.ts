export type ViewerDisplayMode = 'outline' | 'shaded' | 'toon'

export const DEFAULT_DISPLAY_MODE: ViewerDisplayMode = 'outline'
export const DISPLAY_MODE_STORAGE_KEY = 'slopifc.viewer.displayMode'

export function isViewerDisplayMode(value: unknown): value is ViewerDisplayMode {
  return value === 'outline' || value === 'shaded' || value === 'toon'
}

export function displayModeUsesToon(mode: ViewerDisplayMode): boolean {
  return mode === 'toon'
}

export function displayModeUsesEffects(mode: ViewerDisplayMode): boolean {
  return mode === 'outline' || mode === 'toon'
}

/** The user's last explicit choice, or null when they never chose one. */
export function storedDisplayMode(): ViewerDisplayMode | null {
  if (typeof window === 'undefined') return null
  try {
    const value = window.localStorage?.getItem(DISPLAY_MODE_STORAGE_KEY)
    return isViewerDisplayMode(value) ? value : null
  } catch {
    return null
  }
}

/** Stores an explicit choice. The default and the frame-budget fallback are never stored. */
export function saveDisplayMode(mode: ViewerDisplayMode) {
  if (typeof window === 'undefined') return
  try {
    window.localStorage?.setItem(DISPLAY_MODE_STORAGE_KEY, mode)
  } catch {
    // Viewer preferences are optional when storage is blocked.
  }
}
