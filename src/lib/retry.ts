/** How long after a failed load it is tried again. */
export const RETRY_MS = 5000

/**
 * Run a load until it works: phones lose signal in pubs, and a screen that gave up on its map
 * or questions would stay broken until reopened. Tries again every RETRY_MS and as soon as the
 * phone is back online; onError hears about every failure. Returns a function that stops it.
 */
export function loadUntilDone<T>(load: () => Promise<T>, onDone: (value: T) => void, onError: (e: unknown) => void = () => {}): () => void {
  let live = true
  let timer: ReturnType<typeof setTimeout> | null = null
  const again = () => {
    if (!timer) return
    clearTimeout(timer)
    run()
  }
  const stop = () => {
    live = false
    if (timer) clearTimeout(timer)
    globalThis.removeEventListener?.('online', again)
  }
  const run = () => {
    timer = null
    load().then(
      (v) => {
        if (!live) return
        stop()
        onDone(v)
      },
      (e: unknown) => {
        if (!live) return
        timer = setTimeout(run, RETRY_MS)
        onError(e)
      },
    )
  }
  globalThis.addEventListener?.('online', again)
  run()
  return stop
}
