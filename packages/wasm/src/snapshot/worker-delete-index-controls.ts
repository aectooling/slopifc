/**
 * Worker-side state for delete-index controls, which bypass the request queue
 * because the prepare they steer holds it. One entry per prepare from its
 * arrival until it settles, so a control for a finished or unknown prepare
 * leaves nothing behind. Kept outside the worker entry, which exports nothing.
 */
export const workerDeleteIndexPrepares = new Map<number, { cancelled: boolean; resume?: (() => void) | undefined }>()
