/** The phone layout's widest width: one bottom sheet (spec 4.4). The one phone breakpoint. */
export const PHONE_MAX = 719
/** Below this width the window holds one sheet at a time. */
export const TWO_SHEETS_MIN = 1100

/** Sheet and bar sizes of the shell, in CSS pixels (spec 4.1 to 4.4). */
export const SHELL = {
  nav: 360,
  inspector: 320,
  narrowSheet: 320,
  bar: 32,
  phoneTop: 45,
  phoneToolbar: 48,
  phoneContext: 45,
  phonePeek: 320,
  inset: 24,
} as const

export type ShellLayout = 'wide' | 'narrow' | 'phone'
export type Rect = { left: number; top: number; right: number; bottom: number }

export function shellLayout(width: number): ShellLayout {
  return width <= PHONE_MAX ? 'phone' : width < TWO_SHEETS_MIN ? 'narrow' : 'wide'
}

export type SheetState = { nav: boolean; inspector: boolean; full?: boolean }

let insets: { top: number; bottom: number } | undefined
if (typeof window !== 'undefined') window.addEventListener('resize', () => { insets = undefined })

/** The device's safe-area insets (a notch, a home bar) from CSS env(); zero elsewhere. Read once per size. */
export function safeAreaInsets(): { top: number; bottom: number } {
  if (insets) return insets
  if (typeof document === 'undefined' || !document.body) return { top: 0, bottom: 0 }
  const probe = document.body.appendChild(document.createElement('div'))
  probe.style.cssText = 'position:fixed;visibility:hidden;padding-top:env(safe-area-inset-top,0px);padding-bottom:env(safe-area-inset-bottom,0px)'
  const style = getComputedStyle(probe)
  insets = { top: parseFloat(style.paddingTop) || 0, bottom: parseFloat(style.paddingBottom) || 0 }
  probe.remove()
  return insets
}

/**
 * A phone sheet's peek height: 320, and never more than half the room between the
 * bars, so a short (landscape) screen keeps a strip of model above the sheet and
 * Expand still grows it. `below` is the height of the bars under the sheet.
 */
export function phonePeek(height: number, below: number = SHELL.phoneToolbar + SHELL.phoneContext): number {
  const { top, bottom } = safeAreaInsets()
  return Math.max(0, Math.min(SHELL.phonePeek, Math.floor((height - top - bottom - SHELL.phoneTop - below) / 2)))
}

/**
 * The part of the window that no sheet covers. Fit and focus aim at it, the
 * view strip and status block sit on its bottom corners, and the toolbar moves
 * into it only when a sheet would cover the toolbar.
 */
export function uncovered(width: number, height: number, sheets: SheetState): Rect {
  const layout = shellLayout(width)
  if (layout === 'phone') {
    const open = sheets.nav || sheets.inspector
    const inset = safeAreaInsets(), top = SHELL.phoneTop + inset.top
    const bottom = height - inset.bottom - SHELL.phoneToolbar - SHELL.phoneContext - (open ? sheets.full ? height : phonePeek(height) : 0)
    return { left: 0, top, right: width, bottom: Math.max(top, bottom) }
  }
  const navWidth = layout === 'wide' ? SHELL.nav : SHELL.narrowSheet
  const inspectorWidth = layout === 'wide' ? SHELL.inspector : SHELL.narrowSheet
  return {
    left: sheets.nav ? navWidth : 0,
    top: 0,
    right: width - (sheets.inspector ? inspectorWidth : 0),
    bottom: height,
  }
}

/** The safe frame: the uncovered rectangle minus the title block, the bottom bars and a 24 px margin. */
export function safeFrame(width: number, height: number, sheets: SheetState): Rect {
  const phone = shellLayout(width) === 'phone'
  const open = uncovered(width, height, sheets)
  const top = phone ? open.top : SHELL.bar
  const bottom = phone ? open.bottom : open.bottom - 2 * SHELL.bar
  const inset = phone ? 12 : SHELL.inset
  const rect = { left: open.left + inset, top: top + inset, right: open.right - inset, bottom: bottom - inset }
  // A frame too small to aim at falls back to the uncovered area.
  return rect.right - rect.left < 80 || rect.bottom - rect.top < 80 ? open : rect
}
