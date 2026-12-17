/**
 * True while a modal dialog is open. Window-level viewer shortcuts check this:
 * a modal owns the keyboard even when focus has fallen to <body> (B4).
 */
export function modalDialogOpen(): boolean {
  try { return !!document.querySelector('dialog:modal') }
  catch { return !!document.querySelector('dialog[open][aria-modal="true"]') } // Engines without :modal.
}
