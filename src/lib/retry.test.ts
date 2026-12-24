import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { loadUntilDone, RETRY_MS } from './retry'

describe('loadUntilDone', () => {
  beforeEach(() => void vi.useFakeTimers())
  afterEach(() => void vi.useRealTimers())

  it('tries again until it works, then stops', async () => {
    const load = vi.fn().mockRejectedValueOnce(new Error('offline')).mockResolvedValue('pack')
    const done = vi.fn()
    const failed = vi.fn()
    loadUntilDone(load, done, failed)
    await vi.advanceTimersByTimeAsync(0)
    expect(failed).toHaveBeenCalledTimes(1)
    await vi.advanceTimersByTimeAsync(RETRY_MS)
    expect(done).toHaveBeenCalledExactlyOnceWith('pack')
    await vi.advanceTimersByTimeAsync(RETRY_MS * 3)
    expect(load).toHaveBeenCalledTimes(2)
  })

  it('does nothing more once stopped', async () => {
    const load = vi.fn().mockRejectedValue(new Error('offline'))
    const done = vi.fn()
    const stop = loadUntilDone(load, done)
    await vi.advanceTimersByTimeAsync(0)
    stop()
    await vi.advanceTimersByTimeAsync(RETRY_MS * 3)
    expect(load).toHaveBeenCalledTimes(1)
    expect(done).not.toHaveBeenCalled()
  })
})
