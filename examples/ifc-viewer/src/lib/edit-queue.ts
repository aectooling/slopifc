/** One action lane. Work keeps FIFO order; save/leave barriers drain queued work
 * before acting, while preserving the order of multiple barriers themselves. */
export function createEditQueue() {
  type Task = { job: () => Promise<unknown>; resolve: (value: unknown) => void; reject: (reason: unknown) => void; drain: boolean }
  const tasks: Task[] = [], idle = new Set<() => void>(), listeners = new Set<() => void>()
  let pending = 0, running = false
  const notify = () => { for (const listener of listeners) listener() }
  const run = async () => {
    while (tasks.length) {
      // A barrier may have received more typing/history while the prior write
      // was pending. Drain those intents, without leapfrogging another barrier.
      const work = tasks[0].drain ? tasks.findIndex(task => !task.drain) : 0
      const task = tasks.splice(work < 0 ? 0 : work, 1)[0]
      try { task.resolve(await task.job()) } catch (reason) { task.reject(reason) }
      pending--; notify()
    }
    running = false
    for (const resolve of idle) resolve()
    idle.clear()
  }
  const add = <T,>(job: () => Promise<T>, drain: boolean): Promise<T> => new Promise<T>((resolve, reject) => {
    tasks.push({ job, resolve: value => resolve(value as T), reject, drain })
    pending++; notify()
    if (!running) { running = true; void Promise.resolve().then(run) }
  })
  return {
    getPending: () => pending,
    subscribe(listener: () => void) { listeners.add(listener); return () => { listeners.delete(listener) } },
    enqueue<T>(job: () => Promise<T>) { return add(job, false) },
    drain<T>(job: () => Promise<T>) { return add(job, true) },
    idle(): Promise<void> { return pending ? new Promise(resolve => idle.add(resolve)) : Promise.resolve() },
  }
}

export const editorQueue = createEditQueue()
