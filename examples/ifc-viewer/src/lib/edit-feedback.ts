import { create } from 'zustand'

export const useEditFeedback = create<{ applied: string; blocked: boolean; blockedRequest: number }>(() => ({ applied: '', blocked: false, blockedRequest: 0 }))
let timer: ReturnType<typeof setTimeout> | undefined
let blockedAction: HTMLElement | null = null
export function announceImplicitEdit(message: string, ms = 2500) {
  clearTimeout(timer)
  useEditFeedback.setState({ applied: message })
  timer = setTimeout(() => useEditFeedback.setState({ applied: '' }), ms)
}
export function showUnappliedDrafts(returnTo: HTMLElement | null) {
  blockedAction = returnTo
  useEditFeedback.setState(state => ({ blocked: true, blockedRequest: state.blockedRequest + 1 }))
  requestAnimationFrame(() => document.querySelector<HTMLElement>('[aria-label="Unapplied drafts"]')?.focus())
}
export function focusAfterDiscard(blocked: boolean) {
  const target = (blocked && blockedAction?.isConnected ? blockedAction : null)
    ?? document.querySelector<HTMLElement>('.inspector [data-edit-field-key]')
    ?? document.querySelector<HTMLElement>('[data-edit-action="export"]')
  blockedAction = null
  target?.focus()
}
