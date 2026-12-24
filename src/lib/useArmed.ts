import { useEffect, useState } from 'react'

const DISARM_MS = 4000

/**
 * "Tap again to confirm" state that lets go by itself after a few seconds. iPhones don't blur
 * buttons, so onBlur alone would leave it armed and one stray tap later would go through.
 */
export function useArmed(ms = DISARM_MS): [boolean, (armed: boolean) => void] {
  const [armed, setArmed] = useState(false)
  useEffect(() => {
    if (!armed) return
    const t = setTimeout(() => setArmed(false), ms)
    return () => clearTimeout(t)
  }, [armed, ms])
  return [armed, setArmed]
}
