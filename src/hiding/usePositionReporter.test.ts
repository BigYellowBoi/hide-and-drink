import { describe, expect, it } from 'vitest'
import { reportDue } from './usePositionReporter'

const T = 1_000_000
const fix = (at: number, fake = false) => ({ lng: 153, lat: -27, accuracyM: 5, at, fake })

describe('reportDue', () => {
  it('reports every interval', () => {
    expect(reportDue(fix(T), null, T, 20)).toBe(true)
    const last = { at: T, fixAt: T, fixAgeMs: 0 }
    expect(reportDue(fix(T + 5000), last, T + 5000, 20)).toBe(false)
    expect(reportDue(fix(T), last, T + 20_000, 20)).toBe(true)
  })
  it('replaces an old position as soon as the unlocked phone has a new one', () => {
    const last = { at: T, fixAt: T - 600_000, fixAgeMs: 600_000 }
    expect(reportDue(fix(T - 600_000), last, T + 2000, 20)).toBe(false)
    expect(reportDue(fix(T + 1000), last, T + 2000, 20)).toBe(true)
  })
  it('sends a moved playtest point at once', () => {
    expect(reportDue(fix(T + 1000, true), { at: T, fixAt: T, fixAgeMs: 0 }, T + 1000, 20)).toBe(true)
  })
})
