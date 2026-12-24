import { describe, expect, it } from 'vitest'
import { uploadProblem } from './photos'

describe('upload problems', () => {
  it('never shows storage or browser jargon', () => {
    expect(uploadProblem('new row violates row-level security policy')).toBe('You can no longer send media for this.')
    expect(uploadProblem('Failed to fetch')).toMatch(/signal/)
    expect(uploadProblem('Load failed')).toMatch(/signal/)
    expect(uploadProblem('The object exceeded the maximum allowed size')).toMatch(/maximum/)
  })
})
