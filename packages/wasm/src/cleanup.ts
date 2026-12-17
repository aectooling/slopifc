/** Always attempt cleanup, preserving an operation error over a cleanup error. */
export function withCleanup<T>(operation: () => T, cleanup: () => void): T {
  let succeeded = false
  try {
    const result = operation()
    succeeded = true
    return result
  } finally {
    if (succeeded) cleanup()
    else {
      try { cleanup() } catch { /* Preserve the original operation error. */ }
    }
  }
}
